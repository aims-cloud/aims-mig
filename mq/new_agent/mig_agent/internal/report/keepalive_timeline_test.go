package report

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
	"time"
)

// The timeline measured on migration 51 (command 85, recovery.start):
//
//	05:59:22  log line, percent 0
//	05:59:27  five log lines, percent 0
//	05:59:28  log line, percent 0
//	05:59:36  monit line, percent 99
//	05:59:37  monit line, percent 99
//	05:59:57  a keepalive arrived carrying **percent 0** and the 05:59:27
//	          sentence - one batch stale (rest-api read it out of report_dedup)
//
// So the question this test asks is narrow: after a second batch goes out,
// does the keepalive that follows carry the second batch's value?
func TestTheKeepaliveAfterASecondBatchCarriesTheSecondBatchsValue(t *testing.T) {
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
	line := func(pct float64, msg string) {
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%v,"message":%q}`, pct, msg))
		r.Progress(Progress("vm-0142", cmd, pct, "", msg, raw, now))
	}

	// First batch: the log lines, all at percent 0.
	line(0, "Repository type : local")
	now = now.Add(5 * time.Second) // 05:59:27
	for i := 0; i < 5; i++ {
		line(0, fmt.Sprintf("info %d", i))
	}
	line(0, "Migration environment : Offline")
	r.Flush(context.Background())

	// Second batch: the monit lines at 99, nine seconds later - past the 5 s
	// interval, so this is a separate request.
	now = now.Add(9 * time.Second) // 05:59:36
	line(99, "Archive extraction completed")
	now = now.Add(time.Second) // 05:59:37
	line(99, "Archive extraction completed")
	r.Flush(context.Background())

	// Quiet. The keepalive is due.
	now = now.Add(31 * time.Second) // 06:00:08
	r.Flush(context.Background())

	got := api.received()
	if len(got) < 3 {
		t.Fatalf("%d requests, expected two batches and a keepalive", len(got))
	}
	items := got[len(got)-1].Body["items"].([]interface{})
	ka := items[len(items)-1].(map[string]interface{})
	if ka["raw"] != nil {
		t.Fatalf("the last request was not a keepalive: %v", ka)
	}
	if ka["percent"].(float64) != 99 {
		t.Fatalf("keepalive carried percent %v, expected 99 from the second batch - "+
			"this is the 99->0 rewind measured on migration 51", ka["percent"])
	}
	if ka["message"].(string) != "Archive extraction completed" {
		t.Fatalf("keepalive carried a stale sentence %q", ka["message"])
	}
}
