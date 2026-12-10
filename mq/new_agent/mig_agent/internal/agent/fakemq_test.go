package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strconv"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/mqclient"
)

// fakeMQ is a stand-in for mig_mq_server/api/agent/inbox.py. The header gate,
// the parameter validation, the implicit ack, the ack outcomes and the error
// bodies are copied from that implementation (and from deps.py) so that a
// change on the server side shows up here as a failing test.
type fakeMQ struct {
	mu  sync.Mutex
	srv *httptest.Server

	msgs       []mqclient.Message
	acked      map[int64]bool
	deliveries map[int64]int
	// extra forces a command to be handed out again even though it was
	// acknowledged - what the real server does when a lease expires because
	// the ack was lost (contract v3 §2.2, at-least-once).
	extra map[int64]int

	maxDeliveries int
	holdEmpty     time.Duration // how long an empty long-poll is held
	failNext      int           // answer 5xx this many times first
	failStatus    int
	noContentNext int
	inboxStatus   int    // forced status for GET /inbox (0 = normal)
	inboxBody     string // body that goes with inboxStatus
	ackStatus     int    // forced status for POST /ack
	ackBody       string

	inboxCalls int
	afters     []int64
	waits      []int
	limits     []int
	ackCalls   map[int64]int
	ackTotal   int
	headers    []http.Header

	onInbox func(n int)
	onAck   func(commandID int64, n int)
}

// serverUARe and serverVMIDRe are the server's regexes (deps.py, states.py).
var (
	serverUARe   = regexp.MustCompile(`^mig-agent/([0-9]{1,6}(?:\.[0-9]{1,6}){0,3})(?:[-+][0-9A-Za-z.+-]{1,64})?(?:\s.*)?$`)
	serverVMIDRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)
)

func newFakeMQ(t *testing.T) *fakeMQ {
	f := &fakeMQ{
		acked:         map[int64]bool{},
		deliveries:    map[int64]int{},
		extra:         map[int64]int{},
		ackCalls:      map[int64]int{},
		maxDeliveries: 10,
		failStatus:    503,
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/agent/v1/inbox", f.handleInbox)
	mux.HandleFunc("/agent/v1/inbox/ack", f.handleAck)
	f.srv = httptest.NewServer(mux)
	t.Cleanup(f.srv.Close)
	return f
}

// enqueue adds a command with the next seq, as core/commands.enqueue does.
func (f *fakeMQ) enqueue(vmID, kind, payload string) mqclient.Message {
	f.mu.Lock()
	defer f.mu.Unlock()
	seq := int64(len(f.msgs) + 1)
	m := mqclient.Message{
		Schema:    mqclient.EnvelopeSchema,
		ID:        fmt.Sprintf("00000000-0000-4000-8000-%012d", seq),
		CommandID: 1000 + seq,
		Seq:       seq,
		VMID:      vmID,
		Request:   "req-test",
		Kind:      kind,
		IssuedAt:  "2026-09-21T04:00:00.000Z",
		Payload:   json.RawMessage(payload),
	}
	f.msgs = append(f.msgs, m)
	return m
}

func (f *fakeMQ) url() string { return f.srv.URL }

func (f *fakeMQ) snapshot() (inboxCalls int, afters []int64, ackTotal int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.inboxCalls, append([]int64(nil), f.afters...), f.ackTotal
}

// params returns the query parameters of poll i (0-based).
func (f *fakeMQ) params(i int) (wait, limit int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if i >= len(f.waits) {
		return -1, -1
	}
	return f.waits[i], f.limits[i]
}

func (f *fakeMQ) acks(commandID int64) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.ackCalls[commandID]
}

// reject mirrors deps.check_client + vm_principal: protocol, then User-Agent,
// then the VM id - all before the body is read.
func (f *fakeMQ) reject(w http.ResponseWriter, r *http.Request) bool {
	if r.Header.Get(mqclient.ProtocolHeader) != "1" {
		writeJSON(w, 400, map[string]interface{}{"reason": "unsupported_protocol", "supported": []string{"1"}})
		return true
	}
	if !serverUARe.MatchString(r.Header.Get("User-Agent")) {
		writeJSON(w, 400, map[string]interface{}{"reason": "bad_user_agent",
			"expected": "mig-agent/<major.minor.patch>[+build]"})
		return true
	}
	if !serverVMIDRe.MatchString(r.Header.Get(mqclient.VMIDHeader)) {
		writeJSON(w, 400, map[string]interface{}{"reason": "bad_vm_id",
			"detail": "X-MIG-VM-ID: <vm id> is required"})
		return true
	}
	return false
}

func (f *fakeMQ) handleInbox(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	f.headers = append(f.headers, r.Header.Clone())
	f.inboxCalls++
	n := f.inboxCalls
	onInbox := f.onInbox
	f.mu.Unlock()
	if onInbox != nil {
		onInbox(n)
	}
	if f.reject(w, r) {
		return
	}
	afterN, ok := intParam(w, r, "after", 0)
	if !ok {
		return
	}
	after := int64(afterN)
	wait, ok := intParam(w, r, "wait", 30)
	if !ok {
		return
	}
	limit, ok := intParam(w, r, "limit", 16)
	if !ok {
		return
	}
	if wait > 30 {
		wait = 30 // MIG_INBOX_MAX_WAIT_SEC
	}

	f.mu.Lock()
	f.afters = append(f.afters, after)
	f.waits = append(f.waits, wait)
	f.limits = append(f.limits, limit)
	if f.inboxStatus != 0 {
		status, body := f.inboxStatus, f.inboxBody
		f.mu.Unlock()
		w.WriteHeader(status)
		io.WriteString(w, body)
		return
	}
	if f.failNext > 0 {
		f.failNext--
		status := f.failStatus
		f.mu.Unlock()
		writeJSON(w, status, map[string]interface{}{"reason": "internal_error"})
		return
	}
	if f.noContentNext > 0 {
		f.noContentNext--
		f.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
		return
	}
	// Implicit ack: every unacked command with seq <= after (inbox.py).
	for _, m := range f.msgs {
		if m.Seq <= after {
			f.acked[m.CommandID] = true
		}
	}
	out := f.fetchLocked(after, limit)
	hold := f.holdEmpty
	f.mu.Unlock()

	if len(out) == 0 && wait > 0 && hold > 0 {
		max := time.Duration(wait) * time.Second
		if hold > max {
			hold = max
		}
		select {
		case <-time.After(hold):
		case <-r.Context().Done():
			w.WriteHeader(http.StatusNoContent) // client went away
			return
		}
		f.mu.Lock()
		out = f.fetchLocked(after, limit)
		f.mu.Unlock()
	}
	writeJSON(w, 200, map[string]interface{}{
		"server_time": "2026-09-21T04:00:00.000Z",
		"messages":    out,
	})
}

func (f *fakeMQ) fetchLocked(after int64, limit int) []mqclient.Message {
	out := []mqclient.Message{}
	for _, m := range f.msgs {
		if len(out) >= limit {
			break
		}
		if m.Seq <= after || f.acked[m.CommandID] || f.deliveries[m.CommandID] >= f.maxDeliveries {
			continue
		}
		f.deliveries[m.CommandID]++
		out = append(out, m)
	}
	for _, m := range f.msgs {
		if f.extra[m.CommandID] == 0 || len(out) >= limit || contains(out, m.CommandID) {
			continue
		}
		f.extra[m.CommandID]--
		f.deliveries[m.CommandID]++
		out = append(out, m)
	}
	return out
}

func (f *fakeMQ) handleAck(w http.ResponseWriter, r *http.Request) {
	if f.reject(w, r) {
		return
	}
	raw, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	var body map[string]interface{}
	if err := json.Unmarshal(raw, &body); err != nil {
		writeJSON(w, 400, map[string]interface{}{"reason": "bad_json", "detail": "body is not valid JSON"})
		return
	}
	idf, ok := body["command_id"].(float64)
	if !ok || idf < 1 || idf != float64(int64(idf)) {
		writeJSON(w, 400, map[string]interface{}{"reason": "bad_request",
			"detail": "command_id must be a positive integer"})
		return
	}
	id := int64(idf)

	f.mu.Lock()
	f.ackCalls[id]++
	f.ackTotal++
	n := f.ackCalls[id]
	onAck := f.onAck
	status, forced := f.ackStatus, f.ackBody
	f.mu.Unlock()
	if onAck != nil {
		defer onAck(id, n)
	}
	if status != 0 {
		w.WriteHeader(status)
		io.WriteString(w, forced)
		return
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	for _, m := range f.msgs {
		if m.CommandID != id {
			continue
		}
		if m.VMID != r.Header.Get(mqclient.VMIDHeader) {
			writeJSON(w, 403, map[string]interface{}{"reason": "vm_id_mismatch", "command_id": id})
			return
		}
		f.acked[id] = true
		writeJSON(w, 200, map[string]interface{}{"command_id": id, "seq": m.Seq, "acked": true})
		return
	}
	writeJSON(w, 404, map[string]interface{}{"reason": "unknown_command", "command_id": id})
}

func contains(msgs []mqclient.Message, id int64) bool {
	for _, m := range msgs {
		if m.CommandID == id {
			return true
		}
	}
	return false
}

// stopAfterAcks cancels the run at the first poll that happens after n acks
// have been received. Cancelling from the ack handler itself would race with
// the client reading the response.
func stopAfterAcks(f *fakeMQ, n int, cancel context.CancelFunc) {
	f.onInbox = func(int) {
		f.mu.Lock()
		total := f.ackTotal
		f.mu.Unlock()
		if total >= n {
			cancel()
		}
	}
}

func intParam(w http.ResponseWriter, r *http.Request, name string, def int) (int, bool) {
	raw := r.URL.Query().Get(name)
	if raw == "" {
		return def, true
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 {
		writeJSON(w, 400, map[string]interface{}{"reason": "bad_request",
			"detail": name + " must be a non-negative integer"})
		return 0, false
	}
	return v, true
}

func writeJSON(w http.ResponseWriter, status int, body interface{}) {
	data, _ := json.Marshal(body)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}
