package fileutil

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWriteFileAtomicReplacesAndSetsMode(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "inbox.json")
	if err := WriteFile(p, []byte("first"), FileMode); err != nil {
		t.Fatal(err)
	}
	if err := WriteFile(p, []byte("second"), FileMode); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "second" {
		t.Fatalf("content %q", data)
	}
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v, want 0600", st.Mode().Perm())
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.Contains(e.Name(), ".tmp-") {
			t.Fatalf("temporary file left behind: %s", e.Name())
		}
	}
	if len(entries) != 1 {
		t.Fatalf("expected exactly one file, got %d", len(entries))
	}
}

func TestWriteFileFailureKeepsOldContent(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "state.json")
	if err := WriteFile(p, []byte("good"), FileMode); err != nil {
		t.Fatal(err)
	}
	// A directory in place of the temp dir target: rename must fail.
	if err := WriteFile(filepath.Join(dir, "nope", "x"), []byte("x"), FileMode); err == nil {
		t.Fatal("expected an error writing into a missing directory")
	}
	data, _ := os.ReadFile(p)
	if string(data) != "good" {
		t.Fatalf("old content lost: %q", data)
	}
}

func TestWriteJSONAndAppendLine(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "v.json")
	if err := WriteJSON(p, map[string]int{"after": 7}, FileMode); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(p)
	if !strings.Contains(string(data), `"after": 7`) || !strings.HasSuffix(string(data), "\n") {
		t.Fatalf("json %q", data)
	}

	j := filepath.Join(dir, "seen.jsonl")
	for _, l := range []string{"a", "b"} {
		if err := AppendLine(j, []byte(l), FileMode); err != nil {
			t.Fatal(err)
		}
	}
	data, _ = os.ReadFile(j)
	if string(data) != "a\nb\n" {
		t.Fatalf("jsonl %q", data)
	}
	st, _ := os.Stat(j)
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", st.Mode().Perm())
	}
}

func TestEnsureDir(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "state", "jobs")
	if err := EnsureDir(p, DirMode); err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o700 {
		t.Fatalf("mode %v, want 0700", st.Mode().Perm())
	}
	if err := EnsureDir(p, DirMode); err != nil {
		t.Fatalf("second call must be a no-op: %v", err)
	}
	f := filepath.Join(dir, "afile")
	if err := WriteFile(f, nil, FileMode); err != nil {
		t.Fatal(err)
	}
	if err := EnsureDir(f, DirMode); err == nil {
		t.Fatal("expected an error when the path is a regular file")
	}
}

func TestReadTrimmed(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "token")
	if err := WriteFile(p, []byte("  abc\n"), FileMode); err != nil {
		t.Fatal(err)
	}
	got, err := ReadTrimmed(p)
	if err != nil || got != "abc" {
		t.Fatalf("got %q err %v", got, err)
	}
}
