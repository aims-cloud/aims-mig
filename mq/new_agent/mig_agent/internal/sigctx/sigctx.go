// Package sigctx turns process signals into context cancellation.
//
// The OS-specific part is the signal set, kept in sigctx_unix.go and
// sigctx_windows.go so that adding Windows later (plan §4) touches one small
// file instead of the poll loop.
package sigctx

import (
	"context"
	"os"
	"os/signal"
	"sync"
)

// WithSignals returns a context that is cancelled by the first termination
// signal. onSignal (may be nil) is called for every signal with a 1-based
// count, so the caller can decide what a second, impatient SIGTERM means -
// the first one always means "finish the current command, then stop".
func WithSignals(parent context.Context, onSignal func(sig os.Signal, count int)) (context.Context, func()) {
	ch := make(chan os.Signal, 4)
	signal.Notify(ch, Signals()...)
	ctx, cancel := context.WithCancel(parent)
	stopped := make(chan struct{})
	done := make(chan struct{})

	go func() {
		defer close(done)
		count := 0
		for {
			select {
			case s := <-ch:
				count++
				if count == 1 {
					cancel()
				}
				if onSignal != nil {
					onSignal(s, count)
				}
			case <-stopped:
				return
			}
		}
	}()

	var once sync.Once
	return ctx, func() {
		once.Do(func() {
			signal.Stop(ch)
			close(stopped)
			<-done
			cancel()
		})
	}
}
