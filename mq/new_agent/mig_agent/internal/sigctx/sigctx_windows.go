//go:build windows

package sigctx

import "os"

// Signals are the console/service stop events Go maps to os.Interrupt.
// The real Windows service control handler arrives with increment V10.
func Signals() []os.Signal { return []os.Signal{os.Interrupt} }
