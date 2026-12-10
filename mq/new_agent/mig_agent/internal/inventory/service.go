package inventory

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"time"

	"mig-agent/internal/fileutil"
	"mig-agent/internal/report"
)

// Sink is the reporter. Only the outbox side is used, so the inventory
// survives a rest-api that is down when the agent is installed - which is
// exactly when it is most likely to be down (the VM may come up before the
// management VM finishes deploying).
type Sink interface {
	Report(report.Event)
}

// Logf is the subset of the logger this needs.
type Logf func(format string, args ...interface{})

// State is state/inventory.json: what was last reported, and when.
type State struct {
	VMID        string `json:"vm_id"`
	Fingerprint string `json:"fingerprint"`
	SentAt      string `json:"sent_at"`
}

// Service decides *when* to send. The rule is deliberately quiet:
//
//   - first start after an install: always send (this is the "설치 시 자동
//     수집" the platform wants)
//   - later starts: send only when the machine actually changed, or when the
//     refresh interval has passed, so a fleet of VMs does not rewrite the
//     same rows every reboot
//   - a new vm_id (re-registration after a restore): always send, because
//     rest-api has nothing under that id yet
type Service struct {
	Sources      Sources
	Sink         Sink
	StatePath    string
	VMID         string
	AgentVersion string
	// Interval re-checks the machine. 0 means "only at start".
	Interval time.Duration
	Log      Logf
	Now      func() time.Time
}

// Collect gathers the inventory without deciding anything, for `mig-agent
// inventory` and for the tests.
func (s *Service) Collect() Report {
	return Collect(s.Sources, s.VMID, s.AgentVersion)
}

// Once collects and sends if anything warrants it. It returns whether a
// report was queued, and never fails: a machine that cannot be described is
// reported as far as it could be described.
func (s *Service) Once(reason string) bool {
	now := s.now()
	r := s.Collect()
	fingerprint := r.Fingerprint()
	prev := s.load()

	why := ""
	switch {
	case prev.Fingerprint == "":
		why = "first time"
	case prev.VMID != s.VMID:
		why = "new vm id"
	case prev.Fingerprint != fingerprint:
		why = "the machine changed"
	case s.Interval > 0 && s.olderThan(prev.SentAt, now, s.Interval):
		why = "refresh"
	}
	if why == "" {
		s.logf("inventory: unchanged since %s, nothing sent (%s)", prev.SentAt, r)
		return false
	}

	doc, err := json.Marshal(r)
	if err != nil {
		s.logf("inventory: cannot serialise the report: %v", err)
		return false
	}
	s.Sink.Report(report.Resources(s.VMID, fingerprint, doc, now))
	s.logf("inventory: reported (%s, %s): %s", reason, why, r)
	for _, note := range r.Notes {
		s.logf("inventory: %s", note)
	}
	s.save(State{VMID: s.VMID, Fingerprint: fingerprint, SentAt: now.UTC().Format(time.RFC3339)})
	return true
}

// Run sends once at start and then re-checks on the interval until ctx ends.
func (s *Service) Run(ctx context.Context) {
	s.Once("startup")
	if s.Interval <= 0 {
		return
	}
	ticker := time.NewTicker(s.Interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.Once("periodic")
		}
	}
}

func (s *Service) load() State {
	var out State
	data, err := os.ReadFile(s.StatePath)
	if err != nil {
		return out
	}
	if err := json.Unmarshal(data, &out); err != nil {
		// A corrupt file means "we do not know what was sent", and sending
		// again is harmless: the key is the fingerprint, so rest-api folds
		// the duplicate.
		return State{}
	}
	return out
}

func (s *Service) save(st State) {
	// Without the directory the write fails quietly and the agent re-sends
	// its inventory on every single boot - a whole fleet rewriting the same
	// rows for ever. Cheap to prevent, invisible when it happens.
	if err := fileutil.EnsureDir(filepath.Dir(s.StatePath), fileutil.DirMode); err != nil {
		s.logf("inventory: cannot create %s: %v", filepath.Dir(s.StatePath), err)
		return
	}
	if err := fileutil.WriteJSON(s.StatePath, st, fileutil.FileMode); err != nil {
		s.logf("inventory: cannot write %s: %v", s.StatePath, err)
	}
}

func (s *Service) olderThan(stamp string, now time.Time, d time.Duration) bool {
	if stamp == "" {
		return true
	}
	t, err := time.Parse(time.RFC3339, stamp)
	if err != nil {
		return true
	}
	return now.Sub(t) >= d
}

func (s *Service) now() time.Time {
	if s.Now != nil {
		return s.Now()
	}
	return time.Now()
}

func (s *Service) logf(format string, args ...interface{}) {
	if s.Log != nil {
		s.Log(format, args...)
	}
}
