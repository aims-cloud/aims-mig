package sigctx

import (
	"context"
	"testing"
	"time"
)

func TestParentCancellationPropagates(t *testing.T) {
	parent, cancel := context.WithCancel(context.Background())
	ctx, stop := WithSignals(parent, nil)
	defer stop()
	cancel()
	select {
	case <-ctx.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("cancelling the parent did not cancel the signal context")
	}
}

func TestStopIsIdempotent(t *testing.T) {
	ctx, stop := WithSignals(context.Background(), nil)
	stop()
	stop()
	select {
	case <-ctx.Done():
	default:
		t.Fatal("stop must cancel the context")
	}
}

func TestSignalSetIsNotEmpty(t *testing.T) {
	if len(Signals()) == 0 {
		t.Fatal("no termination signals registered for this OS")
	}
}
