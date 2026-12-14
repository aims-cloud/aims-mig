package identity

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"sync"
	"time"

	"mig-agent/internal/fileutil"
	"mig-agent/internal/state"
)

// Result is what a verification changed, for the caller that has to keep
// running with it (the poll loop).
type Result struct {
	// VMID is the id to use from now on ("" when none could be obtained).
	VMID string
	// Changed is true when VMID differs from the one that was in use.
	Changed bool
	// Quarantined is the state.orphan.<ts> directory when the self-check
	// moved state/ aside; "" when nothing moved. The caller must then throw
	// away every in-memory copy of that state (cursor, seen journal).
	Quarantined string
	// Registered is true when a new vm_id was obtained from rest-api.
	Registered bool
	// Source names where the id came from: "state/vm.json", "registration",
	// "agent.conf".
	Source string
	// Mismatches is what the self-check found, for the report (V6).
	Mismatches []Mismatch
}

// Verifier is the identity check the poll loop can ask for detail from. It
// extends Checker, which stays the minimal interface the loop needs.
type Verifier interface {
	Checker
	Verify(ctx context.Context, reason string) (Result, error)
}

// Options builds a Manager.
type Options struct {
	Layout state.Layout

	// Sources are tried in order for the metadata (plan §2.6 steps ② and ③:
	// metadata service, then config drive).
	Sources   []Source
	Prober    *Prober
	Registrar Registrar

	// ConfigVMID is agent.conf's vm_id: the manual-install escape hatch and
	// the last step of the acquisition chain (step ④). When it is set, the
	// agent never registers and never throws the id away.
	ConfigVMID string
	// TokenFile is state/token; used only when the metadata carries no token.
	TokenFile string
	// VMIDFile overrides state/vm.json (agent.conf vm_id_file).
	VMIDFile string
	// AgentVersion goes into identity.json and the registration request.
	AgentVersion string
	// Enabled = false turns the self-check off (identity_check = off); the
	// acquisition chain still runs.
	Enabled bool

	Log Logf
	// AddSecret registers the enrolment token with the log redactor.
	AddSecret func(string)
	Now       func() time.Time
}

// Manager implements the whole of increment V4: acquire a vm_id (plan §2.6),
// keep state/identity.json, and re-check on demand (plan §5.5 layers 2 and 3).
//
// Everything it does is behind an interface that can be swapped: the metadata
// comes from a []Source, registration from a Registrar, the machine facts
// from a Prober.
type Manager struct {
	mu   sync.Mutex
	opts Options

	vmID  string
	last  Result
	calls int
}

// NewManager builds a Manager. Zero values are filled with the defaults.
func NewManager(opts Options) *Manager {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Log == nil {
		opts.Log = func(string, ...interface{}) {}
	}
	if opts.Prober == nil {
		opts.Prober = NewProber("/etc/machine-id", "/sys/class/dmi/id/product_uuid")
	}
	return &Manager{opts: opts}
}

// VMID is the id currently in use ("" before the first Verify).
func (m *Manager) VMID() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.vmID
}

// Last is the outcome of the most recent verification.
func (m *Manager) Last() Result {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.last
}

// Calls counts verifications (tests, "status").
func (m *Manager) Calls() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.calls
}

// Recheck implements Checker: the poll loop's thin entry point.
func (m *Manager) Recheck(ctx context.Context, reason string) error {
	_, err := m.Verify(ctx, reason)
	return err
}

// Verify is the whole of plan §5.5 layer 2, run at startup and again whenever
// something says the stored identity is not this machine's:
//
//  1. read the metadata (short timeout, failure is normal) and the machine
//     facts (/etc/machine-id, DMI UUID, hostname);
//  2. compare them with state/identity.json. **Any** known difference means
//     this disk is a restore of another VM: state/ is quarantined and the
//     vm_id is dropped;
//  3. obtain a vm_id - state/vm.json, then registration, then agent.conf;
//  4. write state/identity.json back.
//
// It is deliberately tolerant on the way in (unreadable fact = unknown =
// excluded) and strict on the way out (one difference is enough).
func (m *Manager) Verify(ctx context.Context, reason string) (Result, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.calls++

	previous := m.vmID
	if previous == "" {
		previous, _ = m.readVMIDFile()
	}

	// agent.conf's vm_id pins the identity: a hand-installed VM has no
	// metadata to check against and no rest-api registration to redo.
	if m.opts.ConfigVMID != "" {
		res := Result{VMID: m.opts.ConfigVMID, Source: "agent.conf",
			Changed: m.opts.ConfigVMID != previous}
		md, _ := m.fetchMetadata(ctx)
		facts := m.opts.Prober.Probe(md)
		m.writeIdentity(facts, res.VMID)
		m.vmID, m.last = res.VMID, res
		return res, nil
	}

	md, mdErrs := m.fetchMetadata(ctx)
	for _, err := range mdErrs {
		m.opts.Log("identity: metadata source failed: %v (continuing with the next source)", err)
	}
	if md != nil && md.Token != "" && m.opts.AddSecret != nil {
		m.opts.AddSecret(md.Token)
	}
	facts := m.opts.Prober.Probe(md)
	for _, note := range facts.Notes {
		m.opts.Log("identity: %s", note)
	}

	var res Result
	var skippedFields []string
	stored, haveStored := m.readIdentity()

	if m.opts.Enabled && haveStored {
		diffs, skipped := Compare(stored, facts)
		res.Mismatches = diffs
		skippedFields = skipped
		if len(skipped) > 0 {
			m.opts.Log("identity: not compared: %v", skipped)
		}
		if len(diffs) > 0 {
			for _, d := range diffs {
				m.opts.Log("identity: MISMATCH %s", d)
			}
			orphan, err := m.opts.Layout.QuarantineState(m.opts.Now())
			if err != nil {
				m.opts.Log("identity: cannot quarantine %s: %v", m.opts.Layout.StateDir(), err)
				return res, fmt.Errorf("identity mismatch (%s) and state could not be quarantined: %w",
					diffs[0], err)
			}
			res.Quarantined = orphan
			m.opts.Log("identity: this disk is not the machine the state was written on (%s); "+
				"state moved to %s and the vm id is discarded (plan §5.5)", diffs[0], orphan)
			// previous is kept: rest-api is told which id is being
			// abandoned, which is how a clone can be told apart from a
			// first registration.
			m.vmID = ""
			stored, haveStored = Stored{}, false
		}
	} else if !m.opts.Enabled {
		m.opts.Log("identity: self-check disabled (identity_check = off); the stored vm id is used as-is")
	}

	// The reason rest-api is told is not always the reason the caller gave:
	// what matters to it is what the self-check found (§3.3).
	regReason := reason
	if len(res.Mismatches) > 0 {
		// Whatever brought us here, the self-check found a real mismatch and
		// that is what rest-api must see.
		regReason = ReasonIdentityMismatch
	} else if reason == ReasonStartup && !haveStored {
		regReason = ReasonNoVMID
	}
	// What this machine could not tell us goes out on every registration, not
	// only when there was something to compare it against. rest-api treats a
	// skipped field as "unknown", and a first registration from a CentOS 6
	// box has to say that machine_uuid is unknown - otherwise the absence
	// reads as a machine that simply did not answer this time.
	vmID, source, registered, err := m.acquire(ctx, md, facts, regReason, previous,
		res.Mismatches, mergeNames(skippedFields, facts.Unknown()))
	res.VMID, res.Source, res.Registered = vmID, source, registered
	res.Changed = vmID != "" && vmID != previous
	if err != nil {
		m.last = res
		return res, err
	}
	if err := m.writeIdentity(facts, vmID); err != nil {
		m.opts.Log("identity: cannot write %s: %v", m.opts.Layout.IdentityFile(), err)
	}
	m.vmID, m.last = vmID, res
	return res, nil
}

// acquire walks the vm_id chain of plan §2.6 in order.
func (m *Manager) acquire(ctx context.Context, md *Metadata, facts Facts, reason, previous string,
	mismatch []Mismatch, skipped []string) (vmID, source string, registered bool, err error) {
	// ① state/vm.json
	//
	// **token_rejected 만은 예외다.** rest-api 가 우리 토큰을 거부했을 때 필요한 것은
	// vm_id 가 아니라 **새 토큰**이고, 새 토큰은 등록을 다시 해야 나온다. 저장된
	// vm_id 를 보고 여기서 돌아서면 등록에 영영 도달하지 못해 보고가 401 로 무한
	// 반복된다 - 실사용 시험에서 실제로 그렇게 멈췄다(2026-09-28). 재등록은 같은
	// vm_id 를 돌려주고 옛 토큰만 폐기한다.
	if id, ferr := m.readVMIDFile(); ferr == nil && id != "" {
		switch {
		case !state.ValidVMID(id):
			m.opts.Log("identity: %s holds %q, which the MQ server would reject; ignoring it",
				m.vmFile(), id)
		case reason == ReasonTokenRejected:
			// 버린 값이 아니라 "지금 우리 것" 이다. rest-api 가 같은 VM 임을 알아볼
			// 수 있도록 실어 보낸다.
			if previous == "" {
				previous = id
			}
			m.opts.Log("identity: the token was refused; registering again to get a new one (vm id %s)", id)
		default:
			return id, "state/vm.json", false, nil
		}
	}
	// ② / ③ registration, with whatever the metadata sources produced
	if m.opts.Registrar == nil {
		return "", "", false, fmt.Errorf("no vm id in %s and no registrar configured", m.vmFile())
	}
	req := RegisterRequest{
		Request:      facts.Request,
		Seq:          facts.Seq,
		InstanceUUID: facts.InstanceUUID,
		MachineUUID:  facts.MachineUUID,
		ProductUUID:  facts.ProductUUID,
		Hostname:     facts.Hostname,
		AgentVersion: m.opts.AgentVersion,
		Reason:       reason,
		PreviousVMID: previous,
		Mismatch:     mismatch,
		Skipped:      skipped,
	}
	HostInfo(&req)
	tokenFromFile := false
	if md != nil {
		req.Token = md.Token
	}
	if req.Token == "" {
		if tok, terr := fileutil.ReadTrimmed(m.opts.TokenFile); terr == nil && tok != "" {
			req.Token, tokenFromFile = tok, true
			if m.opts.AddSecret != nil {
				m.opts.AddSecret(tok)
			}
		}
	}
	m.opts.Log("identity: registering with rest-api (reason=%s, request=%s, seq=%s, token %s)",
		reason, orNone(req.Request), orNone(req.Seq), presence(req.Token))
	out, rerr := m.opts.Registrar.Register(ctx, req)
	if rerr != nil {
		return "", "", false, rerr
	}
	if !state.ValidVMID(out.VMID) {
		return "", "", false, fmt.Errorf("registration returned vm id %q, which does not match %s",
			out.VMID, state.VMIDRe.String())
	}
	if werr := state.WriteVMID(m.vmFile(), out.VMID); werr != nil {
		return "", "", false, fmt.Errorf("cannot store the vm id in %s: %w", m.vmFile(), werr)
	}
	m.opts.Log("identity: registered as vm id %s (stored in %s)", out.VMID, m.vmFile())

	switch {
	case out.Token != "":
		// The answer carries this VM's long-lived token (§3.3). It replaces
		// whatever was in state/token - including the one-time enrolment
		// token, which has now done its job.
		if m.opts.AddSecret != nil {
			m.opts.AddSecret(out.Token)
		}
		if werr := state.WriteToken(m.opts.TokenFile, out.Token); werr != nil {
			// Without the token nothing can be reported, and the next start
			// would have to register again - which is survivable, so this is
			// loud but not fatal.
			m.opts.Log("identity: cannot store the token issued by rest-api in %s: %v",
				m.opts.TokenFile, werr)
		} else {
			m.opts.Log("identity: rest-api issued this VM's token (stored in %s, expires %s)",
				m.opts.TokenFile, orNone(out.TokenExpiresAt))
		}
	case tokenFromFile:
		// No token in the answer: the old rule applies (plan §6, "등록 토큰은
		// state/token(0600)이고 등록 성공 후 삭제가 기본"). A token that came
		// from the metadata is not ours to delete.
		if err := os.Remove(m.opts.TokenFile); err == nil {
			m.opts.Log("identity: enrolment token file %s removed after a successful registration",
				m.opts.TokenFile)
		} else if !os.IsNotExist(err) {
			m.opts.Log("identity: cannot remove %s: %v", m.opts.TokenFile, err)
		}
	}
	return out.VMID, "registration", true, nil
}

func (m *Manager) fetchMetadata(ctx context.Context) (*Metadata, []error) {
	if len(m.opts.Sources) == 0 {
		return nil, nil
	}
	return FetchFirst(ctx, m.opts.Sources)
}

// vmFile is where the vm id is kept: agent.conf's vm_id_file when set,
// state/vm.json otherwise.
func (m *Manager) vmFile() string {
	if m.opts.VMIDFile != "" {
		return m.opts.VMIDFile
	}
	return m.opts.Layout.VMFile()
}

func (m *Manager) readVMIDFile() (string, error) {
	return state.ReadVMID(m.vmFile())
}

func (m *Manager) readIdentity() (Stored, bool) {
	data, err := os.ReadFile(m.opts.Layout.IdentityFile())
	if err != nil {
		return Stored{}, false
	}
	var s Stored
	if err := json.Unmarshal(data, &s); err != nil {
		m.opts.Log("identity: %s is unreadable (%v); treating this boot as a first one",
			m.opts.Layout.IdentityFile(), err)
		return Stored{}, false
	}
	return s, true
}

func (m *Manager) writeIdentity(facts Facts, vmID string) error {
	prev, _ := m.readIdentity()
	rec := Record(prev, facts, vmID, m.opts.AgentVersion, m.opts.Now().UTC().Format(time.RFC3339))
	return fileutil.WriteJSON(m.opts.Layout.IdentityFile(), rec, fileutil.FileMode)
}

func orNone(s string) string {
	if s == "" {
		return "(none)"
	}
	return s
}

// presence never prints a token, only whether there is one.
func presence(s string) string {
	if s == "" {
		return "absent"
	}
	return "present"
}
