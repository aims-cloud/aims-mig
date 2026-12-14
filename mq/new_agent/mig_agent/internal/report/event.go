// Package report is increment V6: everything the agent tells rest-api.
//
// Three rules shape it, all from plan §2 "보고" and §5.2:
//
//   - **Nothing is lost.** start / done / failed / interrupted are written to
//     state/outbox.jsonl (fsynced) *before* the send is attempted, so a
//     blocked or restarted rest-api costs latency, never a report.
//   - **Progress is the exception**: only the latest one matters, so it is
//     never queued and never retried (plan §2: "진행률만 예외로 최신 1건만 유지").
//   - **The wire format lives in one file.** sender.go is the only place that
//     knows paths, field names and headers, because rest-api has not fixed
//     the contract yet (plan §9 risk 6). Everything else here works in terms
//     of Event.
//
// Whatever the mode (progress_source = agent | program | both), start, done,
// failed and interrupted are always the agent's own: a program that dies
// cannot report its own death.
package report

import (
	"encoding/base64"
	"encoding/json"
	"strconv"
	"time"
)

// Event types - **these strings go on the wire**.
//
// They are rest-api's vocabulary, not ours (REST_API_ENDPOINTS.md §3.3:
// "생애주기 이벤트(start · complete · fail · interrupt)"). The first real
// connection test on 2026-09-21 found the agent sending "started" and
// "interrupted", which rest-api answered with 422 unknown_event - and a 4xx
// is permanent, so every one of those reports was lost. Neither document had
// pinned the strings; both do now.
const (
	TypeStarted     = "start"
	TypeProgress    = "progress"
	TypeDone        = "complete"
	TypeFailed      = "fail"
	TypeInterrupted = "interrupt"
	// TypeReady is the agent's "I am up" report. Plan §4 uses it as the
	// provisioning completion call ("프로비저닝 완료 콜은 설치 직후 agent 의
	// ready 보고로 충족한다").
	TypeReady = "ready"

	// TypeResources is the server inventory. It goes to its own endpoint
	// with its own document, so this name is the agent's own and never
	// appears in the events vocabulary above.
	TypeResources = "resources"

	// TypeOutput is a whole log file of one command - the **record layer**
	// of the agent HTTP contract. It is durable: unlike
	// progress, a log file does not go stale while the link is down, so it
	// waits in the outbox instead of being dropped.
	TypeOutput = "output"
)

// Event is one report. It is the agent's own vocabulary; sender.go maps it to
// whatever rest-api ends up wanting.
type Event struct {
	// Key is the idempotency key. It is deterministic for the durable event
	// types, so a report that is retried after a crash is recognisable as the
	// same one - the agent has no way to know whether a timed-out POST
	// arrived.
	Key  string `json:"key"`
	Type string `json:"type"`
	At   string `json:"at"` // RFC3339 UTC, when the event happened

	VMID      string `json:"vm_id,omitempty"`
	CommandID int64  `json:"command_id,omitempty"`
	Seq       int64  `json:"seq,omitempty"`
	Kind      string `json:"kind,omitempty"`
	Request   string `json:"request,omitempty"`

	// Progress fields (TypeProgress only).
	Percent float64 `json:"percent,omitempty"`
	// SourceReadBytes is how many bytes the program's process group has read
	// from the source so far - the numerator of "read 9.8 / 16.3 GB". It is
	// the agent's own measurement (`/proc/<pid>/io` rchar over the group, see
	// program.SourceReader), **not** something the vendor said.
	//
	// An event carrying it sends **no percent and no phase**: it says nothing
	// about those, and sending `percent: 0` would walk a rising percentage
	// backwards (the 2026-10-02 defect, §7.9.6.1.10).
	SourceReadBytes int64  `json:"source_read_bytes,omitempty"`
	Phase           string `json:"phase,omitempty"`
	Message         string `json:"message,omitempty"`
	// Raw is the vendor's own progress line, byte for byte.
	//
	// Percent/Phase/Message are the *current value* of the job and they are
	// deliberately not what the program said: program.Store carries a missing
	// message or phase forward from the previous line and clamps a percentage
	// that rewinds, because the vendor splits one state across two kinds of
	// line (`monit` has the percentage and an empty message, `log` has the
	// sentence and `percent: 0`). That correction is right for "what is this
	// job doing now" and wrong for a history: written to a log it repeats one
	// sentence across dozens of rows.
	//
	// So the history is built from this field instead. It is the unmodified
	// line, so rest-api parses event/job_name/phase/percent/message out of it
	// and a vendor that adds a key needs no change on either side.
	//
	// An item **without** raw is not a vendor line: it is either a keepalive
	// repeat (the same value again so a silent job can be told from a dead
	// one) or an agent older than b11. Neither belongs in a history.
	//
	// On the wire it is a **string** - `progressItem` converts it. The field
	// keeps the raw bytes here because that is what the parser produced, and
	// `json:"-"` keeps the two shapes from ever diverging: progress is not
	// durable, so this struct is never the thing rest-api reads.
	Raw json.RawMessage `json:"-"`
	// Keepalive marks a repeat of the last value, sent so that a silent job
	// can be told from a dead one. It is **not** something the program said.
	//
	// It is on the wire because the receiver cannot tell the two apart
	// otherwise: a keepalive has a fresh `at` and no `raw`, and "no raw" also
	// describes every report from an agent older than b12. Told which is
	// which, rest-api can advance its progress clock without letting the
	// repeat write the value columns - so a stale repeat can never walk a
	// percentage backwards, whatever the cause.
	//
	// Measured on migration 51: a keepalive carried a one-batch-stale value
	// (percent 0 and an earlier sentence) and the current-value columns went
	// 99% -> 0% for 88 seconds. **The staleness itself was not reproduced** -
	// the measured timeline passes in
	// TestTheKeepaliveAfterASecondBatchCarriesTheSecondBatchsValue - so this
	// field is not a fix for that bug. It removes the blast radius: whatever
	// value a keepalive carries, it cannot overwrite anything.
	Keepalive bool `json:"keepalive,omitempty"`
	// Stream says which of the program's two outputs a line came from.
	// Empty means stdout, which is what every report before b16 was, so the
	// receiver reads an absent field as stdout and nothing older changes.
	//
	// stderr is not a progress value: it carries no percentage and no phase.
	// It rides the progress endpoint because that is the path that already
	// carries per-line text, and the receiver keeps it in the history only.
	Stream string `json:"stream,omitempty"`
	// TextOnly marks a line that is **not** a parsed progress document - a
	// plain-text line the program printed. It carries a sentence but no
	// numbers, so percent and phase must stay off the wire: the receiver
	// leaves those columns alone when the fields are absent, and sending a
	// zero would walk a rising percentage backwards.
	TextOnly bool `json:"-"`

	// Outcome fields (done / failed / interrupted).
	Reason         string `json:"reason,omitempty"`
	Detail         string `json:"detail,omitempty"`
	ExitCode       int    `json:"exit_code,omitempty"`
	Signal         string `json:"signal,omitempty"`
	RebootExpected bool   `json:"reboot_expected,omitempty"`
	DurationMS     int64  `json:"duration_ms,omitempty"`

	// Payload is a whole document that belongs to its own endpoint rather
	// than to the event envelope - the server inventory (V11) is one. It
	// rides the outbox like any other durable report, so an inventory
	// collected while rest-api was down still arrives.
	Payload json.RawMessage `json:"payload,omitempty"`

	// Result is the program's own result.json, passed through untouched. The
	// portable programs are not ours and their document may carry fields
	// rest-api wants (plan §9 risk 10).
	Result json.RawMessage `json:"result,omitempty"`

	// Attempts counts the send attempts made so far. It is bookkeeping, kept
	// in the outbox line so that an operator reading the file can see a
	// report that keeps failing.
	Attempts int `json:"attempts,omitempty"`
	// FirstTry is when the first attempt was made, for the retention clock.
	FirstTry string `json:"first_try,omitempty"`
}

// Durable reports whether this event goes through the outbox. Progress does
// not: a percentage that could not be delivered is worthless by the time the
// link comes back.
func (e Event) Durable() bool { return e.Type != TypeProgress }

// NewKey builds the deterministic idempotency key of a command event.
//
// One VM, one command, one event type, **one execution**: the natural
// identity of "command 42 finished, on the run that started at …". A retry of
// the *same* report produces the same key, which is what lets rest-api drop
// the duplicate; a *second execution* of the same command produces a
// different one, which is what keeps its reports from being dropped as
// duplicates of the first execution's.
//
// ## Why the run had to go in
//
// Without it the key is `vm:42:complete`, which reads "command 42 finished" -
// a sentence that is true of every execution of command 42. So the second
// execution's reports arrive under keys the receiver has already seen and are
// folded into the first execution's. rest-api confirmed the receiving half of
// this on 2026-10-16: the key is taken whole and deduplicated, so a second
// `start` for the same command is swallowed.
//
// What that costs is not a missing report but a wrong verdict. If the first
// execution failed and the second succeeded, the `fail` is the one on record
// and rest-api's `UPDATE migration SET sStatus = 'failed'` is not guarded
// against a later success.
//
// ## Why this could not go in first
//
// The three steps have an order, and this is the middle one:
//
//	(1) rest-api stops redelivering a command that already has a terminal
//	    report                                      (deployed 2026-10-16)
//	(2) this: a run component in the lifecycle keys
//	(3) rest-api clears the progress numerator at `start` and takes
//	    GREATEST within one generation             (after (2) is deployed)
//
// Doing (2) before (1) would have unmasked the duplicate terminal events that
// (1) prevents: today's folding is what hides a redelivered command's second
// `fail`, and that `UPDATE … 'failed'` is not guarded.
//
// ## An empty run keeps the old key
//
// Reports that have no execution behind them keep the three-part shape: an
// unknown command kind, and a payload rejected before any job record was
// written. There is nothing to tell apart there - the verdict is a property of
// the command, not of a run, and a second delivery deserves to be folded.
func NewKey(vmID string, commandID int64, typ, run string) string {
	key := vmID + ":" + strconv.FormatInt(commandID, 10) + ":" + typ
	if run == "" {
		return key
	}
	return key + ":run:" + run
}

// progressKey is time-based: progress events are not deduplicated, they are
// replaced. The key exists only so the receiver logs something sensible.
func progressKey(vmID string, commandID int64, at time.Time) string {
	return vmID + ":" + strconv.FormatInt(commandID, 10) + ":progress:" +
		strconv.FormatInt(at.UTC().UnixNano(), 10)
}

// Command fills the fields every command event carries.
type Command struct {
	CommandID int64
	Seq       int64
	Kind      string
	Request   string

	// Run names which execution of the command this is (state.NewRunID). It
	// goes into the idempotency key of the lifecycle events so that a
	// redelivered command's second attempt is not folded into the first.
	// Empty means the caller has no execution to name, which is its own
	// answer - see NewKey.
	Run string
}

// Started builds the "the program is running" event.
func Started(vmID string, cmd Command, now time.Time) Event {
	return command(TypeStarted, vmID, cmd, now)
}

// Done builds the success event.
func Done(vmID string, cmd Command, now time.Time) Event {
	return command(TypeDone, vmID, cmd, now)
}

// Failed builds the failure event. reason is the machine-readable code that
// also goes into seen.jsonl; detail is free text.
func Failed(vmID string, cmd Command, reason, detail string, now time.Time) Event {
	e := command(TypeFailed, vmID, cmd, now)
	e.Reason, e.Detail = reason, detail
	return e
}

// Interrupted builds the "the agent stopped while this was running" event
// (plan §9 risk 4: an upgrade that cannot wait must report exactly this).
func Interrupted(vmID string, cmd Command, detail string, now time.Time) Event {
	e := command(TypeInterrupted, vmID, cmd, now)
	e.Reason, e.Detail = "interrupted", detail
	return e
}

// Progress builds a progress event. It is never queued.
func Progress(vmID string, cmd Command, percent float64, phase, message string, raw json.RawMessage, now time.Time) Event {
	e := Event{
		Key: progressKey(vmID, cmd.CommandID, now), Type: TypeProgress,
		At: stamp(now), VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request,
		Percent: percent, Phase: phase, Message: message, Raw: raw,
	}
	return e
}

// StdoutTextLine is one stdout line that was **not** JSON.
//
// **The vendor changes output format between modes** (measured 2026-10-06):
// `backup` and `recovery` print NDJSON, while `recoveryready` and
// `setupbootdisk` print plain text. ParseProgress drops anything that does not
// start with `{`, so 152 of one run's lines never reached the screen - and
// among them was `recoveryready` reporting its copy progress **every two
// seconds**, exactly the per-second detail that looked missing:
//
//	[root] update progress 21% (374.6 MB / 1.68 GB)
//
// So a line that is not a progress document is still worth sending. It goes as
// text: `raw` for the history and `message` so the stage line has something to
// show, with **no percent and no phase** - this line says nothing about those.
func StdoutTextLine(vmID string, cmd Command, line string, now time.Time) Event {
	return Event{
		Key: progressKey(vmID, cmd.CommandID, now) + ":txt", Type: TypeProgress,
		At: stamp(now), VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request,
		// "stdout" is also what keeps the reporter from remembering this as
		// the command's current value: a keepalive built from it would carry
		// percent 0 and overwrite a value that has climbed.
		Stream: "stdout", TextOnly: true,
		Message: line, Raw: json.RawMessage(line),
	}
}

// SourceRead reports how much of the source the command has read so far.
//
// This is the agent's answer to the silent stretches: the vendor's `monit`
// percentage is too sparse to watch (migration 77 sat on `1%` for fifty
// minutes while the image passed 7 GB, 2026-10-16) and the keepalive carries
// no value on purpose. The denominator is already known - the vendor's
// `Partition size`, which is the *used* bytes and matches our own
// `server_partition.nPartUsed` - so one honest numerator completes the
// fraction and the remaining time.
//
// **No percent, no phase, no message, and no raw.**
//   - no percent/phase: this line says nothing about them, and a 0 would drag
//     a climbing percentage back.
//   - no raw: rest-api builds its history from raw and this is not a line the
//     program printed. An item without raw writes no history row, which is
//     agreed: the viewer computes speed from two successive reads of the
//     command row, not from a history table (rest-api, 2026-10-16).
//
// `Stream` is "stdout" on purpose, and it must stay a value the receiver
// knows: `api/src/report/routes.ts` maps anything that is not "stderr" to
// "stdout", so a hopeful "agent" would be **accepted while losing its
// origin** - worse than being rejected, because nobody would notice. A
// non-empty Stream also keeps this out of lastSent, so no keepalive is ever
// built from it.
func SourceRead(vmID string, cmd Command, bytes int64, now time.Time) Event {
	return Event{
		Key: progressKey(vmID, cmd.CommandID, now) + ":src", Type: TypeProgress,
		At: stamp(now), VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request,
		Stream: "stdout", SourceReadBytes: bytes,
	}
}

// StderrLine is one line the program wrote to stderr.
//
// **No percentage and no phase.** Those belong to the job's current value and
// a stderr line says nothing about it - sending `percent: 0` here would walk
// a rising percentage backwards, which is the defect this agent spent
// 2026-10-02 chasing in another form (§7.9.6.1.10).
func StderrLine(vmID string, cmd Command, line string, now time.Time) Event {
	return Event{
		Key: progressKey(vmID, cmd.CommandID, now) + ":err", Type: TypeProgress,
		At: stamp(now), VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request,
		Stream: "stderr", Raw: json.RawMessage(line),
	}
}

// Output is one of a command's log files, whole.
//
// `sha256` is **of the file on disk**, computed before any truncation, and the
// receiver stores it without recomputing: anything that passes through the
// wire and a size cap is no longer byte-identical, so a hash taken there would
// say "same as the original" and be wrong (the lesson of §5.1.2.2's `tRaw`).
//
// `complete` and the two byte counts are what keep a sample from being read as
// a transcript. A boolean alone cannot say **how much** is missing, so both
// numbers go.
func Output(vmID string, cmd Command, kind, name string,
	originalBytes int64, sha string, complete bool, content []byte, now time.Time) Event {
	doc := map[string]interface{}{
		"schema":          "mig.agent.logfile.v1",
		"idempotency_key": outputKey(vmID, cmd.CommandID, kind, cmd.Run),
		"vm_id":           vmID,
		"kind":            kind,
		"name":            name,
		"original_bytes":  originalBytes,
		"complete":        complete,
		"at":              stamp(now),
		"content_base64":  base64.StdEncoding.EncodeToString(content),
	}
	if sha != "" {
		doc["sha256"] = sha
	}
	payload, _ := json.Marshal(doc)
	return Event{
		Key: outputKey(vmID, cmd.CommandID, kind, cmd.Run), Type: TypeOutput,
		At: stamp(now), VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request, Payload: payload,
	}
}

// outputKey is deterministic on purpose: one file per command per kind **per
// execution**. A resend after a restart carries the same key and the receiver
// folds it; a second execution of the same command does not.
//
// ## Why the run is here too, and why leaving it out was worse than it looked
//
// Without it the key is `vm:42:output:agent_log`, and rest-api's
// `migration_log_file` has a unique constraint on the idempotency key alone
// (`uq_log_file_idem`, confirmed by rest-api 2026-10-16). So the first upload
// wins and later ones are dropped.
//
// **The surviving log is the wrong one.** Since rest-api stopped redelivering
// commands that already have a terminal report, the only path left to a
// second execution is `interrupt` - and there the first execution is the one
// that was cut off. The fragment stays and the log of the run that actually
// finished is discarded.
//
// **And the halves must not disagree.** Once the lifecycle keys carry a run
// (NewKey) and this one does not, rest-api sees two executions in the
// lifecycle and one in the logs: the second execution's `complete` sits next
// to the first execution's fragment. Someone reading the two together
// believes they are looking at the run that finished. Absent is cheaper than
// present-but-different, so these two changes ship together.
func outputKey(vmID string, commandID int64, kind, run string) string {
	key := vmID + ":" + strconv.FormatInt(commandID, 10) + ":output:" + kind
	if run == "" {
		return key
	}
	return key + ":run:" + run
}

// Ready builds the agent's startup report.
// Resources is the server inventory of this VM (increment V11). The key
// carries the fingerprint of what was collected, so re-sending an unchanged
// inventory is recognisably the same report, while a machine that grew a disk
// produces a new one.
func Resources(vmID, fingerprint string, doc []byte, now time.Time) Event {
	return Event{
		Key:  vmID + ":resources:" + fingerprint,
		Type: TypeResources, At: stamp(now), VMID: vmID,
		Payload: json.RawMessage(doc),
	}
}

func Ready(vmID string, now time.Time) Event {
	return Event{
		Key:  vmID + ":ready:" + strconv.FormatInt(now.UTC().Unix(), 10),
		Type: TypeReady, At: stamp(now), VMID: vmID,
	}
}

func command(typ, vmID string, cmd Command, now time.Time) Event {
	return Event{
		Key: NewKey(vmID, cmd.CommandID, typ, cmd.Run), Type: typ, At: stamp(now),
		VMID: vmID, CommandID: cmd.CommandID, Seq: cmd.Seq,
		Kind: cmd.Kind, Request: cmd.Request,
	}
}

func stamp(t time.Time) string { return t.UTC().Format(time.RFC3339) }

// StampedAt returns a copy of e whose `at` is the time **the vendor said**,
// not the time the agent processed the line.
//
// **Why this is not cosmetic.** The plain-text modes buffer their stdout, so a
// burst can land in one second after the program spent 84 seconds producing it.
// With arrival time, `recoveryready`'s 93 lines collapsed into 4 distinct
// seconds while the program had stamped them across 26 - the screen showed a
// minute and a half of work as one instant, and provisioning events that
// arrived late appeared *after* later backup lines. The record was not wrong
// about the order it received things; it was wrong about when they happened.
//
// A zero `at` leaves the event alone, so a line the vendor did not stamp keeps
// arrival time - that is the honest fallback, not a guess.
func (e Event) StampedAt(at time.Time) Event {
	if at.IsZero() {
		return e
	}
	e.At = stamp(at)
	return e
}
