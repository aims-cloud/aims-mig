// Package fileutil writes files so that a power cut or a SIGKILL can never
// leave a half-written state file behind: write a temporary file in the same
// directory, fsync it, rename it over the target, fsync the directory.
//
// Everything the agent persists (state/inbox.json, state/seen.jsonl,
// work/<id>/*) goes through here. Plan §6: "쓰기는 전부 tmp+rename".
package fileutil

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

const (
	// FileMode is the mode of every state file: owner read/write only.
	FileMode os.FileMode = 0o600
	// DirMode is the mode of state/ and work/: owner only.
	DirMode os.FileMode = 0o700
	// LogMode is the mode of log files (0640 in plan §6; group may read).
	LogMode os.FileMode = 0o640
	// LogDirMode is the mode of logs/.
	LogDirMode os.FileMode = 0o750
)

// EnsureDir creates path (and parents) if it does not exist, with perm.
// An existing directory keeps the mode it has - the installer owns that.
func EnsureDir(path string, perm os.FileMode) error {
	st, err := os.Stat(path)
	if err == nil {
		if !st.IsDir() {
			return fmt.Errorf("%s exists and is not a directory", path)
		}
		return nil
	}
	if !os.IsNotExist(err) {
		return err
	}
	if err := os.MkdirAll(path, perm); err != nil {
		return err
	}
	return os.Chmod(path, perm)
}

// WriteFile atomically replaces path with data.
func WriteFile(path string, data []byte, perm os.FileMode) (err error) {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-")
	if err != nil {
		return err
	}
	tmp := f.Name()
	closed := false
	defer func() {
		if err != nil {
			if !closed {
				_ = f.Close()
			}
			_ = os.Remove(tmp)
		}
	}()
	if err = os.Chmod(tmp, perm); err != nil {
		return err
	}
	if _, err = f.Write(data); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	closed = true
	if err = os.Rename(tmp, path); err != nil {
		return err
	}
	return syncDir(dir)
}

// WriteJSON atomically writes v as indented JSON with a trailing newline.
func WriteJSON(path string, v interface{}, perm os.FileMode) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return WriteFile(path, append(data, '\n'), perm)
}

// AppendLine appends one line to path, creating it with perm, and fsyncs.
// Used for the append-only journals (seen.jsonl, outbox.jsonl).
func AppendLine(path string, line []byte, perm os.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, perm)
	if err != nil {
		return err
	}
	buf := make([]byte, 0, len(line)+1)
	buf = append(buf, line...)
	buf = append(buf, '\n')
	if _, err := f.Write(buf); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}

// ReadTrimmed reads a small file and trims surrounding whitespace.
func ReadTrimmed(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return trimSpace(string(data)), nil
}

func trimSpace(s string) string {
	start, end := 0, len(s)
	for start < end && isSpace(s[start]) {
		start++
	}
	for end > start && isSpace(s[end-1]) {
		end--
	}
	return s[start:end]
}

func isSpace(c byte) bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'
}
