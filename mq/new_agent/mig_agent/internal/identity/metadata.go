package identity

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"
)

// Metadata is the part of OpenStack's meta_data.json the agent cares about.
//
//	{"uuid": "...", "hostname": "...", "name": "...",
//	 "meta": {"mig_token": "...", "mig_server": "http://10.0.0.5:8000",
//	          "mig_request": "req-8f3c12", "mig_seq": "1"}}
//
// The four mig_* keys are what tofu-prov plants (TOFU_PROV.md §3.1/§3.2); the
// agent never invents them.
type Metadata struct {
	// Source says where this came from, for the log ("metadata-service",
	// "config-drive:/mnt/config/...").
	Source string

	InstanceUUID string // "uuid": the cloud's id for this instance
	Hostname     string // "hostname"
	Name         string // "name"

	Token  string // meta.mig_token - a secret, never logged
	Server string // meta.mig_server
	// Report is meta.mig_report: the rest-api base url the provisioning
	// planted. **It is read for the restored-image case** - a recovery
	// replaces the root filesystem, so agent.conf on a restored disk carries
	// the *source* VM's addresses and the clone reports to an address that
	// does not exist on its network (measured 2026-10-15, migration 74).
	// Instance metadata belongs to the instance, not to the disk, so it is
	// the one address that survives the restore.
	Report  string // meta.mig_report
	Request string // meta.mig_request
	Seq     string // meta.mig_seq
}

// Found reports whether anything usable was read.
func (m *Metadata) Found() bool {
	return m != nil && (m.InstanceUUID != "" || m.Request != "" || m.Token != "")
}

// ErrNoMetadata means this source has nothing to say. It is not a failure:
// a hand-installed VM has no metadata service and no config drive.
var ErrNoMetadata = fmt.Errorf("no metadata available")

// Source is one place a Metadata can come from. Each acquisition step of plan
// §2.6 is one implementation, so a new cloud is a new Source and nothing else.
type Source interface {
	Name() string
	Fetch(ctx context.Context) (*Metadata, error)
}

// parseMetadata decodes meta_data.json. Unknown fields are ignored; "meta"
// values are strings in OpenStack but numbers are tolerated (mig_seq).
func parseMetadata(data []byte, source string) (*Metadata, error) {
	var doc struct {
		UUID     string                     `json:"uuid"`
		Hostname string                     `json:"hostname"`
		Name     string                     `json:"name"`
		Meta     map[string]json.RawMessage `json:"meta"`
	}
	if err := json.Unmarshal(data, &doc); err != nil {
		return nil, fmt.Errorf("%s: %w", source, err)
	}
	m := &Metadata{
		Source:       source,
		InstanceUUID: doc.UUID,
		Hostname:     doc.Hostname,
		Name:         doc.Name,
		Token:        metaString(doc.Meta, "mig_token"),
		Server:       metaString(doc.Meta, "mig_server"),
		Report:       metaString(doc.Meta, "mig_report"),
		Request:      metaString(doc.Meta, "mig_request"),
		Seq:          metaString(doc.Meta, "mig_seq"),
	}
	return m, nil
}

func metaString(meta map[string]json.RawMessage, key string) string {
	raw, ok := meta[key]
	if !ok {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err == nil {
		return s
	}
	var f float64
	if err := json.Unmarshal(raw, &f); err == nil {
		return strconv.FormatFloat(f, 'f', -1, 64)
	}
	return ""
}

// HTTPSource reads the metadata service (169.254.169.254).
//
// The timeout is deliberately tiny (plan: 2 s). On a VM without a metadata
// service the address is usually black-holed rather than refused, so a long
// timeout would stall every boot by that much before the next source is tried.
type HTTPSource struct {
	URL     string
	Timeout time.Duration
	Client  *http.Client
}

// NewHTTPSource builds a source with its own transport: no proxy (a link
// local address must never go through one) and no connection reuse.
func NewHTTPSource(url string, timeout time.Duration) *HTTPSource {
	if timeout <= 0 {
		timeout = 2 * time.Second
	}
	return &HTTPSource{
		URL:     url,
		Timeout: timeout,
		Client: &http.Client{
			Transport: &http.Transport{
				Proxy:                 nil,
				DialContext:           (&net.Dialer{Timeout: timeout}).DialContext,
				DisableKeepAlives:     true,
				ResponseHeaderTimeout: timeout,
			},
		},
	}
}

// Name implements Source.
func (s *HTTPSource) Name() string { return "metadata-service" }

// Fetch implements Source.
func (s *HTTPSource) Fetch(ctx context.Context) (*Metadata, error) {
	if s.URL == "" {
		return nil, ErrNoMetadata
	}
	ctx, cancel := context.WithTimeout(ctx, s.Timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.URL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	client := s.Client
	if client == nil {
		client = &http.Client{Timeout: s.Timeout}
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", s.Name(), err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
		_ = resp.Body.Close()
	}()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s: HTTP %d", s.Name(), resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", s.Name(), err)
	}
	return parseMetadata(data, s.Name())
}

// ConfigDriveSource reads meta_data.json from an already mounted config
// drive. The agent does not mount anything: mounting means running mount(8),
// and the agent never shells out (plan §1). cloud-init leaves the drive
// mounted, and the usual mount points are the configured candidates.
type ConfigDriveSource struct {
	Paths []string
}

// NewConfigDriveSource builds the source from the configured candidate paths.
func NewConfigDriveSource(paths []string) *ConfigDriveSource {
	return &ConfigDriveSource{Paths: paths}
}

// Name implements Source.
func (s *ConfigDriveSource) Name() string { return "config-drive" }

// Fetch implements Source. The first readable candidate wins.
func (s *ConfigDriveSource) Fetch(ctx context.Context) (*Metadata, error) {
	var lastErr error
	for _, p := range s.Paths {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		data, err := os.ReadFile(p)
		if err != nil {
			if !os.IsNotExist(err) {
				lastErr = err
			}
			continue
		}
		return parseMetadata(data, s.Name()+":"+p)
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, ErrNoMetadata
}

// FetchFirst tries the sources in order and returns the first one that has
// anything. Errors are collected, not fatal: "no metadata" is a normal state
// on a hand-installed VM.
func FetchFirst(ctx context.Context, sources []Source) (*Metadata, []error) {
	var errs []error
	for _, src := range sources {
		md, err := src.Fetch(ctx)
		if err != nil {
			if err != ErrNoMetadata {
				errs = append(errs, err)
			}
			continue
		}
		if md.Found() {
			return md, errs
		}
	}
	return nil, errs
}

// FirstMetadata returns the first source that has something to say, or nil.
//
// It exists for the **restored-image address recovery**: a recovery replaces
// the root filesystem, so `agent.conf` on the restored disk holds the source
// VM's `command_url`/`report_url` and the clone talks to addresses that do
// not exist on its network. Instance metadata belongs to the instance rather
// than to the disk, so `mig_server`/`mig_report` are the only copies that
// survive. The caller reads them **only** when the boot self-check says this
// disk is not the machine its state was written on - a hand-installed VM has
// no metadata at all, and a VM whose metadata is stale must stay fixable from
// agent.conf.
//
// A source that cannot answer is skipped, which is ordinary: ErrNoMetadata is
// "nothing here", not a failure.
func FirstMetadata(ctx context.Context, sources []Source) *Metadata {
	for _, src := range sources {
		md, err := src.Fetch(ctx)
		if err != nil || md == nil || !md.Found() {
			continue
		}
		return md
	}
	return nil
}
