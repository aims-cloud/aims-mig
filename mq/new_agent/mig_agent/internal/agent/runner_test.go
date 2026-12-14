package agent

import (
	"bytes"
	"context"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/backoff"
	"mig-agent/internal/config"
	"mig-agent/internal/identity"
	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/state"
)

// ---------------------------------------------------------------------------
// harness
// ---------------------------------------------------------------------------

type countingIdentity struct {
	mu      sync.Mutex
	calls   int
	reasons []string
}

func (c *countingIdentity) Recheck(ctx context.Context, reason string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.calls++
	c.reasons = append(c.reasons, reason)
	return nil
}

func (c *countingIdentity) count() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.calls
}

type harness struct {
	t      *testing.T
	mq     *fakeMQ
	dir    string
	cfg    *config.Config
	layout state.Layout
	seen   *state.Seen
	log    *logging.Logger
	logBuf *bytes.Buffer
	ident  *countingIdentity
	client *mqclient.Client
	sink   *fakeSink

	mu     sync.Mutex
	sleeps []time.Duration
}

type harnessOpts struct {
	dir       string
	vmID      string
	userAgent string
	wait      int
	retention time.Duration
}

func newHarness(t *testing.T, mq *fakeMQ, o harnessOpts) *harness {
	t.Helper()
	if o.dir == "" {
		o.dir = t.TempDir()
	}
	if o.vmID == "" {
		o.vmID = "vm-0142"
	}
	if o.retention == 0 {
		o.retention = 7 * 24 * time.Hour
	}
	h := &harness{t: t, mq: mq, dir: o.dir, logBuf: &bytes.Buffer{}, ident: &countingIdentity{},
		sink: &fakeSink{}}
	h.cfg = config.Defaults()
	h.cfg.RootDir = o.dir
	h.cfg.CommandURL = mq.url()
	h.cfg.PollWaitSec = o.wait
	h.cfg.InboxLimit = 16
	h.layout = state.NewLayout(o.dir)
	if err := h.layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	log, err := logging.New(logging.Options{Level: logging.LevelDebug, Stderr: h.logBuf})
	if err != nil {
		t.Fatal(err)
	}
	h.log = log
	seen, err := state.OpenSeen(h.layout.SeenFile(), o.retention, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	h.seen = seen
	h.client = mqclient.New(mqclient.Options{BaseURL: mq.url(), VMID: o.vmID, UserAgent: o.userAgent})
	return h
}

// sleep records the delay instead of waiting, so the backoff sequence can be
// asserted and the tests stay fast.
func (h *harness) sleep(ctx context.Context, d time.Duration) error {
	h.mu.Lock()
	h.sleeps = append(h.sleeps, d)
	h.mu.Unlock()
	return ctx.Err()
}

func (h *harness) delays() []time.Duration {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]time.Duration(nil), h.sleeps...)
}

func (h *harness) runner(handlers map[string]Handler) *Runner {
	b := backoff.New()
	b.Jitter = 0
	after := int64(0)
	if in, err := state.LoadInbox(h.layout.InboxFile()); err == nil {
		after = in.After
	}
	return New(Options{
		Config: h.cfg, Log: h.log, Client: h.client, Layout: h.layout, Seen: h.seen,
		Identity: h.ident, Handlers: handlers, After: after, Report: h.sink,
		Sleep: h.sleep, Backoff: b, MinEmptyInterval: time.Millisecond,
	})
}

// run drives the loop until ctx is done, with a hard safety timeout.
func (h *harness) run(ctx context.Context, r *Runner) {
	h.t.Helper()
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- r.Run(ctx) }()
	select {
	case err := <-done:
		if err != nil {
			h.t.Fatalf("Run returned %v\nlog:\n%s", err, h.logBuf.String())
		}
	case <-time.After(25 * time.Second):
		h.t.Fatalf("Run did not return\nlog:\n%s", h.logBuf.String())
	}
}

func (h *harness) logText() string { return h.logBuf.String() }

func (h *harness) afterOnDisk() int64 {
	in, err := state.LoadInbox(h.layout.InboxFile())
	if err != nil {
		if os.IsNotExist(err) {
			return 0
		}
		h.t.Fatal(err)
	}
	return in.After
}

// countingHandler records every execution.
type countingHandler struct {
	mu   sync.Mutex
	runs []int64
	fn   func(ctx context.Context, msg mqclient.Message) Outcome
}

func (c *countingHandler) Handle(ctx context.Context, msg mqclient.Message) Outcome {
	c.mu.Lock()
	c.runs = append(c.runs, msg.CommandID)
	c.mu.Unlock()
	if c.fn != nil {
		return c.fn(ctx, msg)
	}
	return Outcome{Status: state.OutcomeDone}
}

func (c *countingHandler) count() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.runs)
}

// ---------------------------------------------------------------------------
// V2: the loop
// ---------------------------------------------------------------------------

func TestEmptyListMeansAskAgainAtOnce(t *testing.T) {
	mq := newFakeMQ(t)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 5 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))

	calls, afters, acks := mq.snapshot()
	if calls < 5 {
		t.Fatalf("%d polls, expected the empty answer to be re-requested", calls)
	}
	for _, a := range afters {
		if a != 0 {
			t.Fatalf("after moved to %d although nothing was processed: %v", a, afters)
		}
	}
	if acks != 0 {
		t.Fatalf("%d acks for an empty inbox", acks)
	}
	if got := len(h.delays()); got == 0 {
		t.Fatal("expected the small anti-spin floor to be used")
	}
}

func TestNoContentIsTreatedAsEmpty(t *testing.T) {
	mq := newFakeMQ(t)
	mq.noContentNext = 3
	mq.enqueue("vm-0142", "test.kind", `{}`)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	handler := &countingHandler{}
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": handler}))

	calls, _, _ := mq.snapshot()
	if calls < 4 {
		t.Fatalf("%d polls: the three 204 answers should have been followed by a fourth request", calls)
	}
	if handler.count() != 1 {
		t.Fatalf("the command ran %d times", handler.count())
	}
	if !strings.Contains(h.logText(), "204") {
		t.Fatalf("204 not mentioned in the log:\n%s", h.logText())
	}
}

func TestServerErrorsBackOffExponentiallyAndKeepTheCursor(t *testing.T) {
	mq := newFakeMQ(t)
	mq.failNext = 4
	mq.enqueue("vm-0142", "test.kind", `{}`)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	handler := &countingHandler{}
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": handler}))

	want := []time.Duration{time.Second, 2 * time.Second, 4 * time.Second, 8 * time.Second}
	got := h.delays()
	if len(got) < len(want) {
		t.Fatalf("delays %v, want at least %v\nlog:\n%s", got, want, h.logText())
	}
	for i, w := range want {
		if got[i] != w {
			t.Fatalf("delay %d = %v, want %v (full: %v)", i, got[i], w, got)
		}
	}
	_, afters, _ := mq.snapshot()
	for i := 0; i < 5 && i < len(afters); i++ {
		if afters[i] != 0 {
			t.Fatalf("after changed during the outage: %v", afters)
		}
	}
	if handler.count() != 1 {
		t.Fatalf("the command ran %d times after recovery", handler.count())
	}
}

func TestBackoffResetsAfterASuccess(t *testing.T) {
	mq := newFakeMQ(t)
	mq.failNext = 2
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n == 4 {
			mq.mu.Lock()
			mq.failNext = 2 // fail again after a successful poll
			mq.mu.Unlock()
		}
		if n >= 7 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))
	got := h.delays()
	// 1s, 2s for the first outage; the success in between must reset it, so
	// the second outage starts at 1s again.
	var backoffs []time.Duration
	for _, d := range got {
		if d >= time.Second {
			backoffs = append(backoffs, d)
		}
	}
	if len(backoffs) < 4 || backoffs[0] != time.Second || backoffs[1] != 2*time.Second ||
		backoffs[2] != time.Second || backoffs[3] != 2*time.Second {
		t.Fatalf("backoff did not reset after the successful poll: %v", backoffs)
	}
}

func TestLongPollWaitExpires(t *testing.T) {
	mq := newFakeMQ(t)
	mq.holdEmpty = 400 * time.Millisecond
	h := newHarness(t, mq, harnessOpts{wait: 2})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 3 {
			cancel()
		}
	}
	start := time.Now()
	h.run(ctx, h.runner(nil))
	elapsed := time.Since(start)
	if elapsed < 700*time.Millisecond {
		t.Fatalf("two long-polls of 400ms took only %v - the agent is not waiting", elapsed)
	}
	wait, limit := mq.params(0)
	if wait != 2 {
		t.Fatalf("wait parameter %d, want 2", wait)
	}
	if limit != 16 {
		t.Fatalf("limit parameter %d, want 16", limit)
	}
}

// ---------------------------------------------------------------------------
// V2: the three headers and the documented error codes
// ---------------------------------------------------------------------------

func TestAllRequestsCarryTheThreeHeaders(t *testing.T) {
	mq := newFakeMQ(t)
	mq.enqueue("vm-0142", "test.kind", `{}`)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": &countingHandler{}}))

	mq.mu.Lock()
	defer mq.mu.Unlock()
	if len(mq.headers) == 0 {
		t.Fatal("no requests recorded")
	}
	for i, hd := range mq.headers {
		if hd.Get(mqclient.ProtocolHeader) != "1" {
			t.Fatalf("request %d: %s = %q", i, mqclient.ProtocolHeader, hd.Get(mqclient.ProtocolHeader))
		}
		if !serverUARe.MatchString(hd.Get("User-Agent")) {
			t.Fatalf("request %d: User-Agent %q would be rejected", i, hd.Get("User-Agent"))
		}
		if !serverVMIDRe.MatchString(hd.Get(mqclient.VMIDHeader)) {
			t.Fatalf("request %d: %s %q would be rejected", i, mqclient.VMIDHeader, hd.Get(mqclient.VMIDHeader))
		}
	}
}

func TestBadUserAgentIsReportedAndBackedOff(t *testing.T) {
	mq := newFakeMQ(t)
	h := newHarness(t, mq, harnessOpts{wait: 0, userAgent: "curl/8.0"})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 2 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))
	if !strings.Contains(h.logText(), "User-Agent") || !strings.Contains(h.logText(), "agent bug") {
		t.Fatalf("400 bad_user_agent was not diagnosed:\n%s", h.logText())
	}
	if d := h.delays(); len(d) == 0 || d[0] != time.Second {
		t.Fatalf("no backoff after a 400: %v", d)
	}
	if h.afterOnDisk() != 0 {
		t.Fatal("cursor must not move on a 400")
	}
}

func TestUnsupportedProtocolIsDiagnosed(t *testing.T) {
	mq := newFakeMQ(t)
	mq.inboxStatus = 400
	mq.inboxBody = `{"reason":"unsupported_protocol","supported":["2"]}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 2 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))
	if !strings.Contains(h.logText(), "supports 2") {
		t.Fatalf("the supported protocol list was not logged:\n%s", h.logText())
	}
}

func TestUpgradeRequiredDoesNotSelfUpgrade(t *testing.T) {
	mq := newFakeMQ(t)
	mq.inboxStatus = 426
	mq.inboxBody = `{"reason":"agent_upgrade_required","min_agent_version":"3.0.0","agent_version":"2.0.0"}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 3 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))
	log := h.logText()
	if !strings.Contains(log, "3.0.0") || !strings.Contains(log, "not upgrading automatically") {
		t.Fatalf("426 was not reported as the plan requires:\n%s", log)
	}
	if d := h.delays(); len(d) < 2 || d[0] != time.Second || d[1] != 2*time.Second {
		t.Fatalf("426 must back off, got %v", d)
	}
	if calls, _, _ := mq.snapshot(); calls < 3 {
		t.Fatalf("the agent stopped polling after a 426 (%d polls)", calls)
	}
}

func TestInboxForbiddenTriggersIdentityRecheck(t *testing.T) {
	mq := newFakeMQ(t)
	mq.inboxStatus = 403
	mq.inboxBody = `{"reason":"vm_id_mismatch"}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 2 {
			cancel()
		}
	}
	h.run(ctx, h.runner(nil))
	if h.ident.count() < 1 {
		t.Fatalf("403 vm_id_mismatch did not call the identity hook\n%s", h.logText())
	}
	if h.ident.reasons[0] != identity.ReasonVMIDMismatch {
		t.Fatalf("hook reason %q", h.ident.reasons[0])
	}
}

func TestAckForbiddenTriggersIdentityRecheck(t *testing.T) {
	mq := newFakeMQ(t)
	mq.enqueue("vm-0142", "test.kind", `{}`)
	mq.ackStatus = 403
	mq.ackBody = `{"reason":"vm_id_mismatch","command_id":1001}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": &countingHandler{}}))
	if h.ident.count() != 1 {
		t.Fatalf("identity hook called %d times\n%s", h.ident.count(), h.logText())
	}
	if !strings.Contains(h.logText(), "belongs to another VM") {
		t.Fatalf("log:\n%s", h.logText())
	}
}

func TestAckUnknownCommandIsDroppedLocally(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "test.kind", `{}`)
	mq.ackStatus = 404
	mq.ackBody = `{"reason":"unknown_command","command_id":1001}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	r := h.runner(map[string]Handler{"test.kind": &countingHandler{}})
	h.run(ctx, r)
	if !strings.Contains(h.logText(), "unknown to the server") {
		t.Fatalf("log:\n%s", h.logText())
	}
	if r.After() != msg.Seq || h.afterOnDisk() != msg.Seq {
		t.Fatalf("cursor %d/%d, want %d", r.After(), h.afterOnDisk(), msg.Seq)
	}
}

func TestAckFailureFallsBackToTheImplicitAck(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "test.kind", `{}`)
	mq.ackStatus = 500
	mq.ackBody = `{"reason":"internal_error"}`
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, ackAttempts, cancel)
	r := h.runner(map[string]Handler{"test.kind": &countingHandler{}})
	h.run(ctx, r)
	if mq.acks(msg.CommandID) != ackAttempts {
		t.Fatalf("%d ack attempts, want %d", mq.acks(msg.CommandID), ackAttempts)
	}
	if r.After() != msg.Seq {
		t.Fatalf("the cursor must still advance so the next poll acks implicitly (got %d)", r.After())
	}
	if !strings.Contains(h.logText(), "implicitly") {
		t.Fatalf("log:\n%s", h.logText())
	}
}

// ---------------------------------------------------------------------------
// V2: the cursor is raised only after the work is done
// ---------------------------------------------------------------------------

func TestCursorRisesOnlyAfterProcessingAndSurvivesARestart(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "test.kind", `{"step":1}`)
	dir := t.TempDir()

	// First life: the agent is stopped while the command is running.
	h1 := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	ctx1, cancel1 := context.WithCancel(context.Background())
	first := &countingHandler{fn: func(ctx context.Context, m mqclient.Message) Outcome {
		cancel1() // SIGTERM arrives in the middle of the command
		<-ctx.Done()
		return Outcome{Status: state.OutcomeDone}
	}}
	r1 := h1.runner(map[string]Handler{"test.kind": first})
	h1.run(ctx1, r1)

	if first.count() != 1 {
		t.Fatalf("the handler ran %d times", first.count())
	}
	if r1.After() != 0 || h1.afterOnDisk() != 0 {
		t.Fatalf("an interrupted command must not raise the cursor (memory %d, disk %d)", r1.After(), h1.afterOnDisk())
	}
	if mq.acks(msg.CommandID) != 0 {
		t.Fatal("an interrupted command must not be acknowledged")
	}
	if h1.seen.Has(msg.CommandID) {
		t.Fatal("an interrupted command must not be journalled as processed")
	}
	if !strings.Contains(h1.logText(), "redeliver") {
		t.Fatalf("log:\n%s", h1.logText())
	}

	// Second life: the same state directory, the command comes again.
	h2 := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	ctx2, cancel2 := context.WithCancel(context.Background())
	second := &countingHandler{}
	stopAfterAcks(mq, 1, cancel2)
	r2 := h2.runner(map[string]Handler{"test.kind": second})
	h2.run(ctx2, r2)

	if second.count() != 1 {
		t.Fatalf("after the restart the command ran %d times, want 1", second.count())
	}
	if r2.After() != msg.Seq || h2.afterOnDisk() != msg.Seq {
		t.Fatalf("cursor %d/%d, want %d", r2.After(), h2.afterOnDisk(), msg.Seq)
	}
	if mq.acks(msg.CommandID) != 1 {
		t.Fatalf("%d acks, want 1", mq.acks(msg.CommandID))
	}
	// The next poll must carry after=<seq>, which is the implicit ack.
	_, afters, _ := mq.snapshot()
	if afters[len(afters)-1] != msg.Seq {
		t.Fatalf("the last poll used after=%d, want %d", afters[len(afters)-1], msg.Seq)
	}
}

func TestCommandsAreProcessedInSeqOrderAndSerially(t *testing.T) {
	mq := newFakeMQ(t)
	for i := 0; i < 5; i++ {
		mq.enqueue("vm-0142", "test.kind", `{}`)
	}
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	var mu sync.Mutex
	var order []int64
	var concurrent, maxConcurrent int
	handler := &countingHandler{fn: func(ctx context.Context, m mqclient.Message) Outcome {
		mu.Lock()
		concurrent++
		if concurrent > maxConcurrent {
			maxConcurrent = concurrent
		}
		order = append(order, m.Seq)
		mu.Unlock()
		time.Sleep(5 * time.Millisecond)
		mu.Lock()
		concurrent--
		mu.Unlock()
		return Outcome{Status: state.OutcomeDone}
	}}
	stopAfterAcks(mq, 5, cancel)
	r := h.runner(map[string]Handler{"test.kind": handler})
	h.run(ctx, r)

	mu.Lock()
	defer mu.Unlock()
	if maxConcurrent != 1 {
		t.Fatalf("commands ran %d at a time; decision D-G says serial", maxConcurrent)
	}
	for i, seq := range order {
		if seq != int64(i+1) {
			t.Fatalf("out of order: %v", order)
		}
	}
	if r.After() != 5 {
		t.Fatalf("cursor %d", r.After())
	}
}

// ---------------------------------------------------------------------------
// V3: duplicate suppression
// ---------------------------------------------------------------------------

func TestSameCommandTwiceRunsOnceAndAcksTwice(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "test.kind", `{}`)
	mq.extra[msg.CommandID] = 1 // the ack was lost; the lease expired
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	handler := &countingHandler{}
	stopAfterAcks(mq, 2, cancel)
	r := h.runner(map[string]Handler{"test.kind": handler})
	h.run(ctx, r)

	if handler.count() != 1 {
		t.Fatalf("the command ran %d times, want exactly 1", handler.count())
	}
	if mq.acks(msg.CommandID) != 2 {
		t.Fatalf("%d acks, want 2 (every delivery must be acknowledged)", mq.acks(msg.CommandID))
	}
	if r.Stats().Duplicates.Load() != 1 {
		t.Fatalf("duplicates counter %d", r.Stats().Duplicates.Load())
	}
	if !strings.Contains(h.logText(), "already processed") {
		t.Fatalf("log:\n%s", h.logText())
	}
	data, err := os.ReadFile(h.layout.SeenFile())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(string(data), "\n") != 1 {
		t.Fatalf("seen.jsonl should hold one record:\n%s", data)
	}
}

func TestDuplicateAcrossRestartsIsNotRerun(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "test.kind", `{}`)
	dir := t.TempDir()

	h1 := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	ctx1, cancel1 := context.WithCancel(context.Background())
	first := &countingHandler{}
	stopAfterAcks(mq, 1, cancel1)
	h1.run(ctx1, h1.runner(map[string]Handler{"test.kind": first}))
	if first.count() != 1 {
		t.Fatalf("first life ran %d", first.count())
	}

	// The server forgot the ack and hands the command out again after a
	// restart of the agent.
	mq.mu.Lock()
	mq.acked = map[int64]bool{}
	mq.extra[msg.CommandID] = 1
	mq.mu.Unlock()

	h2 := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	ctx2, cancel2 := context.WithCancel(context.Background())
	second := &countingHandler{}
	stopAfterAcks(mq, 2, cancel2)
	h2.run(ctx2, h2.runner(map[string]Handler{"test.kind": second}))

	if second.count() != 0 {
		t.Fatalf("the command ran again after the restart (%d times) - seen.jsonl was not consulted", second.count())
	}
	if mq.acks(msg.CommandID) < 2 {
		t.Fatalf("the redelivery was not acknowledged (%d acks)", mq.acks(msg.CommandID))
	}
}

func TestUnknownKindIsAckedAndRecordedAsFailed(t *testing.T) {
	mq := newFakeMQ(t)
	msg := mq.enqueue("vm-0142", "recovery.do_something_new", `{"x":1}`)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	r := h.runner(nil) // no handlers at all: this is V1-V3
	h.run(ctx, r)

	if mq.acks(msg.CommandID) != 1 {
		t.Fatalf("an unknown kind must still be acknowledged, %d acks", mq.acks(msg.CommandID))
	}
	if r.After() != msg.Seq {
		t.Fatalf("cursor %d, want %d - a stuck command blocks the whole VM queue", r.After(), msg.Seq)
	}
	rec, ok := h.seen.Get(msg.CommandID)
	if !ok {
		t.Fatal("nothing was journalled")
	}
	if rec.Outcome != state.OutcomeUnknownKind || rec.Kind != "recovery.do_something_new" || rec.Seq != msg.Seq {
		t.Fatalf("record %+v", rec)
	}
	if r.Stats().UnknownKind.Load() != 1 {
		t.Fatalf("counter %d", r.Stats().UnknownKind.Load())
	}
	if !strings.Contains(h.logText(), "unknown kind") {
		t.Fatalf("log:\n%s", h.logText())
	}
}

func TestOldSeenRecordsArePrunedAtStartup(t *testing.T) {
	dir := t.TempDir()
	layout := state.NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	seen, err := state.OpenSeen(layout.SeenFile(), 7*24*time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatal(err)
	}
	if err := seen.Add(state.Record{CommandID: 1, Seq: 1, Outcome: state.OutcomeDone,
		At: now.Add(-30 * 24 * time.Hour).Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	if err := seen.Add(state.Record{CommandID: 2, Seq: 2, Outcome: state.OutcomeDone,
		At: now.Add(-1 * time.Hour).Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	dropped, err := seen.Prune()
	if err != nil || dropped != 1 {
		t.Fatalf("dropped %d (%v)", dropped, err)
	}

	// What survives must still suppress a duplicate.
	mq := newFakeMQ(t)
	mq.msgs = append(mq.msgs, mqclient.Message{Schema: mqclient.EnvelopeSchema, CommandID: 2, Seq: 2,
		VMID: "vm-0142", Kind: "test.kind", Payload: []byte(`{}`)})
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	handler := &countingHandler{}
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": handler}))
	if handler.count() != 0 {
		t.Fatalf("a record inside the retention window must still suppress the duplicate (ran %d)", handler.count())
	}
}

func TestPayloadReachesTheHandlerByteForByte(t *testing.T) {
	mq := newFakeMQ(t)
	payload := `{"b":2,"a":[1,{"deep":"값"}]}`
	msg := mq.enqueue("vm-0142", "test.kind", payload)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	ctx, cancel := context.WithCancel(context.Background())
	var got string
	handler := &countingHandler{fn: func(ctx context.Context, m mqclient.Message) Outcome {
		got = string(m.Payload)
		return Outcome{Status: state.OutcomeDone}
	}}
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"test.kind": handler}))
	if got != payload {
		t.Fatalf("payload %q, want %q", got, payload)
	}
	if msg.CommandID == 0 {
		t.Fatal("no command enqueued")
	}
}
