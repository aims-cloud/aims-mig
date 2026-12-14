package report

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"mig-agent/internal/version"
)

// captured is one request as the fake rest-api saw it.
type captured struct {
	Path   string
	Header http.Header
	Body   map[string]interface{}
}

// fakeRestAPI is the stand-in for the service that does not exist yet
// (plan §7, increment V6: "가짜 수신기로 진행").
type fakeRestAPI struct {
	*httptest.Server
	status func(n int) int

	mu   chan struct{}
	got  []captured
	next int
}

func newFakeRestAPI(t *testing.T, status func(n int) int) *fakeRestAPI {
	t.Helper()
	f := &fakeRestAPI{status: status, mu: make(chan struct{}, 1)}
	f.mu <- struct{}{}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		var doc map[string]interface{}
		_ = json.Unmarshal(body, &doc)
		<-f.mu
		f.next++
		n := f.next
		code := 200
		if f.status != nil {
			code = f.status(n)
		}
		if code < 400 {
			f.got = append(f.got, captured{Path: r.URL.Path, Header: r.Header.Clone(), Body: doc})
		}
		f.mu <- struct{}{}
		w.WriteHeader(code)
		_, _ = w.Write([]byte(`{}`))
	}))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeRestAPI) received() []captured {
	<-f.mu
	defer func() { f.mu <- struct{}{} }()
	return append([]captured(nil), f.got...)
}

func TestTheEventGoesOutWithTheHeadersRestAPIWillMatchOn(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	s := NewHTTPSender(api.URL, DefaultPath, version.UserAgent(), 0)
	e := Started("vm-0142", Command{CommandID: 7, Seq: 3, Kind: "migrate.start", Request: "req-1"},
		time.Date(2026, 9, 21, 10, 0, 0, 0, time.UTC))
	if err := s.Send(context.Background(), e); err != nil {
		t.Fatal(err)
	}
	got := api.received()
	if len(got) != 1 {
		t.Fatalf("%d requests", len(got))
	}
	if got[0].Path != "/report/v1/jobs/7/events" {
		t.Fatalf("path %q - {command_id} was not substituted", got[0].Path)
	}
	h := got[0].Header
	if h.Get(VMIDHeader) != "vm-0142" || h.Get(ProtocolHeader) != version.Protocol {
		t.Fatalf("headers %v", h)
	}
	if h.Get(IdempotencyHeader) != NewKey("vm-0142", 7, TypeStarted, "") {
		t.Fatalf("idempotency key %q", h.Get(IdempotencyHeader))
	}
	if !strings.HasPrefix(h.Get("User-Agent"), version.Product+"/") {
		t.Fatalf("user agent %q", h.Get("User-Agent"))
	}
	body := got[0].Body
	if body["event"] != TypeStarted || body["kind"] != "migrate.start" || body["request"] != "req-1" {
		t.Fatalf("body %v", body)
	}
	if body["command_id"].(float64) != 7 || body["seq"].(float64) != 3 {
		t.Fatalf("body %v", body)
	}
}

func TestAPathTemplateNeedsNoCodeChange(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	s := NewHTTPSender(api.URL, "/requests/{request}/vms/{vm_id}/commands/{command_id}/{type}", "", 0)
	e := Done("vm-0007", Command{CommandID: 42, Request: "req-9"}, time.Now())
	if err := s.Send(context.Background(), e); err != nil {
		t.Fatal(err)
	}
	if got := api.received()[0].Path; got != "/requests/req-9/vms/vm-0007/commands/42/complete" {
		t.Fatalf("path %q", got)
	}
}

func TestTheProgramsResultDocumentIsPassedThroughUntouched(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	s := NewHTTPSender(api.URL, DefaultPath, "", 0)
	e := Done("vm-0142", Command{CommandID: 1}, time.Now())
	e.Result = json.RawMessage(`{"status": "ok", "vendor_field": [1, 2]}`)
	if err := s.Send(context.Background(), e); err != nil {
		t.Fatal(err)
	}
	res, ok := api.received()[0].Body["result"].(map[string]interface{})
	if !ok || res["status"] != "ok" {
		t.Fatalf("result %v", api.received()[0].Body["result"])
	}
	if arr, ok := res["vendor_field"].([]interface{}); !ok || len(arr) != 2 {
		t.Fatalf("the agent must not rewrite the program's own document: %v", res)
	}
}

func TestARefusalIsPermanentAndAHiccupIsNot(t *testing.T) {
	cases := []struct {
		status    int
		permanent bool
	}{
		{400, true}, {404, true}, {409, true}, {422, true},
		{408, false}, {429, false}, {500, false}, {503, false},
	}
	for _, c := range cases {
		code := c.status
		api := newFakeRestAPI(t, func(int) int { return code })
		s := NewHTTPSender(api.URL, DefaultPath, "", 0)
		err := s.Send(context.Background(), Started("vm-0142", Command{CommandID: 1}, time.Now()))
		if err == nil {
			t.Fatalf("HTTP %d was accepted", code)
		}
		if Permanent(err) != c.permanent {
			t.Fatalf("HTTP %d: permanent=%v, expected %v (%v)", code, Permanent(err), c.permanent, err)
		}
	}
}

func TestATransportErrorIsAlwaysRetryable(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	url := api.URL
	api.Close() // nothing listens any more
	s := NewHTTPSender(url, DefaultPath, "", time.Second)
	err := s.Send(context.Background(), Started("vm-0142", Command{CommandID: 1}, time.Now()))
	if err == nil {
		t.Fatal("a closed rest-api was reported as success")
	}
	if Permanent(err) {
		t.Fatalf("a connection refused must be retried, not dropped: %v", err)
	}
}

func TestWithoutAReportURLNothingIsSent(t *testing.T) {
	s := NewHTTPSender("", DefaultPath, "", 0)
	if s.Configured() {
		t.Fatal("an empty report_url must not count as configured")
	}
	err := s.Send(context.Background(), Started("vm-0142", Command{CommandID: 1}, time.Now()))
	if !Permanent(err) || err != ErrNoSender {
		t.Fatalf("err %v", err)
	}
}

func TestTheVMsTokenIsSentAndARotationIsStored(t *testing.T) {
	var gotAuth string
	rotated := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		w.Header().Set(RotateHeader, "tok-new")
		w.WriteHeader(http.StatusAccepted)
	}))
	defer srv.Close()
	s := NewHTTPSender(srv.URL, DefaultPath, "", 0)
	s.Token = func() string { return "tok-old" }
	s.OnRotate = func(tok string) { rotated = tok }
	if err := s.Send(context.Background(), Done("vm-0142", Command{CommandID: 1}, time.Now())); err != nil {
		t.Fatal(err)
	}
	if gotAuth != "Bearer tok-old" {
		t.Fatalf("Authorization %q", gotAuth)
	}
	if rotated != "tok-new" {
		t.Fatalf("the rotated token was not handed over: %q", rotated)
	}
}

func TestA401IsTheCueToRegisterAgainNotToDropTheReport(t *testing.T) {
	api := newFakeRestAPI(t, func(int) int { return 401 })
	s := NewHTTPSender(api.URL, DefaultPath, "", 0)
	err := s.Send(context.Background(), Done("vm-0142", Command{CommandID: 1}, time.Now()))
	if !Unauthorized(err) {
		t.Fatalf("401 was not recognised: %v", err)
	}
	if Permanent(err) {
		t.Fatalf("a 401 must not drop the report: %v", err)
	}
}

func TestARedirectIsNeverFollowed(t *testing.T) {
	// Following one would hand the VM's bearer token to whatever host the
	// Location names (REST_API_ENDPOINTS.md §3.3: "3xx 는 따라가지 않는다").
	var elsewhere int
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		elsewhere++
		w.WriteHeader(200)
	}))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/report/v1/jobs/1/events", http.StatusTemporaryRedirect)
	}))
	defer srv.Close()
	s := NewHTTPSender(srv.URL, DefaultPath, "", 0)
	s.Token = func() string { return "tok-secret" }
	err := s.Send(context.Background(), Done("vm-0142", Command{CommandID: 1}, time.Now()))
	if err == nil {
		t.Fatal("the redirect was treated as success")
	}
	if elsewhere != 0 {
		t.Fatalf("the token was sent to the redirect target %d time(s)", elsewhere)
	}
	if !Permanent(err) {
		t.Fatalf("a redirect is a misconfiguration, not a hiccup: %v", err)
	}
}

func TestProgressGoesOutAsOneBatch(t *testing.T) {
	api := newFakeRestAPI(t, nil)
	s := NewHTTPSender(api.URL, DefaultPath, "", 0)
	at := time.Date(2026, 9, 21, 10, 0, 0, 0, time.UTC)
	batch := []Event{
		Progress("vm-0142", Command{CommandID: 1, Request: "req-1"}, 10, "Imaging", "", nil, at),
		Progress("vm-0142", Command{CommandID: 2}, 55, "Converting", "half", nil, at),
	}
	if err := s.SendProgress(context.Background(), batch); err != nil {
		t.Fatal(err)
	}
	got := api.received()
	if len(got) != 1 {
		t.Fatalf("%d requests, expected one batch", len(got))
	}
	if got[0].Path != DefaultProgressPath {
		t.Fatalf("path %q - progress has no command id in the path", got[0].Path)
	}
	items, ok := got[0].Body["items"].([]interface{})
	if !ok || len(items) != 2 {
		t.Fatalf("body %v", got[0].Body)
	}
	first := items[0].(map[string]interface{})
	if first["command_id"].(float64) != 1 || first["percent"].(float64) != 10 ||
		first["phase"] != "Imaging" || first["request"] != "req-1" {
		t.Fatalf("item %v", first)
	}
	if first["idempotency_key"] == "" || first["at"] != "2026-09-21T10:00:00Z" {
		t.Fatalf("item %v", first)
	}
}

// The wire vocabulary is rest-api's, and it is checked here because nothing
// else would catch a rename: a name rest-api does not know comes back as 422,
// which is permanent, which means the report is dropped and the migration
// silently loses its "it started" (found in the first real connection test,
// 2026-09-21).
func TestTheEventNamesAreTheOnesRestAPIAccepts(t *testing.T) {
	for _, c := range []struct{ got, want string }{
		{TypeStarted, "start"},
		{TypeProgress, "progress"},
		{TypeDone, "complete"},
		{TypeFailed, "fail"},
		{TypeInterrupted, "interrupt"},
		{TypeReady, "ready"},
	} {
		if c.got != c.want {
			t.Fatalf("event name %q, rest-api accepts %q (REST_API_ENDPOINTS.md §3.3)", c.got, c.want)
		}
	}
	api := newFakeRestAPI(t, nil)
	s := NewHTTPSender(api.URL, DefaultPath, "", 0)
	if err := s.Send(context.Background(), Started("vm-0142", Command{CommandID: 1}, time.Now())); err != nil {
		t.Fatal(err)
	}
	if got := api.received()[0].Body["event"]; got != "start" {
		t.Fatalf("the body carried %v", got)
	}
}

// The source-read item is a contract with rest-api (agreed 2026-10-16): the
// byte count rides as a **top-level field**, and the item carries nothing
// else that could disturb a column it knows nothing about.
//
// Each absence below is load-bearing:
//   - no `percent`: `percent: 0` beside a climbing percentage is the
//     2026-10-02 defect. The receiver's COALESCE keeps the old value only
//     while the field is absent.
//   - no `phase`/`message`: this item is not the job's current state.
//   - no `raw`: rest-api builds its history from raw, and this is not a line
//     the program printed. No raw means no history row, which is agreed - the
//     viewer computes speed from two reads of the command row.
//   - `stream` exactly "stdout": `routes.ts` maps anything that is not
//     "stderr" to "stdout", so a hopeful "agent" would be accepted while
//     losing its origin, and nobody would notice.
func TestTheSourceReadItemCarriesBytesAndNothingElse(t *testing.T) {
	at := time.Date(2026, 10, 16, 3, 0, 0, 0, time.UTC)
	e := SourceRead("vm-0142", Command{CommandID: 193, Seq: 31, Kind: "backup.start",
		Request: "req-77"}, 10_520_375_296, at)

	item := progressItem(e)

	if item["source_read_bytes"] != int64(10_520_375_296) {
		t.Fatalf("source_read_bytes %v (%T)", item["source_read_bytes"], item["source_read_bytes"])
	}
	if item["stream"] != "stdout" {
		t.Fatalf("stream %v - the receiver only knows stdout and stderr", item["stream"])
	}
	for _, absent := range []string{"percent", "phase", "message", "raw", "keepalive"} {
		if v, ok := item[absent]; ok {
			t.Fatalf("item carries %q = %v; it must be absent", absent, v)
		}
	}
	if item["command_id"] != int64(193) || item["at"] != "2026-10-16T03:00:00Z" {
		t.Fatalf("item %v", item)
	}
}

// A non-empty Stream is what keeps an item out of lastSent, and lastSent is
// what the keepalive is built from. If a source-read item became the
// remembered value, the keepalive would rebroadcast a byte count as the
// command's current state - and rest-api deliberately does not trust values
// arriving on a keepalive, so the number would be ignored anyway.
func TestASourceReadIsNeverTheRememberedValue(t *testing.T) {
	e := SourceRead("vm-0142", Command{CommandID: 1}, 5, time.Now())
	if e.Stream == "" {
		t.Fatal("an empty Stream would let this become lastSent and feed the keepalive")
	}
	if e.Durable() {
		t.Fatal("a byte count is not a durable event; it must not enter the outbox")
	}
}
