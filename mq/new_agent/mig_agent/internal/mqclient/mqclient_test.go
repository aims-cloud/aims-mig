package mqclient

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"mig-agent/internal/version"
)

func newTestClient(url, vmID string) *Client {
	return New(Options{BaseURL: url, VMID: vmID})
}

func TestInboxSendsTheThreeHeadersAndParameters(t *testing.T) {
	var got *http.Request
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = r.Clone(context.Background())
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"server_time":"2026-09-21T04:00:00.000Z","messages":[]}`)
	}))
	defer srv.Close()

	res, err := newTestClient(srv.URL, "vm-0142").Inbox(context.Background(), 7, 30, 16)
	if err != nil {
		t.Fatal(err)
	}
	if res.ServerTime != "2026-09-21T04:00:00.000Z" || len(res.Messages) != 0 {
		t.Fatalf("result %+v", res)
	}
	if got.URL.Path != "/agent/v1/inbox" {
		t.Fatalf("path %s", got.URL.Path)
	}
	q := got.URL.Query()
	if q.Get("after") != "7" || q.Get("wait") != "30" || q.Get("limit") != "16" {
		t.Fatalf("query %v", q)
	}
	if got.Header.Get(ProtocolHeader) != "1" {
		t.Fatalf("%s = %q", ProtocolHeader, got.Header.Get(ProtocolHeader))
	}
	if got.Header.Get("User-Agent") != version.UserAgent() {
		t.Fatalf("User-Agent = %q", got.Header.Get("User-Agent"))
	}
	if got.Header.Get(VMIDHeader) != "vm-0142" {
		t.Fatalf("%s = %q", VMIDHeader, got.Header.Get(VMIDHeader))
	}
}

func TestInboxParsesEnvelopeWithRawPayload(t *testing.T) {
	// Byte-for-byte payload passthrough: the server splices the bytes
	// rest-api enqueued into the envelope and the agent must not re-encode.
	body := `{"server_time":"2026-09-21T04:00:00.000Z","messages":[` +
		`{"schema":"mig.command.v1","id":"3f6b","command_id":1234,"seq":7,"vm_id":"vm-0142",` +
		`"request":"req-8f3c12","kind":"migrate.start","issued_at":"2026-09-21T03:59:58.000Z",` +
		`"expires_at":null,"payload":{"b":2,"a":[1,{"deep":true}]}}]}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, body)
	}))
	defer srv.Close()

	res, err := newTestClient(srv.URL, "vm-0142").Inbox(context.Background(), 0, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Messages) != 1 {
		t.Fatalf("%d messages", len(res.Messages))
	}
	m := res.Messages[0]
	if m.Schema != EnvelopeSchema || m.CommandID != 1234 || m.Seq != 7 || m.Kind != "migrate.start" ||
		m.Request != "req-8f3c12" || m.VMID != "vm-0142" || m.ID != "3f6b" {
		t.Fatalf("envelope %+v", m)
	}
	if m.ExpiresAt != nil {
		t.Fatalf("expires_at should be nil, got %v", *m.ExpiresAt)
	}
	if string(m.Payload) != `{"b":2,"a":[1,{"deep":true}]}` {
		t.Fatalf("payload was not kept raw: %s", m.Payload)
	}
}

func TestInbox204(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	res, err := newTestClient(srv.URL, "vm-1").Inbox(context.Background(), 0, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	if !res.NoContent || len(res.Messages) != 0 {
		t.Fatalf("%+v", res)
	}
}

func TestInboxOmitsLimitWhenZero(t *testing.T) {
	var raw string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw = r.URL.RawQuery
		io.WriteString(w, `{"messages":[]}`)
	}))
	defer srv.Close()
	if _, err := newTestClient(srv.URL, "vm-1").Inbox(context.Background(), 0, 5, 0); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(raw, "limit") {
		t.Fatalf("limit should be left to the server default: %q", raw)
	}
}

func TestErrorBodiesOfTheContract(t *testing.T) {
	cases := []struct {
		status int
		body   string
		reason string
		field  string
		want   string
	}{
		{400, `{"reason":"unsupported_protocol","supported":["1"]}`, ReasonUnsupportedProtocol, "supported", "1"},
		{400, `{"reason":"bad_user_agent","expected":"mig-agent/<major.minor.patch>[+build]"}`, ReasonBadUserAgent, "expected", "mig-agent/<major.minor.patch>[+build]"},
		{400, `{"reason":"bad_vm_id","detail":"X-MIG-VM-ID: <vm id> is required"}`, ReasonBadVMID, "detail", "X-MIG-VM-ID: <vm id> is required"},
		{400, `{"reason":"bad_request","detail":"after must be a non-negative integer"}`, ReasonBadRequest, "detail", "after must be a non-negative integer"},
		{413, `{"reason":"body_too_large","limit":4194304}`, ReasonBodyTooLarge, "limit", "4194304"},
		{426, `{"reason":"agent_upgrade_required","min_agent_version":"3.0.0","agent_version":"2.0.0"}`, ReasonUpgradeRequired, "min_agent_version", "3.0.0"},
	}
	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
		}))
		_, err := newTestClient(srv.URL, "vm-1").Inbox(context.Background(), 0, 0, 0)
		srv.Close()
		ae, ok := err.(*APIError)
		if !ok {
			t.Fatalf("%s: error is %T (%v)", tc.reason, err, err)
		}
		if ae.Status != tc.status || ae.Reason != tc.reason {
			t.Fatalf("got %d %s, want %d %s", ae.Status, ae.Reason, tc.status, tc.reason)
		}
		if got := ae.Field(tc.field); got != tc.want {
			t.Fatalf("%s field %s = %q, want %q", tc.reason, tc.field, got, tc.want)
		}
		if ae.Retryable() {
			t.Fatalf("%s must not be retryable", tc.reason)
		}
	}
}

func TestServerErrorIsRetryable(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(503)
		io.WriteString(w, "upstream down")
	}))
	defer srv.Close()
	_, err := newTestClient(srv.URL, "vm-1").Inbox(context.Background(), 0, 0, 0)
	ae, ok := err.(*APIError)
	if !ok {
		t.Fatalf("error is %T", err)
	}
	if !ae.Retryable() || ae.Body != "upstream down" {
		t.Fatalf("%+v", ae)
	}
}

func TestAckBody(t *testing.T) {
	var body map[string]interface{}
	var ctype, method string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		method = r.Method + " " + r.URL.Path
		ctype = r.Header.Get("Content-Type")
		raw, _ := io.ReadAll(r.Body)
		json.Unmarshal(raw, &body)
		io.WriteString(w, `{"command_id":1234,"seq":7,"acked":true}`)
	}))
	defer srv.Close()

	res, err := newTestClient(srv.URL, "vm-0142").Ack(context.Background(), 1234)
	if err != nil {
		t.Fatal(err)
	}
	if method != "POST /agent/v1/inbox/ack" {
		t.Fatalf("request %q", method)
	}
	if ctype != "application/json" {
		t.Fatalf("content type %q", ctype)
	}
	if len(body) != 1 || body["command_id"] != float64(1234) {
		t.Fatalf("body %v - the contract is exactly {\"command_id\": n}", body)
	}
	if res.CommandID != 1234 || res.Seq != 7 || !res.Acked {
		t.Fatalf("result %+v", res)
	}
}

func TestAckUnknownAndMismatch(t *testing.T) {
	for _, tc := range []struct {
		status int
		body   string
		reason string
	}{
		{404, `{"reason":"unknown_command","command_id":1}`, ReasonUnknownCommand},
		{403, `{"reason":"vm_id_mismatch","command_id":1}`, ReasonVMIDMismatch},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
		}))
		_, err := newTestClient(srv.URL, "vm-1").Ack(context.Background(), 1)
		srv.Close()
		ae, ok := err.(*APIError)
		if !ok || ae.Reason != tc.reason || ae.Retryable() {
			t.Fatalf("%d: %v", tc.status, err)
		}
	}
}

func TestInboxHonoursContextCancellation(t *testing.T) {
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		<-release
	}))
	defer func() { close(release); srv.Close() }()

	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(50 * time.Millisecond); cancel() }()
	start := time.Now()
	if _, err := newTestClient(srv.URL, "vm-1").Inbox(ctx, 0, 30, 0); err == nil {
		t.Fatal("expected an error")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Fatalf("cancellation took %v", d)
	}
}

func TestInboxTimeoutIsWaitPlusSlack(t *testing.T) {
	// wait=0 means the server answers at once; the deadline must still leave
	// TimeoutSlack, so a 200ms server is fine.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(200 * time.Millisecond)
		io.WriteString(w, `{"messages":[]}`)
	}))
	defer srv.Close()
	start := time.Now()
	if _, err := newTestClient(srv.URL, "vm-1").Inbox(context.Background(), 0, 0, 0); err != nil {
		t.Fatalf("a slow answer within the slack must not time out: %v", err)
	}
	if d := time.Since(start); d < 150*time.Millisecond {
		t.Fatalf("suspiciously fast: %v", d)
	}
}

func TestSetVMID(t *testing.T) {
	var seen string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = r.Header.Get(VMIDHeader)
		io.WriteString(w, `{"messages":[]}`)
	}))
	defer srv.Close()
	c := newTestClient(srv.URL, "vm-old")
	c.SetVMID("vm-new")
	if c.VMID() != "vm-new" {
		t.Fatal("SetVMID did not take")
	}
	if _, err := c.Inbox(context.Background(), 0, 0, 0); err != nil {
		t.Fatal(err)
	}
	if seen != "vm-new" {
		t.Fatalf("header %q", seen)
	}
}
