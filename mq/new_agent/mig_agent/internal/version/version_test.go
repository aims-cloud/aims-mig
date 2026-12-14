package version

import (
	"regexp"
	"testing"
)

// serverUARe is copied byte for byte from mig_mq_server/api/agent/deps.py
// (_UA_RE). If the server changes it, this test is where it must be updated.
var serverUARe = regexp.MustCompile(`^mig-agent/([0-9]{1,6}(?:\.[0-9]{1,6}){0,3})(?:[-+][0-9A-Za-z.+-]{1,64})?(?:\s.*)?$`)

func TestUserAgentMatchesServerRegex(t *testing.T) {
	ua := UserAgent()
	m := serverUARe.FindStringSubmatch(ua)
	if m == nil {
		t.Fatalf("User-Agent %q rejected by the server regex", ua)
	}
	if m[1] != Version {
		t.Fatalf("server would read version %q, want %q (build must stay out of the dotted group)", m[1], Version)
	}
}

func TestUserAgentVariants(t *testing.T) {
	saveV, saveB := Version, Build
	defer func() { Version, Build = saveV, saveB }()
	for _, tc := range []struct{ v, b string }{
		{"2.0.0", "0"}, {"1.2.3", "42"}, {"10.0.0", "999999"}, {"2.0", "1"},
	} {
		Version, Build = tc.v, tc.b
		m := serverUARe.FindStringSubmatch(UserAgent())
		if m == nil {
			t.Fatalf("User-Agent %q rejected by the server regex", UserAgent())
		}
		if m[1] != tc.v {
			t.Fatalf("version group %q, want %q", m[1], tc.v)
		}
	}
}

func TestVersionShape(t *testing.T) {
	if !regexp.MustCompile(`^[0-9]{1,6}(\.[0-9]{1,6}){2}$`).MatchString(Version) {
		t.Fatalf("Version %q is not major.minor.patch", Version)
	}
	if !regexp.MustCompile(`^[0-9]{1,6}$`).MatchString(Build) {
		t.Fatalf("Build %q is not a number", Build)
	}
}
