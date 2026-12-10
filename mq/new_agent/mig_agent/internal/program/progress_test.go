package program

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestParseProgressAcceptsTheLikelySpellings(t *testing.T) {
	cases := []struct {
		in      string
		percent float64
		phase   string
	}{
		{`{"percent": 42, "phase": "Imaging"}`, 42, "Imaging"},
		{`{"progress": 7.5, "stage": "Deploy"}`, 7.5, "Deploy"},
		{`{"pct": "80", "step": "Converting"}`, 80, "Converting"},
		{`{"phase": "Preparing VM"}`, 0, "Preparing VM"},
	}
	for _, c := range cases {
		p, ok := ParseProgress([]byte(c.in))
		if !ok {
			t.Fatalf("%s was not recognised as progress", c.in)
		}
		if p.Percent != c.percent || p.Phase != c.phase {
			t.Fatalf("%s -> %+v", c.in, p)
		}
	}
	for _, in := range []string{"", "hello", "[1,2]", `{"unrelated": 1}`, "{bad json"} {
		if _, ok := ParseProgress([]byte(in)); ok {
			t.Fatalf("%q must not be taken for progress", in)
		}
	}
}

func TestStoreKeepsOnlyTheLatestAndIgnoresRepeats(t *testing.T) {
	s := &Store{}
	now := time.Now()
	first, _ := ParseProgress([]byte(`{"percent": 10}`))
	s.Set(first, now)
	s.Set(first, now.Add(time.Second)) // identical document
	if s.Updates() != 1 {
		t.Fatalf("%d updates; an identical document is not progress (the watchdog relies on this)", s.Updates())
	}
	second, _ := ParseProgress([]byte(`{"percent": 20}`))
	s.Set(second, now.Add(2*time.Second))
	got, ok := s.Latest()
	if !ok || got.Percent != 20 || s.Updates() != 2 {
		t.Fatalf("latest %+v updates %d", got, s.Updates())
	}
	if !s.LastChange().Equal(now.Add(2 * time.Second)) {
		t.Fatalf("last change %v", s.LastChange())
	}
}

func TestFileWatcherOnlyReportsChanges(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "progress.json")
	store := &Store{}
	w := NewFileWatcher(path, store)
	if w.Poll(time.Now()) {
		t.Fatal("a missing progress file is not an update")
	}
	if err := os.WriteFile(path, []byte(`{"percent": 5}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if !w.Poll(time.Now()) {
		t.Fatal("the first read must report an update")
	}
	if w.Poll(time.Now()) {
		t.Fatal("an unchanged file must not report an update")
	}
	if err := os.WriteFile(path, []byte("half-written {"), 0o600); err != nil {
		t.Fatal(err)
	}
	if w.Poll(time.Now()) {
		t.Fatal("unparsable content must be ignored, not stored")
	}
	if p, _ := store.Latest(); p.Percent != 5 {
		t.Fatalf("the last good progress was lost: %+v", p)
	}
}

func TestNDJSONTeeSplitsLinesAcrossChunks(t *testing.T) {
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now)
	tee.Feed([]byte(`{"percent": 1}` + "\nplain\n" + `{"perc`))
	tee.Feed([]byte(`ent": 2}` + "\n"))
	tee.Feed([]byte(`{"percent": 3}`)) // no trailing newline
	tee.Flush()
	if store.Updates() != 3 {
		t.Fatalf("%d updates, want 3", store.Updates())
	}
	if p, _ := store.Latest(); p.Percent != 3 {
		t.Fatalf("latest %+v", p)
	}
}

// ZConLinuxCloudAgent prints its log lines with "percent":1 forever, so a job
// that reached 42% falls back to 1% on the very next log line - and rest-api
// keeps the last value it was given. The selector is what stops that; it is
// configuration because the next program will name its fields differently
// (measured 2026-09-22, PORTABLE_BACKUP_FACTS.md §2).
func TestOnlyTheChosenLinesCountAsProgress(t *testing.T) {
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now).Select(&LineSelector{
		Key: "event", Values: []string{"job_status", "active"},
	})
	for _, line := range []string{
		`{"type":"backup_monitor","event":"job_status","percent":42,"process_name":"backup","status":"PROCESSING"}`,
		`{"type":"backup_monitor","event":"log","percent":1,"process_name":"unknown","message":"Start backup job"}`,
		`{"type":"backup_monitor","event":"log","percent":1,"process_name":"unknown","message":"copying"}`,
	} {
		tee.Feed([]byte(line + "\n"))
	}
	got, ok := store.Latest()
	if !ok {
		t.Fatal("no progress was kept")
	}
	if got.Percent != 42 {
		t.Fatalf("percent %v - a log line overwrote real progress", got.Percent)
	}
	if got.Phase != "backup" {
		t.Fatalf("phase %q - process_name is the program's own word for the step", got.Phase)
	}
}

func TestWithoutASelectorEveryParsableLineCounts(t *testing.T) {
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now)
	tee.Feed([]byte(`{"percent": 10}` + "\n" + `{"percent": 20}` + "\n"))
	got, _ := store.Latest()
	if got.Percent != 20 {
		t.Fatalf("percent %v", got.Percent)
	}
}

// ---------------------------------------------------------------------------
// A plain-text line can be a verdict (2026-10-18)
// ---------------------------------------------------------------------------

// `recoveryready` printed `[ERROR] setting failed. cp exit code:1` and then
// **exited 0**, so the command was reported complete and the migration went on
// into `setupbootdisk` and `recovery`, which could not work. The exit code is
// the contract and the agent honoured it; this check is the only thing that
// can see the program contradict itself.
//
// The lines below are verbatim from `migration_log_file`.
func TestAPlainTextErrorTagFailsTheCommand(t *testing.T) {
	const failing = "[2026.10.18 09:24:57][ERROR][root] setting failed. cp exit code:1"
	tee := NewNDJSONTee(&Store{}, time.Now).FailTextSeverities([]string{"ERROR"})
	tee.Feed([]byte(failing + "\n"))

	if tee.ReportedFailure() != failing {
		t.Fatalf("reported %q, want the [ERROR] line", tee.ReportedFailure())
	}
}

// **The obvious implementation breaks every successful run.** A successful
// `recoveryready` opens with this line, and `setupbootdisk` does too - 2 of
// the 4 successful runs on record contain the substring `error`, while the
// `[ERROR]` *tag* appears in none of them. A `grep -i error` rule would have
// failed exactly the two kinds it was written to fix.
func TestASuccessfulRunsOwnErrorWordIsNotAFailure(t *testing.T) {
	for _, line := range []string{
		"[2026.10.17 13:42:28][Z000]Open Error OptionConfigAgent.zct",
		"[2026.10.17 13:43:43][boot_efi] setting complete (100%)",
		"[2026.10.17 13:42:31][root] update progress 99% (1.69 GB / 1.71 GB)",
		"cp: cannot stat './usr/lib/modules/6.8.0-147-generic/.fresh-install': No such file or directory",
	} {
		tee := NewNDJSONTee(&Store{}, time.Now).FailTextSeverities([]string{"ERROR"})
		tee.Feed([]byte(line + "\n"))
		if tee.ReportedFailure() != "" {
			t.Fatalf("line %q was read as a failure (%q)", line, tee.ReportedFailure())
		}
	}
}

// `[root]` sits one bracket further along and is an **item tag** - one
// successful run carries 24 of them. Reading the tag from the wrong position
// is the other way to break this.
func TestAnItemTagIsNotASeverity(t *testing.T) {
	tee := NewNDJSONTee(&Store{}, time.Now).FailTextSeverities([]string{"root"})
	tee.Feed([]byte("[2026.10.18 09:24:57][ERROR][root] setting failed.\n"))
	if tee.ReportedFailure() != "" {
		t.Fatal("the third bracket was read as the severity")
	}
}
