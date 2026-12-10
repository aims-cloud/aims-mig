package state

import (
	"regexp"

	"mig-agent/internal/fileutil"
)

// VMIDRe is the server's VM_ID_RE (core/states.py). A VM id that does not
// match is rejected with 400 bad_vm_id before the body is even read, so the
// agent checks it locally and says so in the log instead of looping on 400.
var VMIDRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)

// ValidVMID reports whether the MQ server would accept this id.
func ValidVMID(id string) bool { return VMIDRe.MatchString(id) }

// WriteToken stores the VM's token atomically at 0600.
//
// It holds the one-time enrolment token before registration and the
// long-lived token rest-api issues afterwards (REST_API_ENDPOINTS.md §3.3).
// Rotation goes through here too, so a crash mid-rotation leaves either the
// old token or the new one, never half of one.
func WriteToken(path, token string) error {
	return fileutil.WriteFile(path, []byte(token+"\n"), fileutil.FileMode)
}
