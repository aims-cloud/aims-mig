package agent

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
)

// CancelSuffix marks a kind as "cancel what is running", e.g. `backup.cancel`.
//
// The suffix is a convention, not a list, so a new cancellable kind needs no
// agent change - only a line in programs.conf and a sender that issues it.
const CancelSuffix = ".cancel"

// DefaultCancelPollInterval is how often the watch asks the MQ whether a cancel
// has arrived. 10s is chosen against the two things it trades off: the vendor's
// own cancel takes 1-2s to land (measured 2026-10-12), so the operator-visible
// delay is dominated by this interval; and every tick is one cheap read-only
// query, so a 30-minute backup costs ~180 of them.
const DefaultCancelPollInterval = 10 * time.Second

// peeker is the slice of mqclient.Client the watch needs. It exists so tests do
// not need a server.
type peeker interface {
	Peek(ctx context.Context, after int64, limit int) (*mqclient.InboxResult, error)
}

// CancelWatch notices a cancel command **while the thing it cancels is still
// running**.
//
// # Why this exists at all
//
// The agent runs commands strictly serially (`Runner.run`'s batch loop). While
// a backup runs - minutes to hours - the next command is not fetched, so a
// cancel sitting in the queue is only seen *after* the backup it was meant to
// stop has finished. Before this, `POST /migrations/:id/stop` therefore stopped
// nothing on the VM: measured on migration 41, the backup kept running while
// `nPercent` stayed frozen and keepalive kept moving `dtProgressAt`, so **the
// timestamps alone made it look healthy forever**.
//
// # Why it peeks instead of fetching
//
// `GET /inbox` cannot be polled: the server increments `nDeliveryCount` on every
// fetch and dead-letters a command after `MAX_DELIVERIES = 10`, so polling it
// during a long run would **kill the queue it is watching**. `GET /inbox/peek`
// leases nothing and mutates nothing.
//
// # What it does with the command
//
// Nothing by itself. It hands the message to `Process`, which is the same path
// the main loop uses - so the cancel is reported, journalled in seen.jsonl and
// acknowledged exactly as any other command. **The cursor is not advanced**,
// because this command is being handled out of order; the main loop will meet
// it later, find it in seen.jsonl and ack it again without re-running it.
type CancelWatch struct {
	Client   peeker
	Log      *logging.Logger
	Interval time.Duration

	// Process runs one command through the normal handler path. It must not
	// advance the cursor.
	Process func(ctx context.Context, msg mqclient.Message)

	// Limit caps one peek. 0 means the server default.
	Limit int
}

// Watch blocks until ctx is done, or until it has processed a cancel for cur.
//
// `after` is the cursor as the main loop knows it, which is **behind** cur
// because cur has not been acked yet. The peek therefore returns cur itself as
// well; matchesCancel skips it.
func (w *CancelWatch) Watch(ctx context.Context, after int64, cur mqclient.Message) {
	if w == nil || w.Client == nil || w.Process == nil {
		return
	}
	iv := w.Interval
	if iv <= 0 {
		iv = DefaultCancelPollInterval
	}
	t := time.NewTicker(iv)
	defer t.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		res, err := w.Client.Peek(ctx, after, w.Limit)
		if err != nil {
			// A failed peek is not an error worth shouting about - the command
			// is still running and the next tick tries again. Debug keeps a
			// 30-minute backup from writing 180 warning lines.
			if w.Log != nil {
				w.Log.Debugf("cancel watch: peek failed: %v", err)
			}
			continue
		}
		for _, m := range res.Messages {
			if !matchesCancel(m, cur) {
				continue
			}
			if w.Log != nil {
				w.Log.Warnf("command %d (%s) is being cancelled by command %d (%s) - running the cancel now, out of order",
					cur.CommandID, cur.Kind, m.CommandID, m.Kind)
			}
			w.Process(ctx, m)
			return
		}
	}
}

// matchesCancel decides whether m cancels cur.
//
// Two ways to say so, in order of strength:
//
//  1. the payload names the command - `{"target_command_id": N}`;
//  2. the envelope's request id matches, which is the migration this command
//     belongs to.
//
// (2) is the fallback because `sRequestID` is already in every envelope, so a
// sender that issues `<kind>.cancel` for the same migration needs no new field.
// It is weaker: a migration with two VMs would match a cancel meant for the
// other one. That is safe here because the MQ only hands a VM its own commands.
func matchesCancel(m, cur mqclient.Message) bool {
	if m.CommandID == cur.CommandID {
		return false // that is the running command itself
	}
	if !strings.HasSuffix(m.Kind, CancelSuffix) {
		return false
	}
	var doc struct {
		TargetCommandID *int64 `json:"target_command_id"`
	}
	if len(m.Payload) > 0 {
		if err := json.Unmarshal(m.Payload, &doc); err == nil && doc.TargetCommandID != nil {
			return *doc.TargetCommandID == cur.CommandID
		}
	}
	return m.Request != "" && m.Request == cur.Request
}

// Cancellable reports whether a running kind is worth watching. A cancel for a
// command that finishes in milliseconds would never arrive in time, and the
// watch would only cost queries.
//
// The rule is the mirror of CancelSuffix: watch `backup.start` when
// `backup.cancel` exists. The caller supplies the lookup so this stays
// independent of the registry.
func Cancellable(kind string, has func(string) bool) bool {
	base := strings.TrimSuffix(kind, ".start")
	if base == kind {
		return false // only `<thing>.start` has a cancel counterpart
	}
	return has(base + CancelSuffix)
}
