package program

import (
	"strings"
	"testing"
	"time"
)

// `recoveryready` 의 실제 출력 모양이다(migration 56, 명령 103 전문에서 발췌).
// **JSON 이 한 줄도 없다** — 벤더가 그 모드에서는 평문을 쓴다. 그런데 그 평문이
// 2초마다 복사 진행률을 담고 있어서, 버리면 76초 구간이 통째로 빈다.
const recoveryReadyOut = `[2026.10.06 05:51:03][Z000]Open Error OptionConfigAgent.zct
[2026.10.06 05:51:03][Z000]Log path :
[2026.10.06 05:51:03]Operation mode : recoveryready
[2026.10.06 05:51:03]ZConverter device name(Last) : /dev/vdb
[2026.10.06 05:51:03]mkdir -p
[2026.10.06 05:51:23][root] source size: 1.68 GB
[2026.10.06 05:51:25][root] update progress 8% (148.1 MB / 1.68 GB)
[2026.10.06 05:51:27][root] update progress 21% (374.6 MB / 1.68 GB)
[2026.10.06 05:52:03][root] update progress 100% (1.70 GB / 1.68 GB)
[2026.10.06 05:52:05][root] setting complete (100%)

[2026.10.06 05:52:09][boot] setting complete (100%)
`

func TestPlainTextStdoutLinesAreForwarded(t *testing.T) {
	// 배포본과 같은 설정으로 돌린다.
	sel := &LineSelector{Key: "event", Values: []string{"monit", "summary", "log"}}
	var progress, text []string
	store := &Store{OnSet: func(p Progress) { progress = append(progress, string(p.Raw)) }}
	tee := NewNDJSONTee(store, func() time.Time { return time.Now() }).
		Select(sel).
		OnText(func(s string) { text = append(text, s) })

	tee.Feed([]byte(recoveryReadyOut))
	tee.Flush()

	if len(progress) != 0 {
		t.Fatalf("JSON 이 없는데 진행률 보고가 %d건 나왔다", len(progress))
	}
	// 빈 줄 하나를 뺀 11줄.
	if len(text) != 11 {
		t.Fatalf("텍스트 %d줄, 기대 11줄: %q", len(text), text)
	}
	for _, want := range []string{
		"update progress 8% (148.1 MB / 1.68 GB)",
		"mkdir -p",
		"Open Error OptionConfigAgent.zct",
	} {
		found := false
		for _, l := range text {
			if strings.Contains(l, want) {
				found = true
			}
		}
		if !found {
			t.Fatalf("%q 가 전달되지 않았다", want)
		}
	}
}

// 설정이 **일부러 거른** event 는 텍스트로도 돌려보내지 않는다. 돌려보내면 그
// 설정이 아무 효과도 없어진다.
func TestAFilteredEventDoesNotComeBackAsText(t *testing.T) {
	sel := &LineSelector{Key: "event", Values: []string{"monit"}}
	var text []string
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now).Select(sel).OnText(func(s string) { text = append(text, s) })
	tee.Feed([]byte(`{"event":"log","percent":0,"message":"걸러져야 한다"}` + "\n"))
	tee.Flush()
	if len(text) != 0 {
		t.Fatalf("걸러진 event 가 텍스트로 돌아왔다: %q", text)
	}
}

// JSON 이지만 진행률 필드가 없는 줄에도 문장이 있을 수 있다.
func TestAJsonLineWithoutProgressFieldsGoesAsText(t *testing.T) {
	var text []string
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now).OnText(func(s string) { text = append(text, s) })
	tee.Feed([]byte(`{"note":"퍼센트도 단계도 없다"}` + "\n"))
	tee.Flush()
	if len(text) != 1 {
		t.Fatalf("텍스트로 가지 않았다: %q", text)
	}
}

// 빈 줄은 버린다 — 아무것도 말하지 않는 행을 이력에 쌓지 않는다.
func TestBlankStdoutLinesAreNotForwarded(t *testing.T) {
	var text []string
	store := &Store{}
	tee := NewNDJSONTee(store, time.Now).OnText(func(s string) { text = append(text, s) })
	tee.Feed([]byte("\n   \n\r\n내용\n"))
	tee.Flush()
	if len(text) != 1 || text[0] != "내용" {
		t.Fatalf("%q", text)
	}
}
