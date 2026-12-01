package identity

import (
	"context"
	"strings"
	"testing"
)

func TestStubRecordsCallsAndNeverFails(t *testing.T) {
	var lines []string
	s := NewStub(func(format string, args ...interface{}) { lines = append(lines, format) })
	if err := s.Recheck(context.Background(), ReasonVMIDMismatch); err != nil {
		t.Fatal(err)
	}
	if err := s.Recheck(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	if s.Calls() != 2 {
		t.Fatalf("calls %d", s.Calls())
	}
	if s.LastReason() != ReasonStartup {
		t.Fatalf("last reason %q", s.LastReason())
	}
	if len(lines) != 2 || !strings.Contains(lines[0], "disabled") {
		t.Fatalf("the stub must say that it checked nothing: %v", lines)
	}
}

func TestStubWithoutLogger(t *testing.T) {
	s := NewStub(nil)
	if err := s.Recheck(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	var c Checker = s
	if err := c.Recheck(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	if s.Calls() != 2 {
		t.Fatalf("calls %d", s.Calls())
	}
}
