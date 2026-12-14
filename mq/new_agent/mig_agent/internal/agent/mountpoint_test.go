package agent

import (
	"encoding/json"
	"strings"
	"testing"
)

// The failure this guards against is not "the backup fails" - it is "the
// backup succeeds and holds the wrong data". The vendor program reads
// mount_point, keeps the first 29 characters, and if that shorter path
// exists it backs *that* up and exits 0.
func TestALongMountPointIsRefusedBeforeTheProgramRuns(t *testing.T) {
	payload := json.RawMessage(`{"backup":[
		{"mount_point":"/srv/app/releases/2026-09-22/current","backup_type":"full"}]}`)
	bad := checkMountPoints(payload, DefaultMountPointMax)
	if len(bad) != 1 {
		t.Fatalf("violations %+v", bad)
	}
	if bad[0].Field != "backup[0].mount_point" {
		t.Fatalf("field %q", bad[0].Field)
	}
	// The message has to show what the program would actually use, because
	// that is the part an operator cannot guess.
	if bad[0].Would != "/srv/app/releases/2026-09-22/" {
		t.Fatalf("truncation %q", bad[0].Would)
	}
	detail := mountPointDetail(bad, DefaultMountPointMax)
	for _, want := range []string{"/srv/app/releases/2026-09-22/", "29자"} {
		if !strings.Contains(detail, want) {
			t.Fatalf("detail %q does not mention %q", detail, want)
		}
	}
}

func TestExactlyTheLimitIsAllowed(t *testing.T) {
	at := strings.Repeat("a", DefaultMountPointMax-1) // "/" + 28 = 29
	payload := json.RawMessage(`{"backup":[{"mount_point":"/` + at + `"}]}`)
	if bad := checkMountPoints(payload, DefaultMountPointMax); len(bad) != 0 {
		t.Fatalf("a path of exactly the limit was refused: %+v", bad)
	}
	payload = json.RawMessage(`{"backup":[{"mount_point":"/` + at + `b"}]}`)
	if bad := checkMountPoints(payload, DefaultMountPointMax); len(bad) != 1 {
		t.Fatalf("one character over the limit was allowed: %+v", bad)
	}
}

func TestRecoveryAndJobArraysAreCheckedToo(t *testing.T) {
	long := "/mnt/restore/target/volume/one/deep"
	payload := json.RawMessage(`{
		"recovery":[{"mount_point":"` + long + `"}],
		"job":[{"backup":[{"mount_point":"` + long + `"}]}]}`)
	bad := checkMountPoints(payload, DefaultMountPointMax)
	if len(bad) != 2 {
		t.Fatalf("violations %+v - recovery and job[] use the same parser", bad)
	}
	fields := bad[0].Field + " " + bad[1].Field
	for _, want := range []string{"recovery[0]", "job[0].backup[0]"} {
		if !strings.Contains(fields, want) {
			t.Fatalf("fields %q do not name %q", fields, want)
		}
	}
}

// Multi-byte paths: the vendor truncates bytes, so a 20-character Korean path
// is 60 bytes and would be cut mid-character. Counting characters here would
// wave it through.
func TestTruncationIsCountedInBytesNotCharacters(t *testing.T) {
	path := "/데이터/백업대상/이번달"
	if len([]rune(path)) > DefaultMountPointMax {
		t.Fatalf("test path is %d characters; it must be short in characters to be meaningful", len([]rune(path)))
	}
	if len(path) <= DefaultMountPointMax {
		t.Fatalf("test path is %d bytes; it must exceed the limit in bytes", len(path))
	}
	if bad := checkMountPoints(json.RawMessage(`{"backup":[{"mount_point":"`+path+`"}]}`), DefaultMountPointMax); len(bad) != 1 {
		t.Fatalf("a path that is short in characters but long in bytes was allowed: %+v", bad)
	}
}

func TestTheCheckCanBeTurnedOffForAFixedVendor(t *testing.T) {
	payload := json.RawMessage(`{"backup":[{"mount_point":"/srv/app/releases/2026-09-22/current"}]}`)
	for _, off := range []int{0, -1} {
		if bad := checkMountPoints(payload, off); len(bad) != 0 {
			t.Fatalf("max=%d still refused: %+v", off, bad)
		}
	}
}

// A payload the agent cannot read is not this check's business: the command
// fails later with the parse error, which says more than a guess from here.
func TestAnUnreadablePayloadIsLeftToTheNormalPath(t *testing.T) {
	for _, raw := range []string{"", "null", "[1,2,3]", "{oops"} {
		if bad := checkMountPoints(json.RawMessage(raw), DefaultMountPointMax); len(bad) != 0 {
			t.Fatalf("payload %q produced %+v", raw, bad)
		}
	}
}
