// Registration with rest-api.
//
// ==========================================================================
//
//	THIS FILE IS THE ONLY PLACE THAT KNOWS THE REGISTRATION WIRE FORMAT.
//
// ==========================================================================
//
// The contract was agreed with rest-api on 2026-09-21:
//
//	POST <report_url>/report/v1/register
//	Authorization: Bearer <one-time mig_token>
//	{"reason": "...", "mismatch": [...], "skipped": [...], "previous_vm_id": ...}
//	-> {"vm_id": "...", "token": "...", "token_expires_at": "...", "report_url"?}
//
// The answer's token is the VM's long-lived one: every later report carries
// it, and a 401 sends the agent back here. The one-time token is never put in
// the body - only in the Authorization header.
//
// Everything about the wire format still lives in this one file (plan §2,
// "설정 + 어댑터 1개"), so a change costs one file.
//
// What is NOT provisional, because the plan settled it (D-F): the vm_id comes
// from the registration answer. The agent never invents one.
package identity

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"runtime"
	"strings"
	"time"
)

// RegisterRequest is everything the agent knows about itself when it asks for
// a vm_id. Every field is optional on the wire; a field rest-api does not
// want costs one line to drop.
type RegisterRequest struct {
	// Token is the enrolment token (metadata mig_token or state/token).
	// It is a secret: it is sent, never logged.
	Token string
	// Request and Seq identify the provisioning request that created this VM
	// (metadata mig_request / mig_seq). They are how rest-api can recognise
	// the VM it asked tofu-prov to build.
	Request string
	Seq     string

	InstanceUUID string // cloud instance uuid, from the metadata
	MachineUUID  string // /etc/machine-id
	ProductUUID  string // DMI UUID ("" when unreadable)
	Hostname     string
	OS           string
	Arch         string
	AgentVersion string

	// Reason is one of ReasonStartup, ReasonIdentityMismatch,
	// ReasonVMIDMismatch, ReasonNoVMID - why the agent is asking. rest-api
	// keys its restored-VM detection on it: reason=no_vm_id is the normal
	// path for a restored disk whose state the agent wiped, while
	// identity_mismatch means that first defence did not run (§3.3).
	Reason string
	// PreviousVMID is the id being abandoned, when there was one.
	PreviousVMID string
	// Mismatch is what the boot-time self-check found different, and Skipped
	// what it could not read at all. CentOS 6 has no /etc/machine-id, so
	// machine_uuid is permanently skipped there - rest-api treats a skipped
	// field as "not a mismatch", never as evidence.
	Mismatch []Mismatch
	Skipped  []string
}

// RegisterResult is what the agent needs out of the answer.
type RegisterResult struct {
	VMID string
	// Token is the VM's long-lived token, issued by this registration. It
	// replaces the one-time enrolment token in state/token.
	Token string
	// TokenExpiresAt is informational; the agent does not pre-empt an expiry,
	// it reacts to the 401.
	TokenExpiresAt string
	// **There is deliberately no ReportURL here.** Removed 2026-10-16.
	//
	// This struct used to carry one, with a comment saying it "lets rest-api
	// move the reporting endpoint without touching agent.conf". **That
	// capability never existed, and it was broken in two independent
	// places**: rest-api's registration answer returns only
	// `{vm_id, token, token_expires_at}` (`api/src/report/routes.ts:333-337`,
	// confirmed by that session), and nothing here ever applied the value -
	// it was parsed and dropped. Fixing either half alone would have left
	// the feature missing while making the fixer believe it was done.
	//
	// **Four things pointed at it and none of them was the feature**: this
	// comment, rest-api's contract line (which listed
	// `report_url`(optional) in the response), the parse below, and
	// a **passing test** asserting the parse. The test was correct about
	// what it checked - the parser worked - but a green test reads as "the
	// server sends this". The root session spent time looking for the
	// feature because of this stack.
	//
	// **Do not add it back on its own.** The address that actually goes
	// wrong goes wrong during a *recovery*: the restored disk carries the
	// source VM's agent.conf, so the clone reports to the source's address
	// and **cannot reach the server to be redirected in the first place**
	// (measured 2026-10-15, migration 74: `--report-url
	// http://127.0.0.1:13000` was restored onto the target). A server-sent
	// redirect cannot fix that. The fix is the agent re-reading
	// `meta.mig_report` from instance metadata, which survives the restore.
	// If rest-api ever does start sending `report_url` for some other
	// reason, add the field **and the code that applies it** in one change.
	// Raw is the whole answer, kept for the log and for later fields.
	Raw json.RawMessage
}

// Registrar turns "I am this machine" into a vm_id.
//
// Implementations must be safe to call from the poll loop: bounded time, no
// retries that outlive the context.
type Registrar interface {
	Register(ctx context.Context, req RegisterRequest) (RegisterResult, error)
}

// ErrNoRegistrar means registration is not configured (no report_url).
var ErrNoRegistrar = fmt.Errorf("registration is not configured: set report_url in agent.conf")

// DefaultRegisterTimeout bounds one registration attempt.
const DefaultRegisterTimeout = 20 * time.Second

// HTTPRegistrar POSTs to <BaseURL><Path>.
//
// Path is a template so that a path-parameter style API ("/requests/{request}/
// vms/{seq}/register") needs no code change:
//
//	{request} {seq} {hostname} {instance_uuid} {machine_uuid}
//
// are substituted, URL-escaping is the caller's business (these values are
// already constrained to [A-Za-z0-9._-] by TOFU_PROV.md §3.1).
type HTTPRegistrar struct {
	BaseURL string
	Path    string
	Client  *http.Client
	Timeout time.Duration

	// TokenHeader carries the one-time enrolment token. rest-api wants
	// "Authorization: Bearer <token>" (§3.3), which is the default; setting
	// it to another header name sends the bare token there instead.
	TokenHeader string
	// UserAgent is sent so rest-api logs show which agent registered.
	UserAgent string
}

// NewHTTPRegistrar builds the default registrar. base is report_url; an empty
// base yields a registrar that always answers ErrNoRegistrar, which keeps the
// caller free of nil checks.
func NewHTTPRegistrar(base, path, userAgent string) *HTTPRegistrar {
	return &HTTPRegistrar{
		BaseURL:     strings.TrimRight(base, "/"),
		Path:        path,
		UserAgent:   userAgent,
		Timeout:     DefaultRegisterTimeout,
		TokenHeader: "Authorization",
		// A redirect would hand the enrolment token to another host.
		Client: &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}},
	}
}

// URL is the endpoint one request would go to (also used in log lines).
func (r *HTTPRegistrar) URL(req RegisterRequest) string {
	path := r.Path
	for from, to := range map[string]string{
		"{request}":       req.Request,
		"{seq}":           req.Seq,
		"{hostname}":      req.Hostname,
		"{instance_uuid}": req.InstanceUUID,
		"{machine_uuid}":  req.MachineUUID,
	} {
		path = strings.ReplaceAll(path, from, to)
	}
	if path != "" && !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return r.BaseURL + path
}

// body is the request document of REST_API_ENDPOINTS.md §3.3.
func (r *HTTPRegistrar) body(req RegisterRequest) ([]byte, error) {
	doc := map[string]interface{}{
		"schema":        "mig.agent.register.v1",
		"os":            req.OS,
		"arch":          req.Arch,
		"agent_version": req.AgentVersion,
		"reason":        req.Reason,
	}
	// Only facts we actually have. A hand-installed VM has no provisioning
	// request and may have no readable machine-id, and sending "" for those
	// is not the same statement as leaving them out - rest-api validates the
	// format of what it receives, so an empty string is a malformed value
	// rather than a missing one (2026-09-21, real interop test: it answered
	// 400 invalid_field "request 형식이 맞지 않는다").
	for key, value := range map[string]string{
		"request":       req.Request,
		"seq":           req.Seq,
		"instance_uuid": req.InstanceUUID,
		"machine_uuid":  req.MachineUUID,
		"hostname":      req.Hostname,
		"product_uuid":  req.ProductUUID,
	} {
		if value != "" {
			doc[key] = value
		}
	}
	if req.PreviousVMID != "" {
		doc["previous_vm_id"] = req.PreviousVMID
	}
	// Always arrays, never absent and never null: "no mismatch" and "not
	// compared" are different answers, and rest-api reads both.
	mismatch := req.Mismatch
	if mismatch == nil {
		mismatch = []Mismatch{}
	}
	skipped := req.Skipped
	if skipped == nil {
		skipped = []string{}
	}
	doc["mismatch"] = mismatch
	doc["skipped"] = skipped
	if req.Token != "" && r.TokenHeader == "" {
		// Only when an operator pointed TokenHeader at nothing: rest-api
		// reads the token from the Authorization header, not the body.
		doc["token"] = req.Token
	}
	return json.Marshal(doc)
}

// Register implements Registrar.
func (r *HTTPRegistrar) Register(ctx context.Context, req RegisterRequest) (RegisterResult, error) {
	if r.BaseURL == "" {
		return RegisterResult{}, ErrNoRegistrar
	}
	body, err := r.body(req)
	if err != nil {
		return RegisterResult{}, err
	}
	timeout := r.Timeout
	if timeout <= 0 {
		timeout = DefaultRegisterTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	url := r.URL(req)
	hreq, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return RegisterResult{}, err
	}
	hreq.Header.Set("Content-Type", "application/json")
	hreq.Header.Set("Accept", "application/json")
	if r.UserAgent != "" {
		hreq.Header.Set("User-Agent", r.UserAgent)
	}
	if r.TokenHeader != "" && req.Token != "" {
		value := req.Token
		if strings.EqualFold(r.TokenHeader, "Authorization") {
			value = "Bearer " + req.Token
		}
		hreq.Header.Set(r.TokenHeader, value)
	}
	client := r.Client
	if client == nil {
		client = &http.Client{}
	}
	resp, err := client.Do(hreq)
	if err != nil {
		return RegisterResult{}, fmt.Errorf("register %s: %w", url, err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
		_ = resp.Body.Close()
	}()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return RegisterResult{}, fmt.Errorf("register %s: %w", url, err)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return RegisterResult{}, fmt.Errorf("register %s: HTTP %d: %s", url, resp.StatusCode, snippet(raw))
	}
	res, err := parseRegisterAnswer(raw)
	if err != nil {
		return RegisterResult{}, fmt.Errorf("register %s: %w", url, err)
	}
	return res, nil
}

// parseRegisterAnswer accepts the shapes rest-api might plausibly return:
//
//	{"vm_id": "vm-0142"}            {"id": "vm-0142"}
//	{"vm": {"vm_id": "vm-0142"}}    {"data": {"vm_id": "vm-0142"}}
//
// Being generous here costs nothing and means an early rest-api draft does
// not stop the agent from working.
func parseRegisterAnswer(raw []byte) (RegisterResult, error) {
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return RegisterResult{}, fmt.Errorf("answer is not a JSON object: %s", snippet(raw))
	}
	out := RegisterResult{Raw: append(json.RawMessage(nil), raw...)}
	out.VMID = pickString(doc, "vm_id", "vmid", "id")
	out.Token = pickString(doc, "token", "agent_token")
	out.TokenExpiresAt = pickString(doc, "token_expires_at", "expires_at")
	if out.VMID == "" {
		for _, nest := range []string{"vm", "data", "result", "agent"} {
			inner, ok := doc[nest]
			if !ok {
				continue
			}
			var sub map[string]json.RawMessage
			if err := json.Unmarshal(inner, &sub); err != nil {
				continue
			}
			if id := pickString(sub, "vm_id", "vmid", "id"); id != "" {
				out.VMID = id
				if out.Token == "" {
					out.Token = pickString(sub, "token", "agent_token")
					out.TokenExpiresAt = pickString(sub, "token_expires_at", "expires_at")
				}
				break
			}
		}
	}
	if out.VMID == "" {
		return out, fmt.Errorf("answer carries no vm_id: %s", snippet(raw))
	}
	return out, nil
}

func pickString(doc map[string]json.RawMessage, keys ...string) string {
	for _, k := range keys {
		raw, ok := doc[k]
		if !ok {
			continue
		}
		var s string
		if err := json.Unmarshal(raw, &s); err == nil && s != "" {
			return s
		}
	}
	return ""
}

func snippet(b []byte) string {
	s := strings.TrimSpace(string(b))
	if len(s) > 200 {
		return s[:200] + "..."
	}
	return s
}

// HostInfo fills the fields that only the running process knows.
func HostInfo(req *RegisterRequest) {
	req.OS = runtime.GOOS
	req.Arch = runtime.GOARCH
}
