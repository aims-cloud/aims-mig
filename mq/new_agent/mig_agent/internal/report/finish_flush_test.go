package report

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
	"time"
)

// The vendor prints its closing lines - `monit 100` per item and then the
// `summary` - within a second of exiting, so they are still queued when the
// command's done event goes out. Measured on migration 52: three of those
// four lines were thrown away with the queue, and they are the lines that say
// each item finished (migration 51 kept all four only because the send window
// fell differently: 14 rows against 10).
func TestTheClosingLinesSurviveTheCommandsDoneEvent(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 10, 2, 8, 52, 20, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 89, Kind: "recovery.start"}
	line := func(pct float64, phase, msg string) {
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%v,"backup_name":%q,"message":%q}`, pct, phase, msg))
		r.Progress(Progress("vm-0142", cmd, pct, phase, msg, raw, now))
	}

	// One line gets out, so the interval gate is armed.
	line(99, "efi", "Archive extraction completed")
	r.Flush(context.Background())

	// The four closing lines, all inside the 5 s window - they stay queued.
	now = now.Add(time.Second)
	for _, phase := range []string{"root", "boot", "efi"} {
		line(100, phase, "Recovery and finalization completed")
	}
	line(100, "recovery", "Recovery and finalization completed")

	// The program exits and the command reports done.
	r.Report(Done("vm-0142", cmd, now))
	r.Flush(context.Background())

	var closing int
	for _, req := range api.received() {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			m := it.(map[string]interface{})
			if m["percent"].(float64) == 100 {
				closing++
			}
		}
	}
	if closing != 4 {
		t.Fatalf("%d of the 4 closing lines went out: the done event discarded the rest", closing)
	}

	// And the finished command must not get a keepalive afterwards.
	before := len(api.received())
	now = now.Add(31 * time.Second)
	r.Flush(context.Background())
	for _, req := range api.received()[before:] {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			if it.(map[string]interface{})["keepalive"] == true {
				t.Fatal("a finished command is still sending keepalives")
			}
		}
	}
}
