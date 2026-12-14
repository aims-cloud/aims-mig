// Package program runs the bundled portable programs: the part of the agent
// that turns one MQ command into one process (plan §5).
//
// Two rules shape everything here.
//
//   - **No shell, ever.** The v1 client ran modules through /bin/sh -c and
//     that is exactly what is being thrown away (plan §1): it broke empty and
//     whitespace arguments and it turned every payload into an injection
//     surface. Arguments go to execve as they arrived, byte for byte.
//   - **Nothing outside bin/portable/ runs, and only if it matches
//     bin/MANIFEST.sha256** (plan §5.1, decision D-B). The programs ship
//     inside the agent bundle, so the hash of every one of them is known
//     before the VM ever boots.
package program

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Manifest maps a path relative to bin/ to its lowercase sha256.
type Manifest struct {
	Path    string
	Entries map[string]string
}

// LoadManifest reads bin/MANIFEST.sha256, in the format sha256sum writes:
//
//	<64 hex>  portable/ZConLinuxCloudAgent
//	<64 hex> *portable/other            (the "binary" marker is accepted)
//
// Paths are normalised: a leading "./" or "bin/" is dropped, so a manifest
// generated from either the bundle root or bin/ works.
func LoadManifest(path string) (*Manifest, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	m := &Manifest{Path: path, Entries: map[string]string{}}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1<<20)
	line := 0
	for sc.Scan() {
		line++
		text := strings.TrimSpace(sc.Text())
		if text == "" || strings.HasPrefix(text, "#") {
			continue
		}
		fields := strings.Fields(text)
		if len(fields) < 2 {
			return nil, fmt.Errorf("%s line %d: expected \"<sha256>  <path>\", got %q", path, line, text)
		}
		sum := strings.ToLower(fields[0])
		if len(sum) != 64 {
			return nil, fmt.Errorf("%s line %d: %q is not a sha256", path, line, fields[0])
		}
		if _, err := hex.DecodeString(sum); err != nil {
			return nil, fmt.Errorf("%s line %d: %q is not hexadecimal", path, line, fields[0])
		}
		name := strings.Join(fields[1:], " ")
		m.Entries[normaliseManifestPath(name)] = sum
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return m, nil
}

func normaliseManifestPath(name string) string {
	name = strings.TrimPrefix(strings.TrimSpace(name), "*")
	name = filepath.ToSlash(filepath.Clean(name))
	name = strings.TrimPrefix(name, "./")
	name = strings.TrimPrefix(name, "/")
	name = strings.TrimPrefix(name, "bin/")
	return name
}

// Sum returns the recorded hash for a path relative to bin/.
func (m *Manifest) Sum(relative string) (string, bool) {
	if m == nil {
		return "", false
	}
	sum, ok := m.Entries[normaliseManifestPath(relative)]
	return sum, ok
}

// FileSum hashes a file. The whole file is read: a portable program is a few
// megabytes and this happens once per command.
func FileSum(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
