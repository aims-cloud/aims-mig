package program

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Verifier is the pre-exec gate of plan §5.1: exists, regular file, not a
// symbolic link, owned by root, not writable by group or other, and its
// sha256 is the one in bin/MANIFEST.sha256.
//
// The point is the window between installation and execution. Everything
// here answers one question - could anyone but root have changed what is
// about to run as root? A symlink, a group-writable bit or a directory on the
// way down that somebody else owns all mean yes.
type Verifier struct {
	// BinDir is <root>/bin; PortableDir is the only directory programs may
	// live in and ManifestFile is bin/MANIFEST.sha256.
	BinDir       string
	PortableDir  string
	ManifestFile string

	// RequireRootOwner can be turned off for tests and for a non-root
	// installation. It is on in production.
	RequireRootOwner bool
	// RequireManifest is on by default: no manifest, nothing runs.
	RequireManifest bool
}

// NewVerifier builds the production verifier for an install root's bin/.
func NewVerifier(binDir, portableDir, manifestFile string) *Verifier {
	return &Verifier{
		BinDir: binDir, PortableDir: portableDir, ManifestFile: manifestFile,
		RequireRootOwner: true, RequireManifest: true,
	}
}

// VerifyError says which rule was broken; Reason is the short code that ends
// up in seen.jsonl and, from V6, in the failure report.
type VerifyError struct {
	Path   string
	Reason string
	Detail string
}

// Error implements error.
func (e *VerifyError) Error() string {
	return fmt.Sprintf("%s: %s (%s)", e.Path, e.Detail, e.Reason)
}

// Reason codes.
const (
	ReasonNotFound      = "program_not_found"
	ReasonOutsideBundle = "program_outside_bundle"
	ReasonSymlink       = "program_is_symlink"
	ReasonNotRegular    = "program_not_regular_file"
	ReasonNotExecutable = "program_not_executable"
	ReasonBadOwner      = "program_bad_owner"
	ReasonWritable      = "program_writable_by_others"
	ReasonManifest      = "program_manifest_missing"
	ReasonManifestEntry = "program_not_in_manifest"
	ReasonHashMismatch  = "program_hash_mismatch"
	ReasonSpawnFailed   = "program_spawn_failed"
	ReasonExitStatus    = "exit_status"
	ReasonSignal        = "signal"
	ReasonProgramFailed = "program_reported_failure"
	ReasonProgressStall = "progress_stalled"
	ReasonCancelled     = "cancelled"
	ReasonWorkDirFailed = "work_dir_failed"
	ReasonBadPayload    = "bad_payload"
)

// Resolve turns a name from programs.conf into an absolute path inside
// PortableDir, refusing anything that tries to leave it.
func (v *Verifier) Resolve(name string) (string, error) {
	clean := strings.TrimSpace(name)
	if clean == "" {
		return "", &VerifyError{Path: name, Reason: ReasonOutsideBundle, Detail: "empty program name"}
	}
	if filepath.IsAbs(clean) {
		// An absolute path is allowed only if it is already inside the
		// portable directory; saying so beats silently rewriting it.
		if !within(v.PortableDir, filepath.Clean(clean)) {
			return "", &VerifyError{Path: name, Reason: ReasonOutsideBundle,
				Detail: "absolute paths outside " + v.PortableDir + " are not allowed"}
		}
		return filepath.Clean(clean), nil
	}
	full := filepath.Clean(filepath.Join(v.PortableDir, clean))
	if !within(v.PortableDir, full) {
		return "", &VerifyError{Path: name, Reason: ReasonOutsideBundle,
			Detail: "resolves to " + full + ", which is outside " + v.PortableDir}
	}
	return full, nil
}

func within(dir, path string) bool {
	dir = filepath.Clean(dir)
	if path == dir {
		return false // the directory itself is not a program
	}
	return strings.HasPrefix(path, dir+string(filepath.Separator))
}

// Check runs every pre-exec rule against an already resolved path.
func (v *Verifier) Check(path string) error {
	if !within(v.PortableDir, path) {
		return &VerifyError{Path: path, Reason: ReasonOutsideBundle,
			Detail: "not inside " + v.PortableDir}
	}
	// Every component from PortableDir down must be a real directory owned by
	// root: a symlinked parent is as good as a symlinked program.
	if err := v.checkParents(path); err != nil {
		return err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return &VerifyError{Path: path, Reason: ReasonNotFound, Detail: "does not exist"}
		}
		return &VerifyError{Path: path, Reason: ReasonNotFound, Detail: err.Error()}
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return &VerifyError{Path: path, Reason: ReasonSymlink,
			Detail: "is a symbolic link; only the file the bundle installed may run"}
	}
	if !fi.Mode().IsRegular() {
		return &VerifyError{Path: path, Reason: ReasonNotRegular, Detail: "is not a regular file"}
	}
	if fi.Mode().Perm()&0o100 == 0 {
		return &VerifyError{Path: path, Reason: ReasonNotExecutable,
			Detail: fmt.Sprintf("mode %04o has no owner execute bit", fi.Mode().Perm())}
	}
	if fi.Mode().Perm()&0o022 != 0 {
		return &VerifyError{Path: path, Reason: ReasonWritable,
			Detail: fmt.Sprintf("mode %04o is writable by group or other", fi.Mode().Perm())}
	}
	if v.RequireRootOwner {
		if uid, ok := fileOwnerUID(fi); ok && uid != 0 {
			return &VerifyError{Path: path, Reason: ReasonBadOwner,
				Detail: fmt.Sprintf("owned by uid %d, not root", uid)}
		}
	}
	return v.checkHash(path)
}

func (v *Verifier) checkParents(path string) error {
	base := filepath.Clean(v.PortableDir)
	rel, err := filepath.Rel(base, filepath.Dir(path))
	if err != nil {
		return &VerifyError{Path: path, Reason: ReasonOutsideBundle, Detail: err.Error()}
	}
	dir := base
	parts := []string{}
	if rel != "." {
		parts = strings.Split(rel, string(filepath.Separator))
	}
	for _, part := range append([]string{""}, parts...) {
		if part != "" {
			dir = filepath.Join(dir, part)
		}
		fi, err := os.Lstat(dir)
		if err != nil {
			return &VerifyError{Path: dir, Reason: ReasonNotFound, Detail: err.Error()}
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return &VerifyError{Path: dir, Reason: ReasonSymlink,
				Detail: "a directory on the way to the program is a symbolic link"}
		}
		if !fi.IsDir() {
			return &VerifyError{Path: dir, Reason: ReasonNotRegular, Detail: "is not a directory"}
		}
		if fi.Mode().Perm()&0o022 != 0 {
			return &VerifyError{Path: dir, Reason: ReasonWritable,
				Detail: fmt.Sprintf("directory mode %04o is writable by group or other", fi.Mode().Perm())}
		}
		if v.RequireRootOwner {
			if uid, ok := fileOwnerUID(fi); ok && uid != 0 {
				return &VerifyError{Path: dir, Reason: ReasonBadOwner,
					Detail: fmt.Sprintf("directory owned by uid %d, not root", uid)}
			}
		}
	}
	return nil
}

func (v *Verifier) checkHash(path string) error {
	man, err := LoadManifest(v.ManifestFile)
	if err != nil {
		if !v.RequireManifest && os.IsNotExist(err) {
			return nil
		}
		return &VerifyError{Path: v.ManifestFile, Reason: ReasonManifest,
			Detail: "cannot read the manifest: " + err.Error()}
	}
	rel, err := filepath.Rel(filepath.Clean(v.BinDir), path)
	if err != nil {
		return &VerifyError{Path: path, Reason: ReasonOutsideBundle, Detail: err.Error()}
	}
	want, ok := man.Sum(rel)
	if !ok {
		return &VerifyError{Path: path, Reason: ReasonManifestEntry,
			Detail: "no entry for " + filepath.ToSlash(rel) + " in " + v.ManifestFile}
	}
	got, err := FileSum(path)
	if err != nil {
		return &VerifyError{Path: path, Reason: ReasonHashMismatch, Detail: err.Error()}
	}
	if got != want {
		return &VerifyError{Path: path, Reason: ReasonHashMismatch,
			Detail: "sha256 is " + got + ", the manifest says " + want}
	}
	return nil
}
