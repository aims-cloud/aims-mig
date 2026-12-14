package program

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Increment V5, end to end: one command, one process. The bundle harness is
// in harness_test.go.

// recorder captures the agent's own log so a test can assert on what the
// agent decided (for example that it escalated to SIGKILL).
type recorder struct {
	mu    sync.Mutex
	lines []string
	t     *testing.T
}

func newRecorder(t *testing.T) *recorder { return &recorder{t: t} }

func (r *recorder) logf(format string, args ...interface{}) {
	line := fmt.Sprintf(format, args...)
	r.mu.Lock()
	r.lines = append(r.lines, line)
	r.mu.Unlock()
	r.t.Log("agent-log: " + line)
}

func (r *recorder) text() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return strings.Join(r.lines, "\n")
}

func waitForFile(t *testing.T, path string, d time.Duration) {
	t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(path); err == nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("%s did not appear within %s", path, d)
}

// ---------------------------------------------------------------------------
// no shell: the arguments arrive as they were sent
// ---------------------------------------------------------------------------

func TestArgumentsReachTheProgramLiterally(t *testing.T) {
	b := newBundle(t)
	// A file that "a;rm -rf <victim>" would delete if anything interpreted
	// the argument. That is the whole test.
	victim := filepath.Join(b.root, "victim")
	if err := os.WriteFile(victim, []byte("do not delete me"), 0o600); err != nil {
		t.Fatal(err)
	}
	prog := b.install("dump", `#!/bin/sh
: > "$MIG_WORK_DIR/argv.txt"
printf 'count=%s\n' "$#" >> "$MIG_WORK_DIR/argv.txt"
for a in "$@"; do printf '[%s]\n' "$a" >> "$MIG_WORK_DIR/argv.txt"; done
`)
	args := []string{"a;rm -rf " + victim, "", "$(id)", "two  spaces", "`hostname`", "*", "--flag=x y"}
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001, args...))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("status %s (%s %s)", res.Status, res.Reason, res.Detail)
	}
	want := fmt.Sprintf("count=%d\n", len(args))
	for _, a := range args {
		want += "[" + a + "]\n"
	}
	if got := b.read(1001, "argv.txt"); got != want {
		t.Fatalf("argv reached the program as\n%q\nwant\n%q", got, want)
	}
	if _, err := os.Stat(victim); err != nil {
		t.Fatalf("an argument was interpreted by a shell and deleted %s: %v", victim, err)
	}
}

func TestFixedArgumentsComeBeforeThePayloadArguments(t *testing.T) {
	b := newBundle(t)
	prog := b.install("dump", `#!/bin/sh
for a in "$@"; do printf '[%s]\n' "$a" >> "$MIG_WORK_DIR/argv.txt"; done
`)
	prog.FixedArgs = []string{"--mode=migrate"}
	if _, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001, "payload")); err != nil {
		t.Fatal(err)
	}
	if got := b.read(1001, "argv.txt"); got != "[--mode=migrate]\n[payload]\n" {
		t.Fatalf("argv %q", got)
	}
}

func TestEnvironmentIsMinimalAndInjected(t *testing.T) {
	b := newBundle(t)
	t.Setenv("MIG_TEST_PARENT_SECRET", "must-not-leak")
	prog := b.install("env", "#!/bin/sh\nenv > \"$MIG_WORK_DIR/env.txt\"\n")
	req := b.request(1001)
	res, err := b.runner(Options{}).Run(context.Background(), prog, req)
	if err != nil || res.Status != StatusDone {
		t.Fatalf("res %+v err %v", res, err)
	}
	env := b.read(1001, "env.txt")
	for _, want := range []string{
		EnvVMID + "=vm-0142",
		EnvCommandID + "=1001",
		EnvRequest + "=req-test",
		EnvWorkDir + "=" + req.WorkDir,
		EnvProgressFile + "=" + filepath.Join(req.WorkDir, FileProgress),
		EnvResultFile + "=" + filepath.Join(req.WorkDir, FileResult),
		EnvProgressInterval + "=",
		"PWD=" + req.WorkDir,
	} {
		if !strings.Contains(env, want) {
			t.Fatalf("%q missing from the program environment:\n%s", want, env)
		}
	}
	if strings.Contains(env, EnvReportURL) {
		t.Fatalf("MIG_REPORT_URL is injected although progress_source = agent:\n%s", env)
	}
	if strings.Contains(env, "MIG_TEST_PARENT_SECRET") {
		t.Fatalf("the agent's own environment was inherited by the program:\n%s", env)
	}
}

func TestDirectReportModeInjectsReportURL(t *testing.T) {
	b := newBundle(t)
	prog := b.install("env", "#!/bin/sh\nenv > \"$MIG_WORK_DIR/env.txt\"\n")
	r := b.runner(Options{DirectReport: true, ReportURL: "http://10.0.0.5:3000"})
	if _, err := r.Run(context.Background(), prog, b.request(1001)); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(b.read(1001, "env.txt"), EnvReportURL+"=http://10.0.0.5:3000") {
		t.Fatalf("direct mode did not inject MIG_REPORT_URL:\n%s", b.read(1001, "env.txt"))
	}
}

func TestMetaJSONRecordsArgvAndEnvKeysButNoValues(t *testing.T) {
	b := newBundle(t)
	prog := b.install("ok", "#!/bin/sh\nexit 0\n")
	if _, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001, "x", "")); err != nil {
		t.Fatal(err)
	}
	var meta map[string]interface{}
	if err := json.Unmarshal([]byte(b.read(1001, FileMeta)), &meta); err != nil {
		t.Fatal(err)
	}
	argv, _ := meta["argv"].([]interface{})
	if len(argv) != 3 || argv[1] != "x" || argv[2] != "" {
		t.Fatalf("argv %v", argv)
	}
	keys := fmt.Sprint(meta["env_keys"])
	if !strings.Contains(keys, EnvVMID) {
		t.Fatalf("env_keys %v", keys)
	}
	if strings.Contains(keys, "vm-0142") {
		t.Fatalf("meta.json holds environment *values*: %v", keys)
	}
	if meta["status"] != StatusDone || meta["command_id"].(float64) != 1001 {
		t.Fatalf("meta %v", meta)
	}
	if meta["started_at"] == "" || meta["finished_at"] == "" {
		t.Fatalf("meta %v", meta)
	}
}

// ---------------------------------------------------------------------------
// process group and cancellation (plan §5.1, §5.3)
// ---------------------------------------------------------------------------

func TestThreeLevelsOfDescendantsAreKilled(t *testing.T) {
	b := newBundle(t)
	l3 := b.install("l3", "#!/bin/sh\necho $$ > \"$MIG_WORK_DIR/l3.pid\"\nsleep 300\n")
	l2 := b.install("l2", "#!/bin/sh\necho $$ > \"$MIG_WORK_DIR/l2.pid\"\n"+l3.Path+" &\nsleep 300\n")
	prog := b.install("l1", "#!/bin/sh\necho $$ > \"$MIG_WORK_DIR/l1.pid\"\n"+l2.Path+" &\nsleep 300\n")

	rec := newRecorder(t)
	ctx, cancel := context.WithCancel(context.Background())
	req := b.request(1001)
	done := make(chan Result, 1)
	go func() {
		res, _ := b.runner(Options{Log: rec.logf}).Run(ctx, prog, req)
		done <- res
	}()
	for _, name := range []string{"l1.pid", "l2.pid", "l3.pid"} {
		waitForFile(t, filepath.Join(req.WorkDir, name), 20*time.Second)
	}
	pgid := 0
	if _, err := fmt.Sscan(strings.TrimSpace(b.read(1001, "l1.pid")), &pgid); err != nil {
		t.Fatal(err)
	}
	if members := liveGroupMembers(pgid); len(members) < 3 {
		t.Fatalf("the three levels are not in one process group: %v", members)
	}

	cancel()
	select {
	case res := <-done:
		if res.Status != StatusCancelled || !res.Cancelled {
			t.Fatalf("status %s (%s)", res.Status, res.Reason)
		}
	case <-time.After(60 * time.Second):
		t.Fatalf("Run did not return after cancellation\n%s", rec.text())
	}
	if live := waitForGroupToEmpty(pgid, 20*time.Second); len(live) > 0 {
		t.Fatalf("processes survived the cancellation: %v\n%s", live, rec.text())
	}
}

func TestCancelEscalatesFromTermToKill(t *testing.T) {
	b := newBundle(t)
	// A program that refuses SIGTERM: only the SIGKILL of plan §5.3 stops it.
	prog := b.install("stubborn", `#!/bin/sh
trap '' TERM
echo $$ > "$MIG_WORK_DIR/pid"
echo started > "$MIG_WORK_DIR/started"
while true; do sleep 1; done
`)
	rec := newRecorder(t)
	ctx, cancel := context.WithCancel(context.Background())
	req := b.request(1001)
	done := make(chan Result, 1)
	go func() {
		res, _ := b.runner(Options{KillGrace: 400 * time.Millisecond, Log: rec.logf}).Run(ctx, prog, req)
		done <- res
	}()
	waitForFile(t, filepath.Join(req.WorkDir, "started"), 20*time.Second)
	pgid := 0
	if _, err := fmt.Sscan(strings.TrimSpace(b.read(1001, "pid")), &pgid); err != nil {
		t.Fatal(err)
	}
	cancel()
	select {
	case res := <-done:
		if res.Status != StatusCancelled {
			t.Fatalf("status %s", res.Status)
		}
	case <-time.After(60 * time.Second):
		t.Fatalf("a program ignoring SIGTERM was not killed\n%s", rec.text())
	}
	if !strings.Contains(rec.text(), "SIGKILL") {
		t.Fatalf("the escalation is not in the log:\n%s", rec.text())
	}
	if live := waitForGroupToEmpty(pgid, 20*time.Second); len(live) > 0 {
		t.Fatalf("processes survived: %v", live)
	}
}

// ---------------------------------------------------------------------------
// output capture (plan §5)
// ---------------------------------------------------------------------------

func TestLargeStdoutIsCapturedAndRotated(t *testing.T) {
	b := newBundle(t)
	prog := b.install("flood", `#!/bin/sh
head -c 20971520 /dev/zero | tr '\0' 'x'
echo "to stderr" >&2
`)
	res, err := b.runner(Options{LogMaxBytes: 4 << 20, LogKeep: 2}).Run(context.Background(), prog, b.request(1001))
	if err != nil || res.Status != StatusDone {
		t.Fatalf("res %+v err %v", res, err)
	}
	if res.StdoutBytes != 20*1024*1024 {
		t.Fatalf("stdout captured %d bytes, want 20 MiB", res.StdoutBytes)
	}
	dir := filepath.Join(b.work, "1001")
	live, err := os.Stat(filepath.Join(dir, FileStdout))
	if err != nil {
		t.Fatal(err)
	}
	rotated, err := os.Stat(filepath.Join(dir, FileStdout+".1"))
	if err != nil {
		t.Fatalf("20 MiB through a 4 MiB cap rotated nothing: %v", err)
	}
	if live.Size() != 4<<20 || rotated.Size() != 4<<20 {
		t.Fatalf("sizes: live %d rotated %d, want %d each", live.Size(), rotated.Size(), 4<<20)
	}
	// keep = 2 means two files in total: a flooding program cannot fill the
	// disk of the VM it is migrating.
	if _, err := os.Stat(filepath.Join(dir, FileStdout+".2")); !os.IsNotExist(err) {
		t.Fatalf("keep = 2 left a third file: %v", err)
	}
	if !strings.Contains(b.read(1001, FileStderr), "to stderr") {
		t.Fatalf("stderr was not captured: %q", b.read(1001, FileStderr))
	}
}

// A program that leaves a descendant holding stdout must not hold the agent:
// the exit and the closing of the streams are waited for separately.
func TestADetachedDescendantHoldingStdoutDoesNotBlockTheAgent(t *testing.T) {
	b := newBundle(t)
	keeper := b.install("keeper", "#!/bin/sh\nsleep 120\n")
	prog := b.install("leaves", "#!/bin/sh\necho parent done\n"+keeper.Path+" &\nexit 0\n")
	rec := newRecorder(t)
	start := time.Now()
	res, err := b.runner(Options{Log: rec.logf}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if elapsed := time.Since(start); elapsed > 60*time.Second {
		t.Fatalf("the agent waited %v for a descendant that held the pipe", elapsed)
	}
	if res.Status != StatusDone {
		t.Fatalf("res %+v", res)
	}
	if !strings.Contains(b.read(1001, FileStdout), "parent done") {
		t.Fatalf("stdout %q", b.read(1001, FileStdout))
	}
}

// ---------------------------------------------------------------------------
// progress collection (plan §5.2)
// ---------------------------------------------------------------------------

func TestProgressFileIsCollected(t *testing.T) {
	b := newBundle(t)
	prog := b.install("progress", `#!/bin/sh
write() {
  printf '%s' "$1" > "$MIG_WORK_DIR/.p.tmp"
  mv "$MIG_WORK_DIR/.p.tmp" "$MIG_PROGRESS_FILE"
}
write '{"percent":10,"phase":"Deploy"}'
sleep 0.3
write '{"percent":60,"phase":"Imaging"}'
sleep 0.3
write '{"percent":100,"phase":"Converting","message":"done"}'
sleep 0.3
`)
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil || res.Status != StatusDone {
		t.Fatalf("res %+v err %v", res, err)
	}
	if res.ProgressCount < 3 {
		t.Fatalf("%d progress updates, want at least 3", res.ProgressCount)
	}
	if res.Progress == nil || res.Progress.Percent != 100 || res.Progress.Phase != "Converting" {
		t.Fatalf("latest progress %+v", res.Progress)
	}
	if res.Progress.Message != "done" {
		t.Fatalf("progress %+v", res.Progress)
	}
}

// Whatever the program writes last must be collected, even if it writes it
// immediately before exiting.
func TestTheFinalProgressIsNotLost(t *testing.T) {
	b := newBundle(t)
	prog := b.install("late", `#!/bin/sh
printf '%s' '{"percent":100,"phase":"Converting"}' > "$MIG_WORK_DIR/.p"
mv "$MIG_WORK_DIR/.p" "$MIG_PROGRESS_FILE"
`)
	res, err := b.runner(Options{ProgressInterval: 10 * time.Second}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Progress == nil || res.Progress.Percent != 100 {
		t.Fatalf("the last progress written before exit was lost: %+v", res.Progress)
	}
}

func TestProgressNDJSONOnStdoutIsCollectedAndStillLogged(t *testing.T) {
	b := newBundle(t)
	prog := b.install("ndjson", `#!/bin/sh
echo '{"percent":5,"stage":"Deploy"}'
echo 'ordinary output line'
echo '{"percent":95,"stage":"Converting"}'
`)
	res, err := b.runner(Options{ProgressMode: "stdout"}).Run(context.Background(), prog, b.request(1001))
	if err != nil || res.Status != StatusDone {
		t.Fatalf("res %+v err %v", res, err)
	}
	if res.ProgressCount != 2 {
		t.Fatalf("%d progress updates, want 2", res.ProgressCount)
	}
	if res.Progress == nil || res.Progress.Percent != 95 || res.Progress.Phase != "Converting" {
		t.Fatalf("latest %+v", res.Progress)
	}
	out := b.read(1001, FileStdout)
	if !strings.Contains(out, "ordinary output line") || !strings.Contains(out, `{"percent":5`) {
		t.Fatalf("stdout.log must keep everything the program printed:\n%s", out)
	}
}

func TestProgressBothModesTogether(t *testing.T) {
	b := newBundle(t)
	prog := b.install("both", `#!/bin/sh
echo '{"percent":20,"phase":"stdout"}'
printf '%s' '{"percent":40,"phase":"file"}' > "$MIG_WORK_DIR/.p"
mv "$MIG_WORK_DIR/.p" "$MIG_PROGRESS_FILE"
sleep 0.3
`)
	res, err := b.runner(Options{ProgressMode: "both"}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.ProgressCount < 2 {
		t.Fatalf("%d updates, want both sources counted", res.ProgressCount)
	}
}

// ---------------------------------------------------------------------------
// the failure verdicts (plan §5.3)
// ---------------------------------------------------------------------------

func TestExitZeroWithFailedResultIsAFailure(t *testing.T) {
	b := newBundle(t)
	prog := b.install("saysfailed", `#!/bin/sh
printf '%s' '{"status":"failed","reason":"disk_full","message":"no space on /mnt"}' > "$MIG_RESULT_FILE"
exit 0
`)
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusFailed || res.Reason != ReasonProgramFailed {
		t.Fatalf("res %+v", res)
	}
	if res.ExitCode != 0 {
		t.Fatalf("exit code %d", res.ExitCode)
	}
	if !strings.Contains(res.Detail, "disk_full") {
		t.Fatalf("detail %q", res.Detail)
	}
}

func TestExitZeroWithASuccessfulResultIsDone(t *testing.T) {
	b := newBundle(t)
	prog := b.install("saysok", `#!/bin/sh
printf '%s' '{"status":"ok","message":"migrated"}' > "$MIG_RESULT_FILE"
`)
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone || res.Reason != "" {
		t.Fatalf("res %+v", res)
	}
	if !res.Result.Read {
		t.Fatal("result.json was not read")
	}
}

func TestNonZeroExitIsAFailure(t *testing.T) {
	b := newBundle(t)
	prog := b.install("bad", "#!/bin/sh\nexit 3\n")
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusFailed || res.Reason != ReasonExitStatus || res.ExitCode != 3 {
		t.Fatalf("res %+v", res)
	}
}

// A program that exits non-zero *and* says why must report what it said.
//
// Reported by rest-api and the docs session on 2026-09-29: a recovery failed
// with a precise sentence on stdout and the command row upstream carried no
// reason at all. The exit code alone sends a person to the VM to find out what
// the program already told us.
func TestANonZeroExitKeepsTheProgramsOwnReason(t *testing.T) {
	b := newBundle(t)
	prog := b.install("saidwhy", `#!/bin/sh
printf '%s\n' '{"event":"command","type":"recovery","status":"ERROR","message":"recovery target overlaps mounted filesystem: /"}'
exit 1
`)
	// The same two rules the shipped agent.conf carries: the vendor marks an
	// engine failure with type=failed and a command-level error with
	// status=ERROR, and this line is the second kind.
	// `stdout` because that is where the vendor writes, and the failure tee
	// only exists in that mode (run.go).
	opts := Options{ProgressMode: "stdout", FailureWhen: &LineSelector{
		Rules: []LineRule{{Key: "type", Value: "failed"}, {Key: "status", Value: "ERROR"}},
	}}
	res, err := b.runner(opts).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusFailed || res.Reason != ReasonExitStatus {
		t.Fatalf("res %+v", res)
	}
	// The reason code stays exit_status - rest-api branches on it - but the
	// detail has to carry the sentence, and the exit code with it.
	if !strings.Contains(res.Detail, "overlaps mounted filesystem") {
		t.Fatalf("detail lost the program's reason: %q", res.Detail)
	}
	if !strings.Contains(res.Detail, "exit status 1") {
		t.Fatalf("detail dropped the exit code: %q", res.Detail)
	}
}

// A program that exits non-zero and says nothing still reports the exit code.
func TestANonZeroExitWithNoMessageStillReportsTheCode(t *testing.T) {
	b := newBundle(t)
	prog := b.install("silent", "#!/bin/sh\nexit 4\n")
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Detail != "exit status 4" {
		t.Fatalf("detail %q", res.Detail)
	}
}

func TestDeathBySignalIsAFailure(t *testing.T) {
	b := newBundle(t)
	prog := b.install("suicide", "#!/bin/sh\nkill -9 $$\nsleep 5\n")
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusFailed || res.Reason != ReasonSignal {
		t.Fatalf("res %+v", res)
	}
	if res.Signal == "" {
		t.Fatalf("no signal recorded: %+v", res)
	}
}

func TestProgressWatchdogKillsAStalledProgram(t *testing.T) {
	b := newBundle(t)
	prog := b.install("stalls", `#!/bin/sh
printf '%s' '{"percent":10}' > "$MIG_PROGRESS_FILE"
echo started > "$MIG_WORK_DIR/started"
sleep 120
`)
	rec := newRecorder(t)
	start := time.Now()
	res, err := b.runner(Options{
		StallTimeout: 500 * time.Millisecond, KillGrace: 200 * time.Millisecond, Log: rec.logf,
	}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusFailed || res.Reason != ReasonProgressStall {
		t.Fatalf("res %+v\n%s", res, rec.text())
	}
	if elapsed := time.Since(start); elapsed > 60*time.Second {
		t.Fatalf("the watchdog took %v", elapsed)
	}
}

func TestWatchdogIsOffByDefault(t *testing.T) {
	b := newBundle(t)
	prog := b.install("quiet", "#!/bin/sh\nsleep 1\n")
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("a program that reports no progress must not be killed by default: %+v", res)
	}
}

func TestWatchdogIsSatisfiedByProgress(t *testing.T) {
	b := newBundle(t)
	prog := b.install("ticks", `#!/bin/sh
i=0
while [ $i -lt 8 ]; do
  printf '{"percent":%s}' "$i" > "$MIG_WORK_DIR/.p"
  mv "$MIG_WORK_DIR/.p" "$MIG_PROGRESS_FILE"
  i=$((i + 1))
  sleep 0.15
done
`)
	res, err := b.runner(Options{
		ProgressInterval: 50 * time.Millisecond, StallTimeout: 800 * time.Millisecond,
	}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("a program that keeps reporting was killed: %+v", res)
	}
}

// ---------------------------------------------------------------------------
// pre-exec validation refuses to start (plan §5.1)
// ---------------------------------------------------------------------------

func TestRunRefusesAnUnverifiedProgram(t *testing.T) {
	b := newBundle(t)
	prog := b.install("tampered", "#!/bin/sh\nexit 0\n")
	if err := os.WriteFile(prog.Path, []byte("#!/bin/sh\necho changed > \"$MIG_WORK_DIR/ran\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err == nil {
		t.Fatal("a program whose hash changed was started")
	}
	if res.Status != StatusFailed || res.Reason != ReasonHashMismatch {
		t.Fatalf("res %+v", res)
	}
	if _, serr := os.Stat(filepath.Join(b.work, "1001", "ran")); !os.IsNotExist(serr) {
		t.Fatal("the program ran although verification failed")
	}
}

// ---------------------------------------------------------------------------
// reboot_expected and the restored mount point (plan §5, §5.5)
// ---------------------------------------------------------------------------

func TestRebootExpectedFromResultAndFromRequest(t *testing.T) {
	b := newBundle(t)
	prog := b.install("reboot", `#!/bin/sh
printf '%s' '{"status":"ok","reboot_expected":true,"restored_mounts":["/mnt/restore"]}' > "$MIG_RESULT_FILE"
`)
	res, err := b.runner(Options{}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if !res.RebootExpected {
		t.Fatalf("the program's reboot_expected was ignored: %+v", res)
	}
	if len(res.MountPoints) != 1 || res.MountPoints[0] != "/mnt/restore" {
		t.Fatalf("mount points %v", res.MountPoints)
	}
	if res.Status != StatusDone {
		t.Fatalf("res %+v", res)
	}

	plain := b.install("plain", "#!/bin/sh\nexit 0\n")
	req := b.request(1002)
	req.RebootExpected = true
	res2, err := b.runner(Options{}).Run(context.Background(), plain, req)
	if err != nil {
		t.Fatal(err)
	}
	if !res2.RebootExpected {
		t.Fatalf("the payload's reboot_expected was lost: %+v", res2)
	}
	var meta map[string]interface{}
	if err := json.Unmarshal([]byte(b.read(1002, FileMeta)), &meta); err != nil {
		t.Fatal(err)
	}
	if meta["reboot_expected"] != true {
		t.Fatalf("meta.json %v", meta)
	}
}

func TestAStaleResultFileIsNotReused(t *testing.T) {
	b := newBundle(t)
	req := b.request(1001)
	if err := os.MkdirAll(req.WorkDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(req.WorkDir, FileResult), []byte(`{"status":"failed"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	prog := b.install("ok", "#!/bin/sh\nexit 0\n")
	res, err := b.runner(Options{}).Run(context.Background(), prog, req)
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("the previous attempt's result.json decided this run: %+v", res)
	}
}

func TestUnreadableResultJSONIsNotAFailureByItself(t *testing.T) {
	b := newBundle(t)
	prog := b.install("garbage", "#!/bin/sh\nprintf 'not json' > \"$MIG_RESULT_FILE\"\n")
	rec := newRecorder(t)
	res, err := b.runner(Options{Log: rec.logf}).Run(context.Background(), prog, b.request(1001))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("res %+v", res)
	}
	if !strings.Contains(rec.text(), "not readable JSON") {
		t.Fatalf("the unreadable result was not reported:\n%s", rec.text())
	}
}

// ZConLinuxCloudAgent prints {"status":"FAILED"} and then exits 0 (measured
// 2026-09-22). Believing the exit code records a backup that never happened
// as a success, and the first person to find out is whoever tries to restore
// from it.
func TestAProgramThatAnnouncesFailureAndExitsZeroIsAFailure(t *testing.T) {
	b := newBundle(t)
	prog := b.install("vendorish", `#!/bin/sh
echo '{"event":"job_status","status":"PROCESSING","percent":40}'
echo '{"event":"job_status","status":"FAILED","percent":0,"message":"Pre-count result: 0 files"}'
exit 0
`)
	r := b.runner(Options{
		ProgressMode: "stdout",
		FailureWhen:  &LineSelector{Key: "status", Values: []string{"FAILED", "ERROR"}},
	})
	res, err := r.Run(context.Background(), prog, b.request(7))
	if err != nil {
		t.Fatal(err)
	}

	if res.Status != StatusFailed {
		t.Fatalf("status %q - the program said FAILED", res.Status)
	}
	if res.Reason != ReasonProgramFailed {
		t.Fatalf("reason %q", res.Reason)
	}
	if res.Detail != "Pre-count result: 0 files" {
		t.Fatalf("detail %q - the program's own words are what an operator needs", res.Detail)
	}
}

// Without the configuration nothing changes: a program that exits 0 is done.
func TestWithoutTheFailureRuleExitZeroIsStillSuccess(t *testing.T) {
	b := newBundle(t)
	prog := b.install("quiet", `#!/bin/sh
echo '{"event":"job_status","status":"FAILED","percent":0,"message":"whatever"}'
exit 0
`)
	r := b.runner(Options{ProgressMode: "stdout"})
	res, err := r.Run(context.Background(), prog, b.request(8))
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != StatusDone {
		t.Fatalf("status %q", res.Status)
	}
}
