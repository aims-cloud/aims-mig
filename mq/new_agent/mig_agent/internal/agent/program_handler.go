package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"mig-agent/internal/fileutil"
	"mig-agent/internal/identity"
	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/program"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// ProgramHandler is increment V5: one command kind, one portable program.
//
// The three things it owns beyond starting a process:
//
//   - state/jobs/<command_id>.json is written **before** the program starts,
//     so that a command whose reboot is expected comes back as done rather
//     than interrupted (plan §5 and §2 "재시작 복구");
//   - a cancelled run is reported as such and nothing is journalled, because
//     the handler contract says a handler that returns while ctx is cancelled
//     leaves the command unprocessed;
//   - a restored mount point reported by the program triggers layer 1 of the
//     identity defence (plan §5.5) before that disk can boot.
type ProgramHandler struct {
	Program program.Program
	Runner  *program.Runner
	Layout  state.Layout
	Log     *logging.Logger
	VMID    func() string
	// AgentRoot is the install root to wipe inside a restored mount point.
	AgentRoot string
	Now       func() time.Time

	// Report is V6: started before the program runs, progress while it runs
	// (progress_source = agent|both) and done/failed when it is over. The
	// agent owns those four whatever the progress mode, because a program
	// that dies cannot report its own death (plan §5.2).
	Report report.Sink
	// MountPointMax overrides the length the vendor truncates at. -1 turns
	// the check off entirely; 0 means "use the default".
	MountPointMax int

	// ForwardProgress is false when the program reports progress itself
	// (progress_source = program).
	ForwardProgress bool
	// ForwardStderr sends each stderr line as a progress item with
	// stream="stderr". Off leaves stderr in work/<id>/stderr.log only,
	// which is where it went before b16.
	ForwardStderr bool
	// ForwardStdoutText sends stdout lines that are not progress documents.
	// Off drops them, which is what every build before b18 did.
	ForwardStdoutText bool
	// UploadOutput sends each finished command's stdout.log and stderr.log to
	// the record layer (§5.3). Off leaves them on the VM only.
	UploadOutput bool
	// OutputMaxBytes caps one uploaded file. 0 uses the default.
	OutputMaxBytes int64
}

// payloadDoc is the part of a command payload this increment understands.
//
// **Provisional**: rest-api has not fixed the payload shape yet (contract v3
// §2 says payload is passed through byte for byte and MQ_COMMAND_API.md is
// rest-api's to define). Only "args"/"argv" and "reboot_expected" are read;
// everything else is handed to the program through its own channels.
type payloadDoc struct {
	Args           []string `json:"args"`
	Argv           []string `json:"argv"`
	RebootExpected *bool    `json:"reboot_expected"`
	Reboot         *bool    `json:"reboot"`
	// PostAction is what the **agent** must do once the program has
	// succeeded, as opposed to what the program does by itself. Only
	// "reboot" is understood. It exists for the recovery preparation steps:
	// `setupbootdisk` arms the next boot and then returns - somebody has to
	// actually restart the machine, and before 2026-09-30 that somebody was
	// a person.
	PostAction string `json:"post_action"`
	// RecoveryOption is the portable program's own way of saying the same
	// thing. See rebootFromRecoveryOption.
	RecoveryOption []struct {
		PostRecoveryAction string `json:"post_recovery_action"`
	} `json:"recovery_option"`
	// Recovery is the per-filesystem plan for a recovery. The agent reads
	// only the device out of it, and only to find the restored filesystem
	// when the program leaves no result.json - see restoredMountsFromPayload.
	Recovery []struct {
		MountPoint     string `json:"mount_point"`
		RecoveryDevice string `json:"recovery_device"`
	} `json:"recovery"`
}

// rebootFromRecoveryOption reads the reboot out of the portable spec itself.
//
// **The spec already says it and nobody was reading it.** A recovery carries
// `recovery_option[0].post_recovery_action` ∈ `none` · `reboot` · `shutdown`
// (vendor spec), and on `reboot` the program restarts the machine
// the moment it finishes. Neither of the two fields above is set by anyone:
// rest-api does not put `reboot_expected` in the envelope, and this vendor
// program writes no `result.json` at all. So the agent recorded
// `reboot_expected: false` for a command that was about to reboot the machine.
//
// Measured 2026-09-29 (migration 34): recovery finished 07:07:01.075, SIGTERM
// arrived 07:07:01.146, the machine came back at 07:07:03 — and the job record
// said `"reboot_expected": false`.
//
// Two things went wrong because of that. The agent sent no `/report/v1/ready`
// after coming back, so `migration_target.dtReadyAt` stayed NULL and rest-api
// never learned the VM was up again. And the honest outcome was luck: the
// program happened to exit before the reboot signal, so the command was
// recorded `done`. Had the signal come a moment earlier the same successful
// recovery would have been reported **interrupted** — a failure.
func rebootFromRecoveryOption(doc payloadDoc) bool {
	for _, opt := range doc.RecoveryOption {
		switch strings.ToLower(strings.TrimSpace(opt.PostRecoveryAction)) {
		case "reboot", "shutdown":
			// `shutdown` never comes back, so no ready report follows it. It
			// still belongs here: the command is not interrupted, it is done.
			return true
		}
	}
	return false
}

// parsePayload extracts the argument vector. A payload without arguments is
// normal - many commands need none.
func parsePayload(raw json.RawMessage) (args []string, rebootExpected bool, postAction string, err error) {
	text := strings.TrimSpace(string(raw))
	if text == "" || text == "null" {
		return nil, false, "", nil
	}
	var doc payloadDoc
	if err := json.Unmarshal([]byte(text), &doc); err != nil {
		return nil, false, "", fmt.Errorf("payload is not the expected object: %w", err)
	}
	postAction = strings.ToLower(strings.TrimSpace(doc.PostAction))
	args = doc.Args
	if args == nil {
		args = doc.Argv
	}
	switch {
	case doc.RebootExpected != nil:
		rebootExpected = *doc.RebootExpected
	case doc.Reboot != nil:
		rebootExpected = *doc.Reboot
	default:
		rebootExpected = rebootFromRecoveryOption(doc)
	}
	// An agent-driven reboot is still a reboot: the job record must say so,
	// or the restart sweep calls the command interrupted.
	if postAction == postActionReboot {
		rebootExpected = true
	}
	return args, rebootExpected, postAction, nil
}

// PayloadFilePlaceholder is what programs.conf writes where the program wants
// the path of the command's document:
//
//	backup.start   = zcon/ZConLinuxCloudAgent backup {payload_file}
//	recovery.start = zcon/ZConLinuxCloudAgent recovery {payload_file:/recoveryinfo_v2}
//
// The second form names **where the file must be written**. It exists because
// a program can demand a fixed path: ZConLinuxCloudAgent v7.1's recovery
// ignores the argument entirely and reads /recoveryinfo_v2 (measured
// 2026-09-22, PORTABLE_BACKUP_FACTS.md). Without it the agent would write a
// document the program never looks at, and the run would fail with "Not found
// recovery information file" - after the agent already reported it started.
//
// A program that takes plain arguments simply never mentions the placeholder.
const PayloadFilePlaceholder = "{payload_file}"

// payloadFilePrefix starts the form that names a destination.
const payloadFilePrefix = "{payload_file:"

// PayloadFileName is where the document lands inside the command's work
// directory. It stays after the command so an operator can see exactly what
// the program was given.
const PayloadFileName = "payload.json"

// payloadFileTarget answers whether a document is wanted and, when the
// configuration names one, where it has to go. An empty path means the
// command's work directory.
func payloadFileTarget(argv []string) (wanted bool, path string) {
	for _, a := range argv {
		if strings.Contains(a, PayloadFilePlaceholder) {
			wanted = true
		}
		if i := strings.Index(a, payloadFilePrefix); i >= 0 {
			rest := a[i+len(payloadFilePrefix):]
			if j := strings.Index(rest, "}"); j >= 0 {
				wanted = true
				if p := strings.TrimSpace(rest[:j]); p != "" {
					path = p
				}
			}
		}
	}
	return wanted, path
}

func substitutePayloadFile(argv []string, path string) []string {
	out := make([]string, len(argv))
	for i, a := range argv {
		a = strings.ReplaceAll(a, PayloadFilePlaceholder, path)
		for {
			start := strings.Index(a, payloadFilePrefix)
			if start < 0 {
				break
			}
			end := strings.Index(a[start:], "}")
			if end < 0 {
				break
			}
			a = a[:start] + path + a[start+end+1:]
		}
		out[i] = a
	}
	return out
}

// writePayloadFile writes the document the program is to read.
//
// What goes in the file: payload.spec when the payload has one, the whole
// payload otherwise. The agent does not edit it - the vendor parser tolerates
// keys it does not know but breaks on a known key of the wrong type, so
// anything the agent "helpfully" rewrote would be a new way to fail.
func writePayloadFile(workDir, target string, payload json.RawMessage) (string, error) {
	doc := payload
	if len(payload) > 0 {
		var envelope struct {
			Spec json.RawMessage `json:"spec"`
		}
		if err := json.Unmarshal(payload, &envelope); err == nil && len(envelope.Spec) > 0 {
			doc = envelope.Spec
		}
	}
	if len(doc) == 0 {
		doc = json.RawMessage("{}")
	}
	path := filepath.Join(workDir, PayloadFileName)
	dir := workDir
	if target != "" {
		// The program dictates the location; the agent still owns the mode.
		path, dir = target, filepath.Dir(target)
	}
	if err := fileutil.EnsureDir(dir, fileutil.DirMode); err != nil {
		return "", err
	}
	if err := fileutil.WriteFile(path, append(doc, '\n'), fileutil.FileMode); err != nil {
		return "", err
	}
	return path, nil
}

// Handle implements Handler.
// ReasonMountPointTooLong is reported when a command asks for a mount point
// the vendor program would silently truncate. rest-api uses the same name for
// the 400 it returns at the issuing side, so one search finds both locks.
const ReasonMountPointTooLong = "mount_point_too_long"

// mountPointMax is the length the vendor program truncates at. It is
// configurable so the rule can be lifted the day the vendor fixes it,
// without a new agent build (MIG_MOUNT_POINT_MAX, same name rest-api uses).
func (h *ProgramHandler) mountPointMax() int {
	if h.MountPointMax != 0 {
		return h.MountPointMax
	}
	return DefaultMountPointMax
}

func (h *ProgramHandler) Handle(ctx context.Context, msg mqclient.Message) Outcome {
	now := h.Now
	if now == nil {
		now = time.Now
	}
	args, rebootExpected, postAction, err := parsePayload(msg.Payload)
	if err != nil {
		h.Log.Errorf("command %d (%s): %v", msg.CommandID, msg.Kind, err)
		reportSink(h).Report(report.Failed(h.vmID(), report.Command{
			CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		}, program.ReasonBadPayload, err.Error(), now()))
		return Outcome{Status: state.OutcomeFailed, Reason: program.ReasonBadPayload, Detail: err.Error()}
	}

	// The vendor program shortens mount_point at 29 characters and then
	// backs up whatever that shorter path happens to be, reporting success
	// (mountpoint.go). Refusing here costs one command; letting it through
	// costs a backup nobody knows is wrong until a restore.
	if bad := checkMountPoints(msg.Payload, h.mountPointMax()); len(bad) > 0 {
		detail := mountPointDetail(bad, h.mountPointMax())
		h.Log.Errorf("command %d (%s) 거부: %s", msg.CommandID, msg.Kind, detail)
		reportSink(h).Report(report.Failed(h.vmID(), report.Command{
			CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		}, ReasonMountPointTooLong, detail, now()))
		return Outcome{Status: state.OutcomeFailed, Reason: ReasonMountPointTooLong, Detail: detail}
	}

	// Some programs take a document, not a flag list: ZConLinuxCloudAgent is
	// run as `backup backupinfo.json`. The agent writes that document itself
	// so the program's own file never has to exist on a golden image, and so
	// the bytes rest-api sent are the bytes the program reads
	// (PORTABLE_BACKUP_FACTS.md §1).
	// prog is a copy: the substituted path belongs to this command, and the
	// handler is shared by every command of this kind.
	prog := h.Program
	argv := append(append([]string{}, prog.FixedArgs...), args...)
	if wanted, target := payloadFileTarget(argv); wanted {
		path, werr := writePayloadFile(h.Layout.CommandDir(msg.CommandID), target, msg.Payload)
		if werr != nil {
			detail := "cannot write the payload document: " + werr.Error()
			h.Log.Errorf("command %d (%s): %s", msg.CommandID, msg.Kind, detail)
			reportSink(h).Report(report.Failed(h.vmID(), report.Command{
				CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
			}, program.ReasonBadPayload, detail, now()))
			return Outcome{Status: state.OutcomeFailed, Reason: program.ReasonBadPayload, Detail: detail}
		}
		argv = substitutePayloadFile(argv, path)
		// Both halves have to carry the substitution: the runner rebuilds
		// the command line from the program's fixed arguments plus these,
		// so substituting only the local copy would run the placeholder.
		prog.FixedArgs = substitutePayloadFile(prog.FixedArgs, path)
		args = argv[len(prog.FixedArgs):]
		h.Log.Infof("command %d: payload written to %s", msg.CommandID, path)
	}

	vmID := ""
	if h.VMID != nil {
		vmID = h.VMID()
	}
	sink := h.Report
	if sink == nil {
		sink = report.Nop()
	}
	// **This execution gets a name, and it gets it here.** Everything the
	// command reports from now on is reported as this run (report.NewKey), so
	// a redelivered command's second attempt is not folded into the first
	// attempt's reports. The name goes on the job record too, because the run
	// can outlive this process: an expected reboot means the restart sweep
	// reports the outcome, and it has to close *this* run rather than invent
	// one of its own.
	startedAt := now()
	run := state.NewRunID(startedAt, os.Getpid())
	cmd := report.Command{
		CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		Run: run,
	}
	workDir := h.Layout.CommandDir(msg.CommandID)
	job := state.Job{
		CommandID: msg.CommandID, Message: msg.ID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		Program: prog.Path, WorkDir: workDir, Status: state.JobRunning,
		RebootExpected: rebootExpected,
		Argv:           append([]string{prog.Path}, argv...),
		Run:            run,
		StartedAt:      startedAt.UTC().Format(time.RFC3339),
		// Which disk wrote this. The recovery preparation clones the running
		// root and the machine boots the copy, so without this the copy's
		// restart sweep mistakes this record for its own (state.RootUUID).
		RootUUID: state.RootUUID(),
	}
	// Written before the program starts: after an expected reboot this file
	// is the only thing left that knows the reboot was expected.
	if err := state.SaveJob(h.Layout.JobsDir(), job); err != nil {
		h.Log.Errorf("command %d: cannot write the job record in %s: %v",
			msg.CommandID, h.Layout.JobsDir(), err)
	}
	// Reported before the first instruction of the program runs: if the VM
	// dies one second later, rest-api still knows the command was taken.
	sink.Report(report.Started(vmID, cmd, now()))

	var onProgress func(program.Progress)
	if h.ForwardProgress {
		onProgress = func(p program.Progress) {
			// p.Raw is the vendor's line as printed; p.Percent/Phase/Message
			// are the corrected current value (program.Store carries a
			// missing field forward and clamps a rewind). Both go out: the
			// corrected trio drives "what is this job doing now", the raw
			// line is what the history is built from.
			// **`at` 은 벤더가 말한 시각이다.** `p.At` 은 NDJSON 의 `time` 필드이고
			// 여기까지 파싱돼 오면서 전에는 버려졌다 — 그래서 흐르는 backup 에서는
			// 티가 안 났지만(도착 시각 ≈ 벤더 시각) 버퍼링되는 모드에서는 크게
			// 벌어졌다. 벤더가 말하지 않았으면 도착 시각으로 떨어진다.
			at, _ := program.ParseVendorTime(p.At, time.Local)
			sink.Progress(report.Progress(vmID, cmd, p.Percent, p.Phase, p.Message, p.Raw, now()).StampedAt(at))
		}
	}

	var onStdoutText func(string)
	if h.ForwardStdoutText {
		onStdoutText = func(line string) {
			// 평문 줄도 벤더가 시각을 찍어 준다 — `[2026.10.12 05:46:52]`.
			// 그 접두어를 읽지 않으면 **버퍼가 터질 때의 시각**이 들어가고,
			// 84초에 걸친 일이 한 초로 뭉쳐 보인다(실측 migration 61).
			at, _ := program.VendorTimePrefix(line, time.Local)
			sink.Progress(report.StdoutTextLine(vmID, cmd, line, now()).StampedAt(at))
		}
	}

	var onStderr func(string)
	if h.ForwardStderr {
		onStderr = func(line string) {
			at, _ := program.VendorTimePrefix(line, time.Local)
			sink.Progress(report.StderrLine(vmID, cmd, line, now()).StampedAt(at))
		}
	}

	// **Gated on ForwardProgress, and that costs something.** This number is
	// the agent's own measurement, so in `progress_source = program` the
	// agent could have filled the silence that mode otherwise has. It does
	// not, because that mode's contract is "the agent forwards no progress"
	// and the suite pins it (TestProgressIsNotForwardedWhenTheProgramReportsItself
	// asserts **zero** progress reports, decision D-C). Sending bytes there
	// is a contract change, not an implementation detail - it needs the
	// receiving side to agree, the way the field itself did.
	var onSourceRead func(int64)
	if h.ForwardProgress {
		onSourceRead = func(b int64) {
			// **Progress, not Report.** This is not a durable event: it is
			// the latest value of a running command, and a stale byte count
			// is worth nothing after the fact. Report() would queue it in
			// the outbox and retry it past the end of the command.
			sink.Progress(report.SourceRead(vmID, cmd, b, now()))
		}
	}

	res, runErr := h.Runner.Run(ctx, prog, program.Request{
		CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		VMID: vmID, Args: args, WorkDir: workDir, RebootExpected: rebootExpected,
		OnStdoutText: onStdoutText,
		OnStderr:     onStderr,
		OnProgress:   onProgress,
		OnSourceRead: onSourceRead,
	})

	// **올리는 것은 작업 기록을 쓰기 전이다.** 명령이 끝났으니 파일은 더 안 자라고,
	// 내구 큐에 들어가므로 여기서 보내 두면 그 뒤 재부팅·재시작에도 남는다.
	if h.UploadOutput {
		uploadOutput(sink, vmID, cmd, workDir, h.OutputMaxBytes, now, h.Log.Warnf)
	}

	job.PID = res.PID
	job.ExitCode, job.Signal = res.ExitCode, res.Signal
	job.RebootExpected = res.RebootExpected
	job.Reason, job.Detail = res.Reason, res.Detail
	job.FinishedAt = now().UTC().Format(time.RFC3339)

	if runErr != nil && res.Status != program.StatusFailed {
		res.Status = program.StatusFailed
	}
	switch res.Status {
	case program.StatusCancelled:
		// ctx is cancelled: the runner will not journal or acknowledge this
		// command, and the MQ redelivers it after the lease.
		job.Status = state.JobInterrupted
		_ = state.SaveJob(h.Layout.JobsDir(), job)
		h.Log.Warnf("command %d (%s): the program was terminated because the agent is stopping",
			msg.CommandID, msg.Kind)
		// No report here: the poll loop sends "interrupted" for a command it
		// leaves unprocessed, and two reports for one command would tell
		// rest-api two different stories.
		return Outcome{Status: state.OutcomeFailed, Reason: program.ReasonCancelled, Detail: res.Detail}
	case program.StatusDone:
		job.Status = state.JobDone
	default:
		job.Status = state.JobFailed
	}
	if err := state.SaveJob(h.Layout.JobsDir(), job); err != nil {
		h.Log.Errorf("command %d: cannot update the job record: %v", msg.CommandID, err)
	}
	mounts := res.MountPoints
	if len(mounts) == 0 {
		// **The contracted input never arrives.** PurgeRestoredState is fed
		// from the program's result.json and this vendor writes none, so
		// layer 1 has iterated over an empty list since it was written -
		// 31 recoveries, zero `restored`+`no_vm_id`, 15 days (2026-10-15).
		mounts = h.restoredMountsFromPayload(msg.CommandID, msg.Payload)
	}
	h.purgeRestored(msg.CommandID, mounts)

	if res.Progress != nil {
		h.Log.Infof("command %d: last progress %s", msg.CommandID, program.MarshalProgress(res.Progress))
	}

	final := report.Done(vmID, cmd, now())
	if res.Status != program.StatusDone {
		detail := res.Detail
		if runErr != nil && detail == "" {
			detail = runErr.Error()
		}
		final = report.Failed(vmID, cmd, res.Reason, detail, now())
	}
	final.ExitCode, final.Signal = res.ExitCode, res.Signal
	final.RebootExpected = res.RebootExpected
	if !res.StartedAt.IsZero() && !res.FinishedAt.IsZero() {
		final.DurationMS = res.FinishedAt.Sub(res.StartedAt).Milliseconds()
	}
	// The program's own result.json goes out untouched: it may carry fields
	// rest-api wants and the agent has no business interpreting (plan §9
	// risk 10).
	final.Result = res.Result.Raw
	if res.Progress != nil {
		final.Percent, final.Phase = res.Progress.Percent, res.Progress.Phase
	}
	sink.Report(final)

	if res.Status == program.StatusDone {
		// **Only a command that succeeded reboots.** `setupbootdisk` arms the
		// next boot as its last act, so a failure may well mean nothing is
		// armed - restarting then throws away the machine's working boot for
		// nothing. The runner does the restarting, once this command is
		// journalled and acknowledged.
		return Outcome{Status: state.OutcomeDone, Reboot: postAction == postActionReboot}
	}
	detail := res.Detail
	if runErr != nil && detail == "" {
		detail = runErr.Error()
	}
	return Outcome{Status: state.OutcomeFailed, Reason: res.Reason, Detail: detail}
}

// vmID is the id the poll loop is currently using, "" before V4 wired one in.
func (h *ProgramHandler) vmID() string {
	if h.VMID == nil {
		return ""
	}
	return h.VMID()
}

// reportSink is h.Report or a discard, so no call site needs a nil check.
func reportSink(h *ProgramHandler) report.Sink {
	if h.Report == nil {
		return report.Nop()
	}
	return h.Report
}

// restoredMountsFromPayload finds the restored filesystem from the command
// the agent was given, for programs that report no mount points of their own.
//
// The envelope names the **device** (`recovery[].recovery_device`) and the
// *source's* mount point; the program mounts that device wherever it likes
// inside the one-shot ZConverter environment a recovery runs in. So the
// device is the durable half and the kernel is asked for the rest.
//
// **The live root is skipped, not attempted.** During `recoveryready` the
// same device is this machine's running `/`, and purging there would delete
// the state of the agent doing the purging. PurgeRestoredState refuses `/`
// anyway, but refusing it here keeps an expected situation out of the error
// log - an error that fires on every ordinary run teaches people to ignore
// the log.
func (h *ProgramHandler) restoredMountsFromPayload(commandID int64, raw json.RawMessage) []string {
	if len(raw) == 0 {
		return nil
	}
	var doc payloadDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil // the args parse already reported a malformed payload
	}
	var out []string
	for _, item := range doc.Recovery {
		dev := strings.TrimSpace(item.RecoveryDevice)
		if dev == "" {
			continue
		}
		mount := identity.MountPointOf(dev)
		switch {
		case mount == "":
			h.Log.Infof("command %d: %s (for %s) is not mounted, so there is no restored "+
				"agent state to clear under it", commandID, dev, item.MountPoint)
		case mount == "/":
			h.Log.Infof("command %d: %s is this machine's running root, not a restored "+
				"filesystem - nothing to clear (that is the recoveryready case)",
				commandID, dev)
		default:
			out = append(out, mount)
		}
	}
	return out
}

// purgeRestored is layer 1 of plan §5.5, wired to the program contract: when
// a recovery program says which filesystem it restored, the agent deletes the
// agent state that came with that disk image *before* it is ever booted.
func (h *ProgramHandler) purgeRestored(commandID int64, mounts []string) {
	for _, mount := range mounts {
		removed, err := identity.PurgeRestoredState(mount, h.AgentRoot, h.AgentRoot)
		if err != nil {
			h.Log.Errorf("command %d: cannot clear the agent state restored under %s: %v "+
				"(that disk would boot with this VM's identity - plan §5.5)", commandID, mount, err)
			continue
		}
		if len(removed) == 0 {
			h.Log.Infof("command %d: no agent state under the restored mount %s", commandID, mount)
			continue
		}
		h.Log.Warnf("command %d: removed the restored agent state %v under %s so the new VM registers "+
			"for itself (plan §5.5 layer 1)", commandID, removed, mount)
	}
}
