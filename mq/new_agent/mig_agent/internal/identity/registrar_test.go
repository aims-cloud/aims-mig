package identity

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// The registration wire format is provisional (see registrar.go). These tests
// pin what the agent sends today, so that agreeing the real contract is a
// visible, one-file change rather than a silent drift.

func TestHTTPRegistrarSendsTheProvisionalDocument(t *testing.T) {
	var gotPath, gotUA, gotCT, gotAuth string
	var body map[string]interface{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath, gotUA, gotCT = r.URL.Path, r.Header.Get("User-Agent"), r.Header.Get("Content-Type")
		gotAuth = r.Header.Get("Authorization")
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		_ = json.Unmarshal(raw, &body)
		// **The real answer's shape**, as rest-api sends it
		// (`api/src/report/routes.ts:333-337`): vm_id, token, token_expires_at.
		// `report_url` rides along to pin the other half of this: an unknown
		// key must be ignored, not fail the parse. This stub used to answer
		// `{vm_id, report_url}` and the assertion below checked that
		// `report_url` was picked up - which passed, and read to anyone
		// looking as "the server sends a report_url". It does not, and
		// nothing ever applied it. See the comment on RegisterResult.
		_, _ = w.Write([]byte(`{"vm_id": "vm-0142", "token": "mvm_t0k", ` +
			`"token_expires_at": "2026-11-15T00:00:00Z", ` +
			`"report_url": "http://10.0.0.5:3000"}`))
	}))
	defer srv.Close()

	reg := NewHTTPRegistrar(srv.URL, "/report/v1/register", "mig-agent/2.0.0+b0")
	res, err := reg.Register(context.Background(), RegisterRequest{
		Token: "tok-1", Request: "req-8f3c12", Seq: "3", InstanceUUID: "inst-1",
		MachineUUID: "machine-1", Hostname: "web-01", AgentVersion: "2.0.0+b0",
		Reason: ReasonStartup, PreviousVMID: "vm-old", OS: "linux", Arch: "amd64",
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.VMID != "vm-0142" || res.Token != "mvm_t0k" ||
		res.TokenExpiresAt != "2026-11-15T00:00:00Z" {
		t.Fatalf("result %+v", res)
	}
	if gotPath != "/report/v1/register" {
		t.Fatalf("path %q", gotPath)
	}
	if gotUA != "mig-agent/2.0.0+b0" || gotCT != "application/json" {
		t.Fatalf("headers %q %q", gotUA, gotCT)
	}
	// The enrolment token goes in the Authorization header, never in the
	// body (REST_API_ENDPOINTS.md §3.3).
	if gotAuth != "Bearer tok-1" {
		t.Fatalf("Authorization %q", gotAuth)
	}
	if _, inBody := body["token"]; inBody {
		t.Fatalf("the token was put in the body: %v", body)
	}
	for k, want := range map[string]string{
		"request": "req-8f3c12", "seq": "3", "instance_uuid": "inst-1",
		"machine_uuid": "machine-1", "hostname": "web-01",
		"previous_vm_id": "vm-old", "reason": ReasonStartup, "os": "linux",
	} {
		if got, _ := body[k].(string); got != want {
			t.Fatalf("body[%q] = %q, want %q (whole body %v)", k, got, want, body)
		}
	}
}

func TestPathTemplateAndTokenHeader(t *testing.T) {
	var gotPath, gotToken string
	var body map[string]interface{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath, gotToken = r.URL.Path, r.Header.Get("X-MIG-Enrol")
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		_ = json.Unmarshal(raw, &body)
		_, _ = w.Write([]byte(`{"data": {"id": "vm-7"}}`))
	}))
	defer srv.Close()

	reg := NewHTTPRegistrar(srv.URL, "/requests/{request}/vms/{seq}/register", "ua")
	reg.TokenHeader = "X-MIG-Enrol"
	res, err := reg.Register(context.Background(), RegisterRequest{
		Token: "tok-2", Request: "req-1", Seq: "4",
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.VMID != "vm-7" {
		t.Fatalf("a nested answer was not understood: %+v", res)
	}
	if gotPath != "/requests/req-1/vms/4/register" {
		t.Fatalf("path %q", gotPath)
	}
	if gotToken != "tok-2" {
		t.Fatalf("token header %q", gotToken)
	}
	if _, ok := body["token"]; ok {
		t.Fatal("the token must not be in the body as well as the header")
	}
}

func TestRegisterAnswerShapes(t *testing.T) {
	for _, answer := range []string{
		`{"vm_id": "vm-1"}`, `{"id": "vm-1"}`, `{"vmid": "vm-1"}`,
		`{"vm": {"vm_id": "vm-1"}}`, `{"data": {"id": "vm-1"}}`, `{"result": {"vm_id": "vm-1"}}`,
	} {
		res, err := parseRegisterAnswer([]byte(answer))
		if err != nil || res.VMID != "vm-1" {
			t.Fatalf("%s -> %+v (%v)", answer, res, err)
		}
	}
	for _, answer := range []string{`{}`, `{"status": "ok"}`, `[]`, `not json`} {
		if _, err := parseRegisterAnswer([]byte(answer)); err == nil {
			t.Fatalf("%s should not yield a vm id", answer)
		}
	}
}

func TestRegistrarReportsTheServerError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(503)
		_, _ = w.Write([]byte(`{"reason": "database_unavailable"}`))
	}))
	defer srv.Close()
	reg := NewHTTPRegistrar(srv.URL, "/register", "ua")
	_, err := reg.Register(context.Background(), RegisterRequest{})
	if err == nil || !strings.Contains(err.Error(), "503") ||
		!strings.Contains(err.Error(), "database_unavailable") {
		t.Fatalf("error %v", err)
	}
}

func TestNoReportURLMeansNoRegistration(t *testing.T) {
	reg := NewHTTPRegistrar("", DefaultRegisterPathForTest, "ua")
	_, err := reg.Register(context.Background(), RegisterRequest{})
	if err != ErrNoRegistrar {
		t.Fatalf("error %v, want ErrNoRegistrar", err)
	}
}

// DefaultRegisterPathForTest keeps this package free of an import of config
// just to name a default.
const DefaultRegisterPathForTest = "/api/v1/agents/register"

// A 401 sends the agent back to /register with token_rejected: the identity
// is fine, only the credential was refused (agreed with rest-api 2026-09-21).
// mismatch and skipped are still sent, as empty arrays - "nothing differed"
// and "nothing was compared" are different answers.
func TestARejectedTokenRegistersWithItsOwnReason(t *testing.T) {
	var body map[string]interface{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		_ = json.Unmarshal(raw, &body)
		_, _ = w.Write([]byte(`{"vm_id": "vm-0142", "token": "tok-new"}`))
	}))
	defer srv.Close()
	reg := NewHTTPRegistrar(srv.URL, "/report/v1/register", "mig-agent/2.0.0+b0")
	res, err := reg.Register(context.Background(), RegisterRequest{
		Token: "tok-old", Reason: ReasonTokenRejected, PreviousVMID: "vm-0142",
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.Token != "tok-new" {
		t.Fatalf("the new token was not read out of the answer: %+v", res)
	}
	if body["reason"] != ReasonTokenRejected {
		t.Fatalf("reason %v", body["reason"])
	}
	for _, key := range []string{"mismatch", "skipped"} {
		arr, ok := body[key].([]interface{})
		if !ok || len(arr) != 0 {
			t.Fatalf("%s = %v, want an empty array", key, body[key])
		}
	}
}

// A hand-installed VM has no provisioning request and may have no readable
// machine-id. Sending "" for those is not the same as leaving them out:
// rest-api checks the format of every field it receives, and answered
// 400 invalid_field to the empty "request" in the first real interop test
// (2026-09-21).
func TestUnknownFactsAreLeftOutRatherThanSentEmpty(t *testing.T) {
	var body map[string]interface{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		_ = json.Unmarshal(raw, &body)
		_, _ = w.Write([]byte(`{"vm_id": "vm-0142"}`))
	}))
	defer srv.Close()
	reg := NewHTTPRegistrar(srv.URL, "/report/v1/register", "mig-agent/2.0.0+b0")
	_, err := reg.Register(context.Background(), RegisterRequest{
		Reason: ReasonNoVMID, Hostname: "web-01", OS: "linux", Arch: "amd64",
		AgentVersion: "2.0.0+b0", // no request, no seq, no uuids
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"request", "seq", "instance_uuid", "machine_uuid", "product_uuid"} {
		if _, present := body[key]; present {
			t.Fatalf("%q was sent although the agent does not know it: %v", key, body[key])
		}
	}
	// What is known is still sent.
	if body["hostname"] != "web-01" || body["reason"] != ReasonNoVMID || body["os"] != "linux" {
		t.Fatalf("body %v", body)
	}
}
