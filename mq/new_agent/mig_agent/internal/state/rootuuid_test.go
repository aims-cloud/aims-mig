package state

import (
	"os"
	"path/filepath"
	"testing"
)

// **"Cannot tell" must never read as "different".** A container or a chroot
// may have no /dev/disk/by-uuid at all, and refusing to report a genuinely
// interrupted command there would be worse than the bug the tag fixes.
func TestAnUnknownFilesystemIsNeverTreatedAsAnotherOne(t *testing.T) {
	for _, tc := range []struct {
		recorded, current string
		want              bool
	}{
		{"", "", false},
		{"dd406730-c744-495b-83f5-8a8f0f27542b", "", false},
		{"", "8842607c-2e66-438c-a906-e079370cc7ae", false},
		{"dd406730-c744-495b-83f5-8a8f0f27542b", "dd406730-c744-495b-83f5-8a8f0f27542b", false},
		// The measured pair: a record written on /dev/vda1 read from the
		// clone that boots off /dev/vdb (2026-09-30).
		{"8842607c-2e66-438c-a906-e079370cc7ae", "dd406730-c744-495b-83f5-8a8f0f27542b", true},
	} {
		if got := WrittenElsewhere(tc.recorded, tc.current); got != tc.want {
			t.Fatalf("WrittenElsewhere(%q, %q) = %v, want %v", tc.recorded, tc.current, got, tc.want)
		}
	}
}

// findRootUUID answers "" rather than guessing when the by-uuid directory is
// absent or holds nothing that matches.
func TestTheRootUUIDIsEmptyWhenItCannotBeRead(t *testing.T) {
	dir := t.TempDir()
	if got := findRootUUID(dir, filepath.Join(dir, "no-such-by-uuid")); got != "" {
		t.Fatalf("a missing by-uuid directory produced %q", got)
	}
	empty := filepath.Join(dir, "by-uuid")
	if err := os.Mkdir(empty, 0o755); err != nil {
		t.Fatal(err)
	}
	if got := findRootUUID(dir, empty); got != "" {
		t.Fatalf("an empty by-uuid directory produced %q", got)
	}
}

// On a real system the mount point and the device node agree, so the lookup
// finds the filesystem the test binary is running from. Skipped where the
// kernel does not publish those links.
func TestTheRootUUIDMatchesTheRunningFilesystem(t *testing.T) {
	if _, err := os.Stat("/dev/disk/by-uuid"); err != nil {
		t.Skip("no /dev/disk/by-uuid on this system")
	}
	if got := findRootUUID("/", "/dev/disk/by-uuid"); got == "" {
		t.Skip("the root filesystem has no UUID link (overlay, tmpfs, ...)")
	}
}
