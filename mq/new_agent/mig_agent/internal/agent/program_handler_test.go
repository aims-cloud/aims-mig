package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mig-agent/internal/identity"
	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/program"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// installProgram writes a fake portable program into <root>/bin/portable and
// records it in the manifest, exactly as the installer would.
func installProgram(t *testing.T, root, name, script string) (program.Program, *program.Verifier) {
	t.Helper()
	layout := state.NewLayout(root)
	if err := os.MkdirAll(layout.PortableDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(layout.PortableDir(), name)
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	sum, err := program.FileSum(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(layout.ManifestFile(),
		[]byte(fmt.Sprintf("%s  portable/%s\n", sum, name)), 0o644); err != nil {
		t.Fatal(err)
	}
	v := program.NewVerifier(layout.BinDir(), layout.PortableDir(), layout.ManifestFile())
	return program.Program{Kind: "migrate.start", Name: name, Path: path}, v
}

func programHandler(t *testing.T, h *harness, prog program.Program, v *program.Verifier, opts program.Options) *ProgramHandler {
	t.Helper()
	opts.Verifier = v
	if opts.ProgressInterval == 0 {
		opts.ProgressInterval = 20 * time.Millisecond
	}
	if opts.KillGrace == 0 {
		opts.KillGrace = 300 * time.Millisecond
	}
	opts.Log = func(format string, args ...interface{}) { h.log.Infof(format, args...) }
	return &ProgramHandler{
		Program: prog, Runner: program.NewRunner(opts), Layout: h.layout, Log: h.log,
		VMID: h.client.VMID, AgentRoot: h.dir,
		Report: h.sink, ForwardProgress: true,
	}
}

// ---------------------------------------------------------------------------
// V5: one command, one program, through the whole loop
// ---------------------------------------------------------------------------

func TestACommandRunsItsProgramAndIsJournalled(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", `#!/bin/sh
echo "argv: $*"
printf '{"status": "ok"}' > "$MIG_RESULT_FILE"
`)
	msg := mq.enqueue("vm-0142", "migrate.start", `{"args": ["--source", "/dev/sda"]}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	rec, ok := h.seen.Get(msg.CommandID)
	if !ok || rec.Outcome != state.OutcomeDone {
		t.Fatalf("journal record %+v (ok=%v)\n%s", rec, ok, h.logText())
	}
	if mq.acks(msg.CommandID) != 1 {
		t.Fatalf("%d acks", mq.acks(msg.CommandID))
	}
	out, err := os.ReadFile(filepath.Join(h.layout.CommandDir(msg.CommandID), program.FileStdout))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(out), "argv: --source /dev/sda") {
		t.Fatalf("stdout.log:\n%s", out)
	}
	job, err := state.LoadJob(h.layout.JobsDir(), msg.CommandID)
	if err != nil {
		t.Fatal(err)
	}
	if job.Status != state.JobDone || job.Kind != "migrate.start" || job.WorkDir == "" {
		t.Fatalf("job %+v", job)
	}
}

func TestAFailingProgramIsAckedWithAFailure(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 4\n")
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	rec, _ := h.seen.Get(msg.CommandID)
	if rec.Outcome != state.OutcomeFailed || rec.Reason != program.ReasonExitStatus {
		t.Fatalf("record %+v", rec)
	}
	// A failure is still an ack: the queue of this VM must keep moving.
	if mq.acks(msg.CommandID) != 1 {
		t.Fatalf("%d acks", mq.acks(msg.CommandID))
	}
	job, _ := state.LoadJob(h.layout.JobsDir(), msg.CommandID)
	if job.Status != state.JobFailed || job.ExitCode != 4 {
		t.Fatalf("job %+v", job)
	}
}

func TestAProgramThatFailsVerificationIsAckedNotRun(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 0\n")
	// Somebody replaced the program after installation.
	if err := os.WriteFile(prog.Path, []byte("#!/bin/sh\ntouch /tmp/pwned\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	rec, _ := h.seen.Get(msg.CommandID)
	if rec.Outcome != state.OutcomeFailed || rec.Reason != program.ReasonHashMismatch {
		t.Fatalf("record %+v\n%s", rec, h.logText())
	}
	if _, err := os.Stat("/tmp/pwned"); err == nil {
		t.Fatal("the tampered program ran")
	}
}

func TestPayloadArgumentsReachTheProgramUntouched(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "dump", `#!/bin/sh
for a in "$@"; do printf '%s\0' "$a" >> "$MIG_WORK_DIR/argv.bin"; done
`)
	msg := mq.enqueue("vm-0142", "migrate.start", `{"args": ["a;rm -rf /tmp/x", "", "$(id)"]}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	raw, err := os.ReadFile(filepath.Join(h.layout.CommandDir(msg.CommandID), "argv.bin"))
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Split(string(raw), "\x00")
	got = got[:len(got)-1]
	want := []string{"a;rm -rf /tmp/x", "", "$(id)"}
	if len(got) != 3 || got[0] != want[0] || got[1] != want[1] || got[2] != want[2] {
		t.Fatalf("the program saw %q, want %q", got, want)
	}
}

func TestABadPayloadIsAFailureNotACrash(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "migrate", "#!/bin/sh\nexit 0\n")
	msg := mq.enqueue("vm-0142", "migrate.start", `["not", "an", "object"]`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})}))

	rec, _ := h.seen.Get(msg.CommandID)
	if rec.Outcome != state.OutcomeFailed || rec.Reason != program.ReasonBadPayload {
		t.Fatalf("record %+v", rec)
	}
}

// ---------------------------------------------------------------------------
// V5: reboot_expected and the restart sweep
// ---------------------------------------------------------------------------

func TestRebootExpectedIsRecordedBeforeTheProgramRuns(t *testing.T) {
	dir := t.TempDir()
	layout := state.NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	log := logging.Discard()
	prog, v := installProgram(t, dir, "recover", `#!/bin/sh
# The job record has to be on disk before this program can reboot the VM.
cp "`+filepath.Join(dir, "state", "jobs", "77.json")+`" "$MIG_WORK_DIR/seen-by-the-program.json"
`)
	h := &ProgramHandler{
		Program: prog, Layout: layout, Log: log, AgentRoot: dir,
		Runner: program.NewRunner(program.Options{Verifier: v, ProgressInterval: 20 * time.Millisecond}),
		VMID:   func() string { return "vm-0142" },
	}
	out := h.Handle(context.Background(), mqclient.Message{
		CommandID: 77, Seq: 7, Kind: "recovery.finish", Request: "req-1",
		Payload: json.RawMessage(`{"reboot_expected": true}`),
	})
	if out.Status != state.OutcomeDone {
		t.Fatalf("outcome %+v", out)
	}
	data, err := os.ReadFile(filepath.Join(layout.CommandDir(77), "seen-by-the-program.json"))
	if err != nil {
		t.Fatalf("the job record did not exist while the program ran: %v", err)
	}
	var early state.Job
	if err := json.Unmarshal(data, &early); err != nil {
		t.Fatal(err)
	}
	if !early.RebootExpected || early.Status != state.JobRunning {
		t.Fatalf("job record during the run: %+v", early)
	}
}

func TestRestartSweepCompletesAnExpectedRebootAndInterruptsTheRest(t *testing.T) {
	dir := t.TempDir()
	layout := state.NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	for _, job := range []state.Job{
		{CommandID: 10, Seq: 1, Kind: "recovery.finish", Status: state.JobRunning,
			RebootExpected: true, StartedAt: time.Now().UTC().Format(time.RFC3339)},
		{CommandID: 11, Seq: 2, Kind: "migrate.start", Status: state.JobRunning,
			StartedAt: time.Now().UTC().Format(time.RFC3339)},
		{CommandID: 12, Seq: 3, Kind: "migrate.start", Status: state.JobDone,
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
	done, interrupted := RecoverJobs(layout, seen, report.Nop(), "vm-test", logging.Discard(), time.Now, "")
	if done != 1 || interrupted != 1 {
		t.Fatalf("done %d interrupted %d", done, interrupted)
	}
	rec, ok := seen.Get(10)
	if !ok || rec.Outcome != state.OutcomeDone || rec.Reason != "reboot_expected" {
		t.Fatalf("the rebooted command was not completed: %+v", rec)
	}
	rec, ok = seen.Get(11)
	if !ok || rec.Outcome != state.OutcomeFailed || rec.Reason != "interrupted" {
		t.Fatalf("the interrupted command: %+v", rec)
	}
	if seen.Has(12) {
		t.Fatal("a command that was already finished must not be touched")
	}
	job, _ := state.LoadJob(layout.JobsDir(), 10)
	if job.Status != state.JobDone || job.RecoveredAt == "" {
		t.Fatalf("job %+v", job)
	}
	job, _ = state.LoadJob(layout.JobsDir(), 11)
	if job.Status != state.JobInterrupted {
		t.Fatalf("job %+v", job)
	}
}

// TestARedeliveredRecoveredCommandIsAckedNotRerun ties the sweep to the loop:
// after a reboot the MQ hands the command over again and the agent must only
// acknowledge it.
func TestARedeliveredRecoveredCommandIsAckedNotRerun(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "recover", "#!/bin/sh\nexit 0\n")
	msg := mq.enqueue("vm-0142", "recovery.finish", `{"reboot_expected": true}`)
	if err := state.SaveJob(h.layout.JobsDir(), state.Job{
		CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Status: state.JobRunning,
		RebootExpected: true, StartedAt: time.Now().UTC().Format(time.RFC3339),
	}); err != nil {
		t.Fatal(err)
	}
	if done, _ := RecoverJobs(h.layout, h.seen, report.Nop(), "vm-test", h.log, time.Now, ""); done != 1 {
		t.Fatal("the sweep did not complete the rebooted command")
	}
	handler := programHandler(t, h, prog, v, program.Options{})
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"recovery.finish": handler}))

	if _, err := os.Stat(h.layout.CommandDir(msg.CommandID)); err == nil {
		t.Fatal("the program ran again after the reboot")
	}
	if mq.acks(msg.CommandID) != 1 {
		t.Fatalf("%d acks", mq.acks(msg.CommandID))
	}
}

// ---------------------------------------------------------------------------
// V5 + V4: a restored disk reported by the program
// ---------------------------------------------------------------------------

func TestRestoredStateIsWipedWhenTheProgramReportsAMountPoint(t *testing.T) {
	dir := t.TempDir()
	layout := state.NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	mount := filepath.Join(dir, "mnt", "restore")
	restoredState := filepath.Join(mount, "opt", "mig", "agent", "state")
	if err := os.MkdirAll(restoredState, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(restoredState, "vm.json"),
		[]byte(`{"vm_id": "vm-original"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	prog, v := installProgram(t, dir, "restore", `#!/bin/sh
printf '{"status": "ok", "restored_mounts": ["`+mount+`"]}' > "$MIG_RESULT_FILE"
`)
	h := &ProgramHandler{
		Program: prog, Layout: layout, Log: logging.Discard(), AgentRoot: "/opt/mig/agent",
		Runner: program.NewRunner(program.Options{Verifier: v, ProgressInterval: 20 * time.Millisecond}),
		VMID:   func() string { return "vm-0142" },
	}
	out := h.Handle(context.Background(), mqclient.Message{
		CommandID: 88, Seq: 8, Kind: "recovery.restore", Payload: json.RawMessage(`{}`),
	})
	if out.Status != state.OutcomeDone {
		t.Fatalf("outcome %+v", out)
	}
	if _, err := os.Stat(restoredState); !os.IsNotExist(err) {
		t.Fatalf("the restored state survived (%v); that disk would boot with this VM's identity", err)
	}
}

// ---------------------------------------------------------------------------
// V4 layer 3 in the loop: 403 replaces the vm id and drops the old state
// ---------------------------------------------------------------------------

type fakeVerifier struct {
	result  identity.Result
	err     error
	calls   int
	reasons []string
}

func (f *fakeVerifier) Recheck(ctx context.Context, reason string) error {
	_, err := f.Verify(ctx, reason)
	return err
}

func (f *fakeVerifier) Verify(ctx context.Context, reason string) (identity.Result, error) {
	f.calls++
	f.reasons = append(f.reasons, reason)
	return f.result, f.err
}

func TestForbiddenSwitchesTheVMIDAndForgetsTheQuarantinedState(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	// The agent starts believing it is vm-original with a cursor of 42.
	if err := state.SaveInbox(h.layout.InboxFile(), state.Inbox{After: 42}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := h.seen.Add(state.Record{CommandID: 999, Seq: 40, Kind: "old", Outcome: state.OutcomeDone,
		At: time.Now().UTC().Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	orphan := filepath.Join(dir, "state.orphan.20260921T000000Z")
	if err := os.MkdirAll(orphan, 0o700); err != nil {
		t.Fatal(err)
	}
	// Simulate the quarantine the real manager performs.
	if err := os.Remove(h.layout.SeenFile()); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(h.layout.InboxFile()); err != nil {
		t.Fatal(err)
	}
	verifier := &fakeVerifier{result: identity.Result{
		VMID: "vm-fresh", Changed: true, Quarantined: orphan, Registered: true, Source: "registration",
	}}

	mq.inboxStatus = 403
	mq.inboxBody = `{"reason":"vm_id_mismatch"}`
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 2 {
			cancel()
		}
	}
	r := New(Options{Config: h.cfg, Log: h.log, Client: h.client, Layout: h.layout, Seen: h.seen,
		Identity: verifier, After: 42, Sleep: h.sleep, MinEmptyInterval: time.Millisecond})
	h.run(ctx, r)

	if verifier.calls == 0 || verifier.reasons[0] != identity.ReasonVMIDMismatch {
		t.Fatalf("the verifier was not used: %+v", verifier)
	}
	if h.client.VMID() != "vm-fresh" {
		t.Fatalf("the poll loop kept the old vm id %q", h.client.VMID())
	}
	if r.After() != 0 {
		t.Fatalf("the cursor of the other VM survived: %d", r.After())
	}
	if r.seen.Has(999) {
		t.Fatal("the quarantined de-duplication journal is still in memory")
	}
	if !strings.Contains(h.logText(), "quarantined") {
		t.Fatalf("log:\n%s", h.logText())
	}
}

func TestACommandForAnotherVMIsNeitherRunNorAcked(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	msg := mq.enqueue("vm-somebody-else", "test.kind", `{}`)
	handler := &countingHandler{}
	verifier := &fakeVerifier{result: identity.Result{VMID: "vm-0142", Source: "state/vm.json"}}
	ctx, cancel := context.WithCancel(context.Background())
	mq.onInbox = func(n int) {
		if n >= 2 {
			cancel()
		}
	}
	r := New(Options{Config: h.cfg, Log: h.log, Client: h.client, Layout: h.layout, Seen: h.seen,
		Identity: verifier, Handlers: map[string]Handler{"test.kind": handler},
		Sleep: h.sleep, MinEmptyInterval: time.Millisecond})
	h.run(ctx, r)

	if handler.count() != 0 {
		t.Fatal("another VM's command was executed")
	}
	if mq.acks(msg.CommandID) != 0 {
		t.Fatal("another VM's command was acknowledged, which would take it away from its owner")
	}
	if verifier.calls == 0 {
		t.Fatal("the identity was not re-checked")
	}
	if !strings.Contains(h.logText(), "not ours") {
		t.Fatalf("log:\n%s", h.logText())
	}
}

// TestACancelledProgramLeavesTheCommandUnprocessed is the handler contract:
// a handler that returns while ctx is cancelled means "this did not happen",
// so nothing is journalled, the cursor stays put and no ack is sent - the MQ
// redelivers the command after the lease and the next agent runs it.
func TestACancelledProgramLeavesTheCommandUnprocessed(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "slow", `#!/bin/sh
echo ready > "$MIG_WORK_DIR/ready"
sleep 60
`)
	msg := mq.enqueue("vm-0142", "migrate.start", `{}`)
	ctx, cancel := context.WithCancel(context.Background())
	ready := filepath.Join(h.layout.CommandDir(msg.CommandID), "ready")
	go func() {
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			if _, err := os.Stat(ready); err == nil {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
		cancel() // SIGTERM, in effect
	}()
	r := h.runner(map[string]Handler{"migrate.start": programHandler(t, h, prog, v, program.Options{})})
	h.run(ctx, r)

	if h.seen.Has(msg.CommandID) {
		t.Fatal("an interrupted command must not be journalled as processed")
	}
	if r.After() != 0 || h.afterOnDisk() != 0 {
		t.Fatalf("the cursor moved to %d/%d although the command did not finish", r.After(), h.afterOnDisk())
	}
	if mq.acks(msg.CommandID) != 0 {
		t.Fatalf("%d acks for an interrupted command", mq.acks(msg.CommandID))
	}
	job, err := state.LoadJob(h.layout.JobsDir(), msg.CommandID)
	if err != nil {
		t.Fatal(err)
	}
	if job.Status != state.JobInterrupted {
		t.Fatalf("job %+v", job)
	}
	if r.Stats().Interrupted.Load() != 1 {
		t.Fatalf("interrupted counter %d", r.Stats().Interrupted.Load())
	}
}

// ZConLinuxCloudAgent is run as `backup backupinfo.json`: it reads a document,
// not a flag list. The agent writes that document from the command payload so
// the bytes rest-api sent are the bytes the program reads
// (PORTABLE_BACKUP_FACTS.md §1).
func TestTheProgramCanBeGivenTheCommandDocumentAsAFile(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	// The program copies the file it was handed into the result, so the test
	// can assert on what the program actually saw.
	prog, v := installProgram(t, dir, "reader", `#!/bin/sh
cp "$1" "$MIG_RESULT_FILE"
`)
	handler := programHandler(t, h, prog, v, program.Options{})
	handler.Program.FixedArgs = []string{"{payload_file}"}
	mq.enqueue("vm-0142", "backup.start",
		`{"spec": {"job_name": "j1", "source_system_name": "web-01", "job_id": 7,
		           "repository": [{"repository_id": 10}],
		           "backup": [{"repository_id": 10, "exclude_dir": "/a|/b"}]}}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"backup.start": handler}))

	got := h.sink.all()
	if len(got) != 2 || got[1].Type != report.TypeDone {
		t.Fatalf("reports %v\n%s", h.sink.types(), h.logText())
	}
	// What the program read is the spec, byte for byte - not the envelope,
	// and not something the agent rewrote.
	var spec map[string]interface{}
	if err := json.Unmarshal(got[1].Result, &spec); err != nil {
		t.Fatalf("result: %v (%s)", err, got[1].Result)
	}
	if spec["job_name"] != "j1" || spec["job_id"].(float64) != 7 {
		t.Fatalf("the program was handed %v", spec)
	}
	backup := spec["backup"].([]interface{})[0].(map[string]interface{})
	if backup["exclude_dir"] != "/a|/b" {
		t.Fatalf("exclude_dir came through as %v - the vendor parser breaks on a wrong type",
			backup["exclude_dir"])
	}
	// The file stays behind: an operator asking "what was this program given?"
	// has an answer.
	if _, err := os.Stat(filepath.Join(dir, "work", "1001", "payload.json")); err != nil {
		t.Fatalf("payload.json was not kept: %v", err)
	}
}

// A program that takes plain arguments never mentions the placeholder and
// nothing is written.
func TestWithoutThePlaceholderNoDocumentIsWritten(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "plain", "#!/bin/sh\nexit 0\n")
	mq.enqueue("vm-0142", "migrate.start", `{"args": ["--fast"]}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{
		"migrate.start": programHandler(t, h, prog, v, program.Options{}),
	}))
	if _, err := os.Stat(filepath.Join(dir, "work", "1001", "payload.json")); !os.IsNotExist(err) {
		t.Fatalf("a document was written for a program that did not ask (err %v)", err)
	}
}

// ZConLinuxCloudAgent v7.1's recovery ignores the path it is given and reads
// /recoveryinfo_v2 (measured 2026-09-22). Writing the document where the
// program never looks would fail *after* the agent reported the command
// started, so programs.conf can name the destination.
func TestTheDocumentCanBeWrittenWhereTheProgramInsists(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	target := filepath.Join(dir, "recoveryinfo_v2") // an absolute path outside work/
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	prog, v := installProgram(t, dir, "reader", `#!/bin/sh
cp "$1" "$MIG_RESULT_FILE"
`)
	handler := programHandler(t, h, prog, v, program.Options{})
	handler.Program.FixedArgs = []string{"{payload_file:" + target + "}"}
	mq.enqueue("vm-0142", "recovery.start", `{"spec": {"operation": "recovery", "version": 2}}`)
	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"recovery.start": handler}))

	data, err := os.ReadFile(target)
	if err != nil {
		t.Fatalf("the document was not written where the program demands: %v", err)
	}
	if !strings.Contains(string(data), `"operation"`) {
		t.Fatalf("document %s", data)
	}
	// The program is still handed that same path, so a build that does read
	// its argument works too.
	got := h.sink.all()
	if len(got) != 2 || got[1].Type != report.TypeDone {
		t.Fatalf("reports %v\n%s", h.sink.types(), h.logText())
	}
	if !strings.Contains(string(got[1].Result), `"operation"`) {
		t.Fatalf("the program was handed %s", got[1].Result)
	}
}

// The guard has to stop the program from running at all: once the vendor
// binary starts, it backs up the truncated path and exits 0, and nothing
// downstream can tell that apart from a good backup.
func TestACommandWithATooLongMountPointNeverStartsTheProgram(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	// The program writes a marker file. If the marker appears, the guard let
	// the command through.
	marker := filepath.Join(dir, "the-program-ran")
	prog, v := installProgram(t, dir, "backup", "#!/bin/sh\ntouch "+marker+"\n")
	mq.enqueue("vm-0142", "backup.start",
		`{"backup":[{"mount_point":"/srv/app/releases/2026-09-22/current"}]}`)

	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"backup.start": programHandler(t, h, prog, v, program.Options{})}))

	if _, err := os.Stat(marker); err == nil {
		t.Fatal("the program ran; the truncated path would have been backed up and reported as success")
	}
	got := h.sink.all()
	if len(got) != 1 || got[0].Type != report.TypeFailed {
		t.Fatalf("reports %+v - a refused command is a failure, reported once", got)
	}
	if got[0].Reason != ReasonMountPointTooLong {
		t.Fatalf("reason %q", got[0].Reason)
	}
	if !strings.Contains(got[0].Detail, "/srv/app/releases/2026-09-22/") {
		t.Fatalf("detail does not say what the program would have used: %q", got[0].Detail)
	}
	// The command is acknowledged: a refusal must not block the VM's queue
	// (plan §9 risk 5 - the same rule as an unknown kind).
	if _, _, ackTotal := mq.snapshot(); ackTotal == 0 {
		t.Fatal("the refused command was never acknowledged; the VM's queue would stall behind it")
	}
}

// A short mount point is untouched by the guard - the normal path still runs.
func TestAShortMountPointRunsAsUsual(t *testing.T) {
	mq := newFakeMQ(t)
	dir := t.TempDir()
	h := newHarness(t, mq, harnessOpts{dir: dir, wait: 0})
	marker := filepath.Join(dir, "the-program-ran")
	prog, v := installProgram(t, dir, "backup", "#!/bin/sh\ntouch "+marker+"\n")
	mq.enqueue("vm-0142", "backup.start", `{"backup":[{"mount_point":"/data"}]}`)

	ctx, cancel := context.WithCancel(context.Background())
	stopAfterAcks(mq, 1, cancel)
	h.run(ctx, h.runner(map[string]Handler{"backup.start": programHandler(t, h, prog, v, program.Options{})}))

	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("the program did not run: %v\n%s", err, h.logText())
	}
}
