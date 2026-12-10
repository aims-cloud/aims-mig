package agent

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"mig-agent/internal/report"
)

type collectSink struct{ events []report.Event }

func (c *collectSink) Report(e report.Event)   { c.events = append(c.events, e) }
func (c *collectSink) Progress(e report.Event) {}

func (c *collectSink) outputs() map[string]map[string]interface{} {
	out := map[string]map[string]interface{}{}
	for _, e := range c.events {
		if e.Type != report.TypeOutput {
			continue
		}
		var doc map[string]interface{}
		_ = json.Unmarshal(e.Payload, &doc)
		out[doc["kind"].(string)] = doc
	}
	return out
}

func writeWork(t *testing.T, stdout, stderr string) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "stdout.log"), []byte(stdout), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "stderr.log"), []byte(stderr), 0o640); err != nil {
		t.Fatal(err)
	}
	return dir
}

var at = func() time.Time { return time.Date(2026, 10, 6, 6, 0, 0, 0, time.UTC) }

// The record layer exists to promise completeness, so the hash must be of the
// file on disk and the two byte counts must agree when nothing was cut.
func TestAnUploadedFileCarriesItsOwnHashAndSize(t *testing.T) {
	body := "line one\nline two\n"
	dir := writeWork(t, body, "")
	sink := &collectSink{}
	uploadOutput(sink, "vm-0142", report.Command{CommandID: 7}, dir, 0, at, func(string, ...interface{}) {})

	got := sink.outputs()
	o := got["stdout"]
	if o == nil {
		t.Fatalf("stdout 이 올라가지 않았다: %v", got)
	}
	sum := sha256.Sum256([]byte(body))
	if o["sha256"] != hex.EncodeToString(sum[:]) {
		t.Fatalf("해시가 파일 원본의 것이 아니다: %v", o["sha256"])
	}
	if o["original_bytes"].(float64) != float64(len(body)) {
		t.Fatalf("original_bytes %v, 기대 %d", o["original_bytes"], len(body))
	}
	if o["complete"] != true {
		t.Fatalf("자르지 않았는데 complete 가 아니다: %v", o)
	}
	raw, err := base64.StdEncoding.DecodeString(o["content_base64"].(string))
	if err != nil || string(raw) != body {
		t.Fatalf("본문이 원본과 다르다: %q", raw)
	}
}

// **"프로그램이 아무것도 안 썼다" 와 "우리가 안 보냈다" 는 받는 쪽에서 똑같이 보인다** —
// 행이 없으면 둘을 가를 수 없다. 그래서 0바이트도 올린다. 받는 쪽이 0바이트를
// stored=0 · complete=1 로 받아 주는 것을 확인했다.
func TestAnEmptyStderrIsStillUploaded(t *testing.T) {
	dir := writeWork(t, "something\n", "")
	sink := &collectSink{}
	uploadOutput(sink, "vm-0142", report.Command{CommandID: 7}, dir, 0, at, func(string, ...interface{}) {})

	o := sink.outputs()["stderr"]
	if o == nil {
		t.Fatal("빈 stderr 가 올라가지 않았다 — 안 보낸 것과 구분되지 않는다")
	}
	if o["original_bytes"].(float64) != 0 || o["complete"] != true {
		t.Fatalf("빈 파일의 표시가 틀렸다: %v", o)
	}
	if o["content_base64"] != "" {
		t.Fatalf("빈 파일인데 본문이 있다: %v", o["content_base64"])
	}
}

// 잘렸으면 숫자가 그것을 말해야 한다. 불리언만으로는 **얼마나** 를 말할 수 없다.
func TestATruncatedFileSaysHowMuchWasCut(t *testing.T) {
	body := "0123456789abcdef"
	dir := writeWork(t, body, "")
	var warned string
	sink := &collectSink{}
	uploadOutput(sink, "vm-0142", report.Command{CommandID: 7}, dir, 8, at,
		func(f string, a ...interface{}) { warned = f })

	o := sink.outputs()["stdout"]
	if o["complete"] != false {
		t.Fatalf("잘렸는데 complete 가 true 다: %v", o)
	}
	if o["original_bytes"].(float64) != 16 {
		t.Fatalf("original_bytes 가 원본 크기가 아니다: %v", o["original_bytes"])
	}
	raw, _ := base64.StdEncoding.DecodeString(o["content_base64"].(string))
	// **앞쪽**을 보낸다 — 프로그램은 할 일을 하기 전에 말하므로 시작이 실패를 설명한다.
	if string(raw) != "01234567" {
		t.Fatalf("앞 8바이트가 아니다: %q", raw)
	}
	sum := sha256.Sum256([]byte(body))
	if o["sha256"] != hex.EncodeToString(sum[:]) {
		t.Fatal("해시가 자른 뒤의 것이다 — 원본 파일의 해시여야 한다")
	}
	if warned == "" {
		t.Fatal("잘랐는데 로그가 없다")
	}
}

// 파일이 없는 것은 실패가 아니다 — 프로그램이 시작조차 못 했을 수 있다.
func TestAMissingFileIsNotReportedAsAnError(t *testing.T) {
	sink := &collectSink{}
	var warned int
	uploadOutput(sink, "vm-0142", report.Command{CommandID: 7}, t.TempDir(), 0, at,
		func(string, ...interface{}) { warned++ })
	if len(sink.outputs()) != 0 {
		t.Fatalf("없는 파일을 올렸다: %v", sink.outputs())
	}
	if warned != 0 {
		t.Fatalf("없는 파일로 경고를 %d번 냈다", warned)
	}
}

// 기록 층은 **내구** 경로다 — 진행률처럼 버려지면 안 된다.
func TestAnOutputEventIsDurable(t *testing.T) {
	e := report.Output("vm-0142", report.Command{CommandID: 7}, "stdout", "stdout.log",
		3, "abc", true, []byte("abc"), at())
	if !e.Durable() {
		t.Fatal("기록 층 이벤트가 내구가 아니다 — 끊기면 사라진다")
	}
}
