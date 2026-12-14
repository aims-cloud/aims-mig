package state

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLayoutEnsureAndPaths(t *testing.T) {
	root := filepath.Join(t.TempDir(), "agent")
	l := NewLayout(root)
	if err := l.Ensure(); err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{l.StateDir(), l.WorkDir(), l.JobsDir()} {
		st, err := os.Stat(d)
		if err != nil {
			t.Fatal(err)
		}
		if st.Mode().Perm() != 0o700 {
			t.Fatalf("%s mode %v, want 0700", d, st.Mode().Perm())
		}
	}
	if l.InboxFile() != filepath.Join(root, "state", "inbox.json") {
		t.Fatalf("inbox path %s", l.InboxFile())
	}
	if l.CommandDir(42) != filepath.Join(root, "work", "42") {
		t.Fatalf("command dir %s", l.CommandDir(42))
	}
}

func TestInboxRoundTrip(t *testing.T) {
	p := filepath.Join(t.TempDir(), "inbox.json")
	in, err := LoadInbox(p)
	if err != nil || in.After != 0 {
		t.Fatalf("missing file must read as after=0: %+v %v", in, err)
	}
	now := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	if err := SaveInbox(p, Inbox{After: 7, LastCommandID: 1234}, now); err != nil {
		t.Fatal(err)
	}
	in, err = LoadInbox(p)
	if err != nil {
		t.Fatal(err)
	}
	if in.After != 7 || in.LastCommandID != 1234 || in.UpdatedAt != "2026-09-21T04:00:00.000Z" {
		t.Fatalf("round trip: %+v", in)
	}
	st, _ := os.Stat(p)
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", st.Mode().Perm())
	}
	if err := os.WriteFile(p, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadInbox(p); err == nil {
		t.Fatal("corrupt cursor must be reported")
	}
	dst, err := Quarantine(p, now)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(dst, ".bad-2026") {
		t.Fatalf("quarantine name %s", dst)
	}
	if _, err := os.Stat(p); !os.IsNotExist(err) {
		t.Fatal("the corrupt file should have been moved aside")
	}
}

func TestSeenDedupAndReload(t *testing.T) {
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	now := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	s, err := OpenSeen(p, 7*24*time.Hour, clock)
	if err != nil {
		t.Fatal(err)
	}
	if s.Has(1) {
		t.Fatal("empty journal must not know anything")
	}
	if err := s.Add(Record{CommandID: 1234, Seq: 7, Kind: "migrate.start", Outcome: OutcomeDone}); err != nil {
		t.Fatal(err)
	}
	if !s.Has(1234) {
		t.Fatal("record not indexed")
	}
	rec, _ := s.Get(1234)
	if rec.At == "" {
		t.Fatal("timestamp should have been filled in")
	}

	s2, err := OpenSeen(p, 7*24*time.Hour, clock)
	if err != nil {
		t.Fatal(err)
	}
	if !s2.Has(1234) || s2.Len() != 1 {
		t.Fatalf("reload lost the record: %d", s2.Len())
	}

	// A torn line must not stop the agent.
	f, _ := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0o600)
	f.WriteString("{\"command_id\": 99, \"outc\n")
	f.Close()
	s3, err := OpenSeen(p, 7*24*time.Hour, clock)
	if err != nil {
		t.Fatal(err)
	}
	if s3.BadLines() != 1 || !s3.Has(1234) {
		t.Fatalf("bad=%d has=%v", s3.BadLines(), s3.Has(1234))
	}
}

func TestSeenPruneRetention(t *testing.T) {
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	now := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	s, _ := OpenSeen(p, 7*24*time.Hour, clock)
	old := now.Add(-8 * 24 * time.Hour).Format(time.RFC3339)
	recent := now.Add(-1 * time.Hour).Format(time.RFC3339)
	mustAdd(t, s, Record{CommandID: 1, Seq: 1, Outcome: OutcomeDone, At: old})
	mustAdd(t, s, Record{CommandID: 2, Seq: 2, Outcome: OutcomeDone, At: recent})
	mustAdd(t, s, Record{CommandID: 3, Seq: 3, Outcome: OutcomeUnknownKind, At: old})
	dropped, err := s.Prune()
	if err != nil {
		t.Fatal(err)
	}
	if dropped != 2 {
		t.Fatalf("dropped %d, want 2", dropped)
	}
	if s.Has(1) || s.Has(3) || !s.Has(2) {
		t.Fatalf("wrong survivors: %d", s.Len())
	}
	reloaded, _ := OpenSeen(p, 7*24*time.Hour, clock)
	if reloaded.Len() != 1 || !reloaded.Has(2) {
		t.Fatalf("pruned file has %d records", reloaded.Len())
	}
	data, _ := os.ReadFile(p)
	if strings.Count(string(data), "\n") != 1 {
		t.Fatalf("file should hold exactly one line: %q", data)
	}
	if n, err := s.Prune(); err != nil || n != 0 {
		t.Fatalf("second prune should be a no-op: %d %v", n, err)
	}
}

func TestSeenRetentionDisabled(t *testing.T) {
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	now := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	s, _ := OpenSeen(p, 0, func() time.Time { return now })
	mustAdd(t, s, Record{CommandID: 1, Outcome: OutcomeDone, At: now.Add(-100 * 24 * time.Hour).Format(time.RFC3339)})
	if n, _ := s.Prune(); n != 0 || !s.Has(1) {
		t.Fatalf("retention 0 must keep everything (dropped %d)", n)
	}
}

func TestReadVMID(t *testing.T) {
	dir := t.TempDir()
	j := filepath.Join(dir, "vm.json")
	if err := WriteVMID(j, "vm-0142"); err != nil {
		t.Fatal(err)
	}
	got, err := ReadVMID(j)
	if err != nil || got != "vm-0142" {
		t.Fatalf("json: %q %v", got, err)
	}
	raw := filepath.Join(dir, "vm.txt")
	os.WriteFile(raw, []byte(" vm-plain \n"), 0o600)
	got, err = ReadVMID(raw)
	if err != nil || got != "vm-plain" {
		t.Fatalf("plain: %q %v", got, err)
	}
	if _, err := ReadVMID(filepath.Join(dir, "nope")); err == nil {
		t.Fatal("expected an error for a missing file")
	}
}

func TestValidVMIDMatchesServerRegex(t *testing.T) {
	for _, ok := range []string{"vm-0142", "a", "A.b_c-9", strings.Repeat("x", 128)} {
		if !ValidVMID(ok) {
			t.Fatalf("%q should be valid", ok)
		}
	}
	for _, bad := range []string{"", "-lead", ".lead", "has space", "vm/1", strings.Repeat("x", 129)} {
		if ValidVMID(bad) {
			t.Fatalf("%q should be invalid", bad)
		}
	}
}

func mustAdd(t *testing.T, s *Seen, rec Record) {
	t.Helper()
	if err := s.Add(rec); err != nil {
		t.Fatal(err)
	}
}

// ---------------------------------------------------------------------------
// V5: per-command job records
// ---------------------------------------------------------------------------

func TestJobRoundTripAndSweepInput(t *testing.T) {
	dir := t.TempDir()
	layout := NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	job := Job{CommandID: 5, Seq: 2, Kind: "migrate.start", Request: "req-1",
		Program: "/opt/mig/agent/bin/portable/zcon", Argv: []string{"zcon", "--mode=migrate"},
		Status: JobRunning, RebootExpected: true, StartedAt: time.Now().UTC().Format(time.RFC3339)}
	if err := SaveJob(layout.JobsDir(), job); err != nil {
		t.Fatal(err)
	}
	got, err := LoadJob(layout.JobsDir(), 5)
	if err != nil {
		t.Fatal(err)
	}
	if got.Kind != job.Kind || !got.RebootExpected || got.Status != JobRunning || len(got.Argv) != 2 {
		t.Fatalf("job %+v", got)
	}
	if _, err := os.Stat(layout.JobFile(5)); err != nil {
		t.Fatalf("JobFile does not name the file SaveJob wrote: %v", err)
	}
	// A corrupt record must be skipped, not fatal.
	if err := os.WriteFile(filepath.Join(layout.JobsDir(), "6.json"), []byte("{oops"), 0o600); err != nil {
		t.Fatal(err)
	}
	jobs, bad, err := LoadJobs(layout.JobsDir())
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 1 || bad != 1 {
		t.Fatalf("%d job(s), %d unreadable", len(jobs), bad)
	}
}

func TestPruneJobsKeepsRunningOnes(t *testing.T) {
	dir := t.TempDir()
	layout := NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-30 * 24 * time.Hour).UTC().Format(time.RFC3339)
	for _, job := range []Job{
		{CommandID: 1, Status: JobDone, StartedAt: old, FinishedAt: old},
		{CommandID: 2, Status: JobRunning, StartedAt: old},
		{CommandID: 3, Status: JobDone, StartedAt: time.Now().UTC().Format(time.RFC3339),
			FinishedAt: time.Now().UTC().Format(time.RFC3339)},
	} {
		if err := SaveJob(layout.JobsDir(), job); err != nil {
			t.Fatal(err)
		}
	}
	removed, err := PruneJobs(layout.JobsDir(), 7*24*time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if removed != 1 {
		t.Fatalf("removed %d, want only the finished old one", removed)
	}
	jobs, _, _ := LoadJobs(layout.JobsDir())
	if len(jobs) != 2 {
		t.Fatalf("%d job(s) left", len(jobs))
	}
}

// ---------------------------------------------------------------------------
// V4: quarantining the state of a restored disk
// ---------------------------------------------------------------------------

func TestQuarantineStateMovesEverythingAside(t *testing.T) {
	dir := t.TempDir()
	layout := NewLayout(dir)
	if err := layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := WriteVMID(layout.VMFile(), "vm-original"); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	orphan, err := layout.QuarantineState(now)
	if err != nil {
		t.Fatal(err)
	}
	if orphan != filepath.Join(dir, "state.orphan.20260921T040000Z") {
		t.Fatalf("orphan %s", orphan)
	}
	if _, err := os.Stat(filepath.Join(orphan, "vm.json")); err != nil {
		t.Fatalf("the evidence was not kept: %v", err)
	}
	if _, err := os.Stat(layout.VMFile()); !os.IsNotExist(err) {
		t.Fatalf("the old vm id is still in state/ (%v)", err)
	}
	fi, err := os.Stat(layout.StateDir())
	if err != nil || !fi.IsDir() {
		t.Fatalf("state/ was not recreated: %v", err)
	}
	// A second quarantine in the same second must not collide.
	if err := WriteVMID(layout.VMFile(), "vm-second"); err != nil {
		t.Fatal(err)
	}
	second, err := layout.QuarantineState(now)
	if err != nil {
		t.Fatal(err)
	}
	if second == orphan {
		t.Fatalf("the second quarantine overwrote the first: %s", second)
	}
}

func TestSeenLookupIgnoresAReusedCommandIDFromAnotherSite(t *testing.T) {
	// The 2026-12-04 shape: the management VM was reinstalled, so
	// vm_command.nID starts at 1 again and the old journal's command 1 has
	// nothing to do with the new site's command 1.
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	now := time.Date(2026, 12, 4, 4, 0, 0, 0, time.UTC)
	s, err := OpenSeen(p, 7*24*time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Add(Record{
		CommandID: 1, MessageID: "11111111-1111-4111-8111-111111111111",
		Seq: 1, Kind: "backup.start", Outcome: OutcomeDone,
	}); err != nil {
		t.Fatal(err)
	}

	// Same command_id, different command: must NOT be treated as processed.
	if _, ok := s.Lookup("22222222-2222-4222-8222-222222222222", 1); ok {
		t.Fatal("a reused command_id was answered by another site's record")
	}
	// The real one is still found by its own uuid.
	if _, ok := s.Lookup("11111111-1111-4111-8111-111111111111", 1); !ok {
		t.Fatal("the record was not found by its own message id")
	}
	// And by a different command_id too - the uuid is what decides.
	if _, ok := s.Lookup("11111111-1111-4111-8111-111111111111", 987); !ok {
		t.Fatal("the uuid must decide regardless of command_id")
	}
}

func TestSeenLookupStillHonoursRecordsWrittenBeforeMessageIDExisted(t *testing.T) {
	// Upgrading must not forget what the agent already finished, or a command
	// whose ack never landed would run a second time.
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	legacy := "{\"command_id\":42,\"seq\":3,\"kind\":\"backup.start\"," +
		"\"outcome\":\"done\",\"at\":\"2026-12-04T04:00:00Z\"}\n"
	if err := os.WriteFile(p, []byte(legacy), 0o600); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 4, 5, 0, 0, 0, time.UTC)
	s, err := OpenSeen(p, 7*24*time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatal(err)
	}
	if s.BadLines() != 0 {
		t.Fatalf("the legacy line should parse: bad=%d", s.BadLines())
	}
	rec, ok := s.Lookup("33333333-3333-4333-8333-333333333333", 42)
	if !ok || rec.Kind != "backup.start" {
		t.Fatalf("a legacy record must still match by command_id: %+v %v", rec, ok)
	}
	// But a legacy record must not answer for a command_id it never held.
	if _, ok := s.Lookup("33333333-3333-4333-8333-333333333333", 43); ok {
		t.Fatal("legacy fallback matched the wrong command_id")
	}
}

func TestSeenPruneRebuildsTheMessageIndex(t *testing.T) {
	p := filepath.Join(t.TempDir(), "seen.jsonl")
	now := time.Date(2026, 12, 4, 4, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	s, err := OpenSeen(p, time.Hour, clock)
	if err != nil {
		t.Fatal(err)
	}
	keep := "44444444-4444-4444-8444-444444444444"
	old := "55555555-5555-4555-8555-555555555555"
	if err := s.Add(Record{CommandID: 1, MessageID: old, Kind: "a", Outcome: OutcomeDone,
		At: now.Add(-48 * time.Hour).Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	if err := s.Add(Record{CommandID: 2, MessageID: keep, Kind: "b", Outcome: OutcomeDone,
		At: now.Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Prune(); err != nil {
		t.Fatal(err)
	}
	if _, ok := s.Lookup(keep, 2); !ok {
		t.Fatal("prune dropped a live record from the message index")
	}
	if _, ok := s.Lookup(old, 1); ok {
		t.Fatal("prune kept a stale record in the message index")
	}
}

func TestInboxCursorIsVoidedWhenTheBackendChanges(t *testing.T) {
	// 2026-12-04: the agent was re-pointed at another management VM and kept
	// after=1009. The new queue numbers from 1, and _FETCH_SQL selects
	// nSeq > after, so every command it issued was invisible.
	old := Inbox{After: 1009, Backend: "http://10.77.0.102:54000", LastCommandID: 77}
	next, why := old.ForBackend("http://192.168.3.167:54000")
	if why == "" {
		t.Fatal("a cursor from another backend must be reported as reset")
	}
	if next.After != 0 || next.LastCommandID != 0 {
		t.Fatalf("cursor was not voided: %+v", next)
	}
	if next.Backend != "http://192.168.3.167:54000" {
		t.Fatalf("the new backend was not recorded: %q", next.Backend)
	}
}

func TestInboxCursorSurvivesTheSameBackend(t *testing.T) {
	in := Inbox{After: 1009, Backend: "http://10.77.0.102:54000"}
	// A trailing slash is not a different server.
	for _, same := range []string{"http://10.77.0.102:54000", "http://10.77.0.102:54000/"} {
		next, why := in.ForBackend(same)
		if why != "" || next.After != 1009 {
			t.Fatalf("%q was treated as a different backend: %+v %q", same, next, why)
		}
	}
}

func TestInboxCursorFromAnOlderAgentIsLeftAlone(t *testing.T) {
	// Files written before Backend existed cannot be judged. Resetting them
	// would replay every unacked command on every machine at once on upgrade.
	in := Inbox{After: 1009}
	next, why := in.ForBackend("http://10.77.0.102:54000")
	if why != "" {
		t.Fatalf("an unknown backend must not reset the cursor: %q", why)
	}
	if next.After != 1009 {
		t.Fatalf("cursor was lost: %+v", next)
	}
	if next.Backend != "http://10.77.0.102:54000" {
		t.Fatalf("the backend should be stamped on from now on: %q", next.Backend)
	}
}

func TestInboxCursorRoundTripsTheBackend(t *testing.T) {
	p := filepath.Join(t.TempDir(), "inbox.json")
	now := time.Date(2026, 12, 7, 4, 0, 0, 0, time.UTC)
	if err := SaveInbox(p, Inbox{After: 5, Backend: "http://mq:54000"}, now); err != nil {
		t.Fatal(err)
	}
	in, err := LoadInbox(p)
	if err != nil {
		t.Fatal(err)
	}
	if in.Backend != "http://mq:54000" || in.After != 5 {
		t.Fatalf("backend did not survive the file: %+v", in)
	}
}
