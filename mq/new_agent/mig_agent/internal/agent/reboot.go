package agent

import (
	"fmt"
	"os"
	"os/exec"
)

// postActionReboot is the only value of payload.post_action the agent acts on.
const postActionReboot = "reboot"

// systemReboot restarts this machine.
//
// **`systemctl` existing does not mean systemd is running** (CLAUDE.md §8, and
// measured: `systemctl` in a container exits on a D-Bus error). The test is the
// directory, exactly as install.sh decides which init to use. Recovery runs in
// ordinary VMs today, but the preparation steps also run in environments where
// that is not true, and a reboot that silently fails leaves a machine armed for
// a boot it never takes.
func systemReboot() error {
	if _, err := os.Stat("/run/systemd/system"); err == nil {
		if path, err := exec.LookPath("systemctl"); err == nil {
			return runReboot(path, "reboot")
		}
	}
	for _, name := range []string{"reboot", "shutdown"} {
		path, err := exec.LookPath(name)
		if err != nil {
			continue
		}
		if name == "shutdown" {
			return runReboot(path, "-r", "now")
		}
		return runReboot(path)
	}
	return fmt.Errorf("no way to reboot this machine: neither systemctl, reboot nor shutdown is on PATH")
}

func runReboot(path string, args ...string) error {
	out, err := exec.Command(path, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %w: %s", path, err, string(out))
	}
	return nil
}
