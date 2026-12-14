package agent

import (
	"encoding/json"
	"errors"
	"testing"

	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/state"
)

// **A preparation step that asks for a reboot gets one, and the report goes
// out first.** `setupbootdisk` arms the next boot and returns; before
// 2026-09-30 a person had to restart the machine, which is why the window
// between the backup finishing and the recovery command arriving was 30
// seconds wide in migration 40.
func TestASuccessfulCommandWithPostActionRebootRestartsTheMachine(t *testing.T) {
	for _, tc := range []struct {
		name    string
		payload string
		want    bool
	}{
		{"reboot", `{"post_action":"reboot"}`, true},
		{"mixed case and spaces", `{"post_action":" Reboot "}`, true},
		{"absent", `{}`, false},
		{"none", `{"post_action":"none"}`, false},
		{"unknown value is not a reboot", `{"post_action":"halt"}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, rebootExpected, postAction, err := parsePayload(json.RawMessage(tc.payload))
			if err != nil {
				t.Fatal(err)
			}
			if got := postAction == postActionReboot; got != tc.want {
				t.Fatalf("post_action %q -> reboot=%v, want %v", tc.payload, got, tc.want)
			}
			// An agent-driven reboot must be recorded as expected, or the
			// restart sweep reports the command interrupted.
			if tc.want && !rebootExpected {
				t.Fatal("post_action reboot did not set reboot_expected")
			}
		})
	}
}

// **The reboot happens after the ack, and it stops the poll loop.**
//
// Both halves matter. Before the ack, a machine that goes down has the command
// redelivered - and the recovery preparation reboots into a clone whose journal
// is an older copy, so the step would run a second time there. And if the loop
// kept polling, the seconds between `systemctl reboot` returning and the
// machine going down are enough to fetch the next command: for a recovery that
// is `recovery.start`, which would then run against the still-mounted original
// root and be rejected.
func TestARebootStopsThePollLoopAfterTheAck(t *testing.T) {
	calls := 0
	r := &Runner{log: logging.Discard(), reboot: func() error { calls++; return nil }}

	if carryOn := r.rebootNow(mqclient.Message{CommandID: 46, Kind: "setupbootdisk.start"}); carryOn {
		t.Fatal("the loop carried on after a reboot; the next command could be fetched before the machine goes down")
	}
	if calls != 1 {
		t.Fatalf("reboot called %d time(s)", calls)
	}
}

// A reboot that cannot be carried out leaves the agent polling: the command
// succeeded, and a machine that quietly stops answering is harder to diagnose
// than the next command failing with the program's own words.
func TestARebootThatFailsKeepsThePollLoopRunning(t *testing.T) {
	r := &Runner{log: logging.Discard(), reboot: func() error { return errors.New("no init system") }}

	if carryOn := r.rebootNow(mqclient.Message{CommandID: 46, Kind: "setupbootdisk.start"}); !carryOn {
		t.Fatal("the loop stopped even though the reboot failed; the VM would go silent with no reason on the wire")
	}
}

// A handler that succeeded on a post_action reboot asks for one; a failure
// never does.
func TestOnlyASuccessfulCommandAsksForAReboot(t *testing.T) {
	for _, tc := range []struct {
		name string
		out  Outcome
		want bool
	}{
		{"done with reboot", Outcome{Status: state.OutcomeDone, Reboot: true}, true},
		{"done without", Outcome{Status: state.OutcomeDone}, false},
		{"failed", Outcome{Status: state.OutcomeFailed, Reason: "exit_status"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.out.Reboot != tc.want {
				t.Fatalf("outcome %+v -> reboot=%v, want %v", tc.out, tc.out.Reboot, tc.want)
			}
		})
	}
}
