//go:build windows

package program

import (
	"errors"
	"os"
	"os/exec"
)

// Windows is increment V10 (plan §7). The functions below keep the package
// compiling for GOOS=windows; process groups and job objects are the part
// that has to be written when that increment starts, and until then nothing
// here is claimed to work.

func setProcessGroup(cmd *exec.Cmd) {}

func signalGroup(pid int, kill bool) error {
	p, err := os.FindProcess(pid)
	if err != nil {
		return err
	}
	return p.Kill()
}

func groupAlive(pid int) bool { return false }

func processAlive(pid int) bool {
	_, err := os.FindProcess(pid)
	return err == nil
}

func exitStatus(err error) (int, string) {
	if err == nil {
		return 0, ""
	}
	var ee *exec.ExitError
	if !errors.As(err, &ee) {
		return -1, ""
	}
	return ee.ExitCode(), ""
}

func fileOwnerUID(fi os.FileInfo) (int, bool) { return 0, false }
