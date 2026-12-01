package report

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
	"time"
)

// Measured on migration 51: the current-value percentage went 99 -> 0 -> 99
// during a window in which no new vendor line arrived, so the only thing sent
// was a keepalive. A keepalive must repeat the **newest** value of the
// command, never an earlier one - the vendor's log lines all carry percent 0
// and they outnumber the monit lines seven to two.
func TestAKeepaliveRepeatsTheNewestValueNotAnEarlierOne(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 10, 2, 5, 59, 22, 0, time.UTC)
	r := New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 85, Kind: "recovery.start"}
	// The real shape: seven log lines at 0, then two monit lines at 99. The
	// agent's clamp means the log lines carry 0 and the monit lines 99.
	for i := 0; i < 7; i++ {
		raw := json.RawMessage(fmt.Sprintf(`{"event":"log","percent":0,"message":"line %d"}`, i))
		r.Progress(Progress("vm-0142", cmd, 0, "", fmt.Sprintf("line %d", i), raw, now))
	}
	for i := 0; i < 2; i++ {
		raw := json.RawMessage(`{"event":"monit","percent":99,"backup_name":"boot"}`)
		r.Progress(Progress("vm-0142", cmd, 99, "boot", "Archive extraction completed", raw, now))
	}
	r.Flush(context.Background())

	now = now.Add(31 * time.Second) // quiet: only a keepalive is due
	r.Flush(context.Background())

	got := api.received()
	last := got[len(got)-1].Body["items"].([]interface{})
	ka := last[len(last)-1].(map[string]interface{})
	if ka["raw"] != nil {
		t.Fatalf("that was not a keepalive: %v", ka)
	}
	if ka["percent"].(float64) != 99 {
		t.Fatalf("keepalive repeated percent %v, expected the newest value 99 - "+
			"this is the 99->0 rewind seen on migration 51", ka["percent"])
	}
	if ka["message"].(string) != "Archive extraction completed" {
		t.Fatalf("keepalive repeated an earlier message: %q", ka["message"])
	}
}
