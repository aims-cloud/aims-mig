package report

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
	"time"
)

func stderrReporter(t *testing.T, api *fakeRestAPI, now func() time.Time, errMax int) *Reporter {
	t.Helper()
	o, err := OpenOutbox(filepath.Join(t.TempDir(), "outbox.jsonl"), 0, 0, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	return New(Options{
		Outbox: o, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second), Now: now,
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 30 * time.Second,
		ProgressStderrQueueMax: errMax,
		Log:                    func(string, ...interface{}) {},
	})
}

// A stderr line carries no percentage. Sending `percent: 0` with it would
// overwrite a percentage that has already climbed - the receiver leaves the
// column alone only when the field is absent.
func TestAStderrLineCarriesNoPercentOrPhase(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	now := time.Date(2026, 10, 6, 3, 0, 0, 0, time.UTC)
	r := stderrReporter(t, api, func() time.Time { return now }, 0)
	cmd := Command{CommandID: 7, Kind: "backup.start"}

	// A real report first, so there is a percentage to protect.
	raw := json.RawMessage(`{"event":"monit","percent":42}`)
	r.Progress(Progress("vm-0142", cmd, 42, "root", "working", raw, now))
	now = now.Add(6 * time.Second)
	r.Progress(StderrLine("vm-0142", cmd, "tar: /x: Cannot open: Permission denied", now))
	r.Flush(context.Background())

	var errItem map[string]interface{}
	for _, req := range api.received() {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			m := it.(map[string]interface{})
			if m["stream"] == "stderr" {
				errItem = m
			}
		}
	}
	if errItem == nil {
		t.Fatal("stderr 줄이 나가지 않았다")
	}
	if _, ok := errItem["percent"]; ok {
		t.Fatalf("stderr 항목에 percent 가 실렸다: %v", errItem)
	}
	for _, k := range []string{"phase", "message"} {
		if _, ok := errItem[k]; ok {
			t.Fatalf("stderr 항목에 %s 가 실렸다: %v", k, errItem)
		}
	}
	if errItem["raw"].(string) != "tar: /x: Cannot open: Permission denied" {
		t.Fatalf("원문이 그대로 가지 않았다: %v", errItem["raw"])
	}
}

// The two queues must not evict each other. stderr matters most exactly when
// stdout is loudest, so one shared bound would lose the error lines first.
func TestAStdoutFloodDoesNotEvictStderrLines(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	now := time.Date(2026, 10, 6, 3, 0, 0, 0, time.UTC)
	r := New(Options{
		Outbox: nil, Sender: NewHTTPSender(api.URL, DefaultPath, "", time.Second),
		Now:              func() time.Time { return now },
		ProgressInterval: 5 * time.Second, ProgressKeepalive: 0,
		ProgressQueueMax: 4, ProgressStderrQueueMax: 4, ProgressBatchMax: 100,
		Log: func(string, ...interface{}) {},
	})
	cmd := Command{CommandID: 9, Kind: "backup.start"}
	r.Progress(StderrLine("vm-0142", cmd, "첫 에러 줄", now))
	for i := 0; i < 50; i++ { // stdout 홍수
		raw := json.RawMessage(fmt.Sprintf(`{"percent":%d}`, i))
		r.Progress(Progress("vm-0142", cmd, float64(i), "root", "", raw, now))
	}
	r.Flush(context.Background())

	found := false
	for _, req := range api.received() {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			m := it.(map[string]interface{})
			if m["stream"] == "stderr" && m["raw"] == "첫 에러 줄" {
				found = true
			}
		}
	}
	if !found {
		t.Fatal("stdout 50줄이 stderr 한 줄을 밀어냈다 — 큐가 분리되지 않았다")
	}
}

// A keepalive repeats the job's current value. Built from a stderr line it
// would broadcast an error sentence as the job's state.
func TestAKeepaliveNeverRepeatsAStderrLine(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	now := time.Date(2026, 10, 6, 3, 0, 0, 0, time.UTC)
	r := stderrReporter(t, api, func() time.Time { return now }, 0)
	cmd := Command{CommandID: 11, Kind: "backup.start"}
	raw := json.RawMessage(`{"event":"monit","percent":77}`)
	r.Progress(Progress("vm-0142", cmd, 77, "root", "정상 문장", raw, now))
	now = now.Add(6 * time.Second)
	r.Progress(StderrLine("vm-0142", cmd, "에러 줄", now))
	r.Flush(context.Background())

	now = now.Add(31 * time.Second)
	r.Flush(context.Background())

	for _, req := range api.received() {
		items, _ := req.Body["items"].([]interface{})
		for _, it := range items {
			m := it.(map[string]interface{})
			if m["keepalive"] == true {
				if m["stream"] != nil {
					t.Fatalf("keepalive 가 stderr 를 반복했다: %v", m)
				}
				if m["message"] != "정상 문장" {
					t.Fatalf("keepalive 가 엉뚱한 값을 들고 있다: %v", m)
				}
				return
			}
		}
	}
	t.Fatal("keepalive 가 나가지 않았다")
}
