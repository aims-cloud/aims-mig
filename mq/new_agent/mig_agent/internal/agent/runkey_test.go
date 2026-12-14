package agent

import (
	"context"
	"encoding/json"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/program"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// steppingClock advances by one millisecond per reading. The run id is built
// from the clock and the pid, so two executions inside one agent process are
// separated by the clock alone - this makes that separation deterministic
// instead of leaving it to how long a shell takes to fork.
func steppingClock(start time.Time) func() time.Time {
	at := start
	return func() time.Time {
		at = at.Add(time.Millisecond)
		return at
	}
}

// **This is the whole point of the run component.** A command that was
// interrupted is redelivered and runs a second time, genuinely from the
// beginning. Without a run in the key both executions report under
// `vm:42:complete`, the receiver folds the second into the first, and the
// verdict on record is the first execution's - so a command that failed and
// then succeeded stays failed.
//
// Ordering note: this could only be added after rest-api stopped redelivering
// a command that already has a terminal report (deployed 2026-10-16). Before
// that, telling the two executions apart would have unmasked duplicate
// terminal events, and the `UPDATE migration SET sStatus = 'failed'` behind
// them is not guarded.
func TestASecondExecutionOfOneCommandReportsUnderADifferentRun(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 0\n")
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)

	handler := programHandler(t, h, prog, v, program.Options{})
	handler.Now = steppingClock(time.Date(2026, 10, 16, 5, 0, 0, 0, time.UTC))

	// The same command delivered twice - what the MQ does when the first
	// attempt never acknowledged.
	first := runOf(t, h, handler, msg)
	second := runOf(t, h, handler, msg)

	if first == "" || second == "" {
		t.Fatalf("an execution named no run: %q and %q", first, second)
	}
	if first == second {
		t.Fatalf("both executions reported as run %q; the second one's reports "+
			"would be folded into the first one's", first)
	}
}

// runOf drives one execution and returns the run its start report named.
func runOf(t *testing.T, h *harness, handler *ProgramHandler, msg mqclient.Message) string {
	t.Helper()
	before := len(h.sink.all())
	if out := handler.Handle(context.Background(), msg); out.Status != state.OutcomeDone {
		t.Fatalf("the program did not run: %+v\n%s", out, h.logText())
	}
	events := h.sink.all()[before:]
	if len(events) == 0 || events[0].Type != report.TypeStarted {
		t.Fatalf("no start report: %+v", events)
	}
	return runOfKey(t, events[0].Key, msg.CommandID, report.TypeStarted)
}

// **The sweep closes the run the start opened.** A recovery reboots the VM, so
// the agent process that reports the outcome is not the one that reported the
// start. The run has to come off the job record; naming it again here would
// hand rest-api a `start` and a `complete` from two different executions of
// one command, which is exactly the confusion the component exists to remove.
func TestTheRestartSweepClosesTheRunThatWasStarted(t *testing.T) {
	const started = "20261016T050000.000Z.4242"
	for _, tc := range []struct {
		name           string
		rebootExpected bool
		want           string
	}{
		{"an expected reboot is reported done", true, report.TypeDone},
		{"a cut-off command is reported interrupted", false, report.TypeInterrupted},
	} {
		t.Run(tc.name, func(t *testing.T) {
			layout := state.NewLayout(t.TempDir())
			if err := layout.Ensure(); err != nil {
				t.Fatal(err)
			}
			if err := state.SaveJob(layout.JobsDir(), state.Job{
				CommandID: 77, Seq: 1, Kind: "recovery.start", Status: state.JobRunning,
				RebootExpected: tc.rebootExpected, Run: started,
				StartedAt: "2026-10-16T05:00:00Z",
			}); err != nil {
				t.Fatal(err)
			}
			sink := &fakeSink{}
			RecoverJobs(layout, nil, sink, "vm-0142", logging.Discard(), time.Now, "")

			got := sink.all()
			if len(got) != 1 || got[0].Type != tc.want {
				t.Fatalf("reports %+v, want one %s", got, tc.want)
			}
			if run := runOfKey(t, got[0].Key, 77, tc.want); run != started {
				t.Fatalf("the sweep closed run %q but the start opened %q", run, started)
			}
		})
	}
}

// A job record written by a build that did not name runs has no run, and then
// the key keeps the three-part shape it had. That is right rather than merely
// tolerable: the start report for that execution had no run either, so adding
// one here would be the mismatch above with the halves swapped.
func TestAJobRecordFromAnOlderAgentKeepsTheOldKeyShape(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 77, Seq: 1, Kind: "migrate.start", Status: state.JobRunning,
		StartedAt: "2026-10-15T05:00:00Z", // no Run: a b22-era record
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}
	RecoverJobs(layout, nil, sink, "vm-0142", logging.Discard(), time.Now, "")

	got := sink.all()
	if len(got) != 1 {
		t.Fatalf("reports %+v", got)
	}
	if want := report.NewKey("vm-0142", 77, report.TypeInterrupted, ""); got[0].Key != want {
		t.Fatalf("key %q, want the old shape %q", got[0].Key, want)
	}
	if strings.Contains(got[0].Key, ":run:") {
		t.Fatalf("key %q invented a run for an execution that had none", got[0].Key)
	}
}

// The run is written onto the job record, and it names **this** agent
// process. Both halves matter: the record is what the restart sweep reads
// after a reboot this process does not come back from, and the pid is what
// separates two executions that an agent restart put in the same millisecond.
func TestTheJobRecordNamesTheRunAndThisProcess(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 0\n")
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)
	handler := programHandler(t, h, prog, v, program.Options{})
	if out := handler.Handle(context.Background(), msg); out.Status != state.OutcomeDone {
		t.Fatalf("%+v\n%s", out, h.logText())
	}

	job, err := state.LoadJob(h.layout.JobsDir(), msg.CommandID)
	if err != nil {
		t.Fatal(err)
	}
	if job.Run == "" {
		t.Fatal("the job record names no run")
	}
	if !strings.HasSuffix(job.Run, "."+strconv.Itoa(os.Getpid())) {
		t.Fatalf("run %q does not name this agent process (%d)", job.Run, os.Getpid())
	}
	// The key joins its parts with colons, so a run carrying one would make
	// the key ambiguous to whoever reads it.
	if strings.Contains(job.Run, ":") {
		t.Fatalf("run %q contains a colon", job.Run)
	}
}

// ---------------------------------------------------------------------------
// The log upload carries the run too
// ---------------------------------------------------------------------------

// **The two halves have to agree.** rest-api's `migration_log_file` is unique
// on the idempotency key alone (`uq_log_file_idem`), so without a run the
// first upload wins - and since only `interrupt` can still produce a second
// execution, the first upload is the **cut-off** one. The log of the run that
// finished would be the one dropped.
//
// Shipping this together with the lifecycle keys is the point: with one half
// carrying a run and the other not, a second execution's `complete` sits next
// to the first execution's fragment, and whoever reads them together believes
// they are looking at the run that finished.
func TestASecondExecutionUploadsItsLogUnderADifferentKey(t *testing.T) {
	dir := writeWork(t, "first execution stdout", "")
	sink := &collectSink{}
	cmd := report.Command{CommandID: 42, Seq: 1, Kind: "backup.start", Run: "20261016T050000.000Z.100"}
	uploadOutput(sink, "vm-0142", cmd, dir, 0, time.Now, func(string, ...interface{}) {})

	// Interrupted, redelivered, run again: a new run, the same command.
	second := cmd
	second.Run = "20261016T051500.000Z.200"
	uploadOutput(sink, "vm-0142", second, dir, 0, time.Now, func(string, ...interface{}) {})

	byKind := map[string][]report.Event{}
	for _, e := range sink.events {
		if e.Type != report.TypeOutput {
			continue
		}
		var doc map[string]interface{}
		if err := json.Unmarshal(e.Payload, &doc); err != nil {
			t.Fatal(err)
		}
		kind := doc["kind"].(string)
		// **The envelope key and the document's own key must match.** rest-api
		// reads one of them to deduplicate and stores the other; if they
		// disagree the row it keeps is not the row it deduplicated on.
		if doc["idempotency_key"] != e.Key {
			t.Fatalf("%s: envelope key %q but the document says %q",
				kind, e.Key, doc["idempotency_key"])
		}
		byKind[kind] = append(byKind[kind], e)
	}
	if len(byKind) == 0 {
		t.Fatal("nothing was uploaded")
	}
	for kind, events := range byKind {
		if len(events) != 2 {
			t.Fatalf("%s: %d uploads, want one per execution", kind, len(events))
		}
		if events[0].Key == events[1].Key {
			t.Fatalf("%s: both executions uploaded under %q, so the second one "+
				"is dropped and the surviving log is the interrupted run's",
				kind, events[0].Key)
		}
		if !strings.Contains(events[0].Key, ":run:20261016T050000.000Z.100") {
			t.Fatalf("%s: key %q does not name the first run", kind, events[0].Key)
		}
	}
}

// A command with no execution behind it keeps the old output key, for the same
// reason the lifecycle keys do.
func TestALogUploadWithoutARunKeepsTheOldKeyShape(t *testing.T) {
	dir := writeWork(t, "out", "")
	sink := &collectSink{}
	uploadOutput(sink, "vm-0142", report.Command{CommandID: 42, Seq: 1, Kind: "backup.start"},
		dir, 0, time.Now, func(string, ...interface{}) {})

	for _, e := range sink.events {
		if e.Type != report.TypeOutput {
			continue
		}
		if strings.Contains(e.Key, ":run:") {
			t.Fatalf("key %q invented a run for an execution that had none", e.Key)
		}
	}
}
