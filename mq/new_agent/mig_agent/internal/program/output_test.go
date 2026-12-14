package program

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRotatingWriterCapsAndKeeps(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "stdout.log")
	w, err := NewRotatingWriter(path, 10, 2, 0o640)
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	if _, err := w.Write([]byte(strings.Repeat("a", 25))); err != nil {
		t.Fatal(err)
	}
	if w.Written() != 25 {
		t.Fatalf("written %d", w.Written())
	}
	live, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(live) != 5 {
		t.Fatalf("live file holds %d bytes, want the 5 most recent", len(live))
	}
	rotated, err := os.ReadFile(path + ".1")
	if err != nil {
		t.Fatal(err)
	}
	if len(rotated) != 10 {
		t.Fatalf(".1 holds %d bytes", len(rotated))
	}
	if _, err := os.Stat(path + ".2"); err == nil {
		t.Fatal("keep = 2 must not leave a .2")
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o640 {
		t.Fatalf("mode %04o", fi.Mode().Perm())
	}
}

func TestRotatingWriterWithoutRotation(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "stderr.log")
	w, err := NewRotatingWriter(path, 8, 1, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	if _, err := w.Write([]byte("0123456789")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path + ".1"); err == nil {
		t.Fatal("keep = 1 means no rotated copies")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "89" {
		t.Fatalf("live file %q", data)
	}
}
