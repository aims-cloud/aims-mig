package agent

import (
	"context"

	"mig-agent/internal/mqclient"
)

// Outcome is what the agent did with one command.
type Outcome struct {
	// Status is state.OutcomeDone / OutcomeFailed / OutcomeUnknownKind.
	Status string
	// Reason is a short machine-readable code (goes into seen.jsonl and, from
	// V6, into the report sent to rest-api).
	Reason string
	// Detail is free text for the log.
	Detail string
	// Reboot is set by a handler whose command asked the **agent** to restart
	// the machine (payload.post_action = "reboot"). The runner carries it out
	// **after the journal, the cursor and the ack** - a machine that goes down
	// before those would have the command redelivered, and the recovery
	// preparation reboots into a *different* filesystem whose journal is an
	// older copy, so the redelivery would run the step a second time there.
	Reboot bool
}

// Handler runs one kind of command. Increment V5 adds the real one (execve of
// a portable program); V1-V3 ship with an empty registry, so every kind is
// unknown and is acknowledged with a failure instead of blocking the queue
// (plan §9 risk 5: "막힌 명령 하나가 그 VM 큐 전체를 막는다").
//
// A Handler must return as soon as ctx is cancelled. If it returns while ctx
// is cancelled the command is treated as interrupted: it is NOT recorded as
// processed, the cursor is not advanced and the MQ redelivers it after the
// 60 s lease.
type Handler interface {
	Handle(ctx context.Context, msg mqclient.Message) Outcome
}

// HandlerFunc adapts a function to Handler.
type HandlerFunc func(ctx context.Context, msg mqclient.Message) Outcome

// Handle implements Handler.
func (f HandlerFunc) Handle(ctx context.Context, msg mqclient.Message) Outcome {
	return f(ctx, msg)
}
