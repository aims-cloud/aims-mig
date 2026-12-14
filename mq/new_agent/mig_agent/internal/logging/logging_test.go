package logging

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func fixedNow() func() time.Time {
	t0 := time.Date(2026, 9, 21, 4, 0, 0, 0, time.UTC)
	return func() time.Time { return t0 }
}

func TestLevelFiltering(t *testing.T) {
	var buf bytes.Buffer
	l, err := New(Options{Level: LevelWarn, Stderr: &buf, Now: fixedNow()})
	if err != nil {
		t.Fatal(err)
	}
	l.Debugf("d")
	l.Infof("i")
	l.Warnf("w")
	l.Errorf("e")
	out := buf.String()
	if strings.Contains(out, " d") || strings.Contains(out, " i") {
		t.Fatalf("debug/info leaked: %q", out)
	}
	if !strings.Contains(out, "WARN  w") || !strings.Contains(out, "ERROR e") {
		t.Fatalf("missing lines: %q", out)
	}
	if !strings.HasPrefix(out, "2026-09-21T04:00:00.000Z") {
		t.Fatalf("timestamp format: %q", out)
	}
}

func TestSecretsNeverReachTheLog(t *testing.T) {
	var buf bytes.Buffer
	l, _ := New(Options{Level: LevelDebug, Stderr: &buf, Now: fixedNow()})
	l.AddSecret("s3cr3t-enrolment-token")
	l.Infof("registering with token %s", "s3cr3t-enrolment-token")
	l.Infof("url=http://h/x?token=s3cr3t-enrolment-token")
	l.Infof("Authorization: Bearer abcdef123456")
	l.Infof("password = hunter2xyz")
	out := buf.String()
	if strings.Contains(out, "s3cr3t-enrolment-token") {
		t.Fatalf("registered secret leaked: %q", out)
	}
	if strings.Contains(out, "abcdef123456") || strings.Contains(out, "hunter2xyz") {
		t.Fatalf("secret-shaped value leaked: %q", out)
	}
	if !strings.Contains(out, "[redacted]") {
		t.Fatalf("nothing was redacted: %q", out)
	}
}

func TestRotation(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "agent.log")
	l, err := New(Options{Path: p, Level: LevelInfo, MaxBytes: 300, Keep: 3, Now: fixedNow()})
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 40; i++ {
		l.Infof("line %02d %s", i, strings.Repeat("x", 40))
	}
	if err := l.Close(); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 3; i++ {
		if _, err := os.Stat(fmt.Sprintf("%s.%d", p, i)); err != nil {
			t.Fatalf("expected rotated file .%d: %v", i, err)
		}
	}
	if _, err := os.Stat(p + ".4"); !os.IsNotExist(err) {
		t.Fatalf("keep=3 must not leave a .4 file (%v)", err)
	}
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if st.Size() > 300 {
		t.Fatalf("current log %d bytes, should have rotated", st.Size())
	}
	if st.Mode().Perm() != 0o640 {
		t.Fatalf("log mode %v, want 0640", st.Mode().Perm())
	}
	// The newest lines must be in the live file.
	data, _ := os.ReadFile(p)
	if !strings.Contains(string(data), "line 39") {
		t.Fatalf("last line missing from the live log: %q", data)
	}
}

func TestParseLevel(t *testing.T) {
	for in, want := range map[string]Level{"debug": LevelDebug, "INFO": LevelInfo, "warn": LevelWarn, "warning": LevelWarn, "error": LevelError, "": LevelInfo} {
		got, err := ParseLevel(in)
		if err != nil || got != want {
			t.Fatalf("ParseLevel(%q) = %v, %v", in, got, err)
		}
	}
	if _, err := ParseLevel("chatty"); err == nil {
		t.Fatal("expected an error")
	}
}
