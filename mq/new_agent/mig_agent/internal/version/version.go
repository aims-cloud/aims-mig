// Package version holds the identity the MQ server sees.
//
// The MQ server gate (mig_mq_server/api/agent/deps.py) matches the
// User-Agent against
//
//	^mig-agent/([0-9]{1,6}(?:\.[0-9]{1,6}){0,3})(?:[-+][0-9A-Za-z.+-]{1,64})?(?:\s.*)?$
//
// and compares the captured dotted version against MIG_MIN_AGENT_VERSION.
// Only the dotted part counts as the version, so the build number is carried
// in the "+b<build>" suffix and never in the dotted group.
package version

import (
	"fmt"
	"runtime"
)

const (
	// Product is the User-Agent product token the server matches on.
	Product = "mig-agent"
	// Protocol is the value of the X-MIG-Protocol header (contract v3 §1).
	Protocol = "1"
)

// Overridable at link time:
//
//	-ldflags "-X mig-agent/internal/version.Version=2.0.0 -X mig-agent/internal/version.Build=7"
var (
	Version = "2.0.0" // major.minor.patch, digits and dots only
	Build   = "0"     // build number, digits only
)

// String returns "<major.minor.patch>+b<build>".
func String() string { return Version + "+b" + Build }

// UserAgent returns the exact User-Agent header value, with no extra product
// comments: the fewer bytes on that line, the less can drift from the regex.
func UserAgent() string { return Product + "/" + String() }

// Long is the human line printed by "mig-agent version".
func Long() string {
	return fmt.Sprintf("%s %s (%s %s/%s)", Product, String(), runtime.Version(), runtime.GOOS, runtime.GOARCH)
}
