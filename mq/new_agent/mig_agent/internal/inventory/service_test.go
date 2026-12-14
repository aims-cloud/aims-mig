//go:build linux

package inventory

import (
	"encoding/json"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/report"
)

type fakeSink struct {
	mu     sync.Mutex
	events []report.Event
}

func (f *fakeSink) Report(e report.Event) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.events = append(f.events, e)
}

func (f *fakeSink) all() []report.Event {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]report.Event(nil), f.events...)
}

func newService(t *testing.T, m *fakeMachine, sink *fakeSink, now *time.Time) *Service {
	t.Helper()
	s := m.sources()
	s.Statfs = func(string) (uint64, uint64, error) { return 100, 40, nil }
	s.PartitionTable = func(string) (string, string) { return "gpt", "" }
	s.Now = func() time.Time { return *now }
	return &Service{
		Sources: s, Sink: sink, VMID: "vm-0142", AgentVersion: "2.0.0+b0",
		StatePath: filepath.Join(m.root, "state", "inventory.json"),
		Interval:  24 * time.Hour,
		Now:       func() time.Time { return *now },
		Log:       func(string, ...interface{}) {},
	}
}

// The install is the point of this increment: the agent starts for the first
// time and rest-api learns what this machine is without anyone asking.
func TestTheFirstStartAfterAnInstallReportsTheMachine(t *testing.T) {
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)

	if !svc.Once("startup") {
		t.Fatal("the first start sent nothing")
	}
	got := sink.all()
	if len(got) != 1 || got[0].Type != report.TypeResources {
		t.Fatalf("events %+v", got)
	}
	if got[0].VMID != "vm-0142" {
		t.Fatalf("vm id %q", got[0].VMID)
	}

	var doc Report
	if err := json.Unmarshal(got[0].Payload, &doc); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if doc.Basic.Hostname != "web-01" || doc.Basic.OSName != "Ubuntu" {
		t.Fatalf("basic %+v", doc.Basic)
	}
	if len(doc.Disks) != 1 || len(doc.Partitions) != 2 {
		t.Fatalf("storage %+v / %+v", doc.Disks, doc.Partitions)
	}
	if doc.Basic.AgentVersion != "2.0.0+b0" {
		t.Fatalf("agent version %q", doc.Basic.AgentVersion)
	}
	// The key carries the fingerprint, so re-sending the same machine is
	// recognisably the same report.
	if got[0].Key != "vm-0142:resources:"+doc.Fingerprint() {
		t.Fatalf("key %q", got[0].Key)
	}
	// It is durable: an install that happens while rest-api is down must not
	// lose the inventory.
	if !got[0].Durable() {
		t.Fatal("the inventory does not go through the outbox")
	}
}

func TestAnUnchangedMachineIsSilentOnTheNextStart(t *testing.T) {
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)
	svc.Once("startup")

	now = now.Add(2 * time.Hour) // a reboot later
	if svc.Once("startup") {
		t.Fatal("the same machine reported itself again; a fleet would rewrite every row on every reboot")
	}
	if len(sink.all()) != 1 {
		t.Fatalf("%d reports", len(sink.all()))
	}
}

func TestAChangedMachineReportsAgain(t *testing.T) {
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)
	svc.Once("startup")

	m.write("sys/block/sdb/size", "1048576\n") // a disk was attached
	now = now.Add(time.Minute)
	if !svc.Once("periodic") {
		t.Fatal("a new disk was not reported")
	}
	got := sink.all()
	if len(got) != 2 || got[0].Key == got[1].Key {
		t.Fatalf("keys %q %q", got[0].Key, got[1].Key)
	}
	var doc Report
	_ = json.Unmarshal(got[1].Payload, &doc)
	if len(doc.Disks) != 2 {
		t.Fatalf("disks %+v", doc.Disks)
	}
}

func TestTheRefreshIntervalRewritesTheRowEventually(t *testing.T) {
	// Nothing changed, but rest-api's sLastUpdateTime should not age for
	// ever: a row last touched in March says nothing about a VM that is
	// still alive.
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)
	svc.Once("startup")

	now = now.Add(25 * time.Hour)
	if !svc.Once("periodic") {
		t.Fatal("the refresh did not fire after the interval")
	}
}

// A restored VM registers again and gets a different vm_id. rest-api has
// nothing stored under that id, so the inventory has to go again even though
// the hardware fingerprint is identical.
func TestANewVMIDForcesTheInventoryAgain(t *testing.T) {
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)
	svc.Once("startup")

	svc.VMID = "vm-0999"
	now = now.Add(time.Minute)
	if !svc.Once("startup") {
		t.Fatal("the new vm id did not re-send the inventory")
	}
	got := sink.all()
	if got[1].VMID != "vm-0999" {
		t.Fatalf("vm id %q", got[1].VMID)
	}
}

func TestACorruptStateFileJustMeansSendAgain(t *testing.T) {
	m := newMachine(t)
	m.modern()
	sink := &fakeSink{}
	now := time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC)
	svc := newService(t, m, sink, &now)
	svc.Once("startup")
	m.write("state/inventory.json", "{ this is not json")

	if !svc.Once("startup") {
		t.Fatal("a corrupt state file must not stop the inventory")
	}
}
