package program

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRegistryMapsKindsToPrograms(t *testing.T) {
	b := newBundle(t)
	b.install("zcon/agent", "#!/bin/sh\nexit 0\n")
	path := filepath.Join(b.root, "programs.conf")
	if err := os.WriteFile(path, []byte(`
# one kind per line
migrate.start  = zcon/agent --mode=migrate
recovery.start = zcon/agent
`), 0o640); err != nil {
		t.Fatal(err)
	}
	reg, err := LoadRegistry(path, b.verifier())
	if err != nil {
		t.Fatal(err)
	}
	if got := reg.Kinds(); len(got) != 2 || got[0] != "migrate.start" || got[1] != "recovery.start" {
		t.Fatalf("kinds %v", got)
	}
	p, ok := reg.Lookup("migrate.start")
	if !ok {
		t.Fatal("migrate.start is not registered")
	}
	if p.Path != filepath.Join(b.portDir, "zcon/agent") {
		t.Fatalf("path %s", p.Path)
	}
	if len(p.FixedArgs) != 1 || p.FixedArgs[0] != "--mode=migrate" {
		t.Fatalf("fixed args %v", p.FixedArgs)
	}
	if _, ok := reg.Lookup("nope"); ok {
		t.Fatal("an unmapped kind must not resolve")
	}
}

func TestRegistryRefusesAProgramOutsideTheBundle(t *testing.T) {
	b := newBundle(t)
	path := filepath.Join(b.root, "programs.conf")
	if err := os.WriteFile(path, []byte("bad.kind = ../../bin/sh\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadRegistry(path, b.verifier()); err == nil {
		t.Fatal("a program outside bin/portable/ must be refused at load time")
	}
}

func TestMissingRegistryIsAWarningNotAnError(t *testing.T) {
	b := newBundle(t)
	reg, err := LoadRegistry(filepath.Join(b.root, "absent.conf"), b.verifier())
	if err != nil {
		t.Fatalf("a missing programs.conf must not stop the agent: %v", err)
	}
	if len(reg.Programs) != 0 || len(reg.Warnings) != 1 {
		t.Fatalf("programs %v warnings %v", reg.Programs, reg.Warnings)
	}
}
