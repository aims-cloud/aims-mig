package report

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"mig-agent/internal/backoff"
)

// testReporter builds a reporter whose retries are fast enough for a test but
// otherwise the real one.
func testReporter(t *testing.T, path, url string) (*Reporter, *Outbox) {
	t.Helper()
	o, err := OpenOutbox(path, 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	b := &backoff.Backoff{Base: 2 * time.Millisecond, Max: 10 * time.Millisecond, Factor: 2}
	return New(Options{
		Outbox: o, Sender: NewHTTPSender(url, DefaultPath, "", 2*time.Second),
		Backoff: b, IdleInterval: 5 * time.Millisecond, ShutdownGrace: time.Second,
		Log: func(string, ...interface{}) {},
	}), o
}

// flushUntilEmpty drains until nothing is queued or the deadline passes.
func flushUntilEmpty(t *testing.T, r *Reporter, d time.Duration) int {
	t.Helper()
	deadline := time.Now().Add(d)
	for {
		left := r.Flush(context.Background())
		if left == 0 || time.Now().After(deadline) {
			return left
		}
	}
}

// TestARestAPIThatIsDownCostsLatencyNotReports is the증분 V6 verification of
// the plan: "rest-api 2분 차단 후 복구 → 무손실". The two minutes are a
// blocked receiver here; what is verified is the same thing - every report
// made while it was refusing arrives once it answers again.
func TestARestAPIThatIsDownCostsLatencyNotReports(t *testing.T) {
	var down atomic.Bool
	down.Store(true)
	api := newFakeRestAPI(t, func(int) int {
		if down.Load() {
			return 503
		}
		return 200
	})
	r, o := testReporter(t, filepath.Join(t.TempDir(), "outbox.jsonl"), api.URL)

	at := time.Now().UTC()
	for i := int64(1); i <= 3; i++ {
		cmd := Command{CommandID: i, Seq: i, Kind: "migrate.start"}
		r.Report(Started("vm-0142", cmd, at))
		r.Report(Done("vm-0142", cmd, at))
	}
	if left := flushUntilEmpty(t, r, 200*time.Millisecond); left != 6 {
		t.Fatalf("%d report(s) queued while rest-api was down, expected 6", left)
	}
	if got := len(api.received()); got != 0 {
		t.Fatalf("%d report(s) accepted by a rest-api that answered 503", got)
	}

	down.Store(false)
	if left := flushUntilEmpty(t, r, 5*time.Second); left != 0 {
		t.Fatalf("%d report(s) still queued after rest-api came back\n%+v", left, o.Pending())
	}
	got := api.received()
	if len(got) != 6 {
		t.Fatalf("%d report(s) arrived, expected 6", len(got))
	}
	// Order per command is the order the events happened in: a "done" that
	// overtakes its "started" would tell rest-api a story that never was.
	for i, want := range []string{TypeStarted, TypeDone, TypeStarted, TypeDone, TypeStarted, TypeDone} {
		if got[i].Body["event"] != want {
			t.Fatalf("report %d is %v, expected %s", i, got[i].Body["type"], want)
		}
	}
	if got[0].Body["idempotency_key"] != NewKey("vm-0142", 1, TypeStarted, "") {
		t.Fatalf("idempotency_key %v", got[0].Body["idempotency_key"])
	}
	if o.Len() != 0 {
		t.Fatalf("%s still holds %d event(s)", o.Path(), o.Len())
	}
}

// A restart in the middle is the same story with a process boundary in it.
func TestReportsSurviveARestartOfTheAgent(t *testing.T) {
	var down atomic.Bool
	down.Store(true)
	api := newFakeRestAPI(t, func(int) int {
		if down.Load() {
			return 503
		}
		return 200
	})
	path := filepath.Join(t.TempDir(), "outbox.jsonl")

	first, _ := testReporter(t, path, api.URL)
	cmd := Command{CommandID: 11, Seq: 4, Kind: "recovery.start"}
	first.Report(Started("vm-0142", cmd, time.Now()))
	first.Report(Failed("vm-0142", cmd, "exit_status", "exit 4", time.Now()))
	flushUntilEmpty(t, first, 50*time.Millisecond)
	first.Close() // the agent stops with the reports undelivered

	down.Store(false)
	second, _ := testReporter(t, path, api.URL) // the agent starts again
	if left := flushUntilEmpty(t, second, 5*time.Second); left != 0 {
		t.Fatalf("%d report(s) left after the restart", left)
	}
	got := api.received()
	if len(got) != 2 {
		t.Fatalf("%d report(s) after the restart, expected 2", len(got))
	}
	// The key is deterministic, so the resend of a report that may already
	// have arrived is recognisable as the same one.
	if got[0].Header.Get(IdempotencyHeader) != NewKey("vm-0142", 11, TypeStarted, "") {
		t.Fatalf("idempotency key %q", got[0].Header.Get(IdempotencyHeader))
	}
	if got[1].Body["reason"] != "exit_status" || got[1].Body["detail"] != "exit 4" {
		t.Fatalf("body %v", got[1].Body)
	}
}

func TestProgressIsDroppedRatherThanQueued(t *testing.T) {
	var down atomic.Bool
	down.Store(true)
	api := newFakeRestAPI(t, func(int) int {
		if down.Load() {
			return 503
		}
		return 200
	})
	r, o := testReporter(t, filepath.Join(t.TempDir(), "outbox.jsonl"), api.URL)
	cmd := Command{CommandID: 5, Kind: "migrate.start"}
	for _, pct := range []float64{10, 20, 30} {
		r.Progress(Progress("vm-0142", cmd, pct, "Imaging", "", nil, time.Now()))
		r.Flush(context.Background())
	}
	if o.Len() != 0 {
		t.Fatalf("%d progress report(s) were queued; a stale percentage is worthless", o.Len())
	}
	down.Store(false)
	r.Flush(context.Background())
	if got := len(api.received()); got != 0 {
		t.Fatalf("%d progress report(s) were replayed after the outage", got)
	}
	if r.Stats().Skipped.Load() == 0 {
		t.Fatal("dropped progress was not counted")
	}
}

// Every line of a command rides the same request, in the order the program
// printed it. This replaces an earlier test that asserted the opposite
// ("only the latest is sent"): that was right while a progress report was
// only a percentage, and wrong once the vendor's own sentence rides along -
// collapsing then threw away what the job was doing (Event.Raw).
func TestEveryLineOfACommandIsSentInOrderInOneRequest(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	r, _ := testReporter(t, filepath.Join(t.TempDir(), "outbox.jsonl"), api.URL)
	cmd := Command{CommandID: 5, Kind: "migrate.start"}
	for _, pct := range []float64{10, 20, 90} {
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%v}`, pct))
		r.Progress(Progress("vm-0142", cmd, pct, "Converting", "", raw, time.Now()))
	}
	r.Flush(context.Background())
	got := api.received()
	if len(got) != 1 {
		t.Fatalf("%d requests, expected the three lines to ride one request", len(got))
	}
	items, ok := got[0].Body["items"].([]interface{})
	if !ok || len(items) != 3 {
		t.Fatalf("progress body %v", got[0].Body)
	}
	for i, want := range []float64{10, 20, 90} {
		item := items[i].(map[string]interface{})
		if item["percent"].(float64) != want {
			t.Fatalf("items[%d] percent %v, expected %v - the order the program printed",
				i, item["percent"], want)
		}
		// rest-api builds its history from raw, so every line has to carry
		// its own. Without this the table holds one sentence repeated.
		//
		// **The type is checked, not just the presence.** Sent as a nested
		// object this field reaches rest-api's `str()` as a non-string, comes
		// back null, and the history row is skipped with no error anywhere
		// (measured 2026-10-02, migration 50).
		got, ok := item["raw"].(string)
		if !ok {
			t.Fatalf("items[%d] raw is %T, must be a string: %v", i, item["raw"], item)
		}
		if got != fmt.Sprintf(`{"percent":%v}`, want) {
			t.Fatalf("items[%d] raw = %q, expected the line as printed", i, got)
		}
	}
	// Two lines in the same nanosecond must not share a key: rest-api keys
	// its history on it and would drop the second one as a duplicate.
	keys := map[string]bool{}
	for i, it := range items {
		k := it.(map[string]interface{})["idempotency_key"].(string)
		if keys[k] {
			t.Fatalf("items[%d] repeats idempotency_key %q", i, k)
		}
		keys[k] = true
	}
	if got[0].Path != DefaultProgressPath {
		t.Fatalf("progress went to %q", got[0].Path)
	}
}

func TestARefusedReportDoesNotBlockTheOnesBehindIt(t *testing.T) {
	// The first POST is refused with a 400 (rest-api understood and said no);
	// everything after it is accepted. Retrying the refused one for ever
	// would stop this VM from ever reporting again - the same reasoning as
	// "an unknown kind is still acked" (plan §9 risk 5).
	api := newFakeRestAPI(t, func(n int) int {
		if n == 1 {
			return 400
		}
		return 200
	})
	r, o := testReporter(t, filepath.Join(t.TempDir(), "outbox.jsonl"), api.URL)
	r.Report(Started("vm-0142", Command{CommandID: 1}, time.Now()))
	r.Report(Started("vm-0142", Command{CommandID: 2}, time.Now()))
	if left := flushUntilEmpty(t, r, 2*time.Second); left != 0 {
		t.Fatalf("%d left: a refused report is blocking the queue\n%+v", left, o.Pending())
	}
	if r.Stats().Refused.Load() != 1 {
		t.Fatalf("refused=%d", r.Stats().Refused.Load())
	}
	got := api.received()
	if len(got) != 1 || got[0].Body["command_id"].(float64) != 2 {
		t.Fatalf("delivered %+v", got)
	}
}

func TestTheRetryLoopDeliversWithoutBeingAsked(t *testing.T) {
	var down atomic.Bool
	down.Store(true)
	api := newFakeRestAPI(t, func(int) int {
		if down.Load() {
			return 503
		}
		return 200
	})
	r, _ := testReporter(t, filepath.Join(t.TempDir(), "outbox.jsonl"), api.URL)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	r.Start(ctx)
	r.Report(Done("vm-0142", Command{CommandID: 3, Kind: "migrate.start"}, time.Now()))

	// Nothing calls Flush here: the loop is expected to keep trying on its own.
	// Wait for at least one failed attempt first, so what is verified is the
	// retry and not a lucky first try.
	deadlineRetry := time.Now().Add(5 * time.Second)
	for r.Stats().Retries.Load() == 0 && time.Now().Before(deadlineRetry) {
		time.Sleep(time.Millisecond)
	}
	down.Store(false)
	deadline := time.Now().Add(5 * time.Second)
	for r.Pending() > 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if n := r.Pending(); n != 0 {
		t.Fatalf("%d report(s) still queued; the retry loop did not deliver them", n)
	}
	cancel()
	r.Wait()
	if r.Stats().Sent.Load() != 1 || r.Stats().Retries.Load() == 0 {
		t.Fatalf("sent=%d retries=%d", r.Stats().Sent.Load(), r.Stats().Retries.Load())
	}
}

func TestWithoutAReportURLTheEventsWaitOnDisk(t *testing.T) {
	path := filepath.Join(t.TempDir(), "outbox.jsonl")
	o, err := OpenOutbox(path, 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	r := New(Options{Outbox: o, Sender: nil, Log: func(string, ...interface{}) {}})
	r.Report(Started("vm-0142", Command{CommandID: 1}, time.Now()))
	if left := r.Flush(context.Background()); left != 1 {
		t.Fatalf("left %d: an unconfigured reporter must keep the event, not drop it", left)
	}
	again, _ := OpenOutbox(path, 0, 0, nil)
	if again.Len() != 1 {
		t.Fatalf("%d event(s) on disk", again.Len())
	}
}

func TestProgressIsSentAtTheAgreedCadenceNotAtEveryUpdate(t *testing.T) {
	// Collection is one second, sending is five (REST_API_ENDPOINTS.md §3.3).
	// A program that writes a new percentage every second must not turn into
	// one request per second per VM.
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 9, 21, 10, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second), Now: clock,
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 1, Kind: "migrate.start"}
	for i := 0; i < 4; i++ { // four seconds, four updates
		r.Progress(Progress("vm-0142", cmd, float64(10*i), "Imaging", "", nil, now))
		r.Flush(context.Background())
		now = now.Add(time.Second)
	}
	if got := len(api.received()); got != 1 {
		t.Fatalf("%d requests in four seconds, expected one (the first)", got)
	}
	now = now.Add(2 * time.Second) // now past the 5 s mark
	r.Progress(Progress("vm-0142", cmd, 90, "Imaging", "", nil, now))
	r.Flush(context.Background())
	got := api.received()
	if len(got) != 2 {
		t.Fatalf("%d requests after the interval elapsed", len(got))
	}
	// The cadence is unchanged - one request per interval. What changed is
	// that the request carries the lines that accumulated, newest last, so
	// the live value is the final item and the rest are the history.
	items := got[1].Body["items"].([]interface{})
	last := items[len(items)-1].(map[string]interface{})
	if last["percent"].(float64) != 90 {
		t.Fatalf("the last item is not the latest percentage: %v", last)
	}
}

func TestAnUnchangedPercentageIsRepeatedAsAKeepalive(t *testing.T) {
	// "멈춘 작업" and "죽은 VM" look the same to rest-api unless something
	// keeps arriving, so the last value is repeated every keepalive period.
	api := newFakeRestAPI(t, nil)
	o, _ := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	now := time.Date(2026, 9, 21, 10, 0, 0, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 1, Kind: "migrate.start"}
	r.Progress(Progress("vm-0142", cmd, 42, "Converting", "", nil, now))
	r.Flush(context.Background())

	now = now.Add(20 * time.Second) // nothing new, not yet due
	r.Flush(context.Background())
	if got := len(api.received()); got != 1 {
		t.Fatalf("%d requests after 20 s, the keepalive fired early", got)
	}
	now = now.Add(15 * time.Second) // 35 s since the last send
	r.Flush(context.Background())
	got := api.received()
	if len(got) != 2 {
		t.Fatalf("%d requests after 35 s, the keepalive did not fire", len(got))
	}
	first := got[0].Body["items"].([]interface{})[0].(map[string]interface{})
	second := got[1].Body["items"].([]interface{})[0].(map[string]interface{})
	if second["percent"].(float64) != 42 {
		t.Fatalf("the keepalive changed the value: %v", second)
	}
	// A repeat must carry a new key, or rest-api folds it into the report it
	// repeats and the timestamp never moves.
	if first["idempotency_key"] == second["idempotency_key"] {
		t.Fatalf("the keepalive reused the idempotency key %v", second["idempotency_key"])
	}

	// Once the command is over there is nothing left to keep alive.
	r.Report(Done("vm-0142", cmd, now))
	now = now.Add(60 * time.Second)
	flushUntilEmpty(t, r, time.Second)
	for _, c := range api.received()[2:] {
		if _, isProgress := c.Body["items"]; isProgress {
			t.Fatalf("progress was still reported after the command finished: %v", c.Body)
		}
	}
}

func TestA401MakesTheAgentRegisterAgainAndKeepsTheReport(t *testing.T) {
	var refuse atomic.Bool
	refuse.Store(true)
	api := newFakeRestAPI(t, func(int) int {
		if refuse.Load() {
			return 401
		}
		return 202
	})
	o, _ := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	var registered atomic.Int64
	b := &backoff.Backoff{Base: time.Millisecond, Max: 2 * time.Millisecond, Factor: 2}
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second), Backoff: b,
		Log: func(string, ...interface{}) {},
		OnUnauthorized: func() {
			registered.Add(1)
			refuse.Store(false) // registration issued a new token
		},
	})
	r.Report(Done("vm-0142", Command{CommandID: 1}, time.Now()))
	if left := flushUntilEmpty(t, r, 2*time.Second); left != 0 {
		t.Fatalf("%d report(s) left after re-registration", left)
	}
	if registered.Load() == 0 {
		t.Fatal("a 401 did not trigger a re-registration")
	}
	if len(api.received()) != 1 {
		t.Fatalf("%d report(s) accepted", len(api.received()))
	}
}

// A keepalive repeats the value, never the line. rest-api writes a history
// row for every item that carries a raw, so a keepalive with one would
// re-insert the same vendor sentence every 30 s and invent a transcript the
// program never produced.
func TestAKeepaliveRepeatsTheValueButNotTheVendorLine(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 10, 2, 5, 0, 0, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 7, Kind: "backup.start"}
	raw := json.RawMessage(`{"event":"log","percent":42,"message":"[root] 42%"}`)
	r.Progress(Progress("vm-0142", cmd, 42, "root", "[root] 42%", raw, now))
	r.Flush(context.Background())

	// Nothing new happens for the whole keepalive window.
	now = now.Add(31 * time.Second)
	r.Flush(context.Background())

	got := api.received()
	if len(got) != 2 {
		t.Fatalf("%d requests, expected the first report and one keepalive", len(got))
	}
	first := got[0].Body["items"].([]interface{})[0].(map[string]interface{})
	if first["raw"] == nil {
		t.Fatalf("the program's own line did not go out: %v", first)
	}
	alive := got[1].Body["items"].([]interface{})[0].(map[string]interface{})
	if alive["raw"] != nil {
		t.Fatalf("the keepalive carried a vendor line and would duplicate a history row: %v", alive)
	}
	// Marked, so the receiver can advance its clock without writing the value
	// columns. Without this a stale repeat can walk a percentage backwards and
	// the receiver has no way to refuse it (measured, migration 51).
	if alive["keepalive"] != true {
		t.Fatalf("the keepalive is not marked as one: %v", alive)
	}
	if first["keepalive"] != nil {
		t.Fatalf("a real report was marked as a keepalive: %v", first)
	}
	if alive["percent"].(float64) != 42 {
		t.Fatalf("the keepalive lost the value it exists to repeat: %v", alive)
	}
	if alive["idempotency_key"] == first["idempotency_key"] {
		t.Fatalf("the keepalive reused the key of the report it repeats: %v", alive)
	}
}

// The queue is bounded, and overflow drops the **oldest** line: the newest is
// what the live percentage is read from, so a gap at the start of a flood is
// the cheaper loss. It stays best effort - nothing here reaches the outbox.
func TestAFloodDropsTheOldestLinesAndCountsThem(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 10, 2, 5, 0, 0, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 0,
		ProgressQueueMax: 3, ProgressBatchMax: 100,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 9, Kind: "backup.start"}
	for i := 1; i <= 5; i++ {
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%d}`, i))
		r.Progress(Progress("vm-0142", cmd, float64(i), "root", "", raw, now))
	}
	r.Flush(context.Background())

	items := api.received()[0].Body["items"].([]interface{})
	if len(items) != 3 {
		t.Fatalf("%d items, expected the bound of 3", len(items))
	}
	for i, want := range []float64{3, 4, 5} {
		if got := items[i].(map[string]interface{})["percent"].(float64); got != want {
			t.Fatalf("items[%d] percent %v, expected %v - the oldest two should be gone", i, got, want)
		}
	}
	if n := r.Stats().Skipped.Load(); n != 2 {
		t.Fatalf("Skipped = %d, expected the 2 dropped lines to be counted", n)
	}
	if o.Len() != 0 {
		t.Fatalf("%d progress lines reached the durable outbox; it is for lifecycle events only", o.Len())
	}
}

// One request must stay under rest-api's own batch limit, which answers 422
// for an oversized batch - and a 422 loses every item in it. The remainder
// waits for the next send instead of riding a request that gets rejected.
func TestABatchStaysUnderTheLimitAndTheRestWaits(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 10, 2, 5, 0, 0, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 0,
		ProgressQueueMax: 100, ProgressBatchMax: 2,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 11, Kind: "backup.start"}
	for i := 1; i <= 5; i++ {
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%d}`, i))
		r.Progress(Progress("vm-0142", cmd, float64(i), "root", "", raw, now))
	}
	r.Flush(context.Background())
	if items := api.received()[0].Body["items"].([]interface{}); len(items) != 2 {
		t.Fatalf("%d items in one request, expected the cap of 2", len(items))
	}
	// The interval has to pass before the next one goes out.
	now = now.Add(6 * time.Second)
	r.Flush(context.Background())
	got := api.received()
	if len(got) != 2 {
		t.Fatalf("%d requests, expected the remainder to follow in a second one", len(got))
	}
	items := got[1].Body["items"].([]interface{})
	if len(items) != 2 {
		t.Fatalf("%d items in the second request, expected the cap of 2", len(items))
	}
	if items[0].(map[string]interface{})["percent"].(float64) != 3 {
		t.Fatalf("the remainder did not resume where the first batch stopped: %v", items[0])
	}
}
