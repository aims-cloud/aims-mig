package state

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"time"

	"mig-agent/internal/fileutil"
)

// Outcome values recorded in seen.jsonl.
const (
	OutcomeDone        = "done"
	OutcomeFailed      = "failed"
	OutcomeUnknownKind = "unknown_kind"
)

// Record is one line of state/seen.jsonl.
//
// Delivery from the MQ is at-least-once and de-duplication is the VM's job
// (contract v3 §2.2), so every command the agent has *finished* is journalled
// here. A command found here is never run a second time - it is only
// acknowledged again.
//
// # Why MessageID and not command_id
//
// command_id is `vm_command.nID`, an AUTO_INCREMENT that **restarts at 1 when
// the management VM is reinstalled**. Keyed on it alone, an old journal makes
// the new site's completely unrelated commands 1, 2, 3 look finished, and the
// agent acknowledges them without running them - the migration then hangs with
// no error anywhere. MessageID is the envelope's `id`, a uuid4 the MQ picks once
// at enqueue (`core/commands.py:172`) and never rewrites, so it does not
// collide across reinstalls and is stable across redeliveries.
//
// Records written before this field existed have no MessageID; see Lookup for
// how they are still honoured without reopening the collision.
type Record struct {
	CommandID int64  `json:"command_id"`
	MessageID string `json:"message_id,omitempty"`
	Seq       int64  `json:"seq"`
	Kind      string `json:"kind"`
	Request   string `json:"request,omitempty"`
	Outcome   string `json:"outcome"`
	Reason    string `json:"reason,omitempty"`
	At        string `json:"at"` // RFC3339 UTC, also the retention clock
}

// Seen is the in-memory index of seen.jsonl plus the append-only file.
type Seen struct {
	path      string
	retention time.Duration
	now       func() time.Time
	byID      map[int64]Record
	byMsg     map[string]Record // only records that carry a MessageID
	bad       int               // unparsable lines found while loading
}

// OpenSeen loads the journal. Unparsable lines are skipped and counted rather
// than fatal: a torn last line after a power cut must not stop the agent.
// retention <= 0 disables pruning.
func OpenSeen(path string, retention time.Duration, now func() time.Time) (*Seen, error) {
	if now == nil {
		now = time.Now
	}
	s := &Seen{path: path, retention: retention, now: now,
		byID: map[int64]Record{}, byMsg: map[string]Record{}}
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return s, nil
		}
		return nil, err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var rec Record
		if err := json.Unmarshal(line, &rec); err != nil || rec.CommandID <= 0 {
			s.bad++
			continue
		}
		s.index(rec)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return s, nil
}

// index puts one record into both maps. A record without a MessageID is a
// legacy line and reachable only through the command_id map.
func (s *Seen) index(rec Record) {
	s.byID[rec.CommandID] = rec
	if rec.MessageID != "" {
		s.byMsg[rec.MessageID] = rec
	}
}

// BadLines is the number of unparsable lines skipped at load time.
func (s *Seen) BadLines() int { return s.bad }

// Len is the number of distinct commands remembered.
func (s *Seen) Len() int { return len(s.byID) }

// Get returns the record for a command, if it has been processed.
//
// Prefer Lookup when an envelope is in hand: command_id is not unique across a
// management-VM reinstall (see Record).
func (s *Seen) Get(commandID int64) (Record, bool) {
	rec, ok := s.byID[commandID]
	return rec, ok
}

// Lookup finds the record for a delivered envelope.
//
// messageID is the envelope's `id`. The rule is deliberately asymmetric:
//
//   - with a messageID, the uuid map decides. It is the only key that survives a
//     management-VM reinstall, so a hit here is trustworthy.
//   - a miss then falls back to the command_id map **only for a legacy record**
//     (one written before MessageID existed). Without that fallback an upgrade
//     would forget everything the agent had already finished and could re-run a
//     command that was redelivered because its ack never landed.
//   - a record that *has* a MessageID is never matched by command_id. That is
//     what shuts the collision: the new site's command 7 cannot be answered by
//     the old site's command 7.
//
// So the collision window is only ever "legacy records that have not aged out
// of the retention window yet", and it closes by itself. `--reset-state` closes
// it immediately, which is the documented way to re-point an agent anyway.
func (s *Seen) Lookup(messageID string, commandID int64) (Record, bool) {
	if messageID != "" {
		if rec, ok := s.byMsg[messageID]; ok {
			return rec, true
		}
		if rec, ok := s.byID[commandID]; ok && rec.MessageID == "" {
			return rec, true
		}
		return Record{}, false
	}
	return s.Get(commandID)
}

// Has reports whether the command has already been processed.
func (s *Seen) Has(commandID int64) bool {
	_, ok := s.byID[commandID]
	return ok
}

// Add appends a record and indexes it. The append is fsynced before the
// caller acknowledges anything, so a crash cannot lose the fact that a
// command already ran.
func (s *Seen) Add(rec Record) error {
	if rec.At == "" {
		rec.At = s.now().UTC().Format(time.RFC3339)
	}
	line, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	if err := fileutil.AppendLine(s.path, line, fileutil.FileMode); err != nil {
		return err
	}
	s.index(rec)
	return nil
}

// Prune drops records older than the retention window and rewrites the file
// atomically. It also compacts superseded duplicate lines for the same id.
// Returns the number of records dropped.
func (s *Seen) Prune() (int, error) {
	if s.retention <= 0 {
		return 0, nil
	}
	cutoff := s.now().UTC().Add(-s.retention)
	kept := make(map[int64]Record, len(s.byID))
	dropped := 0
	for id, rec := range s.byID {
		at, err := time.Parse(time.RFC3339, rec.At)
		if err != nil {
			kept[id] = rec // unreadable timestamp: keep, never lose a de-dup entry by accident
			continue
		}
		if at.Before(cutoff) {
			dropped++
			continue
		}
		kept[id] = rec
	}
	if dropped == 0 && s.bad == 0 && !s.needsCompaction() {
		return 0, nil
	}
	var buf bytes.Buffer
	for _, rec := range sortedBySeq(kept) {
		line, err := json.Marshal(rec)
		if err != nil {
			return 0, err
		}
		buf.Write(line)
		buf.WriteByte('\n')
	}
	if err := fileutil.WriteFile(s.path, buf.Bytes(), fileutil.FileMode); err != nil {
		return 0, err
	}
	s.byID = kept
	s.byMsg = make(map[string]Record, len(kept))
	for _, rec := range kept {
		if rec.MessageID != "" {
			s.byMsg[rec.MessageID] = rec
		}
	}
	s.bad = 0
	return dropped, nil
}

// needsCompaction reports whether the file has more lines than distinct ids.
func (s *Seen) needsCompaction() bool {
	f, err := os.Open(s.path)
	if err != nil {
		return false
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	lines := 0
	for sc.Scan() {
		if len(bytes.TrimSpace(sc.Bytes())) > 0 {
			lines++
		}
	}
	return lines > len(s.byID)
}

func sortedBySeq(m map[int64]Record) []Record {
	out := make([]Record, 0, len(m))
	for _, rec := range m {
		out = append(out, rec)
	}
	for i := 1; i < len(out); i++ { // insertion sort: the journal is small
		for j := i; j > 0 && out[j].CommandID < out[j-1].CommandID; j-- {
			out[j], out[j-1] = out[j-1], out[j]
		}
	}
	return out
}
