package report

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func tempOutbox(t *testing.T, max int, retention time.Duration, now func() time.Time) *Outbox {
	t.Helper()
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), max, retention, now)
	if err != nil {
		t.Fatal(err)
	}
	return o
}

func mustAppend(t *testing.T, o *Outbox, e Event) int {
	t.Helper()
	dropped, err := o.Append(e)
	if err != nil {
		t.Fatal(err)
	}
	return dropped
}

func TestTheOutboxSurvivesAReopen(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "outbox.jsonl")
	at := time.Date(2026, 9, 21, 10, 0, 0, 0, time.UTC)
	o, err := OpenOutbox(path, 0, 0, func() time.Time { return at })
	if err != nil {
		t.Fatal(err)
	}
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 7, Seq: 3, Kind: "migrate.start"}, at))
	mustAppend(t, o, Done("vm-0142", Command{CommandID: 7, Seq: 3, Kind: "migrate.start"}, at))

	// A new agent process, the same file: nothing is lost and the order of
	// the events is the order they happened in.
	again, err := OpenOutbox(path, 0, 0, func() time.Time { return at })
	if err != nil {
		t.Fatal(err)
	}
	pending := again.Pending()
	if len(pending) != 2 || pending[0].Type != TypeStarted || pending[1].Type != TypeDone {
		t.Fatalf("pending %+v", pending)
	}
	if pending[0].Key != NewKey("vm-0142", 7, TypeStarted, "") {
		t.Fatalf("key %q is not the deterministic one", pending[0].Key)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("%s is %o, reports may name migration sources", path, perm)
	}
}

func TestAnAckedReportLeavesTheFile(t *testing.T) {
	at := time.Now().UTC()
	o := tempOutbox(t, 0, 0, func() time.Time { return at })
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 1}, at))
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 2}, at))
	if err := o.Ack(NewKey("vm-0142", 1, TypeStarted, "")); err != nil {
		t.Fatal(err)
	}
	if o.Len() != 1 || o.Pending()[0].CommandID != 2 {
		t.Fatalf("pending %+v", o.Pending())
	}
	// The file is rewritten, not just the memory.
	again, err := OpenOutbox(o.Path(), 0, 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	if again.Len() != 1 || again.Pending()[0].CommandID != 2 {
		t.Fatalf("after reopen: %+v", again.Pending())
	}
}

func TestTheSameKeyReplacesInsteadOfDuplicating(t *testing.T) {
	at := time.Now().UTC()
	o := tempOutbox(t, 0, 0, func() time.Time { return at })
	e := Failed("vm-0142", Command{CommandID: 9}, "exit_status", "first", at)
	mustAppend(t, o, e)
	e.Detail = "second"
	mustAppend(t, o, e)
	if o.Len() != 1 {
		t.Fatalf("%d events, a re-reported outcome must replace the earlier one", o.Len())
	}
	if got := o.Pending()[0].Detail; got != "second" {
		t.Fatalf("detail %q", got)
	}
}

func TestAFullOutboxDropsTheOldestAndSaysSo(t *testing.T) {
	at := time.Now().UTC()
	o := tempOutbox(t, 3, 0, func() time.Time { return at })
	for i := int64(1); i <= 3; i++ {
		if dropped := mustAppend(t, o, Started("vm-0142", Command{CommandID: i}, at)); dropped != 0 {
			t.Fatalf("command %d dropped %d", i, dropped)
		}
	}
	if dropped := mustAppend(t, o, Started("vm-0142", Command{CommandID: 4}, at)); dropped != 1 {
		t.Fatalf("dropped %d, expected the oldest to go", dropped)
	}
	ids := []int64{}
	for _, e := range o.Pending() {
		ids = append(ids, e.CommandID)
	}
	if len(ids) != 3 || ids[0] != 2 || ids[2] != 4 {
		t.Fatalf("ids %v", ids)
	}
}

func TestRetentionDropsReportsNobodyWillEverTake(t *testing.T) {
	now := time.Date(2026, 9, 21, 12, 0, 0, 0, time.UTC)
	o := tempOutbox(t, 0, 48*time.Hour, func() time.Time { return now })
	old := Started("vm-0142", Command{CommandID: 1}, now.Add(-72*time.Hour))
	old.FirstTry = stamp(now.Add(-72 * time.Hour))
	mustAppend(t, o, old)
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 2}, now))
	dropped, err := o.Prune()
	if err != nil {
		t.Fatal(err)
	}
	if dropped != 1 || o.Len() != 1 || o.Pending()[0].CommandID != 2 {
		t.Fatalf("dropped=%d pending=%+v", dropped, o.Pending())
	}
}

func TestATornLastLineIsSkippedNotFatal(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "outbox.jsonl")
	good, _ := json.Marshal(Started("vm-0142", Command{CommandID: 5}, time.Now().UTC()))
	body := string(good) + "\n" + `{"key": "half-written", "typ` + "\n"
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	o, err := OpenOutbox(path, 0, 0, nil)
	if err != nil {
		t.Fatalf("a torn line must not stop the agent from starting: %v", err)
	}
	if o.Len() != 1 || o.BadLines() != 1 {
		t.Fatalf("len=%d bad=%d", o.Len(), o.BadLines())
	}
}

func TestTheAttemptCountIsKeptForTheOperator(t *testing.T) {
	at := time.Now().UTC()
	o := tempOutbox(t, 0, 0, func() time.Time { return at })
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 3}, at))
	key := NewKey("vm-0142", 3, TypeStarted, "")
	o.Touch(key, 4)
	if got := o.Pending()[0].Attempts; got != 4 {
		t.Fatalf("attempts %d", got)
	}
	// Touch only writes memory; the count reaches the file at the next rewrite.
	mustAppend(t, o, Started("vm-0142", Command{CommandID: 99}, at))
	_ = o.Ack(NewKey("vm-0142", 99, TypeStarted, ""))
	again, _ := OpenOutbox(o.Path(), 0, 0, nil)
	if got := again.Pending()[0].Attempts; got != 4 {
		t.Fatalf("attempts after reopen %d", got)
	}
	data, _ := os.ReadFile(o.Path())
	if strings.Count(string(data), "\n") != 1 {
		t.Fatalf("file is not compacted:\n%s", data)
	}
}
