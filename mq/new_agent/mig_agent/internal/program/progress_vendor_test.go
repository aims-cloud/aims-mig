package program

import (
	"testing"
	"time"
)

// The vendor's real backup output, copied from a 43,755-byte stdout.log
// (2026-09-30, migration 45). It splits into two kinds of line and **neither
// one alone is enough**: `monit` carries the percentage with an empty message
// (95 of 95 lines), `log` carries the sentence with `percent: 0`.
const (
	vendorMonit = `{"time":"2026-09-30 09:26:06","type":"info","operation":"backup",` +
		`"event":"monit","system_name":"source","job_name":"test20","backup_name":"root",` +
		`"process_type":800,"percent":41,"message":""}`
	vendorLog = `{"time":"2026-09-30 09:26:02","type":"info","operation":"backup",` +
		`"event":"log","system_name":"source","job_name":"test20","backup_name":"",` +
		`"process_type":0,"percent":0,"message":"backup command accepted"}`
)

// **`backup_name` fills the phase the vendor never sends.** Its progress lines
// carry no phase-family key at all, so an operator saw a percentage with no
// word for what it belonged to.
func TestTheItemBeingWorkedOnBecomesThePhase(t *testing.T) {
	p, ok := ParseProgress([]byte(vendorMonit))
	if !ok {
		t.Fatal("the vendor's monit line was not read as progress")
	}
	if p.Phase != "root" {
		t.Fatalf("phase %q; backup_name is the only step-like word this program gives", p.Phase)
	}
	if p.Percent != 41 {
		t.Fatalf("percent %v", p.Percent)
	}

	// A real `phase` must win: this one is a fallback, not a preference.
	p, ok = ParseProgress([]byte(`{"phase":"writing","backup_name":"root","percent":5}`))
	if !ok || p.Phase != "writing" {
		t.Fatalf("phase %q; a vendor that sends a real phase must win over backup_name", p.Phase)
	}
}

// **The percentage must not fall back to zero when a text-only line arrives.**
// Whichever kind of line happens to be last in the send window is what
// rest-api sees, so without carrying forward, a backup shows either a
// percentage with no words or a sentence with the percentage reset.
func TestATextOnlyLineKeepsThePercentageAndAPercentOnlyLineKeepsTheText(t *testing.T) {
	var s Store
	now := time.Now()

	monit, ok := ParseProgress([]byte(vendorMonit))
	if !ok {
		t.Fatal("monit line")
	}
	s.Set(monit, now)

	logline, ok := ParseProgress([]byte(vendorLog))
	if !ok {
		t.Fatal("log line")
	}
	s.Set(logline, now.Add(time.Second))

	got, ok := s.Latest()
	if !ok {
		t.Fatal("no progress stored")
	}
	if got.Percent != 41 {
		t.Fatalf("percent %v; the text-only line (percent 0) must not lower it", got.Percent)
	}
	if got.Message != "backup command accepted" {
		t.Fatalf("message %q; the text-only line's sentence must be kept", got.Message)
	}
	if got.Phase != "root" {
		t.Fatalf("phase %q; the empty backup_name must not erase the earlier one", got.Phase)
	}

	// And forward again: a later percentage keeps the last sentence.
	next, _ := ParseProgress([]byte(`{"event":"monit","backup_name":"root","percent":77,"message":""}`))
	s.Set(next, now.Add(2*time.Second))
	got, _ = s.Latest()
	if got.Percent != 77 || got.Message != "backup command accepted" {
		t.Fatalf("after a later percentage: %v%% %q", got.Percent, got.Message)
	}
}

// The clamp is per run. A Store lives for one program execution, so it must
// not be shared across restarts - this records that expectation, because a
// clamp that outlived a run would hide a genuine rewind.
func TestANewRunStartsItsOwnPercentage(t *testing.T) {
	var first Store
	high, _ := ParseProgress([]byte(`{"percent":90}`))
	first.Set(high, time.Now())

	var second Store // a restart gets a new Store
	low, _ := ParseProgress([]byte(`{"percent":3}`))
	second.Set(low, time.Now())

	got, _ := second.Latest()
	if got.Percent != 3 {
		t.Fatalf("percent %v; a new run must not inherit the old one's floor", got.Percent)
	}
}
