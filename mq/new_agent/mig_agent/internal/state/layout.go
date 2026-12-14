// Package state owns everything under /opt/mig/agent that survives a restart.
//
// Layout (plan §6):
//
//	/opt/mig/agent/            0755
//	  bin/mig-agent            0755
//	  agent.conf               0640   no secrets
//	  state/                   0700   vm.json identity.json token inbox.json
//	                                  seen.jsonl outbox.jsonl jobs/
//	  work/<command_id>/       0700
//	  logs/agent.log           0640
//
// Every write goes through fileutil (tmp + rename, 0600).
package state

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"mig-agent/internal/fileutil"
)

// Layout resolves the paths under the install root.
type Layout struct {
	Root string
}

// NewLayout returns the layout rooted at root.
func NewLayout(root string) Layout { return Layout{Root: root} }

// StateDir holds everything that must survive a restart.
func (l Layout) StateDir() string { return filepath.Join(l.Root, "state") }

// WorkDir holds one directory per command (V5).
func (l Layout) WorkDir() string { return filepath.Join(l.Root, "work") }

// BinDir holds the agent and the bundled portable programs (V7/V8).
func (l Layout) BinDir() string { return filepath.Join(l.Root, "bin") }

// JobsDir holds per-command bookkeeping (V5).
func (l Layout) JobsDir() string { return filepath.Join(l.StateDir(), "jobs") }

// InboxFile stores the last processed seq.
func (l Layout) InboxFile() string { return filepath.Join(l.StateDir(), "inbox.json") }

// SeenFile is the append-only journal of processed commands.
func (l Layout) SeenFile() string { return filepath.Join(l.StateDir(), "seen.jsonl") }

// OutboxFile is the unsent-report journal (V6).
func (l Layout) OutboxFile() string { return filepath.Join(l.StateDir(), "outbox.jsonl") }

// IdentityFile stores the identity self-check material (V4).
func (l Layout) IdentityFile() string { return filepath.Join(l.StateDir(), "identity.json") }

// VMFile is the default location of the VM id.
func (l Layout) VMFile() string { return filepath.Join(l.StateDir(), "vm.json") }

// InventoryFile remembers what was last reported about this machine, so an
// unchanged VM does not re-send its inventory on every start (V11).
func (l Layout) InventoryFile() string { return filepath.Join(l.StateDir(), "inventory.json") }

// JobFile is the per-command bookkeeping file (V5): what was started, with
// which program, and whether a reboot is part of it.
func (l Layout) JobFile(commandID int64) string {
	return filepath.Join(l.JobsDir(), formatID(commandID)+".json")
}

// PortableDir holds the bundled portable programs. Nothing outside this
// directory may be executed (plan §5.1, decision D-B).
func (l Layout) PortableDir() string { return filepath.Join(l.BinDir(), "portable") }

// ManifestFile is bin/MANIFEST.sha256, the hashes every program is checked
// against before it runs.
func (l Layout) ManifestFile() string { return filepath.Join(l.BinDir(), "MANIFEST.sha256") }

// OrphanDir is where state/ goes when the identity self-check decides this
// disk is not the machine the state was written on (plan §5.5 layer 2).
func (l Layout) OrphanDir(now time.Time) string {
	return filepath.Join(l.Root, "state.orphan."+now.UTC().Format("20060102T150405Z"))
}

// QuarantineState renames state/ aside and recreates it empty. The old
// directory is kept, never deleted: it is the evidence that a restored image
// booted with somebody else's identity.
//
// The rename is atomic, so a crash in the middle cannot leave a half-emptied
// state directory in place - the worst case is an orphan directory and a
// missing state/, which Ensure recreates.
func (l Layout) QuarantineState(now time.Time) (string, error) {
	src := l.StateDir()
	if _, err := os.Stat(src); err != nil {
		if os.IsNotExist(err) {
			return "", l.Ensure()
		}
		return "", err
	}
	dst := l.OrphanDir(now)
	for i := 1; ; i++ {
		if _, err := os.Stat(dst); os.IsNotExist(err) {
			break
		}
		if i > 100 {
			return "", fmt.Errorf("cannot find a free name for %s", dst)
		}
		dst = fmt.Sprintf("%s-%d", l.OrphanDir(now), i)
	}
	if err := os.Rename(src, dst); err != nil {
		return "", err
	}
	if err := l.Ensure(); err != nil {
		return dst, err
	}
	return dst, nil
}

// CommandDir is the working directory handed to a command's program (V5).
func (l Layout) CommandDir(commandID int64) string {
	return filepath.Join(l.WorkDir(), formatID(commandID))
}

// Ensure creates the directories the agent writes to.
func (l Layout) Ensure() error {
	if err := fileutil.EnsureDir(l.Root, 0o755); err != nil {
		return err
	}
	for _, d := range []string{l.StateDir(), l.WorkDir(), l.JobsDir()} {
		if err := fileutil.EnsureDir(d, fileutil.DirMode); err != nil {
			return err
		}
	}
	return nil
}

func formatID(id int64) string { return strconv.FormatInt(id, 10) }

// ReadVMID reads the VM id from path. The file is either a JSON object with a
// "vm_id" (what V4 registration will write) or a single bare line (what a
// provisioning template can drop in). The value must match the server's
// VM_ID_RE or the MQ will answer 400 bad_vm_id on every request.
func ReadVMID(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	text := string(data)
	trimmed := trim(text)
	if len(trimmed) > 0 && trimmed[0] == '{' {
		var doc struct {
			VMID string `json:"vm_id"`
		}
		if err := json.Unmarshal([]byte(trimmed), &doc); err != nil {
			return "", err
		}
		return trim(doc.VMID), nil
	}
	return trimmed, nil
}

// WriteVMID atomically writes vm.json (V4 will call this after registration).
func WriteVMID(path, vmID string) error {
	return fileutil.WriteJSON(path, map[string]string{"vm_id": vmID}, fileutil.FileMode)
}

func trim(s string) string {
	start, end := 0, len(s)
	for start < end && isSpace(s[start]) {
		start++
	}
	for end > start && isSpace(s[end-1]) {
		end--
	}
	return s[start:end]
}

func isSpace(c byte) bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}
