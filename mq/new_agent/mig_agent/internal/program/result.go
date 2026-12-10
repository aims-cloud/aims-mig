package program

import (
	"encoding/json"
	"os"
	"strings"
)

// ResultDoc is work/<command_id>/result.json, written by the program.
//
// Only two things are read out of it, because only two things are contracted
// (plan §5.3 and §5.5): did the program consider itself failed, and is a
// reboot part of this command. Everything else is kept raw for V6 to forward.
type ResultDoc struct {
	Raw  json.RawMessage
	Doc  map[string]interface{}
	Read bool
}

// ReadResult reads result.json. A missing file is not an error: a program
// that exits 0 without writing one has succeeded (plan §5.3 only makes exit 0
// **plus** a failed result.json a failure).
func ReadResult(path string) (ResultDoc, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return ResultDoc{}, nil
		}
		return ResultDoc{}, err
	}
	var doc map[string]interface{}
	if err := json.Unmarshal(data, &doc); err != nil {
		return ResultDoc{Raw: data}, err
	}
	return ResultDoc{Raw: data, Doc: doc, Read: true}, nil
}

// Failed reports whether the program declared a failure, and why.
//
// The spellings accepted are the ones a program of unknown provenance is
// likely to use; a document that says nothing about success means success.
func (r ResultDoc) Failed() (bool, string) {
	if !r.Read {
		return false, ""
	}
	if s, ok := r.Doc["status"].(string); ok {
		switch strings.ToLower(strings.TrimSpace(s)) {
		case "failed", "failure", "error", "fail":
			return true, r.detail("failed status " + s)
		}
	}
	if b, ok := r.Doc["failed"].(bool); ok && b {
		return true, r.detail(`"failed": true`)
	}
	if b, ok := r.Doc["ok"].(bool); ok && !b {
		return true, r.detail(`"ok": false`)
	}
	if b, ok := r.Doc["success"].(bool); ok && !b {
		return true, r.detail(`"success": false`)
	}
	if s, ok := r.Doc["error"].(string); ok && strings.TrimSpace(s) != "" {
		return true, s
	}
	return false, ""
}

func (r ResultDoc) detail(fallback string) string {
	for _, key := range []string{"reason", "message", "error", "detail"} {
		if s, ok := r.Doc[key].(string); ok && strings.TrimSpace(s) != "" {
			return s
		}
	}
	return fallback
}

// RebootExpected reports whether the program says a reboot belongs to this
// command (plan §5: a recovery that ends in a reboot must come back as
// "done", not as "interrupted").
func (r ResultDoc) RebootExpected() bool {
	if !r.Read {
		return false
	}
	return boolField(r.Doc, "reboot_expected") || boolField(r.Doc, "reboot") ||
		boolField(r.Doc, "will_reboot") || boolField(r.Doc, "reboot_required")
}

// MountPoints are the restored filesystems the program reported (plan §5.5
// layer 1). Used to wipe the restored copy of state/ before that disk boots.
func (r ResultDoc) MountPoints() []string {
	if !r.Read {
		return nil
	}
	return mountPointsFrom(r.Doc)
}

// mountPointsFrom accepts the plausible spellings of the restored mount
// point. The contract is provisional: plan §5.5 names the field as a contract
// item but the program that will write it has not been received yet.
func mountPointsFrom(doc map[string]interface{}) []string {
	var out []string
	add := func(v interface{}) {
		if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
			out = append(out, strings.TrimSpace(s))
		}
	}
	for _, key := range []string{"restored_mounts", "restore_mounts", "mount_points"} {
		if list, ok := doc[key].([]interface{}); ok {
			for _, item := range list {
				add(item)
			}
		}
	}
	for _, key := range []string{"restore_mount", "mount_point", "restored_mount"} {
		if v, ok := doc[key]; ok {
			add(v)
		}
	}
	return out
}

func boolField(doc map[string]interface{}, key string) bool {
	switch v := doc[key].(type) {
	case bool:
		return v
	case string:
		switch strings.ToLower(strings.TrimSpace(v)) {
		case "1", "true", "yes":
			return true
		}
	case float64:
		return v != 0
	}
	return false
}
