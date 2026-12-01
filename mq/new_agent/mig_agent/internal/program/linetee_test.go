package program

import "testing"

// stderr arrives in whatever chunks the pipe hands over, which has nothing to
// do with line boundaries. A line split across two reads must come out whole.
func TestALineSplitAcrossReadsComesOutWhole(t *testing.T) {
	var got []string
	tee := NewLineTee(func(s string) { got = append(got, s) }, 0)
	tee.Feed([]byte("tar: /x: Cannot "))
	tee.Feed([]byte("open: Permission denied\nnext line\n"))
	tee.Close()
	want := []string{"tar: /x: Cannot open: Permission denied", "next line"}
	if len(got) != len(want) {
		t.Fatalf("%d줄: %q", len(got), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("[%d] %q, 기대 %q", i, got[i], want[i])
		}
	}
}

// A program that dies mid-line still said something, and that fragment is
// often the reason it died.
func TestATrailingLineWithoutNewlineIsFlushed(t *testing.T) {
	var got []string
	tee := NewLineTee(func(s string) { got = append(got, s) }, 0)
	tee.Feed([]byte("죽기 직전 한 마디"))
	tee.Close()
	if len(got) != 1 || got[0] != "죽기 직전 한 마디" {
		t.Fatalf("%q", got)
	}
}

// Blank padding must not become history rows that say nothing.
func TestBlankLinesAreDropped(t *testing.T) {
	var got []string
	tee := NewLineTee(func(s string) { got = append(got, s) }, 0)
	tee.Feed([]byte("\n\n  \n\r\n실제 내용\n\n"))
	tee.Close()
	if len(got) != 1 || got[0] != "실제 내용" {
		t.Fatalf("%q", got)
	}
}

// A program writing megabytes without a newline must not grow the buffer
// without limit.
func TestAnEndlessLineIsCutAtTheCap(t *testing.T) {
	var got []string
	tee := NewLineTee(func(s string) { got = append(got, s) }, 8)
	tee.Feed([]byte("abcdefghijklmnop"))
	tee.Close()
	if len(got) != 2 || got[0] != "abcdefgh" || got[1] != "ijklmnop" {
		t.Fatalf("%q", got)
	}
}

// CRLF 로 끝나는 줄에서 \r 가 내용에 섞이면 안 된다 (윈도우 프로그램).
func TestCarriageReturnIsTrimmed(t *testing.T) {
	var got []string
	tee := NewLineTee(func(s string) { got = append(got, s) }, 0)
	tee.Feed([]byte("윈도우 줄\r\n"))
	tee.Close()
	if len(got) != 1 || got[0] != "윈도우 줄" {
		t.Fatalf("%q", got)
	}
}
