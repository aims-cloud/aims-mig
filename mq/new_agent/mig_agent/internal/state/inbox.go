package state

import (
	"encoding/json"
	"fmt"
	"os"
	"time"

	"mig-agent/internal/fileutil"
)

// Inbox is state/inbox.json: the "after" cursor of the long-poll.
//
// After is the seq of the last command the agent has **finished processing**,
// never the last one received (contract v3 §2: "`after` 는 처리가 끝난 뒤에
// 올린다. 받자마자 올리면 재부팅 때 명령을 잃는다"). It is also an implicit
// ack on the server side, so raising it early would tell the MQ that a command
// was handled when it was not.
// # The cursor only means something against one backend
//
// After is a seq in **one** MQ's `vm_command` numbering. Point the agent at a
// different management VM and the number keeps its value while losing its
// meaning: the new queue numbers from 1, so a carried-over cursor is **ahead of
// everything the new backend will ever issue**. `_FETCH_SQL` selects on
// `nSeq > after`, so those commands are never even delivered - the job hangs
// with no error line anywhere. Measured twice: 2026-12-04 and 2026-12-06.
//
// Backend records which MQ the cursor was counted against so the agent can tell
// that it is meaningless and start from 0 (ForBackend). Resetting is the safe
// direction: at worst the MQ redelivers commands that seen.jsonl then filters.
type Inbox struct {
	After     int64  `json:"after"`
	UpdatedAt string `json:"updated_at"`
	// Backend is the MQ base URL this cursor was counted against. Empty in
	// files written before this field existed, which is treated as "unknown"
	// and left alone - see ForBackend.
	Backend string `json:"backend,omitempty"`
	// LastCommandID is only for humans reading the file / "mig-agent status".
	LastCommandID int64 `json:"last_command_id,omitempty"`
}

// NormalizeBackend makes the stored backend comparable: a trailing slash is not
// a different server.
func NormalizeBackend(base string) string {
	for len(base) > 0 && base[len(base)-1] == '/' {
		base = base[:len(base)-1]
	}
	return base
}

// ForBackend returns the cursor to actually use against backend, and the reason
// it was reset when it was.
//
// The rule is deliberately conservative in one direction only:
//
//   - stored backend matches: use the cursor.
//   - stored backend differs: **the cursor is void**. Start from 0.
//   - stored backend is empty (written by an older agent, so we cannot tell):
//     keep the cursor. Resetting every cursor once on upgrade would replay
//     every unacked command on every machine at once, and seen.jsonl is the
//     only thing standing between that and re-running them.
func (in Inbox) ForBackend(backend string) (Inbox, string) {
	backend = NormalizeBackend(backend)
	stored := NormalizeBackend(in.Backend)
	out := in
	out.Backend = backend
	if stored == "" || stored == backend || in.After == 0 {
		return out, ""
	}
	out.After = 0
	out.LastCommandID = 0
	return out, fmt.Sprintf("the cursor was counted against %s but this agent now talks to %s; "+
		"seq numbers are per-backend, so after=%d would hide every command the new queue issues",
		stored, backend, in.After)
}

// LoadInbox reads the cursor. A missing file is the zero cursor and not an
// error. A corrupt file is an error; the caller decides (the agent moves it
// aside and restarts from 0, which at worst replays commands that the
// duplicate suppression in seen.jsonl then filters).
func LoadInbox(path string) (Inbox, error) {
	var in Inbox
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return Inbox{}, nil
		}
		return Inbox{}, err
	}
	if err := json.Unmarshal(data, &in); err != nil {
		return Inbox{}, fmt.Errorf("%s: %w", path, err)
	}
	if in.After < 0 {
		return Inbox{}, fmt.Errorf("%s: after is negative (%d)", path, in.After)
	}
	return in, nil
}

// SaveInbox atomically writes the cursor.
func SaveInbox(path string, in Inbox, now time.Time) error {
	in.UpdatedAt = now.UTC().Format("2006-01-02T15:04:05.000Z")
	return fileutil.WriteJSON(path, in, fileutil.FileMode)
}

// Quarantine renames a corrupt state file out of the way so the agent can
// start with a fresh one and an operator can still look at the old one.
func Quarantine(path string, now time.Time) (string, error) {
	dst := path + ".bad-" + now.UTC().Format("20060102T150405Z")
	return dst, os.Rename(path, dst)
}
