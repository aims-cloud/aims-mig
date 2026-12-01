// Package identity answers two questions: **which VM am I** (the vm_id every
// inbox request carries) and **am I still that VM** (plan §5.5).
//
// The second question exists because recovery writes one VM's disk onto
// another VM. The restored copy carries the original's state/ - its vm_id,
// its cursor - and the MQ has no authentication to stop it from collecting
// and acking the original's commands (plan §9 risk 3). Three layers answer
// it, and all three live here:
//
//	layer 1  PurgeRestoredState: wipe the restored state/ before that disk
//	         boots, driven by the mount point a recovery program reports
//	layer 2  Manager.Verify at boot: state/identity.json against the live
//	         machine-id, DMI UUID, metadata and hostname
//	layer 3  the poll loop calling Recheck on a 403 vm_id_mismatch, which is
//	         layer 2 again, immediately
//
// Acquiring the vm_id is the chain of plan §2.6, in order: state/vm.json,
// then registration with rest-api using the metadata the provisioner planted
// (metadata service, then config drive), then agent.conf's vm_id for a
// hand-installed VM. Each step is an interface - Source, Registrar - so a new
// cloud or the eventual rest-api contract replaces one file.
package identity

import (
	"context"
	"sync"
)

// Reason values passed to Recheck and sent in the registration body. The set
// is fixed by REST_API_ENDPOINTS.md §3.3: rest-api reads it to tell a
// restored disk (no_vm_id, the normal case once the agent wiped the restored
// state) from one where that first defence did not run (identity_mismatch,
// which it counts as a warning).
const (
	ReasonVMIDMismatch = "vm_id_mismatch" // MQ answered 403: this is not our command
	ReasonStartup      = "startup"        // V4: self-check at boot
	// ReasonIdentityMismatch is the boot-time self-check finding that this
	// disk is not the machine its state was written on.
	ReasonIdentityMismatch = "identity_mismatch"
	// ReasonNoVMID is a first boot, or a boot whose state was wiped: there
	// is nothing to compare and nothing to abandon.
	ReasonNoVMID = "no_vm_id"
	// ReasonTokenRejected is rest-api answering 401: the identity is fine,
	// the credential is not. It is a separate value because rest-api counts
	// identity_mismatch as "the agent's restore defence did not run" - an
	// expired token must not show up in that tally (agreed 2026-09-21).
	ReasonTokenRejected = "token_rejected"
)

// Checker is re-verification of this VM's identity.
type Checker interface {
	// Recheck is called when something suggests the stored identity is not
	// this machine's. It must be cheap and must not block the poll loop for
	// long. Returning an error only means "could not check now".
	Recheck(ctx context.Context, reason string) error
}

// Logf is the subset of the logger the stub needs.
type Logf func(format string, args ...interface{})

// Stub is the do-nothing checker used when the self-check is switched off
// (identity_check = off) and in tests. It records that a re-check was asked
// for and says so in the log; it never changes any state.
type Stub struct {
	mu    sync.Mutex
	logf  Logf
	calls int
	last  string
}

// NewStub returns a Checker that only logs. logf may be nil.
func NewStub(logf Logf) *Stub { return &Stub{logf: logf} }

// Recheck implements Checker.
func (s *Stub) Recheck(ctx context.Context, reason string) error {
	s.mu.Lock()
	s.calls++
	s.last = reason
	s.mu.Unlock()
	if s.logf != nil {
		s.logf("identity re-check requested (%s) but the self-check is disabled (plan §5.5); "+
			"state/identity.json is not verified and the VM id is used as-is", reason)
	}
	return nil
}

// Calls is the number of times Recheck was called (tests, "status").
func (s *Stub) Calls() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.calls
}

// LastReason is the reason of the most recent call.
func (s *Stub) LastReason() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.last
}
