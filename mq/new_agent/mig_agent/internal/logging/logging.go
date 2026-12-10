// Package logging is the agent's log: levels, size-based rotation and, above
// everything else, redaction.
//
// Rule from the plan: **토큰·비밀은 절대 로그에 남기지 않는다.** Two mechanisms
// enforce it, because one is never enough:
//
//  1. Secret values the agent has read (the enrolment token) are registered
//     with AddSecret and replaced with "[redacted]" wherever they appear -
//     including inside a URL or an error string the agent did not format.
//  2. A pattern scrub masks "token=...", "secret: ...", "Authorization: ..."
//     and friends even when the value was never registered.
//
// Rotation: agent.log -> agent.log.1 ... agent.log.<keep>, oldest dropped.
package logging

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"mig-agent/internal/fileutil"
)

// Level is a log level.
type Level int

// Levels, in increasing order of severity.
const (
	LevelDebug Level = iota
	LevelInfo
	LevelWarn
	LevelError
)

var levelNames = map[Level]string{LevelDebug: "DEBUG", LevelInfo: "INFO", LevelWarn: "WARN", LevelError: "ERROR"}

// ParseLevel maps a configuration string to a Level.
func ParseLevel(s string) (Level, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "debug":
		return LevelDebug, nil
	case "info", "":
		return LevelInfo, nil
	case "warn", "warning":
		return LevelWarn, nil
	case "error":
		return LevelError, nil
	}
	return LevelInfo, fmt.Errorf("unknown log level %q", s)
}

// String renders the level name.
func (l Level) String() string { return levelNames[l] }

// Defaults for rotation (plan: 10MB x 5).
const (
	DefaultMaxBytes = 10 * 1024 * 1024
	DefaultKeep     = 5
)

// Options configures New.
type Options struct {
	Path     string    // log file; "" means no file, Stderr only
	Level    Level     //
	MaxBytes int64     // rotate above this size (0 -> DefaultMaxBytes)
	Keep     int       // number of rotated files to keep (0 -> DefaultKeep)
	Stderr   io.Writer // also write here when not nil
	Now      func() time.Time
}

// Logger is safe for concurrent use.
type Logger struct {
	mu       sync.Mutex
	level    Level
	path     string
	file     *os.File
	size     int64
	maxBytes int64
	keep     int
	stderr   io.Writer
	now      func() time.Time
	secrets  []string
}

// New opens the log file (creating its directory) and returns a Logger.
func New(opts Options) (*Logger, error) {
	l := &Logger{
		level:    opts.Level,
		path:     opts.Path,
		maxBytes: opts.MaxBytes,
		keep:     opts.Keep,
		stderr:   opts.Stderr,
		now:      opts.Now,
	}
	if l.maxBytes <= 0 {
		l.maxBytes = DefaultMaxBytes
	}
	if l.keep <= 0 {
		l.keep = DefaultKeep
	}
	if l.now == nil {
		l.now = time.Now
	}
	if l.path != "" {
		if err := fileutil.EnsureDir(filepath.Dir(l.path), fileutil.LogDirMode); err != nil {
			return nil, err
		}
		if err := l.open(); err != nil {
			return nil, err
		}
	}
	return l, nil
}

// Discard is a logger that writes nowhere (tests, "version" subcommand).
func Discard() *Logger {
	return &Logger{level: LevelError, now: time.Now, maxBytes: DefaultMaxBytes, keep: DefaultKeep}
}

func (l *Logger) open() error {
	f, err := os.OpenFile(l.path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, fileutil.LogMode)
	if err != nil {
		return err
	}
	st, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return err
	}
	l.file, l.size = f, st.Size()
	return nil
}

// AddSecret registers a value that must never appear in the log.
func (l *Logger) AddSecret(secret string) {
	if len(secret) < 4 {
		return // too short to mask usefully; would redact half the log
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, s := range l.secrets {
		if s == secret {
			return
		}
	}
	l.secrets = append(l.secrets, secret)
}

// SetLevel changes the level at runtime.
func (l *Logger) SetLevel(lv Level) {
	l.mu.Lock()
	l.level = lv
	l.mu.Unlock()
}

// Enabled reports whether lv would be written.
func (l *Logger) Enabled(lv Level) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return lv >= l.level
}

// Debugf logs at debug level.
func (l *Logger) Debugf(format string, args ...interface{}) { l.logf(LevelDebug, format, args...) }

// Infof logs at info level.
func (l *Logger) Infof(format string, args ...interface{}) { l.logf(LevelInfo, format, args...) }

// Warnf logs at warn level.
func (l *Logger) Warnf(format string, args ...interface{}) { l.logf(LevelWarn, format, args...) }

// Errorf logs at error level.
func (l *Logger) Errorf(format string, args ...interface{}) { l.logf(LevelError, format, args...) }

func (l *Logger) logf(lv Level, format string, args ...interface{}) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if lv < l.level {
		return
	}
	msg := format
	if len(args) > 0 {
		msg = fmt.Sprintf(format, args...)
	}
	msg = strings.ReplaceAll(msg, "\n", " ")
	line := fmt.Sprintf("%s %-5s %s\n", l.now().UTC().Format("2006-01-02T15:04:05.000Z"), lv, l.scrub(msg))
	if l.stderr != nil {
		_, _ = io.WriteString(l.stderr, line)
	}
	if l.file == nil {
		return
	}
	if l.size+int64(len(line)) > l.maxBytes {
		l.rotate()
	}
	n, err := l.file.WriteString(line)
	l.size += int64(n)
	if err != nil && l.stderr == nil {
		fmt.Fprintf(os.Stderr, "mig-agent: cannot write log: %v\n", err)
	}
}

// rotate renames agent.log -> .1 -> .2 ... and reopens. Called with the lock.
func (l *Logger) rotate() {
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	_ = os.Remove(fmt.Sprintf("%s.%d", l.path, l.keep))
	for i := l.keep - 1; i >= 1; i-- {
		_ = os.Rename(fmt.Sprintf("%s.%d", l.path, i), fmt.Sprintf("%s.%d", l.path, i+1))
	}
	_ = os.Rename(l.path, l.path+".1")
	if err := l.open(); err != nil {
		fmt.Fprintf(os.Stderr, "mig-agent: cannot reopen log after rotation: %v\n", err)
	}
}

// Close closes the log file.
func (l *Logger) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file == nil {
		return nil
	}
	err := l.file.Close()
	l.file = nil
	return err
}

var secretPattern = regexp.MustCompile(`(?i)\b(token|secret|password|passwd|api[_-]?key|authorization)\b["']?\s*[:=]?\s*((?:bearer\s+|basic\s+|token\s+)?"?[^\s",}]{4,}"?)`)

// scrub removes registered secrets and anything shaped like one. Called with
// the lock held.
func (l *Logger) scrub(msg string) string {
	for _, s := range l.secrets {
		msg = strings.ReplaceAll(msg, s, "[redacted]")
	}
	return secretPattern.ReplaceAllStringFunc(msg, func(m string) string {
		loc := secretPattern.FindStringSubmatchIndex(m)
		if loc == nil {
			return m
		}
		return m[:loc[4]] + "[redacted]"
	})
}
