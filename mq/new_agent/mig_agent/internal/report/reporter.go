package report

import (
	"context"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"mig-agent/internal/backoff"
)

// Logf is the logger subset this package needs.
type Logf func(format string, args ...interface{})

// Sink is what the rest of the agent sees: somewhere to put a report.
//
// It never returns an error. A caller that has just finished a migration
// command cannot do anything useful with "the report could not be sent", and
// the whole point of the outbox is that it does not have to: the event is on
// disk and will go out when rest-api is back.
type Sink interface {
	// Report queues a durable event (started, done, failed, interrupted).
	Report(e Event)
	// Progress offers the latest progress of one command. It is best effort:
	// superseded or undeliverable progress is dropped, never queued.
	Progress(e Event)
}

// Nop is the Sink used when nothing should be reported (tests, and the
// "report_url is empty and the operator asked for silence" case).
type nopSink struct{}

func (nopSink) Report(Event)   {}
func (nopSink) Progress(Event) {}

// Nop returns a Sink that discards everything.
func Nop() Sink { return nopSink{} }

// Stats are counters for the log and for "mig-agent status".
type Stats struct {
	Queued     atomic.Int64
	Sent       atomic.Int64
	Retries    atomic.Int64
	Refused    atomic.Int64 // dropped because rest-api refused them (4xx)
	Overflowed atomic.Int64 // dropped because the outbox was full
	Expired    atomic.Int64 // dropped by retention
	Progress   atomic.Int64 // progress reports delivered
	Skipped    atomic.Int64 // progress reports superseded or undeliverable
}

// Options build a Reporter.
type Options struct {
	Outbox *Outbox
	Sender Sender
	Log    Logf
	Now    func() time.Time

	// Backoff is the retry delay for a rest-api that is down. The default is
	// the plan's 1 → 60 s with jitter, the same one the poll loop uses.
	Backoff *backoff.Backoff
	// IdleInterval re-checks the queue even when nothing woke the loop, so a
	// report that failed while the agent was otherwise silent still goes out.
	IdleInterval time.Duration
	// ShutdownGrace bounds the final flush in Close.
	ShutdownGrace time.Duration

	// ProgressInterval is how often a command's progress is actually sent
	// (REST_API_ENDPOINTS.md §3.3: "수집 1초 / 전송 5초"). Collection stays
	// at one second, so the screen keeps moving while the request count
	// drops to a fifth.
	ProgressInterval time.Duration
	// ProgressKeepalive re-sends the last percentage when nothing changed,
	// so rest-api can tell "stuck" from "gone". 0 disables it.
	ProgressKeepalive time.Duration
	// ProgressQueueMax bounds how many of one command's lines wait in memory
	// between sends. The queue exists because every vendor line now carries
	// its own text and dropping all but the last one threw the history away;
	// the bound exists because a program that floods stdout must not grow
	// the agent's memory without limit. Overflow drops the **oldest** line,
	// which keeps the live percentage correct and leaves the gap in the
	// history - rest-api treats that table as a sample, not a transcript.
	ProgressQueueMax int
	// ProgressBatchMax bounds one request. rest-api rejects a batch over its
	// own limit (REPORT_PROGRESS_BATCH_MAX, 500) with 422, which would lose
	// every item in it, so this stays well under that and the remainder
	// waits for the next send.
	ProgressBatchMax int
	// ProgressStderrQueueMax bounds a command's **stderr** queue, kept apart
	// from the stdout one on purpose: overflow drops the oldest, and stderr
	// matters most exactly when stdout is loudest. One queue would let a
	// flood of ordinary output evict the error lines that explain the
	// failure (agreed with the receiving side, 2026-10-06).
	ProgressStderrQueueMax int

	// OnUnauthorized is called when rest-api answers 401: the VM's token was
	// revoked or expired and the agent has to register again (§3.3). The
	// report itself is kept and goes out with the new token.
	OnUnauthorized func()
}

// DefaultIdleInterval is the quiet-period re-check.
const DefaultIdleInterval = 30 * time.Second

// DefaultShutdownGrace bounds the flush at shutdown. It is short on purpose:
// a service manager stopping the agent will not wait for a dead rest-api, and
// anything still queued is on disk anyway.
const DefaultShutdownGrace = 5 * time.Second

// The progress cadence agreed with rest-api (§3.3).
const (
	// 1초다. **b18 전에는 5초였다** — 받는 쪽이 항목당 왕복 5회라 200줄 배치면
	// 1,000회였고 그래서 묶었다. 지금은 왕복 5~6회에 중앙값 6ms 이므로(실측
	// 2026-10-06) 그 근거가 없고, 1초로 내리면 화면이 뭉치지 않고 **끊길 때
	// 날아가는 줄이 5줄에서 1줄로 줄어든다.**
	DefaultProgressInterval  = 1 * time.Second
	DefaultProgressKeepalive = 30 * time.Second
)

// The bounds on the progress queue. A measured backup run prints 210 lines in
// about five minutes (2026-09-30), so at the 5 s cadence a batch holds four
// or five lines and neither bound is reached - they are there for a program
// that misbehaves, not for the normal case.
const (
	DefaultProgressQueueMax = 512
	DefaultProgressBatchMax = 200
	// Smaller on purpose: stderr is normally empty (0 bytes in every measured
	// run), so a queue this size only fills when something is wrong, and then
	// the **first** lines are the ones worth keeping.
	DefaultProgressStderrQueueMax = 128
)

// Reporter is the V6 reporting pipeline: a durable queue, one sender and one
// goroutine that keeps trying.
//
// Ordering: durable events go out oldest first and a retryable failure stops
// the drain, so rest-api never sees "done" before "started" for the same
// command. Progress is outside that order - it carries no meaning once it is
// stale.
type Reporter struct {
	outbox *Outbox
	sender Sender
	log    Logf
	now    func() time.Time
	b      *backoff.Backoff
	idle   time.Duration
	grace  time.Duration

	every     time.Duration
	keepalive time.Duration
	queueMax  int
	batchMax  int
	errMax    int
	onAuth    func()

	mu sync.Mutex
	// progress holds one command's unsent lines in the order the program
	// printed them, lastSent the last one that went out and when.
	//
	// **This used to be one slot per command** and everything but the newest
	// value was dropped ("superseded progress is dropped, never queued").
	// That was right while a progress report was only a percentage: the one
	// before it was simply a worse version of the same fact. It stopped being
	// right when the vendor's own line started riding along (Event.Raw) -
	// each line is then a different fact, and keeping only the last one threw
	// away the sentences that say what the job was doing.
	//
	// It is still best effort. The queue is bounded and nothing here reaches
	// the durable outbox: a program that floods stdout must not compete for
	// disk with started/done/failed, which are the reports a migration cannot
	// be reconstructed without.
	progress map[int64][]Event
	// stderrQ is the same shape, kept separate so the two cannot evict each
	// other (see Options.ProgressStderrQueueMax).
	stderrQ  map[int64][]Event
	lastSent map[int64]Event
	lastAt   map[int64]time.Time
	// finished marks commands whose terminal event has gone out while lines
	// were still queued. Their remainder is sent, but nothing about them is
	// remembered afterwards - a finished command must not get a keepalive.
	finished map[int64]struct{}
	closed   bool

	wake    chan struct{}
	stopped chan struct{}
	once    sync.Once
	stats   Stats
}

// New builds a Reporter. Start must be called to run the retry loop; Flush
// works without it (that is what the startup drain and the tests use).
func New(opts Options) *Reporter {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Log == nil {
		opts.Log = func(string, ...interface{}) {}
	}
	if opts.Backoff == nil {
		opts.Backoff = backoff.New()
	}
	if opts.IdleInterval <= 0 {
		opts.IdleInterval = DefaultIdleInterval
	}
	if opts.ShutdownGrace <= 0 {
		opts.ShutdownGrace = DefaultShutdownGrace
	}
	if opts.ProgressInterval < 0 {
		opts.ProgressInterval = 0
	}
	if opts.ProgressInterval == 0 {
		opts.ProgressInterval = DefaultProgressInterval
	}
	if opts.ProgressKeepalive == 0 {
		opts.ProgressKeepalive = DefaultProgressKeepalive
	}
	if opts.ProgressQueueMax <= 0 {
		opts.ProgressQueueMax = DefaultProgressQueueMax
	}
	if opts.ProgressBatchMax <= 0 {
		opts.ProgressBatchMax = DefaultProgressBatchMax
	}
	if opts.ProgressStderrQueueMax <= 0 {
		opts.ProgressStderrQueueMax = DefaultProgressStderrQueueMax
	}
	return &Reporter{
		outbox: opts.Outbox, sender: opts.Sender, log: opts.Log, now: opts.Now,
		b: opts.Backoff, idle: opts.IdleInterval, grace: opts.ShutdownGrace,
		every: opts.ProgressInterval, keepalive: opts.ProgressKeepalive,
		queueMax: opts.ProgressQueueMax, batchMax: opts.ProgressBatchMax,
		errMax:   opts.ProgressStderrQueueMax,
		onAuth:   opts.OnUnauthorized,
		progress: map[int64][]Event{},
		stderrQ:  map[int64][]Event{},
		lastSent: map[int64]Event{},
		finished: map[int64]struct{}{},
		lastAt:   map[int64]time.Time{},
		wake:     make(chan struct{}, 1),
		stopped:  make(chan struct{}),
	}
}

// Stats exposes the counters.
func (r *Reporter) Stats() *Stats { return &r.stats }

// Pending is how many durable reports are still waiting.
func (r *Reporter) Pending() int {
	if r.outbox == nil {
		return 0
	}
	return r.outbox.Len()
}

// Report implements Sink. The event is on disk before this returns.
func (r *Reporter) Report(e Event) {
	if e.At == "" {
		e.At = stamp(r.now())
	}
	if !e.Durable() {
		r.Progress(e)
		return
	}
	switch e.Type {
	case TypeDone, TypeFailed, TypeInterrupted:
		// The command is over: the keepalive must stop, or the agent would
		// report progress for a finished job. **The queued lines stay.**
		r.finishProgress(e.CommandID)
	}
	r.stats.Queued.Add(1)
	if r.outbox == nil {
		return
	}
	dropped, err := r.outbox.Append(e)
	if err != nil {
		// The report is now only in memory and will be lost on a restart.
		// There is nothing better to do than say so: refusing the command
		// afterwards would be worse.
		r.log("cannot journal the %s report of command %d in %s: %v",
			e.Type, e.CommandID, r.outbox.Path(), err)
	}
	if dropped > 0 {
		r.stats.Overflowed.Add(int64(dropped))
		r.log("%s is full (%d events): %d oldest report(s) dropped - rest-api has been unreachable "+
			"for too long", r.outbox.Path(), r.outbox.Len(), dropped)
	}
	r.signal()
}

// Progress implements Sink: latest-only, per command.
func (r *Reporter) Progress(e Event) {
	if e.At == "" {
		e.At = stamp(r.now())
	}
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return
	}
	if e.Stream == "stderr" {
		q := r.stderrQ[e.CommandID]
		if n := len(q); n > 0 && q[n-1].Key == e.Key {
			e.Key += ":" + strconv.Itoa(n)
		}
		q = append(q, e)
		if over := len(q) - r.errMax; over > 0 {
			q = q[over:]
			r.stats.Skipped.Add(int64(over))
		}
		r.stderrQ[e.CommandID] = q
		r.mu.Unlock()
		r.signal()
		return
	}
	q := r.progress[e.CommandID]
	// Two lines in the same nanosecond would carry the same key, and
	// rest-api keys its history on it - the second one would be dropped
	// there as a duplicate, silently. Nudging the key is cheaper than
	// finding out later that a line is missing.
	if n := len(q); n > 0 && q[n-1].Key == e.Key {
		e.Key += ":" + strconv.Itoa(n)
	}
	q = append(q, e)
	// Overflow drops the oldest: the newest line is what the live percentage
	// is read from, and a gap at the start of a flood is the cheaper loss.
	if over := len(q) - r.queueMax; over > 0 {
		q = q[over:]
		r.stats.Skipped.Add(int64(over))
	}
	r.progress[e.CommandID] = q
	r.mu.Unlock()
	r.signal()
}

// finishProgress stops a finished command's keepalive **without discarding
// the lines it has not sent yet**.
//
// It used to delete the queue as well, and that was right while the queue was
// one slot holding the newest percentage: the command was over, so the
// percentage was stale, and the done event carried the outcome anyway.
//
// It stopped being right when the queue became a history (b11). Measured on
// migration 52: the vendor printed its four closing lines - `monit 100` for
// root, boot and efi, then the `summary` - within one second of exiting, they
// were queued waiting for the 5 s send window, and the done event threw three
// of them away. Those are **the most useful lines in the run**: the ones that
// say each item finished. migration 51 kept all four only because the send
// window happened to fall differently (14 rows against 52's 10).
//
// Dropping lastSent and lastAt is what stops the keepalive; dropping lastAt
// also lets the remainder go out on the next pass without waiting for the
// interval, which is what we want at completion. `finished` then keeps
// sendProgress from re-remembering the command and reviving the keepalive.
func (r *Reporter) finishProgress(commandID int64) {
	r.mu.Lock()
	delete(r.lastSent, commandID)
	delete(r.lastAt, commandID)
	if len(r.progress[commandID]) > 0 || len(r.stderrQ[commandID]) > 0 {
		r.finished[commandID] = struct{}{}
	}
	r.mu.Unlock()
	// The lines are due now: wake the loop rather than wait for the idle tick.
	r.signal()
}

// signal wakes the loop without ever blocking the caller.
func (r *Reporter) signal() {
	select {
	case r.wake <- struct{}{}:
	default:
	}
}

// Start runs the retry loop until ctx is done.
func (r *Reporter) Start(ctx context.Context) {
	go r.loop(ctx)
}

func (r *Reporter) loop(ctx context.Context) {
	defer close(r.stopped)
	t := time.NewTimer(r.idle)
	defer t.Stop()
	for {
		delay := r.drain(ctx)
		if ctx.Err() != nil {
			return
		}
		if delay <= 0 {
			delay = r.idle
		}
		if !t.Stop() {
			select {
			case <-t.C:
			default:
			}
		}
		t.Reset(delay)
		select {
		case <-ctx.Done():
			return
		case <-r.wake:
		case <-t.C:
		}
	}
}

// drain sends what it can. It returns the delay before the next attempt when
// something is still queued, or 0 when the queue is empty.
func (r *Reporter) drain(ctx context.Context) time.Duration {
	if r.sender == nil {
		// Nothing is configured (no report_url). The events stay in the
		// outbox - filling report_url in later is all it takes to see what
		// happened in the meantime - and nothing is attempted or logged.
		r.dropProgress()
		if r.Pending() > 0 {
			return r.idle
		}
		return 0
	}
	wait := r.sendProgress(ctx)
	if r.outbox == nil {
		return wait
	}
	for _, e := range r.outbox.Pending() {
		if ctx.Err() != nil {
			return 0
		}
		err := r.send(ctx, e)
		if err == nil {
			r.stats.Sent.Add(1)
			r.b.Reset()
			if aerr := r.outbox.Ack(e.Key); aerr != nil {
				// The event was delivered but the line is still on disk: the
				// resend after a restart carries the same idempotency key.
				r.log("report %s was delivered but cannot be removed from %s: %v",
					e.Key, r.outbox.Path(), aerr)
			}
			continue
		}
		if ctx.Err() != nil {
			return 0
		}
		if Unauthorized(err) {
			// The token is gone. Registration produces a new one; the report
			// stays queued and goes out with it.
			r.stats.Retries.Add(1)
			r.outbox.Touch(e.Key, e.Attempts+1)
			r.log("rest-api refused the token (401) while reporting %s of command %d; registering again",
				e.Type, e.CommandID)
			if r.onAuth != nil {
				r.onAuth()
			}
			return min2(r.b.Next(), wait)
		}
		if Permanent(err) {
			r.stats.Refused.Add(1)
			r.log("rest-api refused the %s report of command %d and it will not be retried: %v",
				e.Type, e.CommandID, err)
			_ = r.outbox.Ack(e.Key)
			continue
		}
		// Retryable: stop here so the order per command is kept.
		attempts := e.Attempts + 1
		r.outbox.Touch(e.Key, attempts)
		r.stats.Retries.Add(1)
		d := r.b.Next()
		r.log("cannot report %s of command %d (attempt %d): %v; retrying in %s (%d report(s) queued)",
			e.Type, e.CommandID, attempts, err, d.Round(time.Millisecond), r.outbox.Len())
		return min2(d, wait)
	}
	return wait
}

// min2 is the sooner of two delays, ignoring zero ("nothing waiting").
func min2(a, b time.Duration) time.Duration {
	switch {
	case a <= 0:
		return b
	case b <= 0:
		return a
	case a < b:
		return a
	}
	return b
}

// dropProgress throws away the progress slots when there is nowhere to send
// them. They are never queued (plan §2).
func (r *Reporter) dropProgress() {
	r.mu.Lock()
	n := 0
	for _, q := range r.progress {
		n += len(q)
	}
	for _, q := range r.stderrQ {
		n += len(q)
	}
	r.progress = map[int64][]Event{}
	r.stderrQ = map[int64][]Event{}
	r.mu.Unlock()
	if n > 0 {
		r.stats.Skipped.Add(int64(n))
	}
}

// sendProgress ships one batch of progress, best effort, respecting the
// agreed cadence: at most one send per command per ProgressInterval, and a
// repeat of the last value every ProgressKeepalive so that a silent job can
// be told from a dead one.
//
// It returns how long until something is due again, or 0 when nothing is.
func (r *Reporter) sendProgress(ctx context.Context) time.Duration {
	now := r.now()
	batch, wait := r.dueProgress(now)
	if len(batch) == 0 {
		return wait
	}
	err := r.sendBatch(ctx, batch)

	// **Remembered whether or not it was delivered.** lastSent feeds the
	// keepalive and lastAt gates the interval, and both are about what this
	// agent has *attempted*, not about what arrived.
	//
	// Keeping them at the last **successful** batch is what produced the
	// migration 51 rewind (reproduced in
	// TestAKeepaliveMustNotBroadcastAValueOlderThanWhatWasAlreadyAttempted):
	// a request that rest-api processed but whose response was lost reads as
	// a failure here, the newer lines are dropped, and the keepalive then
	// broadcasts a value **older than what the server already has** - walking
	// its percentage backwards. The same staleness made the interval look
	// bypassed, because the gate was still measuring from an older attempt.
	//
	// Dropped progress is dropped (plan §2: by the time the link is back this
	// percentage is wrong). But having dropped it, reverting to a value we
	// know is stale and re-broadcasting it is strictly worse than saying
	// nothing - and a keepalive cannot say nothing, so it must say the newest
	// thing we know.
	r.mu.Lock()
	for _, e := range batch {
		if e.Keepalive {
			// A keepalive is not news; it must not become the remembered
			// value, or its own `keepalive` flag would make the next repeat
			// look like a report.
			continue
		}
		if e.Stream != "" {
			// **stderr never becomes the remembered value.** lastSent feeds
			// the keepalive, and a keepalive built from a stderr line would
			// broadcast an error sentence as the job's current state.
			continue
		}
		if _, done := r.finished[e.CommandID]; done {
			// Its terminal event has already gone out. Send the lines, but
			// remember nothing - otherwise the keepalive comes back for a
			// command that is over.
			continue
		}
		// Dropping raw here is what makes every keepalive built from this
		// value raw-free (see dueProgress).
		e.Raw = nil
		r.lastSent[e.CommandID] = e
	}
	for _, e := range batch {
		if _, done := r.finished[e.CommandID]; done {
			continue
		}
		r.lastAt[e.CommandID] = now
	}
	// Stop tracking a finished command once its last line has gone - but
	// **after** the two loops above, or they would remember it again and the
	// keepalive would come back for a command that is over.
	for _, e := range batch {
		if _, done := r.finished[e.CommandID]; !done {
			continue
		}
		if len(r.progress[e.CommandID]) == 0 && len(r.stderrQ[e.CommandID]) == 0 {
			delete(r.finished, e.CommandID)
		}
	}
	r.mu.Unlock()

	if err != nil {
		r.stats.Skipped.Add(int64(len(batch)))
		// **Lines, not commands.** Before b11 a batch held one item per
		// command and the two counts were the same; now one command's whole
		// window rides together, so saying "command(s)" understates a drop
		// by an order of magnitude. The status is in err - a 4xx means
		// rest-api refused it permanently, and it may have applied part of
		// the batch before refusing, so this line is the only local record
		// that those lines existed.
		r.log("progress: %d line(s) of %d command(s) not delivered and dropped: %v",
			len(batch), countCommands(batch), err)
		if Unauthorized(err) && r.onAuth != nil {
			r.onAuth()
		}
		return min2(r.every, wait)
	}
	r.stats.Progress.Add(int64(len(batch)))
	return min2(r.every, wait)
}

// dueProgress picks what may go out now and says when the next one is due.
func (r *Reporter) dueProgress(now time.Time) ([]Event, time.Duration) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var batch []Event
	var wait time.Duration
	for id, q := range r.progress {
		last, seen := r.lastAt[id]
		if seen && now.Sub(last) < r.every {
			wait = min2(wait, r.every-now.Sub(last))
			continue
		}
		room := r.batchMax - len(batch)
		if room <= 0 {
			// The batch is full. What is left stays queued and goes out on
			// the next send rather than riding a request rest-api would
			// reject whole.
			wait = min2(wait, r.every)
			break
		}
		if len(q) > room {
			batch = append(batch, q[:room]...)
			r.progress[id] = q[room:]
			wait = min2(wait, r.every)
			continue
		}
		batch = append(batch, q...)
		delete(r.progress, id)
	}
	// stderr 는 keepalive 가 없고 "현재값" 도 아니다. 간격만 지켜 내보낸다.
	for id, q := range r.stderrQ {
		last, seen := r.lastAt[id]
		if seen && now.Sub(last) < r.every {
			wait = min2(wait, r.every-now.Sub(last))
			continue
		}
		room := r.batchMax - len(batch)
		if room <= 0 {
			wait = min2(wait, r.every)
			break
		}
		if len(q) > room {
			batch = append(batch, q[:room]...)
			r.stderrQ[id] = q[room:]
			wait = min2(wait, r.every)
			continue
		}
		batch = append(batch, q...)
		delete(r.stderrQ, id)
	}
	if r.keepalive > 0 {
		for id, e := range r.lastSent {
			if _, pending := r.progress[id]; pending {
				continue
			}
			if inBatch(batch, id) {
				continue
			}
			since := now.Sub(r.lastAt[id])
			if since < r.keepalive {
				wait = min2(wait, r.keepalive-since)
				continue
			}
			if len(batch) >= r.batchMax {
				wait = min2(wait, r.every)
				break
			}
			// The same value again, with a new key and timestamp: rest-api
			// keys on idempotency_key, so a repeat must not look like the
			// report it repeats.
			//
			// **It carries no raw line.** A keepalive says "still alive, same
			// value", not "the program printed this" - and rest-api inserts a
			// history row for every item that has a raw. Repeating it would
			// write the same vendor sentence again every 30 s and invent a
			// transcript the program never produced.
			e.Key = progressKey(e.VMID, e.CommandID, now)
			e.At = stamp(now)
			e.Raw = nil
			e.Keepalive = true
			batch = append(batch, e)
		}
	}
	// **Stable**, and that is not a detail. The batch now holds several lines
	// of the same command and their order is the order the program printed
	// them; rest-api sorts by `at`, which is second-resolution, so lines from
	// the same second keep whatever order they arrive in. An unstable sort
	// here would shuffle a command's own sentences.
	sort.SliceStable(batch, func(i, j int) bool { return batch[i].CommandID < batch[j].CommandID })
	return batch, wait
}

// countCommands is how many distinct commands a batch touches, for the log
// line that reports a drop.
func countCommands(batch []Event) int {
	seen := map[int64]struct{}{}
	for _, e := range batch {
		seen[e.CommandID] = struct{}{}
	}
	return len(seen)
}

func inBatch(batch []Event, commandID int64) bool {
	for _, e := range batch {
		if e.CommandID == commandID {
			return true
		}
	}
	return false
}

// sendBatch uses the batch endpoint when the sender has one (the HTTP sender
// does; a test double need not).
func (r *Reporter) sendBatch(ctx context.Context, batch []Event) error {
	if r.sender == nil {
		return ErrNoSender
	}
	if bs, ok := r.sender.(BatchSender); ok {
		return bs.SendProgress(ctx, batch)
	}
	for _, e := range batch {
		if err := r.sender.Send(ctx, e); err != nil {
			return err
		}
	}
	return nil
}

func (r *Reporter) send(ctx context.Context, e Event) error {
	if r.sender == nil {
		return ErrNoSender
	}
	return r.sender.Send(ctx, e)
}

// Flush tries to empty the queue once, synchronously. It returns how many
// events are still pending.
//
// Used at startup (everything that happened while the agent was down goes out
// before the first command runs) and at shutdown.
func (r *Reporter) Flush(ctx context.Context) int {
	r.drain(ctx)
	return r.Pending()
}

// Prune applies the retention window. Reports older than it are dropped -
// loudly, because rest-api will now never see them.
func (r *Reporter) Prune() {
	if r.outbox == nil {
		return
	}
	dropped, err := r.outbox.Prune()
	if err != nil {
		r.log("cannot prune %s: %v", r.outbox.Path(), err)
		return
	}
	if dropped > 0 {
		r.stats.Expired.Add(int64(dropped))
		r.log("%s: %d report(s) dropped after the retention window - rest-api never received them",
			r.outbox.Path(), dropped)
	}
}

// Close stops the loop and makes a last, time-bounded attempt to empty the
// queue. Whatever is left stays in state/outbox.jsonl for the next start.
func (r *Reporter) Close() {
	r.once.Do(func() {
		r.mu.Lock()
		r.closed = true
		r.mu.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), r.grace)
		defer cancel()
		if left := r.Flush(ctx); left > 0 {
			r.log("%d report(s) still queued in %s; they go out at the next start",
				left, r.outbox.Path())
		}
	})
}

// Wait blocks until the loop started by Start has returned.
func (r *Reporter) Wait() { <-r.stopped }
