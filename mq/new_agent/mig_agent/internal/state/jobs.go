package state

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"mig-agent/internal/fileutil"
)

// Job statuses.
const (
	JobRunning     = "running"
	JobDone        = "done"
	JobFailed      = "failed"
	JobInterrupted = "interrupted"
)

// Job is state/jobs/<command_id>.json: what the agent started, and - the
// whole reason this file exists - whether a reboot is part of it.
//
// Plan §2: "재시작 복구: running 이던 명령은 재부착하지 않고 interrupted
// 보고(단 reboot_expected 표시가 있으면 완료 처리)". After a reboot the agent
// cannot ask the kernel what happened to a process that no longer exists, so
// the answer has to be on disk **before** the program is started.
type Job struct {
	CommandID int64 `json:"command_id"`
	// Message is the envelope's `id` (a uuid4 from the MQ). Carried so the
	// restart sweep can journal this job under a key that survives a
	// management-VM reinstall - command_id alone does not (see state.Record).
	Message   string `json:"message,omitempty"`
	Seq       int64  `json:"seq"`
	Kind      string `json:"kind"`
	Request   string `json:"request,omitempty"`

	Program string   `json:"program,omitempty"`
	Argv    []string `json:"argv,omitempty"`
	WorkDir string   `json:"work_dir,omitempty"`
	PID     int      `json:"pid,omitempty"`

	Status   string `json:"status"`
	Reason   string `json:"reason,omitempty"`
	Detail   string `json:"detail,omitempty"`
	ExitCode int    `json:"exit_code"`
	Signal   string `json:"signal,omitempty"`

	// RebootExpected is written before the program starts when the command
	// payload says so, and again if the program's result.json says so.
	RebootExpected bool `json:"reboot_expected"`

	// RootUUID is the filesystem this record was written on. It is what lets
	// the restart sweep ignore a record that arrived as part of a **copy of
	// another disk's history** rather than as its own (see state.RootUUID).
	// Empty means the agent could not tell, and every reader must then behave
	// as if the field did not exist.
	RootUUID string `json:"root_uuid,omitempty"`

	// Run identifies **this execution** of the command, where CommandID
	// identifies the command. The two are not the same thing: an interrupted
	// command is redelivered and runs again, genuinely from the beginning.
	//
	// It is written here, before the program starts, because the execution it
	// names may outlive the process that began it - a recovery reboots the VM
	// and the restart sweep reports that command's outcome from a different
	// agent process. Recomputing the value there would invent a second run
	// for what was one, so the report that closes a run reads the run from
	// this record (see RecoverJobs).
	//
	// Empty is valid and means "the agent that wrote this record did not name
	// runs" - a record left by a build before 2026-10-16. Every reader must
	// behave as if the field were absent.
	Run string `json:"run,omitempty"`

	StartedAt  string `json:"started_at,omitempty"`
	FinishedAt string `json:"finished_at,omitempty"`
	// RecoveredAt is set by the restart sweep, so an operator can see that
	// this verdict was reached after a restart and not by the program.
	RecoveredAt string `json:"recovered_at,omitempty"`
	// ReadySentAt marks that the "back after a reboot" report for this
	// command has been sent. It is what keeps that report to **once**: the
	// job record outlives many agent restarts, and rest-api must not be told
	// the VM came back every time the service is bounced.
	ReadySentAt string `json:"ready_sent_at,omitempty"`
}

// NewRunID names one execution of a command: when it started and which agent
// process started it.
//
// **Both halves are needed.** The clock alone cannot separate two executions
// that an agent restart put in the same millisecond, and the pid alone cannot
// separate two executions inside one long-lived agent process. Together they
// are unique for as long as the pid is not reused, which is far longer than a
// command lives.
//
// Milliseconds and not seconds: a command redelivered after a lost
// acknowledgement can be picked up again quickly, and a collision here would
// make the second execution's reports look like duplicates of the first.
//
// The format has no colons in it on purpose - the idempotency key joins its
// parts with colons, and a value containing one would make the key ambiguous
// to anyone reading it.
func NewRunID(startedAt time.Time, pid int) string {
	return startedAt.UTC().Format("20060102T150405.000Z") + "." + strconv.Itoa(pid)
}

// SaveJob atomically writes one job record.
func SaveJob(dir string, job Job) error {
	if err := fileutil.EnsureDir(dir, fileutil.DirMode); err != nil {
		return err
	}
	return fileutil.WriteJSON(filepath.Join(dir, formatID(job.CommandID)+".json"), job, fileutil.FileMode)
}

// LoadJob reads one job record.
func LoadJob(dir string, commandID int64) (Job, error) {
	var job Job
	data, err := os.ReadFile(filepath.Join(dir, formatID(commandID)+".json"))
	if err != nil {
		return job, err
	}
	err = json.Unmarshal(data, &job)
	return job, err
}

// LoadJobs reads every job record, oldest command id first. Unreadable files
// are skipped and counted rather than fatal: one corrupt record must not stop
// the agent from booting.
func LoadJobs(dir string) ([]Job, int, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, 0, nil
		}
		return nil, 0, err
	}
	var jobs []Job
	bad := 0
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil {
			bad++
			continue
		}
		var job Job
		if err := json.Unmarshal(data, &job); err != nil || job.CommandID <= 0 {
			bad++
			continue
		}
		jobs = append(jobs, job)
	}
	sort.Slice(jobs, func(i, j int) bool { return jobs[i].CommandID < jobs[j].CommandID })
	return jobs, bad, nil
}

// PruneJobs removes finished records older than retention.
func PruneJobs(dir string, retention time.Duration, now time.Time) (int, error) {
	if retention <= 0 {
		return 0, nil
	}
	jobs, _, err := LoadJobs(dir)
	if err != nil {
		return 0, err
	}
	cutoff := now.UTC().Add(-retention)
	removed := 0
	for _, job := range jobs {
		if job.Status == JobRunning {
			continue
		}
		stamp := job.FinishedAt
		if stamp == "" {
			stamp = job.StartedAt
		}
		at, perr := time.Parse(time.RFC3339, stamp)
		if perr != nil {
			continue // unreadable timestamp: keep it
		}
		if at.Before(cutoff) {
			if err := os.Remove(filepath.Join(dir, formatID(job.CommandID)+".json")); err == nil {
				removed++
			}
		}
	}
	return removed, nil
}
