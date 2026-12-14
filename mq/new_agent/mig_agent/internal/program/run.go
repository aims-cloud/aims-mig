package program

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"mig-agent/internal/fileutil"
)

// Status values of a finished run.
const (
	StatusDone      = "done"
	StatusFailed    = "failed"
	StatusCancelled = "cancelled"
)

// Env variable names injected into every program (plan §5.1).
const (
	EnvVMID             = "MIG_VM_ID"
	EnvCommandID        = "MIG_COMMAND_ID"
	EnvRequest          = "MIG_REQUEST"
	EnvWorkDir          = "MIG_WORK_DIR"
	EnvProgressFile     = "MIG_PROGRESS_FILE"
	EnvResultFile       = "MIG_RESULT_FILE"
	EnvProgressInterval = "MIG_PROGRESS_INTERVAL_SEC"
	EnvReportURL        = "MIG_REPORT_URL"
)

// File names inside work/<command_id>/.
const (
	FileStdout   = "stdout.log"
	FileStderr   = "stderr.log"
	FileProgress = "progress.json"
	FileResult   = "result.json"
	FileMeta     = "meta.json"
)

// drainTimeout is how long the agent waits for stdout to close **after** the
// program itself has exited. The two are waited for separately on purpose
// (the one lesson kept from the v1 client): a program that leaves a
// descendant holding the pipe would otherwise block the agent for ever.
const drainTimeout = 5 * time.Second

// Program is one entry of programs.conf: which executable a command kind runs.
type Program struct {
	Kind string
	Name string // as written in programs.conf, relative to bin/portable/
	Path string // resolved absolute path
	// FixedArgs come from programs.conf and are placed before the payload
	// arguments. The payload's own arguments are never split or rewritten.
	FixedArgs []string
}

// Request is one command to run.
type Request struct {
	CommandID      int64
	Seq            int64
	Kind           string
	Request        string // the mig request id from the envelope
	VMID           string
	Args           []string // payload arguments, verbatim
	WorkDir        string
	RebootExpected bool // from the command payload

	// OnStdoutText receives stdout lines that are **not** progress documents.
	//
	// The vendor changes format between modes (2026-10-06): `backup` and
	// `recovery` print NDJSON while `recoveryready` and `setupbootdisk` print
	// plain text, and that text carries the only progress those modes give.
	// Without this they were dropped - 152 lines of one run never surfaced.
	OnStdoutText func(string)
	// OnStderr receives every line the program wrote to stderr, as printed.
	//
	// **stderr was going nowhere before this** (2026-10-06): the tee was nil,
	// so it landed in work/<id>/stderr.log on the VM and only its byte count
	// was reported. A program that writes its reason to stderr and dies left
	// `exit status N` on the screen and nothing else.
	OnStderr func(string)
	// OnProgress receives every distinct progress report as it arrives (V6).
	// It must not block: the caller forwards it to the reporter, which only
	// keeps the latest one per command.
	OnProgress func(Progress)
	// OnSourceRead receives, on each progress tick, how many bytes this
	// command's **process group** has read from the source so far
	// (SourceReader). It is the numerator of "read 9.8 / 16.3 GB": the
	// vendor's percentage is too sparse to watch and the keepalive carries no
	// value on purpose.
	//
	// **The total never decreases within one run**, and it is not called at
	// all when nothing could be read - a caller that cannot tell must report
	// nothing rather than report no progress.
	OnSourceRead func(bytes int64)
}

// Result is what the run produced.
type Result struct {
	Status string // done | failed | cancelled
	Reason string // machine readable, "" when done
	Detail string
	// ReportedFailure is what the program itself said went wrong, when it
	// announced a failure in its output rather than in its exit code.
	ReportedFailure string
	ExitCode        int
	Signal          string
	Cancelled       bool
	RebootExpected  bool
	StartedAt       time.Time
	FinishedAt      time.Time
	PID             int
	WorkDir         string
	Progress        *Progress
	ProgressCount   int
	Result          ResultDoc
	StdoutBytes     int64
	StderrBytes     int64
	// MountPoints are the restored filesystems the program reported; the
	// caller wipes their state/ (plan §5.5 layer 1).
	MountPoints []string
}

// Logf is the logger subset this package needs.
type Logf func(format string, args ...interface{})

// Options configure a Runner.
type Options struct {
	Verifier *Verifier

	// ProgressInterval is how often $MIG_PROGRESS_FILE is read (agent.conf
	// progress_interval_sec).
	ProgressInterval time.Duration
	// ProgressMode is file | stdout | both (agent.conf progress_mode).
	ProgressMode string
	// ProgressSelector keeps the stdout mode from reading a program's log
	// lines as progress (agent.conf progress_event_key/values).
	ProgressSelector *LineSelector
	// FailureTextSeverities recognises a **plain-text** line that announces
	// failure, by its severity tag. Defaults to {"ERROR"} when nil - see
	// NDJSONTee.textFailure for the measurement that chose the tag, and for
	// why a substring would fail every successful run of the two kinds this
	// is for. Set to an empty (non-nil) slice to switch it off.
	FailureTextSeverities []string

	// FailureWhen recognises a program that announces its own failure and
	// then exits 0 (agent.conf program_failure_key/values).
	FailureWhen *LineSelector
	// DirectReport injects MIG_REPORT_URL, i.e. lets the program report
	// progress itself (progress_source = program|both, decision D-C).
	DirectReport bool
	ReportURL    string

	// StallTimeout is the progress watchdog (plan §5.3: off by default).
	StallTimeout time.Duration
	// KillGrace is the delay between SIGTERM and SIGKILL (plan §5.3: 10 s).
	KillGrace time.Duration

	LogMaxBytes int64
	LogKeep     int

	Log Logf
	Now func() time.Time
}

// Runner executes portable programs. One Runner may be reused; commands are
// serial (decision D-G) so it holds no per-run state.
type Runner struct {
	opts Options
}

// NewRunner builds a Runner, filling in the defaults.
func NewRunner(opts Options) *Runner {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Log == nil {
		opts.Log = func(string, ...interface{}) {}
	}
	if opts.ProgressInterval <= 0 {
		opts.ProgressInterval = time.Second
	}
	if opts.ProgressMode == "" {
		opts.ProgressMode = "file"
	}
	if opts.KillGrace <= 0 {
		opts.KillGrace = 10 * time.Second
	}
	if opts.LogMaxBytes <= 0 {
		opts.LogMaxBytes = 64 << 20
	}
	if opts.LogKeep <= 0 {
		opts.LogKeep = 2
	}
	return &Runner{opts: opts}
}

// Run executes one program and waits for it.
//
// The shape of this function is the contract of plan §5.1-§5.3:
//
//	verify -> work dir -> execve (no shell, new process group) -> watch
//	       -> verdict -> meta.json
//
// It returns an error only for things that happened before the program
// started; once it has run, the outcome is in Result.
func (r *Runner) Run(ctx context.Context, prog Program, req Request) (Result, error) {
	res := Result{Status: StatusFailed, WorkDir: req.WorkDir, RebootExpected: req.RebootExpected}

	if err := r.opts.Verifier.Check(prog.Path); err != nil {
		res.Reason, res.Detail = reasonOf(err), err.Error()
		return res, err
	}
	if err := fileutil.EnsureDir(req.WorkDir, fileutil.DirMode); err != nil {
		res.Reason, res.Detail = ReasonWorkDirFailed, err.Error()
		return res, err
	}

	progressFile := filepath.Join(req.WorkDir, FileProgress)
	resultFile := filepath.Join(req.WorkDir, FileResult)
	// A redelivery must not inherit the previous attempt's verdict.
	_ = os.Remove(resultFile)

	args := append(append([]string{}, prog.FixedArgs...), req.Args...)
	env := r.env(prog, req, progressFile, resultFile)

	// exec.Command, never "sh -c": the arguments arrive at the program
	// exactly as the payload carried them - empty strings, spaces, ";" and
	// "$(...)" included, because nothing ever interprets them (plan §1).
	cmd := exec.Command(prog.Path, args...)
	cmd.Dir = req.WorkDir
	cmd.Env = env
	cmd.Stdin = nil
	setProcessGroup(cmd)

	stdout, err := NewRotatingWriter(filepath.Join(req.WorkDir, FileStdout), r.opts.LogMaxBytes, r.opts.LogKeep, fileutil.LogMode)
	if err != nil {
		res.Reason, res.Detail = ReasonWorkDirFailed, err.Error()
		return res, err
	}
	defer stdout.Close()
	stderr, err := NewRotatingWriter(filepath.Join(req.WorkDir, FileStderr), r.opts.LogMaxBytes, r.opts.LogKeep, fileutil.LogMode)
	if err != nil {
		res.Reason, res.Detail = ReasonWorkDirFailed, err.Error()
		return res, err
	}
	defer stderr.Close()

	store := &Store{OnSet: req.OnProgress}
	var tee *NDJSONTee
	if r.opts.ProgressMode == "stdout" || r.opts.ProgressMode == "both" {
		tee = NewNDJSONTee(store, r.opts.Now).
			Select(r.opts.ProgressSelector).
			FailWhen(r.opts.FailureWhen).
			FailTextSeverities(r.failureTextSeverities()).
			OnText(req.OnStdoutText)
	}

	// The pipes are real *os.File ends, so os/exec hands them to the child
	// directly and cmd.Wait() returns when the **program** exits rather than
	// when the last descendant closes the pipe.
	outR, outW, err := os.Pipe()
	if err != nil {
		res.Reason, res.Detail = ReasonSpawnFailed, err.Error()
		return res, err
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		outR.Close()
		outW.Close()
		res.Reason, res.Detail = ReasonSpawnFailed, err.Error()
		return res, err
	}
	cmd.Stdout, cmd.Stderr = outW, errW

	started := r.opts.Now()
	res.StartedAt = started
	meta := metaDoc{
		CommandID: req.CommandID, Seq: req.Seq, Kind: req.Kind, RequestID: req.Request,
		VMID: req.VMID, Program: prog.Path, ProgramName: prog.Name,
		Argv: append([]string{prog.Path}, args...), EnvKeys: envKeys(env),
		WorkDir: req.WorkDir, StartedAt: started.UTC().Format(time.RFC3339Nano),
		RebootExpected: req.RebootExpected, Status: "running",
	}
	r.writeMeta(req.WorkDir, meta)

	if err := cmd.Start(); err != nil {
		outR.Close()
		outW.Close()
		errR.Close()
		errW.Close()
		res.Reason, res.Detail = ReasonSpawnFailed, err.Error()
		meta.Status, meta.FinishedAt = StatusFailed, r.opts.Now().UTC().Format(time.RFC3339Nano)
		meta.Reason = res.Reason
		r.writeMeta(req.WorkDir, meta)
		return res, err
	}
	// The parent must let go of the write ends or the reads below never end.
	outW.Close()
	errW.Close()

	pid := cmd.Process.Pid
	res.PID = pid
	meta.PID = pid
	r.writeMeta(req.WorkDir, meta)
	r.opts.Log("command %d: started %s (pid %d, pgid %d) in %s with %d argument(s)",
		req.CommandID, prog.Path, pid, pid, req.WorkDir, len(args))

	var drain sync.WaitGroup
	drain.Add(2)
	go func() {
		defer drain.Done()
		copyOut(outR, stdout, tee)
	}()
	var errTee *LineTee
	if req.OnStderr != nil {
		errTee = NewLineTee(req.OnStderr, 0)
	}
	go func() {
		defer drain.Done()
		copyErr(errR, stderr, errTee)
	}()

	watch := r.watch(ctx, pid, progressFile, store, started, req.CommandID, req.OnSourceRead)
	waitErr := cmd.Wait()
	stalled, cancelled := watch.stop()

	// Wait for the output to close separately from the exit (see drainTimeout).
	if !waitFor(&drain, drainTimeout) {
		r.opts.Log("command %d: the program exited but something still holds its output open after %s; "+
			"killing the process group", req.CommandID, drainTimeout)
		_ = signalGroup(pid, true)
		outR.Close()
		errR.Close()
		waitFor(&drain, drainTimeout)
	}
	if tee != nil {
		tee.Flush()
	}
	finished := r.opts.Now()
	res.FinishedAt = finished
	res.StdoutBytes, res.StderrBytes = stdout.Written(), stderr.Written()
	res.ProgressCount = store.Updates()
	if p, ok := store.Latest(); ok {
		res.Progress = &p
	}

	code, signal := exitStatus(waitErr)
	res.ExitCode, res.Signal = code, signal

	doc, derr := ReadResult(resultFile)
	res.Result = doc
	if derr != nil {
		r.opts.Log("command %d: %s is not readable JSON: %v", req.CommandID, resultFile, derr)
	}
	if doc.RebootExpected() {
		res.RebootExpected = true
	}
	res.MountPoints = doc.MountPoints()
	res.ReportedFailure = tee.ReportedFailure()

	r.verdict(ctx, &res, doc, signal, code, stalled, cancelled)

	meta.Status, meta.Reason, meta.Detail = res.Status, res.Reason, res.Detail
	meta.ExitCode, meta.Signal = code, signal
	meta.FinishedAt = finished.UTC().Format(time.RFC3339Nano)
	meta.DurationMS = finished.Sub(started).Milliseconds()
	meta.RebootExpected = res.RebootExpected
	meta.StdoutBytes, meta.StderrBytes = res.StdoutBytes, res.StderrBytes
	meta.ProgressUpdates = res.ProgressCount
	r.writeMeta(req.WorkDir, meta)

	r.opts.Log("command %d: %s finished: status=%s exit=%d%s%s after %s (%d progress update(s), "+
		"stdout %d B, stderr %d B)", req.CommandID, prog.Name, res.Status, code,
		signalSuffix(signal), reasonSuffix(res.Reason), finished.Sub(started).Round(time.Millisecond),
		res.ProgressCount, res.StdoutBytes, res.StderrBytes)
	return res, nil
}

// verdict applies plan §5.3, in that order.
func (r *Runner) verdict(ctx context.Context, res *Result, doc ResultDoc, signal string, code int, stalled, cancelled bool) {
	switch {
	case cancelled || ctx.Err() != nil:
		// The agent asked for this: not a failure of the program, and the
		// caller must not record or acknowledge the command (handler
		// contract).
		res.Status, res.Cancelled = StatusCancelled, true
		res.Reason = ReasonCancelled
		res.Detail = "the agent is shutting down; the process group was terminated"
	case stalled:
		res.Status, res.Reason = StatusFailed, ReasonProgressStall
		res.Detail = fmt.Sprintf("no progress for %s (watchdog)", r.opts.StallTimeout)
	case signal != "":
		res.Status, res.Reason = StatusFailed, ReasonSignal
		res.Detail = "killed by signal " + signal
	case code != 0:
		res.Status, res.Reason = StatusFailed, ReasonExitStatus
		// **The exit code is the least informative thing we know.** The program
		// usually says why on its own output, and that sentence is what a person
		// reading the failure report actually needs. Reporting only
		// "exit status 1" throws it away and sends them to the VM to find it.
		//
		// Measured 2026-09-29: a recovery failed with
		// `{"status":"ERROR","message":"recovery target overlaps mounted
		// filesystem: /"}` on stdout and exit 1, and the report carried
		// "exit status 1" with the reason left NULL in rest-api's command row.
		// The sentence that identified the defect was on the VM only.
		//
		// The reason code stays `exit_status` — that is what happened, and
		// rest-api branches on it. Only the detail gets the better text.
		res.Detail = fmt.Sprintf("exit status %d", code)
		if said := firstNonEmpty(res.ReportedFailure, resultDetail(doc)); said != "" {
			res.Detail = fmt.Sprintf("%s (exit status %d)", said, code)
		}
	default:
		if failed, detail := doc.Failed(); failed {
			res.Status, res.Reason = StatusFailed, ReasonProgramFailed
			res.Detail = detail
			return
		}
		// A program that said "FAILED" in its own output and then exited 0
		// is still a failure. Believing the exit code here would record a
		// backup that never happened as a success, and nobody would look
		// again until the restore.
		if said := res.ReportedFailure; said != "" {
			res.Status, res.Reason = StatusFailed, ReasonProgramFailed
			res.Detail = said
			return
		}
		res.Status, res.Reason, res.Detail = StatusDone, "", ""
	}
}

// sourceReadMinGap is the shortest interval between two source-read reports.
// It matches the reporter's send window: anything faster cannot arrive sooner.
const sourceReadMinGap = 5 * time.Second

// watcher is the goroutine that reads progress, enforces the watchdog and
// performs cancellation.
type watcher struct {
	done      chan struct{}
	finished  chan struct{}
	mu        sync.Mutex
	stalled   bool
	cancelled bool
}

func (w *watcher) stop() (stalled, cancelled bool) {
	close(w.done)
	<-w.finished
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.stalled, w.cancelled
}

// failureTextSeverities applies the default. **On by default, deliberately**:
// `install.sh upgrade` never rewrites agent.conf, so anything that lives only
// in the example file does not reach a machine that is already installed -
// which is how 10.77.0.53 ran for weeks without two command kinds it needed.
// A check that only works on fresh installs would not have caught the case
// that motivated it.
func (r *Runner) failureTextSeverities() []string {
	if r.opts.FailureTextSeverities == nil {
		return []string{"ERROR"}
	}
	return r.opts.FailureTextSeverities
}

func (r *Runner) watch(ctx context.Context, pid int, progressFile string, store *Store, started time.Time, commandID int64, onSourceRead func(int64)) *watcher {
	w := &watcher{done: make(chan struct{}), finished: make(chan struct{})}
	fileWatch := r.opts.ProgressMode == "file" || r.opts.ProgressMode == "both"
	fw := NewFileWatcher(progressFile, store)
	tick := time.NewTicker(r.opts.ProgressInterval)
	// The group is led by the program we started: setProcessGroup made its
	// pid the pgid, so this watches the vendor binary and everything it forks.
	var source *SourceReader
	if onSourceRead != nil {
		source = NewSourceReader(pid)
	}
	// **Not once per tick.** The tick is one second (progress_interval_sec)
	// and the reporter sends a batch every five, so a faster cadence cannot
	// reach rest-api any sooner - it would only add ~3,000 items to a
	// 50-minute imaging run and crowd a queue that is capped at 512 and
	// drops its oldest entries, which during a vendor flood are the vendor's
	// own lines. One per send window is the most that can do any good.
	var lastSourceAt time.Time
	var lastSourceValue int64
	// **Counted so that "it never arrived" can be told from "it was never
	// sent".** The agreed wire shape carries no `raw`, so the receiver writes
	// no history row for it and - until the column exists - has no way to
	// count what reached it. If its first count were 0 the cause would be
	// ambiguous, and an ambiguous zero is what sends two sessions looking in
	// the wrong half (rest-api raised this, 2026-10-16).
	var sourceSamples int

	go func() {
		defer close(w.finished)
		defer tick.Stop()
		lastChange := started
		for {
			select {
			case <-w.done:
				if fileWatch {
					fw.Poll(r.opts.Now()) // one last read: the program may have
					// written its final progress just before exiting
				}
				if source != nil {
					// One line per command, whichever way it went. "0 times"
					// is the useful half: it says the agent had nothing to
					// report, so a receiver seeing nothing is not broken.
					r.opts.Log("command %d: reported source-read %d time(s), last %d bytes",
						commandID, sourceSamples, lastSourceValue)
				}
				return
			case <-ctx.Done():
				w.mu.Lock()
				w.cancelled = true
				w.mu.Unlock()
				r.terminate(pid, commandID, "the agent is stopping")
				return
			case now := <-tick.C:
				if fileWatch && fw.Poll(now) {
					if p, ok := store.Latest(); ok {
						r.opts.Log("command %d: progress %.1f%% %s", commandID, p.Percent, p.Phase)
					}
				}
				if c := store.LastChange(); !c.IsZero() && c.After(lastChange) {
					lastChange = c
				}
				if source != nil {
					// **Sampled whether or not the vendor said anything.**
					// The whole point is the silent stretches: migration 77
					// sat on one `monit 1%` for fifty minutes while the
					// image grew past 7 GB (2026-10-16).
					if b := source.Read(); b > lastSourceValue &&
						now.Sub(lastSourceAt) >= sourceReadMinGap {
						lastSourceAt, lastSourceValue = now, b
						sourceSamples++
						if sourceSamples == 1 {
							r.opts.Log("command %d: reporting source-read bytes (first sample %d)",
								commandID, b)
						}
						onSourceRead(b)
					}
				}
				if r.opts.StallTimeout > 0 && now.Sub(lastChange) >= r.opts.StallTimeout {
					w.mu.Lock()
					w.stalled = true
					w.mu.Unlock()
					r.opts.Log("command %d: no progress for %s; the watchdog is killing the process group",
						commandID, r.opts.StallTimeout)
					r.terminate(pid, commandID, "progress watchdog")
					return
				}
			}
		}
	}()
	return w
}

// terminate is the cancellation sequence of plan §5.3:
// kill(-pgid, TERM) -> 10 s -> kill(-pgid, KILL). The whole group is
// signalled, which is why every program gets its own (setpgid).
func (r *Runner) terminate(pid int, commandID int64, why string) {
	r.opts.Log("command %d: terminating process group %d (%s): SIGTERM, then SIGKILL in %s",
		commandID, pid, why, r.opts.KillGrace)
	if err := signalGroup(pid, false); err != nil {
		r.opts.Log("command %d: SIGTERM to group %d failed: %v", commandID, pid, err)
	}
	deadline := time.Now().Add(r.opts.KillGrace)
	for time.Now().Before(deadline) {
		if !groupAlive(pid) {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	if groupAlive(pid) {
		r.opts.Log("command %d: process group %d ignored SIGTERM for %s; sending SIGKILL",
			commandID, pid, r.opts.KillGrace)
		if err := signalGroup(pid, true); err != nil {
			r.opts.Log("command %d: SIGKILL to group %d failed: %v", commandID, pid, err)
		}
	}
}

// env builds the child's environment: a minimal base plus the injected MIG_*
// variables (plan §5.1). The agent's own environment is **not** inherited -
// it may hold anything systemd or an operator put there, and a portable
// program has no business seeing it.
func (r *Runner) env(prog Program, req Request, progressFile, resultFile string) []string {
	env := []string{
		"PATH=/usr/sbin:/usr/bin:/sbin:/bin",
		"HOME=" + req.WorkDir,
		"PWD=" + req.WorkDir,
		"LANG=C",
		"LC_ALL=C",
		EnvVMID + "=" + req.VMID,
		EnvCommandID + "=" + strconv.FormatInt(req.CommandID, 10),
		EnvRequest + "=" + req.Request,
		EnvWorkDir + "=" + req.WorkDir,
		EnvProgressFile + "=" + progressFile,
		EnvResultFile + "=" + resultFile,
		EnvProgressInterval + "=" + strconv.Itoa(int(r.opts.ProgressInterval/time.Second)),
	}
	if r.opts.DirectReport && r.opts.ReportURL != "" {
		// Only in direct mode: a program that is not supposed to report must
		// not even know where to (decision D-C).
		env = append(env, EnvReportURL+"="+r.opts.ReportURL)
	}
	return env
}

func envKeys(env []string) []string {
	keys := make([]string, 0, len(env))
	for _, e := range env {
		if i := strings.Index(e, "="); i > 0 {
			keys = append(keys, e[:i])
		}
	}
	sort.Strings(keys)
	return keys
}

// metaDoc is work/<command_id>/meta.json: what was run, with which arguments,
// which environment **keys** (never values - one of them could be a token in
// a later increment), and how it ended.
type metaDoc struct {
	CommandID       int64    `json:"command_id"`
	Seq             int64    `json:"seq"`
	Kind            string   `json:"kind"`
	RequestID       string   `json:"request,omitempty"`
	VMID            string   `json:"vm_id,omitempty"`
	Program         string   `json:"program"`
	ProgramName     string   `json:"program_name"`
	Argv            []string `json:"argv"`
	EnvKeys         []string `json:"env_keys"`
	WorkDir         string   `json:"work_dir"`
	PID             int      `json:"pid,omitempty"`
	StartedAt       string   `json:"started_at"`
	FinishedAt      string   `json:"finished_at,omitempty"`
	DurationMS      int64    `json:"duration_ms,omitempty"`
	Status          string   `json:"status"`
	Reason          string   `json:"reason,omitempty"`
	Detail          string   `json:"detail,omitempty"`
	ExitCode        int      `json:"exit_code"`
	Signal          string   `json:"signal,omitempty"`
	RebootExpected  bool     `json:"reboot_expected"`
	StdoutBytes     int64    `json:"stdout_bytes,omitempty"`
	StderrBytes     int64    `json:"stderr_bytes,omitempty"`
	ProgressUpdates int      `json:"progress_updates,omitempty"`
}

func (r *Runner) writeMeta(dir string, doc metaDoc) {
	if err := fileutil.WriteJSON(filepath.Join(dir, FileMeta), doc, fileutil.FileMode); err != nil {
		r.opts.Log("command %d: cannot write %s: %v", doc.CommandID, filepath.Join(dir, FileMeta), err)
	}
}

// copyErr is copyOut for stderr: the file always gets the bytes, and the tee
// (when there is one) gets them split into lines.
func copyErr(src *os.File, dst io.Writer, tee *LineTee) {
	defer src.Close()
	defer tee.Close()
	buf := make([]byte, 32*1024)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				dst = io.Discard
			}
			tee.Feed(buf[:n])
		}
		if err != nil {
			return
		}
	}
}

func copyOut(src *os.File, dst io.Writer, tee *NDJSONTee) {
	defer src.Close()
	buf := make([]byte, 32*1024)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				// The log file is full or gone; keep draining so the program
				// does not block on a full pipe.
				dst = io.Discard
			}
			if tee != nil {
				tee.Feed(buf[:n])
			}
		}
		if err != nil {
			return
		}
	}
}

func waitFor(wg *sync.WaitGroup, d time.Duration) bool {
	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	select {
	case <-done:
		return true
	case <-time.After(d):
		return false
	}
}

func reasonOf(err error) string {
	var ve *VerifyError
	if errors.As(err, &ve) {
		return ve.Reason
	}
	return ReasonSpawnFailed
}

func signalSuffix(sig string) string {
	if sig == "" {
		return ""
	}
	return " signal=" + sig
}

func reasonSuffix(reason string) string {
	if reason == "" {
		return ""
	}
	return " reason=" + reason
}

// MarshalProgress renders the latest progress for a log line (V6 will send
// this document instead).
func MarshalProgress(p *Progress) string {
	if p == nil {
		return "none"
	}
	if len(p.Raw) > 0 {
		return string(p.Raw)
	}
	b, _ := json.Marshal(p)
	return string(b)
}

// firstNonEmpty returns the first argument that is not blank.
func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

// resultDetail is the program's own explanation from result.json, "" when it
// did not write one or did not call itself failed.
func resultDetail(doc ResultDoc) string {
	if failed, detail := doc.Failed(); failed {
		return detail
	}
	return ""
}
