//go:build !windows

package sigctx

import (
	"os"
	"syscall"
)

// Signals are the signals that mean "shut down" on unix.
// SIGTERM is what systemd sends, SIGINT is Ctrl-C.
func Signals() []os.Signal { return []os.Signal{syscall.SIGTERM, syscall.SIGINT} }
