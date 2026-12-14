package program

import (
	"fmt"
	"os"
	"sort"
	"strings"
)

// Registry maps a command kind to the program that handles it.
//
// The mapping is configuration, not code, because the command kinds rest-api
// will send are not all known yet and a new one must not need a new agent
// build. What is *not* configurable is where a program may live: the value is
// always relative to bin/portable/ (plan §5.1, decision D-B).
type Registry struct {
	Path     string
	Programs map[string]Program
	Warnings []string
}

// LoadRegistry reads programs.conf:
//
//	# kind = <program under bin/portable/> [fixed arguments...]
//	migrate.start   = zcon/ZConLinuxCloudAgent --mode=migrate
//	recovery.start  = zcon/ZConLinuxCloudAgent --mode=recovery
//
// Fixed arguments are the installer's, and are placed *before* the payload's
// arguments; they are whitespace separated because they are written by hand.
// The payload's own arguments are never parsed - they arrive as an array and
// reach execve unchanged.
//
// A missing file is not an error: an agent with no programs still runs, and
// every command is acknowledged with "unknown kind" instead of blocking the
// VM's queue (plan §9 risk 5).
func LoadRegistry(path string, v *Verifier) (*Registry, error) {
	reg := &Registry{Path: path, Programs: map[string]Program{}}
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			reg.Warnings = append(reg.Warnings,
				fmt.Sprintf("%s does not exist; no command kind can run", path))
			return reg, nil
		}
		return nil, err
	}
	for n, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		eq := strings.Index(line, "=")
		if eq < 0 {
			return nil, fmt.Errorf("%s line %d: expected \"kind = program [args...]\", got %q", path, n+1, line)
		}
		kind := strings.TrimSpace(line[:eq])
		value := strings.TrimSpace(line[eq+1:])
		if kind == "" {
			return nil, fmt.Errorf("%s line %d: empty command kind", path, n+1)
		}
		if value == "" {
			return nil, fmt.Errorf("%s line %d: kind %q has no program", path, n+1, kind)
		}
		fields := strings.Fields(value)
		resolved, rerr := v.Resolve(fields[0])
		if rerr != nil {
			return nil, fmt.Errorf("%s line %d: %w", path, n+1, rerr)
		}
		if _, dup := reg.Programs[kind]; dup {
			reg.Warnings = append(reg.Warnings,
				fmt.Sprintf("%s line %d: kind %q was already mapped; the later line wins", path, n+1, kind))
		}
		reg.Programs[kind] = Program{
			Kind: kind, Name: fields[0], Path: resolved,
			FixedArgs: append([]string{}, fields[1:]...),
		}
	}
	return reg, nil
}

// Lookup returns the program for a kind.
func (r *Registry) Lookup(kind string) (Program, bool) {
	p, ok := r.Programs[kind]
	return p, ok
}

// Kinds lists the configured kinds, sorted (log, "status").
func (r *Registry) Kinds() []string {
	out := make([]string, 0, len(r.Programs))
	for k := range r.Programs {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
