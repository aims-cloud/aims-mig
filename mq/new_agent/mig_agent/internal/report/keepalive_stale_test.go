package report

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"testing"
	"time"
)

// The remaining explanation for migration 51, reconstructed from rest-api's
// row timings. Five other hypotheses were ruled out by data; this one fits
// every number, including the keepalive's exact timestamp and the exact stale
// value it carried.
//
// The idea: a progress request that **rest-api processed** but that the agent
// read as a failure (timeout, dropped response). The agent then leaves
// lastSent/lastAt at the last batch it believes was delivered - which is now
// *older than what the server already has* - and the keepalive broadcasts it,
// walking the server's percentage backwards.
//
// Reconstruction (times from migration_progress_log, command 85):
//
//	05:59:27.92  batch A (log lines, percent 0) - delivered, lastAt = 27.92
//	05:59:32.94  batch B (nID 13)              - stored by rest-api, agent sees an error
//	05:59:36.17  batch C (nID 14, percent 99)  - same
//	05:59:37.32  batch D (nID 15, percent 99)  - same
//	05:59:57.92  keepalive = 27.92 + 30 s      - carries batch A's value: 0%
//
// Both oddities fall out of it: the 5 s interval looks bypassed at 36.17
// (lastAt is still 27.92, so 8.2 s have "elapsed"), and the keepalive fires at
// :57.92 rather than :06 (also measured from 27.92).
func TestAKeepaliveMustNotBroadcastAValueOlderThanWhatWasAlreadyAttempted(t *testing.T) {
	// Fail every request after the first batch, the way a lost response looks
	// from here: the server has the rows, the agent does not know it.
	// Request 1 is delivered. Requests 2 and 3 carry the newer lines and are
	// the ones whose response is lost. The keepalive that follows must be
	// delivered, or there is nothing to assert on.
	api := newFakeRestAPI(t, func(n int) int {
		if n == 2 || n == 3 {
			return http.StatusInternalServerError
		}
		return http.StatusOK
	})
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

	line(0, "Migration environment : Offline") // batch A - delivered
	r.Flush(context.Background())

	now = now.Add(5 * time.Second)
	line(0, "info") // batch B - stored by the server, error here
	r.Flush(context.Background())

	now = now.Add(4 * time.Second)
	line(99, "Archive extraction completed") // batch C
	r.Flush(context.Background())

	now = now.Add(time.Second)
	line(99, "Archive extraction completed") // batch D
	r.Flush(context.Background())

	// Quiet, then the keepalive.
	now = now.Add(30 * time.Second)
	r.Flush(context.Background())

	got := api.received()
	var ka map[string]interface{}
	for _, req := range got {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			m := it.(map[string]interface{})
			if m["keepalive"] == true {
				ka = m
			}
		}
	}
	if ka == nil {
		t.Fatalf("no keepalive was sent in %d requests", len(got))
	}
	if ka["percent"].(float64) != 99 {
		t.Fatalf("the keepalive broadcast percent %v after 99 had already been "+
			"attempted: this is the migration 51 rewind, reproduced", ka["percent"])
	}
}
