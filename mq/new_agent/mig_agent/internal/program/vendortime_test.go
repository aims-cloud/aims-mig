package program

import (
	"testing"
	"time"
)

func TestParseVendorTime(t *testing.T) {
	seoul := time.FixedZone("KST", 9*3600)

	cases := []struct {
		name string
		in   string
		loc  *time.Location
		want string // RFC3339 in UTC, or "" for "must not parse"
	}{
		// 실측 두 형식. NDJSON 은 하이픈, 평문 접두어는 점이다.
		{"NDJSON 의 time 필드", "2026-10-12 05:41:54", time.UTC, "2026-10-12T05:41:54Z"},
		{"평문 접두어 형식", "2026.10.12 05:46:52", time.UTC, "2026-10-12T05:46:52Z"},
		{"T 구분자도 받는다", "2026-10-12T05:41:54", time.UTC, "2026-10-12T05:41:54Z"},

		// **벤더는 지역 시각을 찍고 오프셋을 안 붙인다.** 그래서 어느 지역으로
		// 읽을지는 부르는 쪽이 정한다 — 같은 기계에서 도는 agent 의 지역이다.
		{"지역 시각으로 읽는다", "2026-10-12 05:41:54", seoul, "2026-10-11T20:41:54Z"},

		// 오프셋이 붙어 오면 그것을 따른다 — 지역으로 다시 해석하면 안 된다.
		{"명시된 오프셋이 이긴다", "2026-10-12T05:41:54+09:00", time.UTC, "2026-10-11T20:41:54Z"},

		{"빈 문자열", "", time.UTC, ""},
		{"공백만", "   ", time.UTC, ""},
		{"형식이 다르면 안 읽는다", "12/10/2026 05:41", time.UTC, ""},
		{"날짜만", "2026-10-12", time.UTC, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, ok := ParseVendorTime(c.in, c.loc)
			if c.want == "" {
				if ok {
					t.Fatalf("읽히면 안 되는데 %s 로 읽었다", got.UTC().Format(time.RFC3339))
				}
				return
			}
			if !ok {
				t.Fatalf("%q 를 못 읽었다", c.in)
			}
			if g := got.UTC().Format(time.RFC3339); g != c.want {
				t.Fatalf("%q → %s, want %s", c.in, g, c.want)
			}
		})
	}
}

// nil 지역은 UTC 다. 부르는 쪽이 `time.Local` 을 못 주는 자리가 있어도 죽지 않아야 한다.
func TestParseVendorTimeNilLocationIsUTC(t *testing.T) {
	got, ok := ParseVendorTime("2026-10-12 05:41:54", nil)
	if !ok {
		t.Fatal("못 읽었다")
	}
	if g := got.UTC().Format(time.RFC3339); g != "2026-10-12T05:41:54Z" {
		t.Fatalf("got %s", g)
	}
}

func TestVendorTimePrefix(t *testing.T) {
	cases := []struct {
		name string
		line string
		want string
	}{
		// 실측 줄 그대로.
		{"setupbootdisk 의 첫 줄",
			"[2026.10.12 05:48:16][Z000]Open Error OptionConfigAgent.zct",
			"2026-10-12T05:48:16Z"},
		{"recoveryready 의 진행 줄",
			"[2026.10.12 05:46:52][Z000]Starting ZConverter Linux agent process",
			"2026-10-12T05:46:52Z"},

		// **접두어가 없는 줄은 도착 시각으로 떨어져야 한다** — 실측 93행 중 5행이
		// 그랬다. 거기서 추측한 시각을 넣으면 거짓이 된다.
		{"접두어 없음", "[root] update progress 21% (374.6 MB / 1.68 GB)", ""},
		{"대괄호로 시작하지만 시각이 아님", "[Z000]Starting", ""},
		{"닫는 대괄호가 없다", "[2026.10.12 05:48:16 Starting", ""},
		{"빈 줄", "", ""},
		{"대괄호만", "[", ""},
		{"평범한 줄", "Starting ZConverter Linux agent process", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, ok := VendorTimePrefix(c.line, time.UTC)
			if c.want == "" {
				if ok {
					t.Fatalf("읽히면 안 되는데 %s 로 읽었다", got.UTC().Format(time.RFC3339))
				}
				return
			}
			if !ok {
				t.Fatalf("%q 에서 시각을 못 뽑았다", c.line)
			}
			if g := got.UTC().Format(time.RFC3339); g != c.want {
				t.Fatalf("%q → %s, want %s", c.line, g, c.want)
			}
		})
	}
}

// migration 61 의 실측을 그대로 재현한다: `setupbootdisk` 59행이 **한 초**에
// 도착했지만 벤더는 **두 초**에 걸쳐 찍었다. 접두어를 읽으면 그 둘이 갈린다.
func TestPrefixSeparatesWhenItHappenedFromWhenItArrived(t *testing.T) {
	arrived := time.Date(2026, 10, 12, 5, 48, 17, 0, time.UTC) // 전부 같은 초에 도착
	lines := []string{
		"[2026.10.12 05:48:16][Z000]Open Error OptionConfigAgent.zct",
		"[2026.10.12 05:48:16][Z000]Starting ZConverter Linux agent process",
		"[2026.10.12 05:48:17][Z000]Setup boot disk done",
	}
	seen := map[string]int{}
	for _, l := range lines {
		at, ok := VendorTimePrefix(l, time.UTC)
		if !ok {
			t.Fatalf("%q", l)
		}
		if at.After(arrived) {
			t.Fatalf("벤더 시각이 도착 시각보다 뒤다: %s > %s", at, arrived)
		}
		seen[at.UTC().Format("15:04:05")]++
	}
	if len(seen) != 2 {
		t.Fatalf("서로 다른 초가 %d개, 2개여야 한다: %v", len(seen), seen)
	}
}
