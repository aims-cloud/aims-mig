package agent

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"time"

	"mig-agent/internal/program"
	"mig-agent/internal/report"
)

// DefaultOutputMaxBytes matches the receiver's own cap
// (`report/logfile.ts` MAX_BYTES). Sending more only means the server cuts it
// instead of us, and then **our byte counts would not describe what we sent**.
const DefaultOutputMaxBytes = 8 * 1024 * 1024

// uploadOutput sends a finished command's log files to the record layer.
//
// **This is the durable path, unlike progress.** A percentage goes stale while
// the link is down, so progress is dropped; a log file does not, so it waits
// in the outbox. That is the whole reason the record layer exists - the
// streaming path cannot promise completeness and says so (`sampled: true`).
//
// The hash is of the file **as it is on disk**, taken before any truncation.
// The receiver stores it without recomputing, because anything that crosses
// the wire and a size cap is no longer byte-identical - a hash taken there
// would claim "same as the original" and be wrong.
func uploadOutput(sink report.Sink, vmID string, cmd report.Command, workDir string,
	maxBytes int64, now func() time.Time, logf func(string, ...interface{})) {
	if sink == nil || workDir == "" {
		return
	}
	if maxBytes <= 0 {
		maxBytes = DefaultOutputMaxBytes
	}
	for _, f := range []struct{ kind, name string }{
		{"stdout", program.FileStdout},
		{"stderr", program.FileStderr},
	} {
		path := filepath.Join(workDir, f.name)
		size, sum, err := fileDigest(path)
		if err != nil {
			// A missing file is not a failure worth a report: the program may
			// never have been started. Anything else is worth one line.
			if !os.IsNotExist(err) {
				logf("command %d: %s 를 읽지 못해 기록 층에 올리지 못했습니다: %v",
					cmd.CommandID, f.name, err)
			}
			continue
		}
		// **A zero-byte file is still uploaded.** "the program wrote nothing"
		// and "we never sent it" look identical from the receiving side
		// otherwise, and that difference is what tells a working stderr path
		// from a broken one. The receiver accepts 0 bytes and records
		// stored=0 · complete=1.
		content, err := readCapped(path, maxBytes)
		if err != nil {
			logf("command %d: %s 를 읽지 못해 기록 층에 올리지 못했습니다: %v",
				cmd.CommandID, f.name, err)
			continue
		}
		complete := int64(len(content)) == size
		sink.Report(report.Output(vmID, cmd, f.kind, f.name, size, sum, complete, content, now()))
		if !complete {
			logf("command %d: %s 가 %d 바이트 중 앞 %d 바이트만 올라갑니다 (상한 %d)",
				cmd.CommandID, f.name, size, len(content), maxBytes)
		}
	}
}

// fileDigest is the size and sha256 of the whole file, streamed so a large
// one does not have to fit in memory twice.
func fileDigest(path string) (int64, string, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return 0, "", err
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

// readCapped reads at most max bytes from the front of the file.
//
// The **front**, not the tail: a program says what it is about to do before it
// does it, so the beginning carries the setup that explains a failure. The
// tail of a truncated run is usually the percentage ticking.
func readCapped(path string, max int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, max))
}
