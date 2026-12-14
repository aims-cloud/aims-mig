package program

import (
	"strings"
	"time"
)

// VendorTimeLayouts are the shapes the vendor program stamps its own output
// with. Both were measured against `ZConLinuxCloudAgent v5.0 build 5005`:
//
//	NDJSON `time` field   "2026-10-12 05:41:54"      (backup, recovery)
//	plain-text prefix     "[2026.10.12 05:46:52]"    (recoveryready, setupbootdisk)
//
// The dot form is the one that mattered: the plain-text modes buffer their
// stdout, so 59 lines of one run reached the agent inside a single second even
// though the program had stamped them across two. Reading the stamp is what
// separates **when it happened** from **when we heard about it**.
var VendorTimeLayouts = []string{
	"2006-01-02 15:04:05",
	"2006.01.02 15:04:05",
	"2006-01-02T15:04:05",
}

// ParseVendorTime reads a timestamp the vendor wrote.
//
// **The vendor stamps local time with no zone**, so the location must be
// supplied by the caller - that is the VM's own zone, since the program and the
// agent run on the same machine. Passing nil means UTC.
func ParseVendorTime(s string, loc *time.Location) (time.Time, bool) {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}, false
	}
	if loc == nil {
		loc = time.UTC
	}
	// An explicit offset wins: if the vendor ever starts emitting one, honour
	// it rather than reinterpreting it in the local zone.
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		return t, true
	}
	for _, layout := range VendorTimeLayouts {
		if t, err := time.ParseInLocation(layout, s, loc); err == nil {
			return t, true
		}
	}
	return time.Time{}, false
}

// VendorTimePrefix pulls the timestamp out of a plain-text line.
//
//	[2026.10.12 05:46:52][Z000]Starting ZConverter Linux agent process
//	 ^^^^^^^^^^^^^^^^^^^
//
// It returns the time and the line unchanged - the prefix stays in the message
// because that is what the program wrote, and the record layer keeps vendor
// output byte for byte.
//
// Measured on one run: 88 of 93 `recoveryready` lines and 59 of 59
// `setupbootdisk` lines carry it. The five without it are the ones that fall
// back to arrival time.
func VendorTimePrefix(line string, loc *time.Location) (time.Time, bool) {
	if len(line) < 3 || line[0] != '[' {
		return time.Time{}, false
	}
	end := strings.IndexByte(line, ']')
	if end < 0 {
		return time.Time{}, false
	}
	return ParseVendorTime(line[1:end], loc)
}
