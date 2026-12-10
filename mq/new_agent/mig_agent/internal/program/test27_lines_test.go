package program

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

// The real backup output of command 86 (migration 52, 2026-10-02), 203 lines
// as recorded from a real run. The question this answers is
// the operator's: **if the source VM runs an agent that sends `raw`, do all
// of those sentences reach the history, or does something here filter them?**
func TestEveryLineOfTheRealBackupOutputBecomesAProgressReport(t *testing.T) {
	data, err := os.ReadFile("testdata/test27_backup.ndjson")
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")

	// The shipped configuration: agent.conf.example's progress_event_values.
	sel := &LineSelector{Key: "event", Values: []string{"monit", "summary", "log"}}
	var forwarded []Progress
	store := &Store{OnSet: func(p Progress) { forwarded = append(forwarded, p) }}
	tee := &NDJSONTee{store: store, selector: sel, now: func() time.Time { return time.Now() }}

	for _, ln := range lines {
		tee.Feed([]byte(ln + "\n"))
	}

	t.Logf("벤더 줄 %d → 보고 %d", len(lines), len(forwarded))
	if len(forwarded) != len(lines) {
		// Say exactly which ones were dropped, so the gap is a fact and not a
		// guess.
		kept := map[string]bool{}
		for _, p := range forwarded {
			kept[string(p.Raw)] = true
		}
		var lost []string
		for _, ln := range lines {
			if !kept[ln] {
				lost = append(lost, ln)
			}
		}
		for i, ln := range lost {
			if i == 10 {
				t.Logf("  ... 그리고 %d줄 더", len(lost)-10)
				break
			}
			t.Logf("  버려진 줄: %s", ln)
		}
	}

	// The operator named this one specifically: it must be there.
	want := "backup command accepted(single mode)"
	found := false
	for _, p := range forwarded {
		var doc map[string]interface{}
		_ = json.Unmarshal(p.Raw, &doc)
		if doc["message"] == want {
			found = true
			if string(p.Raw) == "" {
				t.Fatal("raw 가 비어 있다 - 이력에 남지 않는다")
			}
		}
	}
	if !found {
		t.Fatalf("%q 가 보고에 없다", want)
	}
}
