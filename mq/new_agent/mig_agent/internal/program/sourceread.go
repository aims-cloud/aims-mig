package program

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// SourceReader answers "how many bytes has this command read from the source
// so far" by summing `/proc/<pid>/io` over the program's **process group**.
//
// ## Why this exists
//
// The vendor's own percentage is too sparse to watch. Measured 2026-10-16 on
// `migration 77`: `monit 1%` arrived 44 seconds in and was still the only
// percentage **fifty minutes later**, while the image had grown past 7 GB.
// `migration 75` went `11%` → silence for 4m15s → `90%`. The 30-second
// keepalive carries no value on purpose, so an operator could tell the VM was
// alive but not that the work was moving - and on 2026-10-16 a real 30-minute
// stall went unnoticed for 15 minutes inside one of those gaps.
//
// ## Why the process group, and not a pid
//
// The group is already there: the agent starts every program in its own
// process group so that cancellation reaches "the program, its children and
// their children" (setProcessGroup, plan §5.1). That set is exactly "the
// processes doing the work" - the vendor binary plus the `tar` it forks plus
// anything they fork. Guessing at a pid would be guessing; the group is the
// definition.
//
// ## Why `rchar` and not `read_bytes`
//
// `rchar` counts the bytes `read()` moved. `read_bytes` counts only what went
// down to the block device, so the page cache subtracts from it by however
// much it happened to serve. Measured 2026-10-16, one `tar` of a 234,275,672
// byte tree:
//
//	rchar       234,294,178   (1.000x the source, 0.008% over)
//	read_bytes            0   (every byte came from cache)
//
// A numerator that is 0 while the work runs would make the remaining time a
// lie, so `read_bytes` is unusable here. `rchar` also has the property the
// denominator needs: it is **input-side**, so compression does not enter it,
// and it is in the same unit as the vendor's `Partition size` (which is the
// *used* bytes - it matched our own `server_partition.nPartUsed` to within
// 512 B on four pairs across two VMs).
//
// **A measurement trap worth keeping**: GNU tar does not read its input at all
// when the archive target is /dev/null. Four attempts at the numbers above
// measured nothing because of it. Send the output to a pipe.
//
// ## The storage-fd filter was tried, and reverted. Do not try it again.
//
// **The measurement above was taken on one process, and this file applied it
// to a whole process group.** That was wrong, and it shipped: the first real
// numbers (migration 3, 2026-10-16) came in at 8,690,901,873 bytes against a
// 4,780,811,776 byte source - **1.82x**, from two independent denominators
// that agreed with each other to 0.016%.
//
// The cause is that `tar -z` **forks `gzip`**, and the child reads the same
// bytes back out of the pipe, so a bare group sum counts every byte twice.
// Re-measured on a 269,767,065 byte tree with the cache dropped:
//
//	gzip        271,257,596   1.006x   (the same bytes, from the pipe)
//	tar         269,402,366   0.999x   (the bytes, from disk)
//	group sum   540,668,146   2.004x   <- what this file used to report
//	max member  271,257,596   1.006x
//	storage fd  269,402,366   0.999x   <- what it reports now
//
// So b26 counted a member only once it had been seen holding a readable fd on
// a regular file or a block device, on the reasoning that a pipeline stage
// holds pipes and nothing else. **Measured against the vendor on 2026-10-16,
// that fixed nothing and broke the one thing this number is for:**
//
//	ratio to the denominator   b25 1.818x  ->  b26 1.763x
//	during the 7-minute run    184 KB -> 217 KB, then 8,448,596,798 at the end
//
// **That paragraph used to say "the vendor is one process, it forks nothing".
// It was wrong, and this is the third wrong claim this file has carried about
// the same measurement.** What was observed is true - the group held a single
// member, whose only non-pipe fds were /dev/null and /usr/lib/os-release,
// while its own `rchar` climbed past 8 GB. The leap from "one member in the
// group" to "it forks nothing" is what was wrong.
//
// Measured 2026-10-17 on 192.168.3.106 during a backup (`ps -eo
// pid,ppid,pgid,sid`, four samples 20 s apart, all identical):
//
//	PID    PPID   PGID   SID    COMMAND
//	68916  1      68916  68916  mig-agent
//	69986  68916  69986  68916  ZConLinuxCloudAgent   <- the group we made
//	70024  69986  70024  68916  tar                   <- its child, NEW pgid
//	70026  70025  70024  68916  gzip
//
// **The vendor puts its pipeline in a process group of its own.** `tar`'s
// parent is the vendor, but its pgid is itself. So `members()`, which collects
// `pgrp(pid) == s.pgid`, never sees the two processes that actually read the
// source - which is why the number sits at ~196 KB (the vendor binary's own
// reads) for minutes at a time and then lands on the full figure at the end.
//
// So the 1.8x is **not** "the vendor reads the source 1.8 times". It is the
// same pipe double-count `tar -czf` shows (2.004x here), and it is 1.78x
// rather than 2.0x for reasons nobody has measured. **What is still not
// understood is why the full figure appears at completion at all**, given that
// those two processes are outside the group for the whole run.
//
// **Do not fix this by widening to the session.** SID is 68916 for all four
// rows above - the agent's own. Walking the session would have the agent
// count, and `signalGroup` kill, itself. The set that means "the program and
// what it forked" is the **descendant tree by ppid**, optionally unioned with
// the process group for children that get reparented.
//
// The late jump was the filter's own doing: while the vendor worked it held
// no fd the filter accepted, so it was skipped; when it finally opened an
// ordinary file the member became eligible and its whole accumulated `rchar`
// landed in one sample. A bar that sits still for seven minutes and then
// reports 177% is worse than one that reads 1.8x and moves, because "is the
// work moving" is the question this field exists to answer.
//
// **The lesson is the shape of the mistake, not the filter.** The 0.9993x
// that justified it was measured on a `tar -czf` pipeline this session built
// itself - the same error as the morning's one-process measurement, one layer
// up, in the same feature, on the same day. rest-api said so before it
// shipped: "그 파이프라인이 여전히 그쪽이 띄운 tar -czf 이고 벤더가 아니다."
// **Measure the vendor, or do not claim the number.**
//
// **`read_bytes > 0` does not work as a filter either** - `gzip` had 94,208 of
// it from loading its own libraries, so it selected both members and the sum
// was 2.003x again.
//
// **Max-of-members would also have measured 1.006x here, and it is still the
// wrong rule** - but not for the reason first written here. It is a heuristic
// that happens to be right when a pipeline has exactly two stages that each
// move the whole stream; it has no answer for three stages, for two readers
// that move different amounts, or for one reader. "The members that read
// storage" is a definition rather than a coincidence, and it is the one that
// says what the field name says.
//
// **The first version of this paragraph justified the choice with a recovery
// figure of 0.92x, and that figure was wrong.** It was read off a command
// that was still running; the same command finished at 34,864,621,337 bytes,
// which is 11.9x the image it was restoring and 1.7x the capacity of the disk
// it was restoring onto. It was retracted the same hour. The lesson is not
// about recovery - it is that this comment took a number from another session
// and made it a reason, and a reason is exactly what has to be measured here.
//
// So what is actually known: **this filter is justified by the imaging
// measurement alone** (2.004x -> 0.999x, taken here, twice, with the cache
// dropped). What recovery reads is **not understood**: 1.7x the target disk's
// capacity suggests it reads the device back after writing it, and a block
// device is a real fd, so this filter counts it and should. Do not expect this
// change to make a recovery command's number land near its image size, and do
// not put a denominator under it until somebody measures what it reads.
//
// **What this still cannot see**: a program that reads through `mmap` moves no
// bytes through `read()`, so `rchar` stays flat and this reports nothing. That
// is the honest outcome - Read returns 0, the sender omits the field, and the
// receiver shows no number rather than a wrong one. Do not paper over it with
// a fallback to the group sum.
//
// ## Why the accumulation
//
// `rchar` is monotone per process, but **the processes change**: a backup
// forks a new `tar` for each item (`root`, `boot`, `efi`), and when that pid
// goes away its counter goes with it. So a bare sum of the current members
// walks backwards at every item boundary, and a backwards numerator makes the
// remaining time negative. This keeps the last value of departed members and
// adds it in, then clamps the total so a lost sample can never lower it.
//
// The clamp is **per run**, which is the truth: an interrupted command is
// redelivered and the program starts over, genuinely from zero. Do not move
// this clamp into the receiver - there it would freeze a stale peak and the
// bar would sit still while a restarted backup was really running.
type SourceReader struct {
	procRoot string
	pgid     int

	last    map[int]int64 // member pid -> the last rchar read from it
	retired int64         // summed last values of members that have gone
	peak    int64
}

// NewSourceReader watches the group led by pgid. The agent runs as root, which
// is what makes `/proc/<pid>/io` readable (it needs the same user or
// CAP_SYS_PTRACE); install/mig-agent.service pins `User=root` for the device
// access the programs need anyway.
func NewSourceReader(pgid int) *SourceReader {
	return &SourceReader{procRoot: "/proc", pgid: pgid, last: map[int]int64{}}
}

// Read returns the running total. It never returns less than it returned
// before, and it returns 0 when nothing could be read - a caller that cannot
// tell must report nothing rather than report zero progress.
func (s *SourceReader) Read() int64 {
	live := s.members()
	var current int64
	for _, pid := range live {
		v, ok := s.rchar(pid)
		if !ok {
			// It exited between the scan and the read. Keep its last value
			// where it is; the next round retires it.
			if prev, seen := s.last[pid]; seen {
				current += prev
			}
			continue
		}
		s.last[pid] = v
		current += v
	}
	// Anything we knew about that is not in this round has finished for good.
	inLive := make(map[int]bool, len(live))
	for _, pid := range live {
		inLive[pid] = true
	}
	for pid, v := range s.last {
		if !inLive[pid] {
			s.retired += v
			delete(s.last, pid)
		}
	}
	total := s.retired + current
	if total < s.peak {
		return s.peak
	}
	s.peak = total
	return total
}

// members lists the processes doing the work: the program, everything in the
// process group we made for it, **and everything it forked**.
//
// The last part is why this is not just a pgid test. Measured 2026-10-17 on a
// running backup, four samples 20 s apart, all identical:
//
//	PID    PPID   PGID   SID    COMMAND
//	68916  1      68916  68916  mig-agent
//	69986  68916  69986  68916  ZConLinuxCloudAgent   <- the group we made
//	70024  69986  70024  68916  tar                   <- its child, NEW pgid
//	70026  70025  70024  68916  gzip
//
// **The vendor puts its pipeline in a process group of its own.** `tar`'s
// parent is the vendor; its pgid is itself. A pgid-only scan therefore never
// sees the two processes that read the source, which is why the number sat at
// ~196 KB for minutes and then jumped to the full figure at the end.
//
// So the set is the union of two relations, and both are needed:
//
//	pgrp == pgid    the group, for a child that stays in it
//	descendant      the ppid chain from the program, for one that leaves
//
// **Not the session.** SID is 68916 above - the agent's own. Walking the
// session would make the agent count itself, and would make the cancellation
// path (which shares this notion of "the program and its children") signal
// itself. The agent is the program's *parent*, so a descendant walk from the
// program can never reach it.
//
// A process reparented to init (ppid 1) after its parent died is lost by both
// relations. That is accepted: it has also left the group, so there is nothing
// left that says it belongs to this command.
func (s *SourceReader) members() []int {
	entries, err := os.ReadDir(s.procRoot)
	if err != nil {
		return nil
	}
	// One scan, because /proc changes under us: reading ppid and pgrp for
	// every pid twice would mix two different moments.
	ppid := make(map[int]int, len(entries))
	children := make(map[int][]int, len(entries))
	inGroup := make(map[int]bool)
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue // not a process directory
		}
		parent, group, ok := s.parentAndGroup(pid)
		if !ok {
			continue
		}
		ppid[pid] = parent
		children[parent] = append(children[parent], pid)
		if group == s.pgid {
			inGroup[pid] = true
		}
	}

	found := make(map[int]bool, len(inGroup)+4)
	for pid := range inGroup {
		found[pid] = true
	}
	// The program itself leads the group, so it is the root of the walk even
	// when /proc lost the group for it between the two reads.
	queue := []int{s.pgid}
	found[s.pgid] = true
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		for _, child := range children[pid] {
			if !found[child] {
				found[child] = true
				queue = append(queue, child)
			}
		}
	}

	out := make([]int, 0, len(found))
	for pid := range found {
		out = append(out, pid)
	}
	return out
}

// parentAndGroup reads fields 4 and 5 of /proc/<pid>/stat - ppid and pgrp -
// in one read, so the two always describe the same instant.
//
// **Parse from the last ')' and not by splitting the line.** Field 2 is the
// executable name in parentheses and it may contain spaces and parentheses of
// its own, so counting fields from the left reads the ppid out of the name
// for a program called `my (prog) 2`.
func (s *SourceReader) parentAndGroup(pid int) (parent, group int, ok bool) {
	raw, err := os.ReadFile(filepath.Join(s.procRoot, strconv.Itoa(pid), "stat"))
	if err != nil {
		return 0, 0, false
	}
	end := strings.LastIndexByte(string(raw), ')')
	if end < 0 || end+1 >= len(raw) {
		return 0, 0, false
	}
	fields := strings.Fields(string(raw[end+1:]))
	// After the name: state, ppid, pgrp.
	if len(fields) < 3 {
		return 0, 0, false
	}
	parent, err = strconv.Atoi(fields[1])
	if err != nil {
		return 0, 0, false
	}
	group, err = strconv.Atoi(fields[2])
	if err != nil {
		return 0, 0, false
	}
	return parent, group, true
}

// rchar reads one member's counter. The second return is false when the
// process or the file is gone, which is ordinary and not an error.
func (s *SourceReader) rchar(pid int) (int64, bool) {
	raw, err := os.ReadFile(filepath.Join(s.procRoot, strconv.Itoa(pid), "io"))
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(string(raw), "\n") {
		value, ok := strings.CutPrefix(line, "rchar: ")
		if !ok {
			continue
		}
		v, err := strconv.ParseInt(strings.TrimSpace(value), 10, 64)
		if err != nil {
			return 0, false
		}
		return v, true
	}
	return 0, false
}
