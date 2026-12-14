package program

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// fakeProc builds a synthetic /proc so these tests do not depend on what is
// running on the build host.
type fakeProc struct {
	root    string
	t       *testing.T
	parents map[int]int // pid -> ppid, for the descendant walk
}

// setParent records that child was forked by parent. Without it a process is
// a child of pid 1, which is how a member outside the group stays invisible.
func (f *fakeProc) setParent(child, parent int) {
	if f.parents == nil {
		f.parents = map[int]int{}
	}
	f.parents[child] = parent
}

func (f *fakeProc) ppid(pid int) int {
	if p, ok := f.parents[pid]; ok {
		return p
	}
	return 1
}

func newFakeProc(t *testing.T) *fakeProc {
	t.Helper()
	return &fakeProc{root: t.TempDir(), t: t}
}

// add writes one process that reads a file: its group id, its executable name
// and its rchar. Everything the old tests assert is about the accumulation, so
// this is the shape they want - a member that counts.
func (f *fakeProc) add(pid, pgrp int, comm string, rchar int64) {
	f.t.Helper()
	f.addWith(pid, pgrp, comm, rchar, "file")
}

// addPipe writes a process whose only fd is a pipe: a pipeline stage reading
// another stage's output. It must not count.
func (f *fakeProc) addPipe(pid, pgrp int, comm string, rchar int64) {
	f.t.Helper()
	f.addWith(pid, pgrp, comm, rchar, "pipe")
}

// addWriter writes a process holding a regular file open **for writing** - the
// program's own output. An input-side number must not include it.
func (f *fakeProc) addWriter(pid, pgrp int, comm string, rchar int64) {
	f.t.Helper()
	f.addWith(pid, pgrp, comm, rchar, "writer")
}

func (f *fakeProc) addWith(pid, pgrp int, comm string, rchar int64, kind string) {
	f.t.Helper()
	dir := filepath.Join(f.root, fmt.Sprint(pid))
	for _, sub := range []string{"fd", "fdinfo"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o755); err != nil {
			f.t.Fatal(err)
		}
	}
	// The real format: pid, (comm), state, ppid, pgrp, …
	stat := fmt.Sprintf("%d (%s) S %d %d 0 0 -1 4194304 0 0\n", pid, comm, f.ppid(pid), pgrp)
	if err := os.WriteFile(filepath.Join(dir, "stat"), []byte(stat), 0o644); err != nil {
		f.t.Fatal(err)
	}
	io := fmt.Sprintf("rchar: %d\nwchar: 7\nsyscr: 3\nread_bytes: 0\n", rchar)
	if err := os.WriteFile(filepath.Join(dir, "io"), []byte(io), 0o644); err != nil {
		f.t.Fatal(err)
	}

	// fd 3 is what decides whether this member counts.
	target, flags := "", "0"
	switch kind {
	case "file":
		target = f.source()
	case "writer":
		target, flags = f.source(), "1" // O_WRONLY, in octal
	case "pipe":
		target = "pipe:[40119]" // not a path, so it never stats
	}
	if err := os.Symlink(target, filepath.Join(dir, "fd", "3")); err != nil {
		f.t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "fdinfo", "3"),
		[]byte("pos:\t0\nflags:\t"+flags+"\nmnt_id:\t29\n"), 0o644); err != nil {
		f.t.Fatal(err)
	}
}

// source is a real file for the fd symlinks to point at, so os.Stat sees a
// regular file the way it would on a live /proc.
func (f *fakeProc) source() string {
	f.t.Helper()
	path := filepath.Join(f.root, "backed-up-file")
	if _, err := os.Stat(path); err != nil {
		if err := os.WriteFile(path, []byte("payload"), 0o644); err != nil {
			f.t.Fatal(err)
		}
	}
	return path
}

func (f *fakeProc) remove(pid int) {
	f.t.Helper()
	if err := os.RemoveAll(filepath.Join(f.root, fmt.Sprint(pid))); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fakeProc) reader(pgid int) *SourceReader {
	return &SourceReader{procRoot: f.root, pgid: pgid, last: map[int]int64{}}
}

// The whole group counts, not just the leader: the vendor binary forks `tar`
// and the bytes come out of the child.
func TestSourceReadSumsTheProcessGroup(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "ZConLinuxCloudAgent", 1_000)
	f.add(101, 100, "tar", 40_000)
	f.add(200, 200, "somebody-else", 9_999_999) // another group: not ours
	f.add(1, 1, "init", 123)

	got := f.reader(100).Read()
	if got != 41_000 {
		t.Fatalf("total %d, want 41000 (leader + its tar, and nothing else)", got)
	}
}

// **A storage-fd filter was tried here and reverted.** b26 counted only the
// members holding a readable fd on a regular file or block device, to drop a
// pipeline's second stage. Measured against the vendor the same day: the ratio
// barely moved (1.818x -> 1.763x) and the value stopped moving during the run
// - 184 KB after seven minutes, then 8,448,596,798 in one sample at the end.
//
// The reason is that **the vendor is a single process that forks nothing**, so
// there was no second stage to drop; the 1.8x is the vendor reading its source
// about 1.8 times. The filter's justification had been measured on a
// `tar -czf` pipeline built by this session, not on the vendor.
//
// This test pins the group sum, which is what "is the work moving" needs. If
// you are about to narrow it again, measure the vendor first.
func TestSourceReadSumsEveryMemberOfTheGroup(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "vendor", 1_000)
	f.addPipe(101, 100, "a-stage-that-only-reads-a-pipe", 40_000)
	f.addWriter(102, 100, "a-writer", 500)

	// All three count. The filter that excluded the last two is gone.
	if got := f.reader(100).Read(); got != 41_500 {
		t.Fatalf("total %d, want 41500 (every member of the group)", got)
	}
}

// **The item boundary is the dangerous moment.** A backup forks a new `tar`
// for `root`, then `boot`, then `efi`; each exit takes its counter with it. If
// the departed member's last value were dropped, the numerator would fall at
// every boundary and the remaining time would go negative.
func TestSourceReadKeepsWhatAFinishedMemberHadRead(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "vendor", 1_000)
	f.add(101, 100, "tar", 500_000) // reading `root`
	r := f.reader(100)

	if got := r.Read(); got != 501_000 {
		t.Fatalf("first total %d, want 501000", got)
	}

	// `root` is done: that tar exits and a new one starts on `boot`.
	f.remove(101)
	f.add(102, 100, "tar", 10_000)

	got := r.Read()
	if got != 511_000 {
		t.Fatalf("after the item boundary: %d, want 511000 "+
			"(1,000 + retired 500,000 + the new tar's 10,000)", got)
	}
	if got < 501_000 {
		t.Fatal("the total went backwards across the boundary")
	}
}

// A sample we cannot take must not look like progress lost. `/proc` entries
// vanish mid-scan as a matter of course.
func TestSourceReadNeverGoesBackwards(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "vendor", 2_000)
	f.add(101, 100, "tar", 300_000)
	r := f.reader(100)
	high := r.Read()
	if high != 302_000 {
		t.Fatalf("total %d, want 302000", high)
	}

	// Everything is gone - the program finished between two ticks.
	f.remove(100)
	f.remove(101)
	if got := r.Read(); got != high {
		t.Fatalf("total %d after the group exited, want it held at %d", got, high)
	}

	// And a fresh reader on an empty group reports nothing rather than zero
	// progress it cannot vouch for.
	if got := f.reader(100).Read(); got != 0 {
		t.Fatalf("a reader that can read nothing returned %d, want 0", got)
	}
}

// Field 2 of /proc/<pid>/stat is the executable name in parentheses and it may
// contain spaces and parentheses. Counting fields from the left reads the
// group id out of the name for a program called `my (prog) 2`.
func TestSourceReadParsesAnAwkwardProcessName(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "my (prog) 2", 777)
	f.add(101, 100, "tar", 223)

	if got := f.reader(100).Read(); got != 1_000 {
		t.Fatalf("total %d, want 1000 - the group id was read out of the name", got)
	}
}

// **The vendor moves its pipeline into a process group of its own**, so the
// processes that read the source are not in the group the agent made. Measured
// 2026-10-17: `tar`'s parent was the vendor but its pgid was itself, and the
// reported total therefore sat at the vendor binary's own ~196 KB for minutes
// before jumping to the full figure at the end.
func TestSourceReadFollowsChildrenThatLeftTheGroup(t *testing.T) {
	f := newFakeProc(t)
	f.add(100, 100, "ZConLinuxCloudAgent", 196_000) // the group we made
	// tar: forked by the vendor, but pgid is itself.
	f.setParent(200, 100) // before add: the stat file is written there
	f.add(200, 200, "tar", 2_700_000_000)
	// gzip: forked by a shell under tar's group, two hops out.
	f.setParent(201, 200)
	f.add(201, 200, "gzip", 2_700_000_000)
	// Somebody else's work, same machine, unrelated tree.
	f.add(300, 300, "another-job", 9_999_999_999)

	got := f.reader(100).Read()
	want := int64(196_000 + 2_700_000_000 + 2_700_000_000)
	if got != want {
		t.Fatalf("total %d, want %d - a pgid-only scan reports %d and sits there",
			got, want, 196_000)
	}
}

// **Never the session.** Walking sessions instead of the descendant tree would
// reach the agent itself, which shares the session with everything it starts.
func TestSourceReadNeverCountsTheAgent(t *testing.T) {
	f := newFakeProc(t)
	f.add(50, 50, "mig-agent", 7_000_000) // the agent: parent of the program
	f.setParent(100, 50)
	f.add(100, 100, "vendor", 1_000)

	if got := f.reader(100).Read(); got != 1_000 {
		t.Fatalf("total %d, want 1000 - the agent itself was counted", got)
	}
}
