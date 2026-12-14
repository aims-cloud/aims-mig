package state

import (
	"os"
	"path/filepath"
	"sync"
	"syscall"
)

// RootUUID is the UUID of the filesystem mounted at "/".
//
// **Why the agent needs to know which disk it is running from.** The recovery
// preparation (`recoveryready`) copies the running root onto another disk and
// the machine then boots *that* copy. So the agent can come up on a filesystem
// whose `state/jobs/` is a **snapshot of its own history taken mid-command** -
// including the command that was running when the copy was made.
//
// Measured 2026-09-30: `jobs/45.json` was copied while command 45 was still
// `running`. On the clone the restart sweep found it, called it `interrupted`
// and reported that to rest-api - for a command that had in fact finished and
// been acknowledged from the original disk at 05:35:10.
//
// Tagging each record with the UUID of the filesystem it was written on lets
// the sweep tell "this is my history" from "this is a copy of someone else's".
// Identity (`vm.json`, `token`, `identity.json`) is deliberately **not**
// tagged: the clone really is the same VM, only its work history belongs to
// the other disk.
//
// **An empty return means "cannot tell", never "different".** Every caller
// must treat it as a reason to behave exactly as before tagging existed - a
// container or a chroot may have no `/dev/disk/by-uuid` at all, and refusing
// to report a genuinely interrupted command there would be a worse bug than
// the one this fixes.
func RootUUID() string {
	rootUUIDOnce.Do(func() { rootUUIDValue = findRootUUID("/", "/dev/disk/by-uuid") })
	return rootUUIDValue
}

var (
	rootUUIDOnce  sync.Once
	rootUUIDValue string
)

// findRootUUID matches the device the mount point lives on against the block
// devices /dev/disk/by-uuid points at. It reads no text: `st_dev` of the mount
// point and `st_rdev` of the device node are the same number, so there is
// nothing to parse and nothing to get wrong about /proc/self/mountinfo
// quoting.
func findRootUUID(mountPoint, byUUID string) string {
	var root syscall.Stat_t
	if err := syscall.Stat(mountPoint, &root); err != nil {
		return ""
	}
	entries, err := os.ReadDir(byUUID)
	if err != nil {
		return ""
	}
	for _, e := range entries {
		var dev syscall.Stat_t
		if err := syscall.Stat(filepath.Join(byUUID, e.Name()), &dev); err != nil {
			continue
		}
		if dev.Rdev == root.Dev {
			return e.Name()
		}
	}
	return ""
}

// WrittenElsewhere reports whether a record was written on a different
// filesystem than the one now running.
//
// It answers false whenever either side is unknown, so a record written by an
// older agent (no tag) or a system where the UUID cannot be read behaves as it
// always did.
func WrittenElsewhere(recorded, current string) bool {
	return recorded != "" && current != "" && recorded != current
}
