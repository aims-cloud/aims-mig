package identity

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Layer 1 of plan §5.5. The mount point comes from a portable program's
// result.json, i.e. from outside the agent, so every refusal below matters as
// much as the deletion itself.

func TestPurgeRemovesTheRestoredAgentState(t *testing.T) {
	base := t.TempDir()
	mount := filepath.Join(base, "mnt", "restore")
	restored := filepath.Join(mount, "opt", "mig", "agent")
	for _, d := range []string{filepath.Join(restored, "state", "jobs"), filepath.Join(restored, "work", "12")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	vmFile := filepath.Join(restored, "state", "vm.json")
	if err := os.WriteFile(vmFile, []byte(`{"vm_id": "vm-original"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	keep := filepath.Join(restored, "agent.conf")
	if err := os.WriteFile(keep, []byte("root_dir = /opt/mig/agent\n"), 0o640); err != nil {
		t.Fatal(err)
	}

	live := filepath.Join(base, "live", "opt", "mig", "agent")
	if err := os.MkdirAll(live, 0o755); err != nil {
		t.Fatal(err)
	}
	removed, err := PurgeRestoredState(mount, "/opt/mig/agent", live)
	if err != nil {
		t.Fatal(err)
	}
	if len(removed) != 2 {
		t.Fatalf("removed %v, want state/ and work/", removed)
	}
	if _, err := os.Stat(vmFile); !os.IsNotExist(err) {
		t.Fatalf("the restored vm id survived (%v) - that disk would boot as this VM", err)
	}
	if _, err := os.Stat(keep); err != nil {
		t.Fatalf("only state/ and work/ may go, agent.conf must stay: %v", err)
	}
}

func TestPurgeIsQuietWhenThereIsNoAgentOnTheRestoredDisk(t *testing.T) {
	base := t.TempDir()
	mount := filepath.Join(base, "mnt")
	if err := os.MkdirAll(mount, 0o755); err != nil {
		t.Fatal(err)
	}
	removed, err := PurgeRestoredState(mount, "/opt/mig/agent", filepath.Join(base, "live"))
	if err != nil {
		t.Fatalf("a restored disk without an agent is normal: %v", err)
	}
	if len(removed) != 0 {
		t.Fatalf("removed %v", removed)
	}
}

func TestPurgeRefusesDangerousMountPoints(t *testing.T) {
	base := t.TempDir()
	live := filepath.Join(base, "opt", "mig", "agent")
	if err := os.MkdirAll(filepath.Join(live, "state"), 0o700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(base, link); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name  string
		mount string
		want  string
	}{
		{"empty", "", "empty mount point"},
		{"relative", "mnt/restore", "not absolute"},
		{"root", "/", "refusing to treat /"},
		{"dot dot", "/mnt/../etc", ".."},
		{"missing", filepath.Join(base, "nope"), "no such file"},
		{"symlink", link, "symbolic link"},
		{"the live installation", base, "running installation"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := PurgeRestoredState(c.mount, "/opt/mig/agent", live)
			if err == nil {
				t.Fatalf("%q must be refused", c.mount)
			}
			if !strings.Contains(err.Error(), c.want) {
				t.Fatalf("error %v, expected it to mention %q", err, c.want)
			}
		})
	}
	// The live state must still be there after all those refusals.
	if _, err := os.Stat(filepath.Join(live, "state")); err != nil {
		t.Fatalf("a refused purge deleted something: %v", err)
	}
}

func TestPurgeRefusesAMountPointThatIsAFile(t *testing.T) {
	base := t.TempDir()
	file := filepath.Join(base, "afile")
	if err := os.WriteFile(file, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := PurgeRestoredState(file, "/opt/mig/agent", base); err == nil {
		t.Fatal("a file is not a mount point")
	}
}

// Layer 1 has to find the restored filesystem from the device the command
// named, because the program that mounted it reports nothing. Asking the
// kernel is the only answer that cannot go stale.
func TestMountPointOfFindsTheDeviceAndNothingElse(t *testing.T) {
	mounts := filepath.Join(t.TempDir(), "mounts")
	// Shape and escaping as the kernel writes them.
	body := "sysfs /sys sysfs rw,nosuid 0 0\n" +
		"/dev/vda1 / ext4 rw,relatime 0 0\n" +
		"/dev/vdb /ZConverter ext4 rw,relatime 0 0\n" +
		"10.77.0.102:/srv/mig-repository /mnt/repository nfs4 rw 0 0\n" +
		"/dev/vdc1 /mnt/odd\\040name ext4 rw 0 0\n"
	if err := os.WriteFile(mounts, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct{ device, want string }{
		{"/dev/vdb", "/ZConverter"},
		{"/dev/vda1", "/"}, // the caller must recognise and skip this one
		{"/dev/vdc1", "/mnt/odd name"},
		{"/dev/vdd1", ""}, // not mounted
		{"", ""},
		{"/ZConverter", ""}, // the mount point is not the device
	} {
		if got := mountPointIn(mounts, tc.device); got != tc.want {
			t.Errorf("mountPointIn(%q) = %q, want %q", tc.device, got, tc.want)
		}
	}

	// An unreadable file is "not mounted", never a panic: the agent also runs
	// in environments where /proc is not what it expects.
	if got := mountPointIn(filepath.Join(t.TempDir(), "absent"), "/dev/vdb"); got != "" {
		t.Errorf("a missing mounts file returned %q", got)
	}
}
