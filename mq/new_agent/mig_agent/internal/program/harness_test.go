package program

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// bundle is a throw-away /opt/mig/agent/bin: a portable directory, a
// manifest, and whatever fake programs a test installs.
//
// The fake programs are /bin/sh scripts. A test may use a shell; the agent
// may not, and that is exactly what several of these tests check.
type bundle struct {
	t       *testing.T
	root    string
	bin     string
	portDir string
	man     string
	work    string
}

func newBundle(t *testing.T) *bundle {
	t.Helper()
	root := t.TempDir()
	b := &bundle{
		t: t, root: root,
		bin:     filepath.Join(root, "bin"),
		portDir: filepath.Join(root, "bin", "portable"),
		man:     filepath.Join(root, "bin", "MANIFEST.sha256"),
		work:    filepath.Join(root, "work"),
	}
	for _, d := range []string{b.portDir, b.work} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// t.TempDir() is 0700 for the leaf but the parents belong to the test
	// runner; the verifier only walks from the portable directory down.
	if err := os.WriteFile(b.man, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	return b
}

// install writes a program and records its hash in the manifest.
func (b *bundle) install(name, script string) Program {
	b.t.Helper()
	path := filepath.Join(b.portDir, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		b.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		b.t.Fatal(err)
	}
	b.addToManifest(name)
	return Program{Kind: "test.kind", Name: name, Path: path}
}

func (b *bundle) addToManifest(name string) {
	b.t.Helper()
	sum, err := FileSum(filepath.Join(b.portDir, name))
	if err != nil {
		b.t.Fatal(err)
	}
	f, err := os.OpenFile(b.man, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o644)
	if err != nil {
		b.t.Fatal(err)
	}
	defer f.Close()
	if _, err := fmt.Fprintf(f, "%s  portable/%s\n", sum, filepath.ToSlash(name)); err != nil {
		b.t.Fatal(err)
	}
}

func (b *bundle) verifier() *Verifier {
	v := NewVerifier(b.bin, b.portDir, b.man)
	return v
}

// runner builds a Runner with test-friendly timings.
func (b *bundle) runner(opts Options) *Runner {
	if opts.Verifier == nil {
		opts.Verifier = b.verifier()
	}
	if opts.ProgressInterval == 0 {
		opts.ProgressInterval = 20 * time.Millisecond
	}
	if opts.KillGrace == 0 {
		opts.KillGrace = 300 * time.Millisecond
	}
	if opts.Log == nil {
		opts.Log = func(format string, args ...interface{}) { b.t.Logf(format, args...) }
	}
	return NewRunner(opts)
}

func (b *bundle) request(commandID int64, args ...string) Request {
	return Request{
		CommandID: commandID, Seq: commandID, Kind: "test.kind", Request: "req-test",
		VMID: "vm-0142", Args: args,
		WorkDir: filepath.Join(b.work, strconv.FormatInt(commandID, 10)),
	}
}

func (b *bundle) read(commandID int64, name string) string {
	b.t.Helper()
	data, err := os.ReadFile(filepath.Join(b.work, strconv.FormatInt(commandID, 10), name))
	if err != nil {
		b.t.Fatalf("cannot read %s: %v", name, err)
	}
	return string(data)
}

// liveGroupMembers lists the processes of a process group that are not
// zombies. A killed descendant whose parent is gone stays in /proc as a
// zombie until init reaps it, and kill(pid, 0) still succeeds for it - so the
// state letter is what actually answers "is it still running".
func liveGroupMembers(pgid int) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var out []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		f, err := os.Open(filepath.Join("/proc", e.Name(), "stat"))
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(f)
		sc.Buffer(make([]byte, 0, 8192), 1<<16)
		line := ""
		if sc.Scan() {
			line = sc.Text()
		}
		f.Close()
		// "<pid> (<comm>) <state> <ppid> <pgrp> ..." - comm may contain
		// spaces and parentheses, so start after the last ')'.
		close := strings.LastIndex(line, ")")
		if close < 0 || close+2 >= len(line) {
			continue
		}
		fields := strings.Fields(line[close+2:])
		if len(fields) < 3 {
			continue
		}
		state := fields[0]
		group, err := strconv.Atoi(fields[2])
		if err != nil || group != pgid || state == "Z" {
			continue
		}
		out = append(out, pid)
	}
	return out
}

func waitForGroupToEmpty(pgid int, d time.Duration) []int {
	deadline := time.Now().Add(d)
	var live []int
	for time.Now().Before(deadline) {
		live = liveGroupMembers(pgid)
		if len(live) == 0 {
			return nil
		}
		time.Sleep(20 * time.Millisecond)
	}
	return live
}
