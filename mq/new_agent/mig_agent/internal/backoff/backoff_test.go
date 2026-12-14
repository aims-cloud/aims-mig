package backoff

import (
	"testing"
	"time"
)

func TestSequenceWithoutJitter(t *testing.T) {
	b := New()
	b.Jitter = 0
	want := []time.Duration{1, 2, 4, 8, 16, 32, 60, 60, 60}
	for i, w := range want {
		got := b.Next()
		if got != w*time.Second {
			t.Fatalf("attempt %d: got %v, want %v", i, got, w*time.Second)
		}
	}
	b.Reset()
	if b.Attempt() != 0 {
		t.Fatal("reset did not clear the attempt count")
	}
	if got := b.Next(); got != time.Second {
		t.Fatalf("after reset: %v", got)
	}
}

func TestJitterStaysInBand(t *testing.T) {
	b := New()
	for i := 0; i < 200; i++ {
		d := b.Next()
		if d < 0 || d > 72*time.Second {
			t.Fatalf("delay %v out of band", d)
		}
	}
}

func TestJitterVaries(t *testing.T) {
	b := New()
	first := b.Next()
	same := 0
	for i := 0; i < 20; i++ {
		b.Reset()
		if b.Next() == first {
			same++
		}
	}
	if same == 20 {
		t.Fatal("jitter produced identical delays 20 times")
	}
}
