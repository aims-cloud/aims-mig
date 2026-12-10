package report

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"sync"
	"time"

	"mig-agent/internal/fileutil"
)

// DefaultMaxEvents bounds state/outbox.jsonl. A VM whose rest-api never comes
// back must not fill its own disk (the whole reason V6 exists is that the
// disk filling up is what took this platform down once already).
const DefaultMaxEvents = 1000

// Outbox is the durable queue of unsent reports: state/outbox.jsonl.
//
// Append is fsynced before the caller is told the report is accepted, so the
// order is always
//
//	event happens -> outbox.jsonl (fsynced) -> POST -> line removed
//
// A crash anywhere in that chain leaves the event in the file, which is why
// the keys are deterministic: the resend after the restart carries the same
// idempotency key as the attempt that may already have arrived.
type Outbox struct {
	path      string
	max       int
	retention time.Duration
	now       func() time.Time

	mu      sync.Mutex
	pending []Event
	bad     int
}

// OpenOutbox loads the journal. Unparsable lines are skipped and counted, not
// fatal: a torn last line after a power cut must not stop the agent.
// max <= 0 uses DefaultMaxEvents; retention <= 0 disables pruning.
func OpenOutbox(path string, max int, retention time.Duration, now func() time.Time) (*Outbox, error) {
	if now == nil {
		now = time.Now
	}
	if max <= 0 {
		max = DefaultMaxEvents
	}
	o := &Outbox{path: path, max: max, retention: retention, now: now}
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return o, nil
		}
		return nil, err
	}
	defer f.Close()
	byKey := map[string]int{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var e Event
		if err := json.Unmarshal(line, &e); err != nil || e.Key == "" || e.Type == "" {
			o.bad++
			continue
		}
		if i, ok := byKey[e.Key]; ok {
			o.pending[i] = e // a later line for the same key supersedes it
			continue
		}
		byKey[e.Key] = len(o.pending)
		o.pending = append(o.pending, e)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return o, nil
}

// BadLines is the number of unparsable lines skipped at load time.
func (o *Outbox) BadLines() int { o.mu.Lock(); defer o.mu.Unlock(); return o.bad }

// Len is the number of events waiting to be sent.
func (o *Outbox) Len() int { o.mu.Lock(); defer o.mu.Unlock(); return len(o.pending) }

// Path is the journal file.
func (o *Outbox) Path() string { return o.path }

// Append stores one event. It returns how many old events had to be dropped
// to stay under the cap - a number the caller is expected to log loudly,
// because a dropped report is the one thing this package promises not to do.
func (o *Outbox) Append(e Event) (int, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if e.FirstTry == "" {
		e.FirstTry = stamp(o.now())
	}
	dropped := 0
	for i, p := range o.pending {
		if p.Key == e.Key {
			// Same key: this is the same report with more information
			// (another attempt, a filled-in detail). Replace it in place.
			o.pending[i] = e
			return 0, o.rewriteLocked()
		}
	}
	o.pending = append(o.pending, e)
	if len(o.pending) > o.max {
		dropped = len(o.pending) - o.max
		o.pending = append([]Event(nil), o.pending[dropped:]...)
		if err := o.rewriteLocked(); err != nil {
			return dropped, err
		}
		return dropped, nil
	}
	line, err := json.Marshal(e)
	if err != nil {
		return 0, err
	}
	return 0, fileutil.AppendLine(o.path, line, fileutil.FileMode)
}

// Pending returns a copy of the queue, oldest first.
func (o *Outbox) Pending() []Event {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]Event(nil), o.pending...)
}

// Ack removes a delivered event and rewrites the file atomically.
func (o *Outbox) Ack(key string) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	kept := o.pending[:0:0]
	found := false
	for _, e := range o.pending {
		if e.Key == key {
			found = true
			continue
		}
		kept = append(kept, e)
	}
	if !found {
		return nil
	}
	o.pending = kept
	return o.rewriteLocked()
}

// Touch records another failed attempt. It only updates memory: the count is
// bookkeeping for the operator and is written out at the next rewrite, so a
// rest-api that is down for an hour does not cause an fsync per retry.
func (o *Outbox) Touch(key string, attempts int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	for i := range o.pending {
		if o.pending[i].Key == key {
			o.pending[i].Attempts = attempts
			return
		}
	}
}

// Prune drops events whose first attempt is older than the retention window.
// It returns how many were dropped - again, something to log: these are
// reports rest-api will now never receive.
func (o *Outbox) Prune() (int, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.retention <= 0 {
		if o.bad > 0 {
			o.bad = 0
			return 0, o.rewriteLocked()
		}
		return 0, nil
	}
	cutoff := o.now().UTC().Add(-o.retention)
	kept := o.pending[:0:0]
	dropped := 0
	for _, e := range o.pending {
		clock := e.FirstTry
		if clock == "" {
			clock = e.At
		}
		at, err := time.Parse(time.RFC3339, clock)
		if err != nil {
			kept = append(kept, e) // unreadable timestamp: never drop by accident
			continue
		}
		if at.Before(cutoff) {
			dropped++
			continue
		}
		kept = append(kept, e)
	}
	if dropped == 0 && o.bad == 0 {
		return 0, nil
	}
	o.pending = kept
	o.bad = 0
	return dropped, o.rewriteLocked()
}

// rewriteLocked writes the whole queue atomically (tmp + rename + fsync).
func (o *Outbox) rewriteLocked() error {
	var buf bytes.Buffer
	for _, e := range o.pending {
		line, err := json.Marshal(e)
		if err != nil {
			return err
		}
		buf.Write(line)
		buf.WriteByte('\n')
	}
	return fileutil.WriteFile(o.path, buf.Bytes(), fileutil.FileMode)
}
