package agent

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/logging"
	"mig-agent/internal/program"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// fakeSink is the rest-api side of increment V6 as the agent sees it: it only
// records, so the tests can assert what the agent decided to report and in
// which order.
type fakeSink struct {
	mu       sync.Mutex
	events   []report.Event
	progress []report.Event
}

func (f *fakeSink) Report(e report.Event) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.events = append(f.events, e)
}

func (f *fakeSink) Progress(e report.Event) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.progress = append(f.progress, e)
}

func (f *fakeSink) all() []report.Event {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]report.Event(nil), f.events...)
}

func (f *fakeSink) progressEvents() []report.Event {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]report.Event(nil), f.progress...)
}

func (f *fakeSink) types() []string {
	out := []string{}
	for _, e := range f.all() {
		out = append(out, e.Type)
	}
	return out
}

func TestACommandIsReportedStartedThenDone(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", `#!/bin/sh
printf '{"status": "ok", "vendor": 1}' > "$MIG_RESULT_FILE"
`)
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	got := h.sink.all()
	if len(got) != 2 || got[0].Type != report.TypeStarted || got[1].Type != report.TypeDone {
		t.Fatalf("reports %v\n%s", h.sink.types(), h.logText())
	}
	// The names are rest-api's, and a rename is a silent data loss (422 is
	// permanent), so the test says them out loud.
	if got[0].Type != "start" || got[1].Type != "complete" {
		t.Fatalf("wire names %q/%q", got[0].Type, got[1].Type)
	}
	// "started" is reported before the program can possibly have finished, so
	// a VM that dies mid-command still left a trace with rest-api.
	//
	// **Both events name the same execution.** The key carries a run
	// component so a redelivered command's second attempt is not folded into
	// the first attempt's reports - but the two halves of *one* attempt must
	// agree, or rest-api would see a start and a complete belonging to
	// different executions of one command.
	run := runOfKey(t, got[0].Key, msg.CommandID, report.TypeStarted)
	if run == "" {
		t.Fatalf("the start report named no run: %q", got[0].Key)
	}
	if doneRun := runOfKey(t, got[1].Key, msg.CommandID, report.TypeDone); doneRun != run {
		t.Fatalf("start ran %q but complete ran %q - one execution, two names", run, doneRun)
	}
	// And the run is on the job record, which is what lets the restart sweep
	// close this same run after a reboot it cannot see across.
	job, err := state.LoadJob(state.Layout{Root: dir}.JobsDir(), msg.CommandID)
	if err != nil {
		t.Fatal(err)
	}
	if job.Run != run {
		t.Fatalf("job record run %q, reports said %q", job.Run, run)
	}
	if got[1].Kind != "migrate.start" || got[1].Seq != msg.Seq || got[1].VMID != "vm-0142" {
		t.Fatalf("done report %+v", got[1])
	}
	if !strings.Contains(string(got[1].Result), `"vendor"`) {
		t.Fatalf("the program's result.json was not passed through: %s", got[1].Result)
	}
}

func TestAFailedProgramIsReportedWithItsReasonAndExitCode(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 4\n")
	mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	got := h.sink.all()
	if len(got) != 2 || got[1].Type != report.TypeFailed {
		t.Fatalf("reports %v", h.sink.types())
	}
	if got[1].Reason != program.ReasonExitStatus || got[1].ExitCode != 4 {
		t.Fatalf("failure report %+v", got[1])
	}
}

func TestAnUnknownKindIsReportedAsAFailure(t *testing.T) {
	mq := newFakeMQ(t)
	h := newHarness(t, mq, harnessOpts{wait: 0})
	msg := mq.enqueue("vm-0142", "nobody.handles.this", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(nil))

	got := h.sink.all()
	if len(got) != 1 || got[0].Type != report.TypeFailed || got[0].Reason != "unknown_kind" {
		t.Fatalf("reports %+v", got)
	}
	if got[0].CommandID != msg.CommandID {
		t.Fatalf("report %+v", got[0])
	}
}

func TestProgressIsForwardedWhileTheProgramRuns(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", `#!/bin/sh
for pct in 10 50 90; do
  printf '{"percent": %s, "phase": "Imaging"}' "$pct" > "$MIG_PROGRESS_FILE.tmp"
  mv "$MIG_PROGRESS_FILE.tmp" "$MIG_PROGRESS_FILE"
  sleep 0.1
done
`)
	mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	// **Two kinds of progress ride this path now.** The vendor's own reports
	// carry a phase and a percentage; the agent's source-read reports carry
	// bytes and deliberately **no** phase and no percent (b23). Asserting
	// over the mixed list would read the byte report as a vendor report with
	// a missing phase, so they are separated first.
	var prog2 []report.Event
	for _, e := range h.sink.progressEvents() {
		if e.SourceReadBytes > 0 {
			continue // the agent's own measurement, not the program's word
		}
		prog2 = append(prog2, e)
	}
	if len(prog2) == 0 {
		t.Fatalf("no progress reached the reporter\n%s", h.logText())
	}
	for _, e := range prog2 {
		if e.Type != report.TypeProgress || e.Phase != "Imaging" || e.VMID != "vm-0142" {
			t.Fatalf("progress report %+v", e)
		}
	}
	if last := prog2[len(prog2)-1]; last.Percent != 90 {
		t.Fatalf("last progress %v%%, expected the program's last write", last.Percent)
	}
	// The final report carries the last progress as well, so rest-api does
	// not have to keep the stream to know where it ended.
	all := h.sink.all()
	if final := all[len(all)-1]; final.Type != report.TypeDone || final.Percent != 90 {
		t.Fatalf("final report %+v", final)
	}
}

func TestProgressIsNotForwardedWhenTheProgramReportsItself(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", `#!/bin/sh
printf '{"percent": 42, "phase": "Converting"}' > "$MIG_PROGRESS_FILE"
sleep 0.1
`)
	handler := programHandler(t, h, prog, v, program.Options{})
	handler.ForwardProgress = false // progress_source = program (decision D-C)
	mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": handler}))

	if got := h.sink.progressEvents(); len(got) != 0 {
		t.Fatalf("%d progress report(s) although the program owns them", len(got))
	}
	// started and done stay the agent's own in every mode: a program that
	// dies cannot report its own death (plan §5.2).
	if types := h.sink.types(); len(types) != 2 || types[0] != report.TypeStarted || types[1] != report.TypeDone {
		t.Fatalf("reports %v", types)
	}
}

func TestTheRestartSweepReportsWhatItSettled(t *testing.T) {
	dir := t.TempDir()
	layout := state.NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	// Two commands were running when the agent stopped: one whose reboot was
	// part of the command, one that was simply cut off.
	for _, job := range []state.Job{
		{CommandID: 1, Seq: 1, Kind: "recovery.finish", Status: state.JobRunning, RebootExpected: true,
			StartedAt: time.Now().UTC().Format(time.RFC3339)},
		{CommandID: 2, Seq: 2, Kind: "migrate.start", Status: state.JobRunning,
			StartedAt: time.Now().UTC().Format(time.RFC3339)},
	} {
		if err := state.SaveJob(layout.JobsDir(), job); err != nil {
			t.Fatal(err)
		}
	}
	seen, err := state.OpenSeen(layout.SeenFile(), 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}
	done, interrupted := RecoverJobs(layout, seen, sink, "vm-0142", logging.Discard(), time.Now, "")
	if done != 1 || interrupted != 1 {
		t.Fatalf("done=%d interrupted=%d", done, interrupted)
	}
	got := sink.all()
	if len(got) != 2 {
		t.Fatalf("reports %+v", got)
	}
	if got[0].Type != report.TypeDone || !got[0].RebootExpected {
		t.Fatalf("the expected reboot was not reported as done: %+v", got[0])
	}
	if got[1].Type != report.TypeInterrupted || got[1].CommandID != 2 {
		t.Fatalf("interrupted report %+v", got[1])
	}
}

// A recovery that reboots does so **after** its program exits, so the restart
// sweep sees nothing running - and the ready report still has to go out.
//
// Measured 2026-09-29 (migration 34): recovery finished 07:07:01.075, the
// machine came back at 07:07:03, and `migration_target.dtReadyAt` stayed NULL
// because the only trigger was "a command was running when we stopped".
func TestAFinishedCommandThatRebootedStillReportsReady(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 29, Seq: 1, Kind: "recovery.start", Request: "mig-x",
		Status: state.JobDone, RebootExpected: true,
		StartedAt: "2026-09-29T07:05:34Z", FinishedAt: "2026-09-29T07:07:01Z",
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}

	// The restart sweep finds nothing: the command was not running.
	if done, interrupted := RecoverJobs(layout, nil, sink, "vm-0142", logging.Discard(), time.Now, ""); done != 0 || interrupted != 0 {
		t.Fatalf("done=%d interrupted=%d", done, interrupted)
	}
	if got := sink.all(); len(got) != 0 {
		t.Fatalf("the sweep reported %+v; it should have found nothing", got)
	}

	if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now, ""); sent != 1 {
		t.Fatalf("ready reports sent: %d", sent)
	}
	got := sink.all()
	if len(got) != 1 || got[0].Type != report.TypeReady {
		t.Fatalf("reports %+v", got)
	}

	// **Once.** The job record outlives every later restart of the service, so
	// bouncing the unit must not tell rest-api the VM came back again.
	if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now, ""); sent != 0 {
		t.Fatalf("a second start sent %d more ready report(s)", sent)
	}
	if got := sink.all(); len(got) != 1 {
		t.Fatalf("reports after the second start: %+v", got)
	}
}

// **A command that failed owes no ready report, even though its spec asked for
// a reboot.** RebootExpected comes from recovery_option[].post_recovery_action,
// so it is set before the program runs; a command that fails never reboots.
//
// This is the shape of the 2026-09-30 defect: migration 39's commands 39 and 40
// failed with reboot_expected true, the machine was rebooted by hand, and the
// agent told rest-api the VM had come back - which stamped a completion time on
// a failed recovery.
func TestAFailedCommandOwesNoReadyReport(t *testing.T) {
	for _, status := range []string{state.JobFailed, state.JobInterrupted} {
		t.Run(status, func(t *testing.T) {
			layout := state.NewLayout(t.TempDir())
			if err := layout.Ensure(); err != nil {
				t.Fatal(err)
			}
			if err := state.SaveJob(layout.JobsDir(), state.Job{
				CommandID: 39, Seq: 1, Kind: "recovery.start", Request: "mig-x",
				Status: status, RebootExpected: true, Reason: "exit_status",
				StartedAt: "2026-09-30T02:07:45Z", FinishedAt: "2026-09-30T02:07:45Z",
			}); err != nil {
				t.Fatal(err)
			}
			sink := &fakeSink{}

			if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now, ""); sent != 0 {
				t.Fatalf("a %s command sent %d ready report(s)", status, sent)
			}
			if got := sink.all(); len(got) != 0 {
				t.Fatalf("reports %+v; a failed command must report nothing", got)
			}

			// The record must not be stamped either: a later, legitimate
			// success on the same machine still owes its own report.
			jobs, _, err := state.LoadJobs(layout.JobsDir())
			if err != nil {
				t.Fatal(err)
			}
			if len(jobs) != 1 || jobs[0].ReadySentAt != "" {
				t.Fatalf("job record %+v; ReadySentAt must stay empty", jobs)
			}
		})
	}
}

// A machine that failed one command and succeeded another still reports once,
// and the report belongs to the one that succeeded.
func TestOnlyTheSucceededCommandDrivesTheReadyReport(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	for _, job := range []state.Job{
		{CommandID: 39, Seq: 1, Kind: "recovery.start", Status: state.JobFailed,
			RebootExpected: true, Reason: "exit_status"},
		{CommandID: 42, Seq: 2, Kind: "recovery.start", Status: state.JobDone,
			RebootExpected: true},
	} {
		if err := state.SaveJob(layout.JobsDir(), job); err != nil {
			t.Fatal(err)
		}
	}
	sink := &fakeSink{}

	if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now, ""); sent != 1 {
		t.Fatalf("ready reports sent: %d", sent)
	}
	jobs, _, err := state.LoadJobs(layout.JobsDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, job := range jobs {
		switch job.CommandID {
		case 39:
			if job.ReadySentAt != "" {
				t.Fatalf("the failed command was stamped: %+v", job)
			}
		case 42:
			if job.ReadySentAt == "" {
				t.Fatalf("the succeeded command was not stamped: %+v", job)
			}
		}
	}
}

// **A record copied from another disk is not this machine's history.**
//
// `recoveryready` copies the running root onto another disk *while a command
// is running*, and the machine then boots that copy. So the copy's
// state/jobs/ holds that command frozen as `running`. Before the root-UUID
// tag the restart sweep found it and reported a command that had in fact
// finished - measured 2026-09-30: jobs/45.json on the clone said
// `interrupted` for a command acknowledged as done from the original disk at
// 05:35:10.
func TestARecordFromAnotherFilesystemIsLeftAlone(t *testing.T) {
	const wroteIt = "8842607c-2e66-438c-a906-e079370cc7ae"   // /dev/vda1
	const runningOn = "dd406730-c744-495b-83f5-8a8f0f27542b" // the clone, /dev/vdb

	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 45, Seq: 2, Kind: "recoveryready.start", Request: "mig-x",
		Status: state.JobRunning, RootUUID: wroteIt,
		StartedAt: "2026-09-30T05:30:47Z",
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}

	done, interrupted := RecoverJobs(layout, nil, sink, "vm-0142", logging.Discard(), time.Now, runningOn)
	if done != 0 || interrupted != 0 {
		t.Fatalf("done=%d interrupted=%d; a copied record must be counted as neither", done, interrupted)
	}
	if got := sink.all(); len(got) != 0 {
		t.Fatalf("reports %+v; the disk that ran the command owns its outcome", got)
	}

	// The record is not rewritten either: the disk that ran it is still
	// updating it, and a verdict from here would contradict that disk.
	jobs, _, err := state.LoadJobs(layout.JobsDir())
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 1 || jobs[0].Status != state.JobRunning {
		t.Fatalf("job record %+v; it must be left as it was", jobs)
	}
}

// The same guard on the ready sweep: a finished job copied from another disk
// is not evidence that *this* machine came back from it.
func TestAFinishedRecordFromAnotherFilesystemSendsNoReady(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 44, Seq: 1, Kind: "recovery.start", Status: state.JobDone,
		RebootExpected: true, RootUUID: "8842607c-2e66-438c-a906-e079370cc7ae",
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}

	if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now,
		"dd406730-c744-495b-83f5-8a8f0f27542b"); sent != 0 {
		t.Fatalf("a copied record sent %d ready report(s)", sent)
	}
	if got := sink.all(); len(got) != 0 {
		t.Fatalf("reports %+v", got)
	}
}

// An untagged record - written by an older agent - keeps the behaviour it had
// before the tag existed. Otherwise an upgrade would silently stop reporting
// interrupted commands.
func TestAnUntaggedRecordStillReportsInterrupted(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 7, Seq: 1, Kind: "backup.start", Status: state.JobRunning,
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}

	_, interrupted := RecoverJobs(layout, nil, sink, "vm-0142", logging.Discard(), time.Now,
		"dd406730-c744-495b-83f5-8a8f0f27542b")
	if interrupted != 1 {
		t.Fatalf("interrupted=%d; an untagged record must behave as before", interrupted)
	}
}

// A finished command that expected no reboot owes no ready report.
func TestAFinishedCommandWithoutARebootReportsNothing(t *testing.T) {
	layout := state.NewLayout(t.TempDir())
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveJob(layout.JobsDir(), state.Job{
		CommandID: 30, Seq: 1, Kind: "backup.start", Status: state.JobDone,
	}); err != nil {
		t.Fatal(err)
	}
	sink := &fakeSink{}
	if sent := ReportReadyAfterReboot(layout, sink, "vm-0142", logging.Discard(), time.Now, ""); sent != 0 {
		t.Fatalf("ready reports sent: %d", sent)
	}
}

// The portable spec's own `post_recovery_action` is what says a reboot is
// coming: rest-api sets no `reboot_expected` in the envelope and this vendor
// program writes no result.json, so without this the agent recorded
// `reboot_expected: false` for a command that rebooted the machine.
func TestPostRecoveryActionMeansARebootIsExpected(t *testing.T) {
	for _, tc := range []struct {
		action string
		want   bool
	}{{"reboot", true}, {"shutdown", true}, {"none", false}, {"", false}} {
		payload := []byte(`{"recovery_option":[{"post_recovery_action":"` + tc.action + `"}]}`)
		_, rebootExpected, _, err := parsePayload(payload)
		if err != nil {
			t.Fatalf("%s: %v", tc.action, err)
		}
		if rebootExpected != tc.want {
			t.Fatalf("post_recovery_action %q -> rebootExpected %v, want %v", tc.action, rebootExpected, tc.want)
		}
	}
}

// An explicit envelope field still wins over the spec.
func TestTheEnvelopeFieldWinsOverTheSpec(t *testing.T) {
	payload := []byte(`{"reboot_expected":false,"recovery_option":[{"post_recovery_action":"reboot"}]}`)
	if _, rebootExpected, _, err := parsePayload(payload); err != nil || rebootExpected {
		t.Fatalf("rebootExpected=%v err=%v", rebootExpected, err)
	}
}

// runOfKey pulls the run component out of a lifecycle idempotency key and
// checks the rest of its shape on the way.
func runOfKey(t *testing.T, key string, commandID int64, typ string) string {
	t.Helper()
	prefix := report.NewKey("vm-0142", commandID, typ, "")
	rest, ok := strings.CutPrefix(key, prefix)
	if !ok {
		t.Fatalf("key %q does not start with %q", key, prefix)
	}
	if rest == "" {
		return ""
	}
	run, ok := strings.CutPrefix(rest, ":run:")
	if !ok {
		t.Fatalf("key %q has %q after the command and type, want a :run: part", key, rest)
	}
	return run
}
