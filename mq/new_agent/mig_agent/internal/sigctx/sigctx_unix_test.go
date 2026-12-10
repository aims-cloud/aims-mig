//go:build !windows

package sigctx

import (
	"context"
	"os"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestSignalCancelsAndCounts(t *testing.T) {
	var count int32
	fired := make(chan os.Signal, 2)
	ctx, stop := WithSignals(context.Background(), func(s os.Signal, n int) {
		atomic.AddInt32(&count, int32(n))
		fired <- s
	})
	defer stop()

	if err := syscall.Kill(syscall.Getpid(), syscall.SIGTERM); err != nil {
		t.Skipf("cannot raise a signal here: %v", err)
	}
	select {
	case <-ctx.Done():
	case <-time.After(3 * time.Second):
		t.Fatal("SIGTERM did not cancel the context")
	}
	select {
	case s := <-fired:
		if s != syscall.SIGTERM {
			t.Fatalf("callback got %v", s)
		}
	case <-time.After(time.Second):
		t.Fatal("callback was not called")
	}

	// A second signal must reach the callback with count 2 and not panic.
	_ = syscall.Kill(syscall.Getpid(), syscall.SIGTERM)
	select {
	case <-fired:
	case <-time.After(3 * time.Second):
		t.Fatal("the second signal was not delivered")
	}
	if atomic.LoadInt32(&count) < 3 { // 1 + 2
		t.Fatalf("counts add up to %d, want >= 3", count)
	}
}
