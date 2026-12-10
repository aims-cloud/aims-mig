// Package agent is the poll loop: long-poll the MQ inbox, run each command in
// seq order, journal it, advance the cursor, acknowledge.
//
// The order of the four steps is the whole point of increments V2 and V3:
//
//		run  ->  seen.jsonl (fsynced)  ->  inbox.json (after=seq)  ->  POST ack
//
//	  - Crash before seen.jsonl: the command is redelivered and runs again.
//	    At-least-once is the contract; that is the accepted cost.
//	  - Crash between seen.jsonl and the ack: the command is redelivered, found
//	    in seen.jsonl, and only acknowledged - never run twice.
//	  - The cursor is raised only after the command finished, because on the
//	    server "after" is an implicit ack (contract v3 §2.1).
//	  - An explicit ack that fails is not fatal: the next long-poll carries
//	    after=<seq>, which acknowledges everything up to it.
package agent

import (
	"context"
	"errors"
	"sync/atomic"
	"time"

	"mig-agent/internal/backoff"
	"mig-agent/internal/config"
	"mig-agent/internal/identity"
	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// ackAttempts is how often an explicit ack is retried before falling back to
// the implicit ack carried by the next long-poll.
const ackAttempts = 3

// DefaultMinEmptyInterval keeps an empty-response loop from becoming a busy
// loop if the server (or a proxy) answers instantly with wait=0. The contract
// says an empty list means "ask again at once"; this is only a floor.
const DefaultMinEmptyInterval = 250 * time.Millisecond

// Stats are counters for the log and for "mig-agent status".
type Stats struct {
	Polls       atomic.Int64
	Empty       atomic.Int64
	Received    atomic.Int64
	Executed    atomic.Int64
	Duplicates  atomic.Int64
	UnknownKind atomic.Int64
	Acked       atomic.Int64
	AckFailed   atomic.Int64
	Errors      atomic.Int64
	Interrupted atomic.Int64
}

// Options builds a Runner.
type Options struct {
	Config   *config.Config
	Log      *logging.Logger
	Client   *mqclient.Client
	Layout   state.Layout
	Seen     *state.Seen
	Identity identity.Checker
	Handlers map[string]Handler
	// Report is where the loop tells rest-api what happened (V6). The
	// handlers get their own reference; this one covers what the loop
	// decides on its own: an unknown kind and an interrupted command.
	Report report.Sink

	After int64 // starting cursor, from state/inbox.json

	// Test seams.
	// Reboot restarts this machine, for a command that asked the agent to.
	// nil means the real thing; a test always sets it.
	Reboot func() error

	Now              func() time.Time
	Sleep            func(ctx context.Context, d time.Duration) error
	Backoff          *backoff.Backoff
	MinEmptyInterval time.Duration

	// CancelPollInterval is how often a *running* command is checked for a
	// cancel that arrived after it started. 0 uses the default; a negative
	// value turns the watch off.
	//
	// **Why a running command needs watching at all**: commands are strictly
	// serial, so the next one is not fetched while this one runs. Without this,
	// a cancel is only seen after the thing it cancels has finished.
	CancelPollInterval time.Duration
}

// Runner owns the loop. One Runner, one goroutine: commands are strictly
// serial (decision D-G, "명령 동시 실행: 직렬 1개").
type Runner struct {
	cfg      *config.Config
	log      *logging.Logger
	client   *mqclient.Client
	layout   state.Layout
	seen     *state.Seen
	reboot   func() error
	identity identity.Checker
	handlers map[string]Handler
	report   report.Sink

	after int64
	stats Stats

	now     func() time.Time
	sleep   func(ctx context.Context, d time.Duration) error
	backoff *backoff.Backoff
	minIdle time.Duration

	cancelEvery time.Duration
}

// New builds a Runner.
func New(opts Options) *Runner {
	r := &Runner{
		cfg:         opts.Config,
		log:         opts.Log,
		client:      opts.Client,
		layout:      opts.Layout,
		seen:        opts.Seen,
		reboot:      opts.Reboot,
		identity:    opts.Identity,
		handlers:    opts.Handlers,
		cancelEvery: opts.CancelPollInterval,
		report:      opts.Report,
		after:       opts.After,
		now:         opts.Now,
		sleep:       opts.Sleep,
		backoff:     opts.Backoff,
		minIdle:     opts.MinEmptyInterval,
	}
	if r.log == nil {
		r.log = logging.Discard()
	}
	if r.handlers == nil {
		r.handlers = map[string]Handler{}
	}
	if r.identity == nil {
		r.identity = identity.NewStub(r.log.Warnf)
	}
	if r.report == nil {
		r.report = report.Nop()
	}
	if r.now == nil {
		r.now = time.Now
	}
	if r.sleep == nil {
		r.sleep = SleepCtx
	}
	if r.backoff == nil {
		r.backoff = backoff.New()
	}
	if r.minIdle == 0 {
		r.minIdle = DefaultMinEmptyInterval
	}
	return r
}

// SleepCtx waits for d or until ctx is done, in which case it returns ctx.Err().
func SleepCtx(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
			return nil
		}
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// After is the current cursor.
func (r *Runner) After() int64 { return r.after }

// Stats exposes the counters.
func (r *Runner) Stats() *Stats { return &r.stats }

// Run polls until ctx is cancelled. It returns nil on a clean shutdown.
func (r *Runner) Run(ctx context.Context) error {
	r.log.Infof("poll loop started: command_url=%s vm_id=%s after=%d wait=%ds limit=%d",
		r.client.BaseURL(), r.client.VMID(), r.after, r.cfg.PollWaitSec, r.cfg.InboxLimit)
	defer func() {
		r.log.Infof("poll loop stopped: after=%d polls=%d executed=%d duplicates=%d",
			r.after, r.stats.Polls.Load(), r.stats.Executed.Load(), r.stats.Duplicates.Load())
	}()

	for {
		if ctx.Err() != nil {
			return nil
		}
		r.stats.Polls.Add(1)
		res, err := r.client.Inbox(ctx, r.after, r.cfg.PollWaitSec, r.cfg.InboxLimit)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			r.stats.Errors.Add(1)
			d := r.classify(ctx, err)
			r.log.Warnf("inbox failed (%v); retrying in %s (after stays at %d)", err, d.Round(time.Millisecond), r.after)
			if r.sleep(ctx, d) != nil {
				return nil
			}
			continue
		}
		r.backoff.Reset()

		if len(res.Messages) == 0 {
			r.stats.Empty.Add(1)
			if res.NoContent {
				r.log.Debugf("inbox: 204, re-requesting")
			} else {
				r.log.Debugf("inbox: no commands after seq %d (waited %s), re-requesting", r.after, res.Elapsed.Round(time.Millisecond))
			}
			// An empty list is normal and means "ask again now"; the floor
			// only protects against a server that answers instantly.
			if res.Elapsed < r.minIdle {
				if r.sleep(ctx, r.minIdle-res.Elapsed) != nil {
					return nil
				}
			}
			continue
		}

		r.stats.Received.Add(int64(len(res.Messages)))
		r.log.Infof("inbox: %d command(s) after seq %d", len(res.Messages), r.after)
		for _, msg := range res.Messages {
			if ctx.Err() != nil {
				return nil
			}
			if !r.handle(ctx, msg) {
				// Interrupted: the cursor stays where it was, so the MQ
				// redelivers this command after the lease expires.
				return nil
			}
		}
	}
}

// handle processes one command. It returns false when the agent is shutting
// down and the command must not be marked as processed.
func (r *Runner) handle(ctx context.Context, msg mqclient.Message) bool {
	// Both checks below mean "this was delivered again": the MQ is
	// at-least-once and de-duplication is the VM's job (contract v3 §2.2).
	if rec, ok := r.seen.Lookup(msg.ID, msg.CommandID); ok {
		r.stats.Duplicates.Add(1)
		r.log.Infof("command %d (%s) was already processed on %s (%s); acknowledging again, not running it",
			msg.CommandID, msg.Kind, rec.At, rec.Outcome)
		r.advance(msg)
		r.ack(ctx, msg)
		return true
	}
	if msg.Seq <= r.after {
		r.stats.Duplicates.Add(1)
		r.log.Warnf("command %d has seq %d <= cursor %d and is not in %s; acknowledging without running it",
			msg.CommandID, msg.Seq, r.after, r.layout.SeenFile())
		r.ack(ctx, msg)
		return true
	}
	if msg.VMID != "" && msg.VMID != r.client.VMID() {
		// The MQ only hands out this VM's commands, so this means our idea of
		// who we are is wrong - exactly the restored-image case of plan §5.5.
		r.log.Warnf("command %d is addressed to vm %q but we are %q", msg.CommandID, msg.VMID, r.client.VMID())
		r.recheckIdentity(ctx, identity.ReasonVMIDMismatch)
		if msg.VMID != r.client.VMID() {
			// Still not ours after the re-check. Running it would be running
			// another VM's migration, and acking it would take the command
			// away from the VM it belongs to (plan §9 risk 3), so the agent
			// does neither: the MQ redelivers it to its owner.
			r.log.Errorf("command %d is not ours (it is addressed to %q); leaving it untouched",
				msg.CommandID, msg.VMID)
			return true
		}
	}

	outcome := r.executeWatched(ctx, msg)
	if ctx.Err() != nil {
		r.stats.Interrupted.Add(1)
		r.log.Warnf("command %d (%s) interrupted by shutdown; not recorded, cursor stays at %d - the MQ will redeliver it",
			msg.CommandID, msg.Kind, r.after)
		// The MQ will redeliver this command, but rest-api is told now: an
		// operator watching a migration must not see it silently stall
		// (plan §9 risk 4).
		r.report.Report(report.Interrupted(r.client.VMID(), commandOf(msg),
			"the agent stopped while the command was running", r.now()))
		return false
	}

	rec := state.Record{
		CommandID: msg.CommandID,
		MessageID: msg.ID,
		Seq:       msg.Seq,
		Kind:      msg.Kind,
		Request:   msg.Request,
		Outcome:   outcome.Status,
		Reason:    outcome.Reason,
		At:        r.now().UTC().Format(time.RFC3339),
	}
	if err := r.seen.Add(rec); err != nil {
		// Without the journal entry a redelivery would run the command twice.
		// Say so loudly, but carry on: the alternative is a stuck queue.
		r.log.Errorf("cannot journal command %d in %s: %v", msg.CommandID, r.layout.SeenFile(), err)
	}
	r.advance(msg)
	r.ack(ctx, msg)

	if outcome.Reboot {
		return r.rebootNow(msg)
	}
	return true
}

// rebootNow restarts the machine for a command that asked the agent to, and
// reports whether the poll loop should carry on.
//
// **It must stop polling.** `systemctl reboot` returns at once and the machine
// takes seconds to go down; in that window the loop would long-poll again and
// could fetch the *next* command - which for a recovery is `recovery.start`,
// the one that must run only after this reboot. It would then run against the
// original root, still mounted, and the program rejects that
// (`recovery target overlaps mounted filesystem: /`).
//
// So the queue itself is the gate: the next command waits in the MQ until the
// machine comes back and polls for it. Nothing new has to be signalled.
//
// If the reboot cannot be carried out, polling **continues**. The command
// itself succeeded, and a machine that quietly stops answering is harder to
// diagnose than the next command failing with the program's own words next to
// the line below.
func (r *Runner) rebootNow(msg mqclient.Message) bool {
	reboot := r.reboot
	if reboot == nil {
		reboot = systemReboot
	}
	r.log.Infof("command %d (%s) asked for a reboot once it finished; restarting this machine "+
		"and taking no further command until it comes back", msg.CommandID, msg.Kind)
	if err := reboot(); err != nil {
		r.log.Errorf("command %d succeeded but this machine could not be rebooted: %v "+
			"(staying up and continuing to poll)", msg.CommandID, err)
		return true
	}
	return false
}

// executeWatched runs the command and, if this kind has a cancel counterpart,
// watches for that cancel while it runs.
//
// **The watch has to be here and not inside the handler.** A cancel is a
// *command*, so handling it needs the loop's machinery - the handler map, the
// report sink, seen.jsonl, ack. The handler only knows about one program.
//
// The cancel is processed **out of order**: `processOutOfOrder` deliberately
// does not advance the cursor, because the command that is still running sits
// before it. The main loop meets the cancel later, finds it in seen.jsonl and
// acks it again without re-running it - the ordinary duplicate path.
func (r *Runner) executeWatched(ctx context.Context, msg mqclient.Message) Outcome {
	if r.cancelEvery < 0 || !Cancellable(msg.Kind, r.hasHandler) {
		return r.execute(ctx, msg)
	}
	wctx, stop := context.WithCancel(ctx)
	defer stop()

	w := &CancelWatch{
		Client:   r.client,
		Log:      r.log,
		Interval: r.cancelEvery,
		Process:  r.processOutOfOrder,
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		w.Watch(wctx, r.after, msg)
	}()

	out := r.execute(ctx, msg)
	stop()
	<-done // the watch must not outlive the command it was watching
	return out
}

func (r *Runner) hasHandler(kind string) bool {
	_, ok := r.handlers[kind]
	return ok
}

// processOutOfOrder runs one command that arrived while another was running.
// It journals and acks it but **leaves the cursor alone**.
func (r *Runner) processOutOfOrder(ctx context.Context, msg mqclient.Message) {
	if _, ok := r.seen.Lookup(msg.ID, msg.CommandID); ok {
		return // already handled; nothing to do
	}
	out := r.execute(ctx, msg)
	if ctx.Err() != nil {
		return
	}
	if err := r.seen.Add(state.Record{
		CommandID: msg.CommandID, MessageID: msg.ID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request,
		Outcome: out.Status, Reason: out.Reason, At: r.now().UTC().Format(time.RFC3339),
	}); err != nil {
		// Without the journal entry the main loop would run this cancel a
		// second time. Harmless for a cancel (it is idempotent), so this is a
		// warning and not a failure.
		r.log.Warnf("cannot journal the out-of-order command %d: %v", msg.CommandID, err)
	}
	r.ack(ctx, msg)
}

// execute dispatches to the handler for this kind.
func (r *Runner) execute(ctx context.Context, msg mqclient.Message) Outcome {
	h, ok := r.handlers[msg.Kind]
	if !ok {
		r.stats.UnknownKind.Add(1)
		r.log.Errorf("command %d: unknown kind %q (request %s); acknowledging with a failure so the queue keeps moving",
			msg.CommandID, msg.Kind, msg.Request)
		detail := "no handler registered for this kind"
		r.report.Report(report.Failed(r.client.VMID(), commandOf(msg), "unknown_kind", detail, r.now()))
		return Outcome{Status: state.OutcomeUnknownKind, Reason: "unknown_kind", Detail: detail}
	}
	r.stats.Executed.Add(1)
	started := r.now()
	out := h.Handle(ctx, msg)
	if out.Status == "" {
		out.Status = state.OutcomeDone
	}
	r.log.Infof("command %d (%s) finished in %s: %s%s", msg.CommandID, msg.Kind,
		r.now().Sub(started).Round(time.Millisecond), out.Status, detailSuffix(out))
	return out
}

// commandOf is the report's view of one delivered command.
func commandOf(msg mqclient.Message) report.Command {
	return report.Command{CommandID: msg.CommandID, Seq: msg.Seq, Kind: msg.Kind, Request: msg.Request}
}

func detailSuffix(o Outcome) string {
	if o.Reason == "" && o.Detail == "" {
		return ""
	}
	if o.Detail == "" {
		return " (" + o.Reason + ")"
	}
	return " (" + o.Reason + ": " + o.Detail + ")"
}

// advance persists the cursor. Only called once a command is finished.
func (r *Runner) advance(msg mqclient.Message) {
	if msg.Seq <= r.after {
		return
	}
	// Backend must go back in on every write: a cursor that forgets which MQ
	// it was counted against is the 2026-12-04 failure again (state.Inbox).
	next := state.Inbox{After: msg.Seq, LastCommandID: msg.CommandID,
		Backend: state.NormalizeBackend(r.client.BaseURL())}
	if err := state.SaveInbox(r.layout.InboxFile(), next, r.now()); err != nil {
		// Keep the in-memory cursor where it is: a cursor we could not store
		// would be lost at the next restart anyway, and replaying is safe.
		r.log.Errorf("cannot store the cursor in %s: %v (staying at %d)", r.layout.InboxFile(), err, r.after)
		return
	}
	r.after = msg.Seq
}

// ack sends the explicit acknowledgement.
func (r *Runner) ack(ctx context.Context, msg mqclient.Message) {
	ab := &backoff.Backoff{Base: 500 * time.Millisecond, Max: 4 * time.Second, Factor: 2, Jitter: 0.2}
	for attempt := 1; attempt <= ackAttempts; attempt++ {
		if ctx.Err() != nil {
			return
		}
		_, err := r.client.Ack(ctx, msg.CommandID)
		if err == nil {
			r.stats.Acked.Add(1)
			r.log.Debugf("command %d acknowledged", msg.CommandID)
			return
		}
		var ae *mqclient.APIError
		if errors.As(err, &ae) && !ae.Retryable() {
			r.stats.AckFailed.Add(1)
			switch {
			case ae.Status == 404:
				// unknown_command: the server has forgotten it (retention).
				r.log.Warnf("command %d is unknown to the server; dropping it locally", msg.CommandID)
			case ae.Status == 403 && ae.Reason == mqclient.ReasonVMIDMismatch:
				r.log.Errorf("command %d belongs to another VM (server said vm_id_mismatch); dropping it locally", msg.CommandID)
				r.recheckIdentity(ctx, identity.ReasonVMIDMismatch)
			default:
				r.log.Errorf("ack of command %d rejected: %v", msg.CommandID, err)
			}
			return
		}
		if ctx.Err() != nil {
			return
		}
		if attempt < ackAttempts {
			if r.sleep(ctx, ab.Next()) != nil {
				return
			}
		}
	}
	r.stats.AckFailed.Add(1)
	// Not fatal: the next long-poll sends after=<seq>, which the server turns
	// into an implicit ack of everything up to it (contract v3 §2.1).
	r.log.Warnf("could not acknowledge command %d explicitly; the next poll (after=%d) will do it implicitly",
		msg.CommandID, r.after)
}

// classify turns a failed inbox call into a log line and a retry delay.
func (r *Runner) classify(ctx context.Context, err error) time.Duration {
	var ae *mqclient.APIError
	if !errors.As(err, &ae) {
		return r.backoff.Next() // network error, timeout, malformed body
	}
	switch ae.Status {
	case 400:
		switch ae.Reason {
		case mqclient.ReasonUnsupportedProtocol:
			r.log.Errorf("the MQ server does not support %s: %s (it supports %s) - this agent cannot talk to it",
				mqclient.ProtocolHeader, "1", ae.Field("supported"))
		case mqclient.ReasonBadUserAgent:
			r.log.Errorf("the MQ server rejected our User-Agent %q, it expects %q - this is an agent bug",
				r.client.UserAgent(), ae.Field("expected"))
		case mqclient.ReasonBadVMID:
			r.log.Errorf("the MQ server rejected our %s %q: %s", mqclient.VMIDHeader, r.client.VMID(), ae.Field("detail"))
			r.reloadVMID()
		default:
			r.log.Errorf("the MQ server rejected the request: %v", err)
		}
	case 403:
		if ae.Reason == mqclient.ReasonVMIDMismatch {
			r.recheckIdentity(ctx, identity.ReasonVMIDMismatch)
		}
	case 404:
		r.log.Errorf("no inbox endpoint at %s - check command_url (%s)", r.client.BaseURL()+"/agent/v1/inbox", r.cfg.CommandURL)
	case 426:
		// Never self-upgrade from a poll answer: the installer owns upgrades
		// (plan §4, increment V8).
		r.log.Errorf("the MQ server requires agent version %s or newer, this is %s - not upgrading automatically, "+
			"an operator must install a newer bundle", ae.Field("min_agent_version"), ae.Field("agent_version"))
	}
	return r.backoff.Next()
}

// recheckIdentity is plan §5.5 layer 3: whatever suggested that the stored
// identity is not this machine's, verify it now.
//
// A checker that can report what it did (identity.Verifier, which the real
// V4 manager is) also tells the loop whether the vm id changed and whether
// state/ was quarantined; a plain Checker only gets asked.
func (r *Runner) recheckIdentity(ctx context.Context, reason string) {
	if r.identity == nil {
		return
	}
	verifier, ok := r.identity.(identity.Verifier)
	if !ok {
		if err := r.identity.Recheck(ctx, reason); err != nil {
			r.log.Errorf("identity re-check (%s) failed: %v", reason, err)
		}
		r.reloadVMID()
		return
	}
	res, err := verifier.Verify(ctx, reason)
	if err != nil {
		r.log.Errorf("identity re-check (%s) failed: %v", reason, err)
	}
	if res.Quarantined != "" {
		r.resetState(res.Quarantined)
	}
	switch {
	case res.VMID == "":
		r.reloadVMID()
	case res.VMID != r.client.VMID():
		r.log.Warnf("identity re-check (%s): vm id is now %s (was %s, from %s); the poll loop continues "+
			"with the new one", reason, res.VMID, r.client.VMID(), res.Source)
		r.client.SetVMID(res.VMID)
	}
}

// resetState throws away everything that came from the quarantined state
// directory. The cursor and the de-duplication journal described another VM's
// life; keeping either would skip commands (a cursor that is too high) or
// acknowledge commands that were never run here.
func (r *Runner) resetState(orphan string) {
	r.after = 0
	retention := time.Duration(r.cfg.WorkRetentionDays) * 24 * time.Hour
	seen, err := state.OpenSeen(r.layout.SeenFile(), retention, r.now)
	if err != nil {
		r.log.Errorf("cannot reopen %s after the state was quarantined: %v", r.layout.SeenFile(), err)
		return
	}
	r.seen = seen
	r.log.Warnf("state was quarantined in %s; restarting from seq 0 with an empty journal", orphan)
}

// reloadVMID re-reads vm_id_file, so that fixing the file is enough to
// recover from a 400 bad_vm_id without a restart.
func (r *Runner) reloadVMID() {
	if r.cfg.VMID != "" {
		return // pinned by configuration/environment
	}
	id, err := state.ReadVMID(r.cfg.VMIDFile)
	if err != nil {
		r.log.Errorf("cannot re-read %s: %v", r.cfg.VMIDFile, err)
		return
	}
	if !state.ValidVMID(id) {
		r.log.Errorf("%s holds %q, which the server will not accept", r.cfg.VMIDFile, id)
		return
	}
	if id != r.client.VMID() {
		r.log.Warnf("vm id changed to %q (was %q)", id, r.client.VMID())
		r.client.SetVMID(id)
	}
}
