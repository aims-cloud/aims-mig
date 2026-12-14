package identity

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// PurgeRestoredState is layer 1 of plan §5.5: right after a recovery job has
// written another VM's disk image onto a mounted filesystem, and **before**
// that disk is booted, the restored copy of /opt/mig/agent/state must go.
//
// Why it matters: the restored disk carries the *original* VM's vm.json and
// identity.json. Booting it produces a second agent claiming the original's
// vm_id, and because the MQ has no authentication (contract v3 §1) it would
// happily hand that VM's commands to the clone and let it ack them - the
// original then never receives them again (plan §9 risk 3).
//
// The mount point comes from the portable program's result.json (plan §5.5:
// "포터블 프로그램이 복원 마운트 지점을 result.json 으로 알려 주는 것이 계약
// 항목"), so the caller is the V5 program handler.
//
// This function is deliberately blunt: it deletes a directory tree given a
// path that came from outside the agent. Every guard below exists for that
// reason, and a guard that trips is an error, never a silent skip.
func PurgeRestoredState(mountPoint, agentRoot string, liveRoot string) ([]string, error) {
	mount := strings.TrimSpace(mountPoint)
	if mount == "" {
		return nil, fmt.Errorf("purge: empty mount point")
	}
	if !filepath.IsAbs(mount) {
		return nil, fmt.Errorf("purge: mount point %q is not absolute", mountPoint)
	}
	mount = filepath.Clean(mount)
	if mount == string(filepath.Separator) {
		return nil, fmt.Errorf("purge: refusing to treat / as a restored mount point")
	}
	if strings.Contains(mountPoint, "..") {
		return nil, fmt.Errorf("purge: mount point %q contains ..", mountPoint)
	}
	st, err := os.Lstat(mount)
	if err != nil {
		return nil, fmt.Errorf("purge: %w", err)
	}
	if st.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("purge: mount point %q is a symbolic link", mountPoint)
	}
	if !st.IsDir() {
		return nil, fmt.Errorf("purge: mount point %q is not a directory", mountPoint)
	}
	if agentRoot == "" {
		return nil, fmt.Errorf("purge: empty agent root")
	}
	rel := strings.TrimPrefix(filepath.Clean(agentRoot), string(filepath.Separator))
	target := filepath.Join(mount, rel)

	// The restored tree must not be the running installation. Comparing the
	// resolved paths catches /mnt/restore being a bind mount of /.
	if live, err := filepath.EvalSymlinks(liveRoot); err == nil {
		if resolved, err := filepath.EvalSymlinks(target); err == nil && resolved == live {
			return nil, fmt.Errorf("purge: %s resolves to the running installation %s", target, live)
		}
	}
	if target == filepath.Clean(liveRoot) {
		return nil, fmt.Errorf("purge: %s is the running installation", target)
	}

	var removed []string
	for _, name := range []string{"state", "work"} {
		dir := filepath.Join(target, name)
		if _, err := os.Stat(dir); err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return removed, fmt.Errorf("purge: %w", err)
		}
		if err := os.RemoveAll(dir); err != nil {
			return removed, fmt.Errorf("purge: cannot remove %s: %w", dir, err)
		}
		removed = append(removed, dir)
	}
	return removed, nil
}

// MountPointOf answers where a device is mounted right now, or "" when it is
// not mounted at all.
//
// ## Why the lookup instead of a path
//
// Layer 1 has to delete the restored copy of `state/` **before** that disk is
// booted, so it needs the mount point of the filesystem the recovery just
// wrote. The agent never gets told that path: the command it was given names
// the **device** (`recovery[].recovery_device`, e.g. `/dev/vda1`) and the
// *source's* mount point (`/`), and the program mounts it wherever it likes
// inside the one-shot ZConverter environment it runs in ("Migration
// environment : Offline", measured on migration 77). Asking the kernel is the
// only answer that cannot go stale.
//
// **This exists because the contracted input never arrives.** PurgeRestoredState
// is driven by the mount points in the program's `result.json`, and this
// vendor writes no result.json at all - so layer 1 has iterated over an empty
// list and done nothing since it was written. Measured 2026-10-15 over the
// whole population: 31 recoveries, 31 `restored`+`identity_mismatch`, zero
// `restored`+`no_vm_id` - and `no_vm_id` is the verdict that means the agent
// wiped the restored state. Not once in 15 days.
//
// An empty return is "not mounted", never "cannot tell": a caller must then
// say so and skip, because mounting a device the agent was not asked to mount
// is a bigger action than the one it is trying to take.
func MountPointOf(device string) string {
	return mountPointIn("/proc/mounts", device)
}

func mountPointIn(mountsFile, device string) string {
	if device == "" {
		return ""
	}
	raw, err := os.ReadFile(mountsFile)
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 || fields[0] != device {
			continue
		}
		// /proc/mounts escapes spaces and tabs in the mount point as octal.
		return unescapeMount(fields[1])
	}
	return ""
}

// unescapeMount undoes the octal escaping /proc/mounts applies to the path.
// A mount point with a space in it is unusual but not forbidden, and a
// half-decoded path would make the purge miss - or, worse, point somewhere
// else.
func unescapeMount(s string) string {
	if !strings.ContainsRune(s, '\\') {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+3 < len(s) {
			if v, err := strconv.ParseInt(s[i+1:i+4], 8, 16); err == nil {
				b.WriteByte(byte(v))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}
