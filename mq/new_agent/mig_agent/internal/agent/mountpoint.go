package agent

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// The vendor program truncates mount_point at 29 characters when it reads the
// field - not when it builds a command line, so its own log and the archive
// header carry the truncated value too (docs/api/BUG_portable_mountpoint_
// truncation.md, reproduced on Ubuntu and CentOS 6).
//
// Why the agent checks this at all, when rest-api already refuses such a
// request: **the truncated path is usually a real directory** - the parent.
// Asked to back up /srv/app/releases/2026-09-22/current the program reads
// /srv/app/releases/2026-09-22/ (29 bytes), backs up every release sitting
// there, and exits 0. The agent then reports "complete" and the operator
// sees a successful backup holding the wrong data, larger than expected and
// missing nothing obvious. Nobody finds out until a restore.
//
// A command can reach this VM without passing through rest-api's validation:
// an operator tool or a hand-issued re-delivery goes straight to the MQ
// server, which checks the shape of a command and never its meaning
// (MQ_COMMAND_API.md §3). So this is the second of two locks on the same
// door, and it is the one closest to the damage.
const DefaultMountPointMax = 29

// MountPointViolation is one field that would be truncated.
type MountPointViolation struct {
	Field string // "backup[0].mount_point"
	Value string
	Would string // what the program would actually use
}

func (v MountPointViolation) String() string {
	return fmt.Sprintf("%s %q (%d자) -> 프로그램이 읽는 값은 %q", v.Field, v.Value, len([]rune(v.Value)), v.Would)
}

// checkMountPoints finds the mount points a payload asks for that the program
// would silently shorten. max <= 0 turns the check off, which is what an
// operator does after the vendor ships a fix (mount_point_max = 0).
//
// It reads the document the way the program does - top level `backup[]` and
// `recovery[]`, plus the same arrays inside `job[]` - and ignores everything
// else. A payload it cannot parse is not this function's problem: the command
// fails later, with the parse error, which is a better message than a guess
// from here.
func checkMountPoints(raw json.RawMessage, max int) []MountPointViolation {
	if max <= 0 || len(raw) == 0 {
		return nil
	}
	var doc map[string]interface{}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil
	}
	var out []MountPointViolation
	collect := func(prefix string, node interface{}) {
		out = append(out, mountPointsOf(prefix, node, max)...)
	}
	collect("backup", doc["backup"])
	collect("recovery", doc["recovery"])
	if jobs, ok := doc["job"].([]interface{}); ok {
		for i, j := range jobs {
			job, ok := j.(map[string]interface{})
			if !ok {
				continue
			}
			collect(fmt.Sprintf("job[%d].backup", i), job["backup"])
			collect(fmt.Sprintf("job[%d].recovery", i), job["recovery"])
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Field < out[j].Field })
	return out
}

func mountPointsOf(prefix string, node interface{}, max int) []MountPointViolation {
	items, ok := node.([]interface{})
	if !ok {
		return nil
	}
	var out []MountPointViolation
	for i, item := range items {
		entry, ok := item.(map[string]interface{})
		if !ok {
			continue
		}
		value, ok := entry["mount_point"].(string)
		if !ok {
			continue
		}
		// The vendor truncates by bytes, and a multi-byte path would be cut
		// mid-character; counting runes here would let such a path through.
		if len(value) <= max {
			continue
		}
		out = append(out, MountPointViolation{
			Field: fmt.Sprintf("%s[%d].mount_point", prefix, i),
			Value: value,
			Would: value[:max],
		})
	}
	return out
}

// mountPointDetail is the one-line explanation that goes to rest-api.
func mountPointDetail(violations []MountPointViolation, max int) string {
	parts := make([]string, 0, len(violations))
	for _, v := range violations {
		parts = append(parts, v.String())
	}
	return fmt.Sprintf("마운트 지점이 %d자를 넘어 벤더 프로그램이 잘라 읽는다(잘린 경로가 실재하면 엉뚱한 디렉토리를 백업하고 성공으로 보고한다): %s",
		max, strings.Join(parts, "; "))
}
