package identity

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestParseMetadataReadsTheMigKeys(t *testing.T) {
	// mig_seq is a string in OpenStack, but a number must not break the boot.
	doc := `{"uuid": "inst-1", "hostname": "web-01", "name": "mig-vm",
	         "meta": {"mig_token": "t", "mig_server": "http://s:8000",
	                  "mig_report": "http://s:3000",
	                  "mig_request": "req-1", "mig_seq": 7, "unrelated": "x"}}`
	md, err := parseMetadata([]byte(doc), "test")
	if err != nil {
		t.Fatal(err)
	}
	if md.InstanceUUID != "inst-1" || md.Hostname != "web-01" || md.Token != "t" ||
		md.Request != "req-1" || md.Seq != "7" || md.Server != "http://s:8000" ||
		md.Report != "http://s:3000" {
		t.Fatalf("%+v", md)
	}
	if !md.Found() {
		t.Fatal("Found() must be true when there is an instance uuid")
	}
	empty, err := parseMetadata([]byte(`{"meta": {}}`), "test")
	if err != nil {
		t.Fatal(err)
	}
	if empty.Found() {
		t.Fatal("a document without any mig_* key is nothing to go on")
	}
}

func TestConfigDriveTakesTheFirstReadableCandidate(t *testing.T) {
	dir := t.TempDir()
	second := filepath.Join(dir, "second.json")
	if err := os.WriteFile(second, []byte(metaDoc("i", "h", "t", "req-second", "1")), 0o444); err != nil {
		t.Fatal(err)
	}
	src := NewConfigDriveSource([]string{filepath.Join(dir, "missing.json"), second})
	md, err := src.Fetch(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if md.Request != "req-second" {
		t.Fatalf("%+v", md)
	}
	if md.Source != "config-drive:"+second {
		t.Fatalf("source %q should name the file it came from", md.Source)
	}
	none := NewConfigDriveSource([]string{filepath.Join(dir, "missing.json")})
	if _, err := none.Fetch(context.Background()); err != ErrNoMetadata {
		t.Fatalf("a VM without a config drive must answer ErrNoMetadata, got %v", err)
	}
}

func TestFetchFirstSkipsFailuresAndKeepsThem(t *testing.T) {
	dir := t.TempDir()
	good := filepath.Join(dir, "good.json")
	if err := os.WriteFile(good, []byte(metaDoc("i", "h", "t", "req-good", "1")), 0o444); err != nil {
		t.Fatal(err)
	}
	md, errs := FetchFirst(context.Background(), []Source{
		NewHTTPSource("http://127.0.0.1:1/meta_data.json", 200*time.Millisecond),
		NewConfigDriveSource([]string{good}),
	})
	if md == nil || md.Request != "req-good" {
		t.Fatalf("metadata %+v", md)
	}
	if len(errs) != 1 {
		t.Fatalf("the failure of the first source should be reported for the log: %v", errs)
	}
}

func TestHTTPSourceRefusesANonOKAnswer(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(404)
	}))
	defer srv.Close()
	if _, err := NewHTTPSource(srv.URL, time.Second).Fetch(context.Background()); err == nil {
		t.Fatal("HTTP 404 from the metadata service is not metadata")
	}
}

// fetchStub is a Source that answers with whatever it was given.
type fetchStub struct {
	name string
	md   *Metadata
	err  error
}

func (f fetchStub) Name() string { return f.name }
func (f fetchStub) Fetch(context.Context) (*Metadata, error) {
	return f.md, f.err
}

// FirstMetadata is what the restored-image address recovery reads. A source
// that cannot answer must be stepped over rather than ending the search: a
// VM with no metadata service still has a config drive, and that order is
// plan §2.6.
func TestFirstMetadataStepsOverASourceThatCannotAnswer(t *testing.T) {
	want := &Metadata{InstanceUUID: "inst-9", Server: "http://mq:8000", Report: "http://api:3000"}
	got := FirstMetadata(context.Background(), []Source{
		fetchStub{name: "http", err: ErrNoMetadata},
		fetchStub{name: "empty", md: &Metadata{}}, // reachable but says nothing
		fetchStub{name: "config-drive", md: want},
	})
	if got == nil || got.Server != "http://mq:8000" || got.Report != "http://api:3000" {
		t.Fatalf("metadata %+v", got)
	}

	// Nothing anywhere is the hand-installed VM. It must come back nil, not
	// a zero Metadata that a caller would read as "the addresses are empty".
	if got := FirstMetadata(context.Background(), []Source{
		fetchStub{name: "http", err: ErrNoMetadata},
	}); got != nil {
		t.Fatalf("metadata %+v, want nil", got)
	}
	if got := FirstMetadata(context.Background(), nil); got != nil {
		t.Fatalf("metadata %+v, want nil", got)
	}
}
