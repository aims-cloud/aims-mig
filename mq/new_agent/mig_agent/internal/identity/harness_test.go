package identity

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"mig-agent/internal/fileutil"
	"mig-agent/internal/state"
)

// vm is a throw-away /opt/mig/agent plus the files the identity check reads
// from the machine: /etc/machine-id, the DMI UUID and the hostname.
type vm struct {
	t      *testing.T
	root   string
	layout state.Layout

	machineIDPath   string
	productUUIDPath string
	hostname        string

	logMu sync.Mutex
	log   []string
}

func newVM(t *testing.T) *vm {
	t.Helper()
	root := t.TempDir()
	v := &vm{t: t, root: root, layout: state.NewLayout(root), hostname: "web-01"}
	if err := v.layout.Ensure(); err != nil {
		t.Fatal(err)
	}
	v.machineIDPath = filepath.Join(root, "machine-id")
	v.productUUIDPath = filepath.Join(root, "product_uuid")
	v.setMachineID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	v.setProductUUID("12345678-1234-1234-1234-123456789abc")
	return v
}

func (v *vm) setMachineID(id string) {
	v.t.Helper()
	if err := os.WriteFile(v.machineIDPath, []byte(id+"\n"), 0o444); err != nil {
		v.t.Fatal(err)
	}
}

func (v *vm) setProductUUID(id string) {
	v.t.Helper()
	if err := os.WriteFile(v.productUUIDPath, []byte(id+"\n"), 0o400); err != nil {
		v.t.Fatal(err)
	}
}

// hideProductUUID is the normal case on a modern kernel: the DMI file exists
// but the agent cannot read it, or it is not there at all.
func (v *vm) hideProductUUID() {
	v.t.Helper()
	if err := os.Remove(v.productUUIDPath); err != nil && !os.IsNotExist(err) {
		v.t.Fatal(err)
	}
}

func (v *vm) prober() *Prober {
	p := NewProber(v.machineIDPath, v.productUUIDPath)
	p.MachineIDFallback = ""
	p.Hostname = func() (string, error) { return v.hostname, nil }
	return p
}

func (v *vm) logf(format string, args ...interface{}) {
	v.logMu.Lock()
	defer v.logMu.Unlock()
	line := fmt.Sprintf(format, args...)
	v.log = append(v.log, line)
	v.t.Log("identity-log: " + line)
}

func (v *vm) logText() string {
	v.logMu.Lock()
	defer v.logMu.Unlock()
	return strings.Join(v.log, "\n")
}

// manager builds the manager under test. Every part is replaceable, which is
// the point of the V4 design.
func (v *vm) manager(opts Options) *Manager {
	if opts.Layout.Root == "" {
		opts.Layout = v.layout
	}
	if opts.Prober == nil {
		opts.Prober = v.prober()
	}
	if opts.Log == nil {
		opts.Log = v.logf
	}
	if opts.TokenFile == "" {
		opts.TokenFile = filepath.Join(v.layout.StateDir(), "token")
	}
	opts.AgentVersion = "2.0.0+b0"
	return NewManager(opts)
}

func (v *vm) writeVMID(id string) {
	v.t.Helper()
	if err := state.WriteVMID(v.layout.VMFile(), id); err != nil {
		v.t.Fatal(err)
	}
}

func (v *vm) writeIdentity(s Stored) {
	v.t.Helper()
	if err := fileutil.WriteJSON(v.layout.IdentityFile(), s, fileutil.FileMode); err != nil {
		v.t.Fatal(err)
	}
}

func (v *vm) readIdentityFile() Stored {
	v.t.Helper()
	data, err := os.ReadFile(v.layout.IdentityFile())
	if err != nil {
		v.t.Fatal(err)
	}
	var s Stored
	if err := json.Unmarshal(data, &s); err != nil {
		v.t.Fatal(err)
	}
	return s
}

func (v *vm) readVMID() string {
	v.t.Helper()
	id, err := state.ReadVMID(v.layout.VMFile())
	if err != nil {
		if os.IsNotExist(err) {
			return ""
		}
		v.t.Fatal(err)
	}
	return id
}

func (v *vm) orphanDirs() []string {
	v.t.Helper()
	entries, err := os.ReadDir(v.root)
	if err != nil {
		v.t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), "state.orphan.") {
			out = append(out, filepath.Join(v.root, e.Name()))
		}
	}
	return out
}

// metadataServer stands in for 169.254.169.254.
func metadataServer(t *testing.T, doc string, delay time.Duration) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if delay > 0 {
			select {
			case <-time.After(delay):
			case <-r.Context().Done():
				return
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(doc))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func metaDoc(uuid, hostname, token, request, seq string) string {
	return fmt.Sprintf(`{"uuid": %q, "hostname": %q, "name": "mig-vm",
	  "meta": {"mig_token": %q, "mig_server": "http://10.0.0.5:8000",
	           "mig_request": %q, "mig_seq": %q}}`, uuid, hostname, token, request, seq)
}

// fakeRegistrar records what the agent asked for and answers with an id.
type fakeRegistrar struct {
	mu       sync.Mutex
	calls    []RegisterRequest
	vmIDs    []string
	err      error
	nextCall int
	// token is what rest-api issues for this VM, when the test wants one.
	token string
}

func (f *fakeRegistrar) Register(ctx context.Context, req RegisterRequest) (RegisterResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, req)
	if f.err != nil {
		return RegisterResult{}, f.err
	}
	id := "vm-0142"
	if f.nextCall < len(f.vmIDs) {
		id = f.vmIDs[f.nextCall]
	} else if len(f.vmIDs) > 0 {
		id = f.vmIDs[len(f.vmIDs)-1]
	}
	f.nextCall++
	return RegisterResult{VMID: id, Token: f.token}, nil
}

func (f *fakeRegistrar) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

func (f *fakeRegistrar) last() RegisterRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.calls) == 0 {
		return RegisterRequest{}
	}
	return f.calls[len(f.calls)-1]
}
