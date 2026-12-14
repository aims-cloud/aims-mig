package program

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The pre-exec gate of plan §5.1. Each case is a way somebody other than root
// could decide what the agent runs as root.

func TestVerifyAcceptsABundledProgram(t *testing.T) {
	b := newBundle(t)
	prog := b.install("good", "#!/bin/sh\nexit 0\n")
	if err := b.verifier().Check(prog.Path); err != nil {
		t.Fatalf("a correctly installed program was rejected: %v", err)
	}
}

func TestVerifyRejectsASymbolicLink(t *testing.T) {
	b := newBundle(t)
	real := b.install("real", "#!/bin/sh\nexit 0\n")
	link := filepath.Join(b.portDir, "link")
	if err := os.Symlink(real.Path, link); err != nil {
		t.Fatal(err)
	}
	b.addToManifest("link") // even a link whose target hashes correctly
	err := b.verifier().Check(link)
	assertReason(t, err, ReasonSymlink)
}

func TestVerifyRejectsAProgramWritableByOthers(t *testing.T) {
	b := newBundle(t)
	prog := b.install("loose", "#!/bin/sh\nexit 0\n")
	if err := os.Chmod(prog.Path, 0o757); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(prog.Path), ReasonWritable)
}

func TestVerifyRejectsAProgramNotOwnedByRoot(t *testing.T) {
	b := newBundle(t)
	prog := b.install("someone-elses", "#!/bin/sh\nexit 0\n")
	if os.Geteuid() != 0 {
		t.Skip("only root can give a file away")
	}
	if err := os.Chown(prog.Path, 12345, 12345); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(prog.Path), ReasonBadOwner)
}

func TestVerifyRejectsAChangedProgram(t *testing.T) {
	b := newBundle(t)
	prog := b.install("tampered", "#!/bin/sh\nexit 0\n")
	if err := os.WriteFile(prog.Path, []byte("#!/bin/sh\nrm -rf /\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	err := b.verifier().Check(prog.Path)
	assertReason(t, err, ReasonHashMismatch)
	if !strings.Contains(err.Error(), "the manifest says") {
		t.Fatalf("the error should show both hashes: %v", err)
	}
}

func TestVerifyRejectsAProgramMissingFromTheManifest(t *testing.T) {
	b := newBundle(t)
	path := filepath.Join(b.portDir, "unlisted")
	if err := os.WriteFile(path, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(path), ReasonManifestEntry)
}

func TestVerifyRefusesToRunWithoutAManifest(t *testing.T) {
	b := newBundle(t)
	prog := b.install("good", "#!/bin/sh\nexit 0\n")
	if err := os.Remove(b.man); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(prog.Path), ReasonManifest)
}

func TestVerifyRejectsAMissingProgram(t *testing.T) {
	b := newBundle(t)
	assertReason(t, b.verifier().Check(filepath.Join(b.portDir, "nope")), ReasonNotFound)
}

func TestVerifyRejectsANonExecutableFile(t *testing.T) {
	b := newBundle(t)
	prog := b.install("data", "#!/bin/sh\nexit 0\n")
	if err := os.Chmod(prog.Path, 0o644); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(prog.Path), ReasonNotExecutable)
}

func TestResolveRefusesToLeaveThePortableDirectory(t *testing.T) {
	b := newBundle(t)
	v := b.verifier()
	for _, name := range []string{"../mig-agent", "../../etc/shadow", "/bin/sh", "..", "."} {
		if path, err := v.Resolve(name); err == nil {
			t.Fatalf("%q resolved to %s; only bin/portable/ may run", name, path)
		}
	}
	if _, err := v.Resolve("sub/dir/prog"); err != nil {
		t.Fatalf("a program in a sub-directory of bin/portable is legitimate: %v", err)
	}
}

func TestVerifyRejectsAProgramReachedThroughASymlinkedDirectory(t *testing.T) {
	b := newBundle(t)
	prog := b.install("nested/prog", "#!/bin/sh\nexit 0\n")
	_ = prog
	elsewhere := filepath.Join(b.root, "elsewhere")
	if err := os.MkdirAll(elsewhere, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(b.portDir, "linkdir")
	if err := os.Symlink(elsewhere, link); err != nil {
		t.Fatal(err)
	}
	assertReason(t, b.verifier().Check(filepath.Join(link, "prog")), ReasonSymlink)
}

func TestManifestPathsAreNormalised(t *testing.T) {
	b := newBundle(t)
	prog := b.install("norm", "#!/bin/sh\nexit 0\n")
	sum, err := FileSum(prog.Path)
	if err != nil {
		t.Fatal(err)
	}
	for _, spelling := range []string{"portable/norm", "./portable/norm", "bin/portable/norm", "*portable/norm"} {
		if err := os.WriteFile(b.man, []byte(sum+"  "+spelling+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := b.verifier().Check(prog.Path); err != nil {
			t.Fatalf("manifest spelling %q was not understood: %v", spelling, err)
		}
	}
}

func TestManifestRejectsGarbage(t *testing.T) {
	b := newBundle(t)
	if err := os.WriteFile(b.man, []byte("not-a-hash  portable/x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadManifest(b.man); err == nil {
		t.Fatal("a manifest line without a sha256 must be an error")
	}
}

func assertReason(t *testing.T, err error, want string) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected the check to fail with %s", want)
	}
	ve, ok := err.(*VerifyError)
	if !ok {
		t.Fatalf("error %v is not a *VerifyError", err)
	}
	if ve.Reason != want {
		t.Fatalf("reason %q, want %q (%v)", ve.Reason, want, err)
	}
}
