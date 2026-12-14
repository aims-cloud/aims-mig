package agent

import (
	"time"

	"mig-agent/internal/logging"
	"mig-agent/internal/report"
	"mig-agent/internal/state"
)

// RecoverJobs is the restart half of the reboot contract (plan §2 "재시작
// 복구", §5).
//
// A command that was running when the agent stopped is never re-attached -
// the process is gone and its output cannot be recovered. What happens to it
// depends on one bit written before it started:
//
//	reboot_expected = true   the reboot *was* the command (a finished
//	                         recovery reboots the VM), so it counts as done
//	reboot_expected = false  the agent died mid-command: "interrupted"
//
// Either way the command is journalled in seen.jsonl, so the redelivery that
// the MQ is about to make is acknowledged instead of run a second time - a
// migration that runs twice is worse than one that is reported wrongly.
//
// Both outcomes owe rest-api a report (V6). They go into state/outbox.jsonl
// here, before the first poll, so the queue is drained in the order the
// events happened: whatever the previous run left behind goes out before
// anything this run produces.
func RecoverJobs(layout state.Layout, seen *state.Seen, sink report.Sink, vmID string,
	log *logging.Logger, now func() time.Time, rootUUID string) (done, interrupted int) {
	if now == nil {
		now = time.Now
	}
	if sink == nil {
		sink = report.Nop()
	}
	jobs, bad, err := state.LoadJobs(layout.JobsDir())
	if err != nil {
		log.Errorf("cannot read %s: %v", layout.JobsDir(), err)
		return 0, 0
	}
	if bad > 0 {
		log.Warnf("%s: %d unreadable job record(s) skipped", layout.JobsDir(), bad)
	}
	stamp := now().UTC().Format(time.RFC3339)
	for _, job := range jobs {
		if job.Status != state.JobRunning {
			continue
		}
		// **Not our history.** This record came in as part of a copy of
		// another disk's root, so what happened to that command happened
		// somewhere we cannot see - and reporting it interrupted would
		// contradict the disk that actually ran it (state.RootUUID).
		if state.WrittenElsewhere(job.RootUUID, rootUUID) {
			log.Infof("command %d (%s) was recorded on another filesystem (%s, this one is %s); "+
				"leaving it alone - the disk that ran it owns its outcome",
				job.CommandID, job.Kind, job.RootUUID, rootUUID)
			continue
		}
		job.RecoveredAt = stamp
		job.FinishedAt = stamp
		outcome, reason := state.OutcomeFailed, "interrupted"
		if job.RebootExpected {
			job.Status, outcome, reason = state.JobDone, state.OutcomeDone, "reboot_expected"
			done++
			log.Infof("command %d (%s) was running when the agent stopped and its reboot was expected; "+
				"counting it as done", job.CommandID, job.Kind)
		} else {
			job.Status = state.JobInterrupted
			interrupted++
			log.Warnf("command %d (%s) was running when the agent stopped; reporting it as interrupted "+
				"and not running it again", job.CommandID, job.Kind)
		}
		job.Reason = reason
		// **The run comes off the record, not from here.** This sweep is a
		// different agent process than the one that started the command, so
		// naming the run now would make the report that *closes* a run look
		// like it belongs to a second one - and for an expected reboot, where
		// this sweep is what reports success, rest-api would see a `start`
		// and a `complete` from two different executions of one command.
		// An old record has no run and then the key keeps its old shape,
		// which is right: that execution's `start` had no run either.
		cmd := report.Command{
			CommandID: job.CommandID, Seq: job.Seq, Kind: job.Kind, Request: job.Request,
			Run: job.Run,
		}
		if job.RebootExpected {
			ev := report.Done(vmID, cmd, now())
			ev.Reason, ev.RebootExpected = reason, true
			sink.Report(ev)
		} else {
			sink.Report(report.Interrupted(vmID, cmd,
				"the agent was not running when the program stopped", now()))
		}
		if err := state.SaveJob(layout.JobsDir(), job); err != nil {
			log.Errorf("cannot update the job record for command %d: %v", job.CommandID, err)
		}
		if seen == nil {
			continue
		}
		// Lookup and not Has: this job's own message id is the key that
		// survives a reinstall, and a legacy record is still honoured.
		if _, already := seen.Lookup(job.Message, job.CommandID); already {
			continue
		}
		if err := seen.Add(state.Record{
			CommandID: job.CommandID, MessageID: job.Message, Seq: job.Seq, Kind: job.Kind,
			Request: job.Request, Outcome: outcome, Reason: reason, At: stamp,
		}); err != nil {
			log.Errorf("cannot journal the recovered command %d: %v", job.CommandID, err)
		}
	}
	return done, interrupted
}

// ReportReadyAfterReboot sends the "back after a reboot" report (`/report/v1/ready`,
// REST_API_ENDPOINTS.md §3.3) once per command whose reboot has happened.
//
// **`RecoverJobs` is not enough on its own.** It only looks at commands that
// were still *running* when the agent stopped. But a recovery with
// `post_recovery_action: reboot` reboots the machine **after the program has
// already exited**, so by then the job is recorded as done and the restart
// sweep finds nothing — and rest-api is never told the VM came back.
//
// Measured 2026-09-29 (migration 34): recovery finished 07:07:01.075, the agent
// was signalled 71ms later, the machine returned at 07:07:03, and
// `migration_target.dtReadyAt` stayed NULL.
//
// So the trigger is the job record, not the running state: any finished job
// that expected a reboot owes one ready report. `ReadySentAt` keeps it to one —
// the record outlives every later restart of the service, and rest-api must not
// hear "the VM is back" each time the unit is bounced.
func ReportReadyAfterReboot(layout state.Layout, sink report.Sink, vmID string,
	log *logging.Logger, now func() time.Time, rootUUID string) int {
	if now == nil {
		now = time.Now
	}
	if sink == nil {
		sink = report.Nop()
	}
	jobs, _, err := state.LoadJobs(layout.JobsDir())
	if err != nil {
		log.Errorf("cannot read %s: %v", layout.JobsDir(), err)
		return 0
	}
	sent := 0
	for _, job := range jobs {
		// **Only a job that succeeded owes a ready report.** RebootExpected
		// comes from the spec (recovery_option[].post_recovery_action), so it
		// says the command *was going to* reboot, not that it did. A command
		// that fails never gets there - and a later reboot from any other
		// cause would then make the agent claim that machine came back from
		// this command.
		//
		// Measured 2026-09-30 (migration 39): commands 39 and 40 both failed
		// with reboot_expected true, the machine was rebooted by hand for the
		// next test, and the agent reported ready. rest-api's ready handler
		// writes sStatus, sPhase, nPercent and dtReadyAt in one statement, so
		// migration_target 42 ended up with sPhase=done, nPercent=100 and a
		// dtReadyAt on a **failed** recovery - a row that reads as success or
		// failure depending on which column you look at.
		if job.Status != state.JobDone || !job.RebootExpected || job.ReadySentAt != "" {
			continue
		}
		// Same reason as the sweep above: a finished job copied from another
		// disk is not evidence that *this* machine came back from it.
		if state.WrittenElsewhere(job.RootUUID, rootUUID) {
			continue
		}
		// One report even if several commands are waiting: rest-api is being
		// told about the machine, not about each command.
		if sent == 0 {
			sink.Report(report.Ready(vmID, now()))
			log.Infof("command %d (%s) expected a reboot and this machine has restarted; "+
				"reporting ready", job.CommandID, job.Kind)
		}
		job.ReadySentAt = now().UTC().Format(time.RFC3339)
		if err := state.SaveJob(layout.JobsDir(), job); err != nil {
			log.Errorf("cannot mark the ready report for command %d: %v", job.CommandID, err)
		}
		sent++
	}
	return sent
}
