package program

import (
	"fmt"
	"os"
	"sync"
)

// RotatingWriter is work/<command_id>/stdout.log (and stderr.log): at most
// MaxBytes per file and Keep files in total (plan §5: "파일당 64MB, 2개 회전").
//
// A program that floods stdout must not fill the disk of the VM it is
// migrating, and the agent must not buffer that output in memory - so the
// bytes go straight to a file that is capped and rotated.
type RotatingWriter struct {
	mu       sync.Mutex
	path     string
	maxBytes int64
	keep     int
	mode     os.FileMode

	f       *os.File
	size    int64
	written int64
	closed  bool
}

// NewRotatingWriter creates (or truncates) path.
//
// keep counts every file including the live one: keep = 2 leaves stdout.log
// and stdout.log.1, so at most 2 x maxBytes on disk. keep <= 1 means no
// rotation at all - the live file is simply truncated when it is full.
func NewRotatingWriter(path string, maxBytes int64, keep int, mode os.FileMode) (*RotatingWriter, error) {
	if maxBytes <= 0 {
		maxBytes = 64 << 20
	}
	if keep <= 0 {
		keep = 1
	}
	w := &RotatingWriter{path: path, maxBytes: maxBytes, keep: keep, mode: mode}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, mode)
	if err != nil {
		return nil, err
	}
	w.f = f
	return w, nil
}

// Written is the total number of bytes handed to the writer, rotation
// included - what the program actually produced, which is what a meta.json
// reader wants to know.
func (w *RotatingWriter) Written() int64 {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.written
}

// Write implements io.Writer. A write larger than maxBytes is split, so one
// huge line cannot defeat the cap.
func (w *RotatingWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return 0, os.ErrClosed
	}
	total := 0
	for len(p) > 0 {
		if w.size >= w.maxBytes {
			if err := w.rotate(); err != nil {
				return total, err
			}
		}
		room := w.maxBytes - w.size
		chunk := p
		if int64(len(chunk)) > room {
			chunk = p[:room]
		}
		n, err := w.f.Write(chunk)
		w.size += int64(n)
		w.written += int64(n)
		total += n
		if err != nil {
			return total, err
		}
		p = p[n:]
	}
	return total, nil
}

// rotate is called with the lock held.
func (w *RotatingWriter) rotate() error {
	if err := w.f.Close(); err != nil {
		return err
	}
	if w.keep > 1 {
		// drop the oldest, shift the rest down
		_ = os.Remove(fmt.Sprintf("%s.%d", w.path, w.keep-1))
		for i := w.keep - 2; i >= 1; i-- {
			_ = os.Rename(fmt.Sprintf("%s.%d", w.path, i), fmt.Sprintf("%s.%d", w.path, i+1))
		}
		if err := os.Rename(w.path, w.path+".1"); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	f, err := os.OpenFile(w.path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, w.mode)
	if err != nil {
		return err
	}
	w.f, w.size = f, 0
	return nil
}

// Close closes the live file.
func (w *RotatingWriter) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return nil
	}
	w.closed = true
	if w.f == nil {
		return nil
	}
	err := w.f.Close()
	w.f = nil
	return err
}
