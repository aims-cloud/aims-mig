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
type Inbox struct {
	After     int64  `json:"after"`
	UpdatedAt string `json:"updated_at"`
	// LastCommandID is only for humans reading the file / "mig-agent status".
	LastCommandID int64 `json:"last_command_id,omitempty"`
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
