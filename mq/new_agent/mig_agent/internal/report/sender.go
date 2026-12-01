// The wire format of a report.
//
// ==========================================================================
//
//	THIS FILE IS THE ONLY PLACE THAT KNOWS WHAT A REPORT LOOKS LIKE ON THE WIRE.
//
// ==========================================================================
//
// rest-api has not fixed the reporting contract (AGENT_HTTP_CONTRACT.md §5
// lists 등록·보고 as "rest-api 담당"; plan §9 risk 6). So the path is a
// configuration key, the document is built in one function, and the headers
// are fields. When the contract is agreed, change this file and nothing else.
//
// Agreed with rest-api on 2026-09-21, which is the reference this file
// follows:
//
//	POST <report_url>/report/v1/jobs/{command_id}/events   one event, at once
//	POST <report_url>/report/v1/jobs/progress              a batch of items
//	POST <report_url>/report/v1/ready                      back after a reboot
//	Authorization: Bearer <the VM's long-lived token>
//	X-MIG-Protocol: 1
//	X-MIG-VM-ID: <vm id>
//	User-Agent: mig-agent/<ver>+b<build>
//	{"schema": "mig.agent.event.v1", "idempotency_key": "...", "event": "...", ...}
//
// What the two sides agreed on, and why it is in the code this way:
//
//   - **idempotency_key is the unique key**, whole. rest-api does not derive
//     one from (vm_id, command_id, event), because progress arrives dozens of
//     times per command and would collapse into its first report.
//   - **202 means accepted, including a duplicate.** 401 means the token is
//     gone and the agent re-registers. 400 / 404 / 422 are permanent: the
//     report is dropped, never retried. Only 5xx and transport errors are
//     "later". A redirect is never sent, and never followed - the token must
//     not be handed to another host.
//   - **Progress is batched, lifecycle events are not.** A start or a finish
//     that arrives late says something different from one that arrives now.
package report

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"mig-agent/internal/version"
)

// Headers the agent sends and reads. The first two match what the MQ server
// already requires of the agent, so both services see the same identity.
const (
	ProtocolHeader    = "X-MIG-Protocol"
	VMIDHeader        = "X-MIG-VM-ID"
	IdempotencyHeader = "X-MIG-Idempotency-Key"
	// RotateHeader carries a replacement token; the agent stores it
	// atomically and uses it from the next request on.
	RotateHeader = "X-MIG-Token-Rotate"
)

// The paths of REST_API_ENDPOINTS.md §3.3. {command_id}, {vm_id}, {seq},
// {request}, {type} and {key} are substituted.
const (
	DefaultPath          = "/report/v1/jobs/{command_id}/events"
	DefaultProgressPath  = "/report/v1/jobs/progress"
	DefaultReadyPath     = "/report/v1/ready"
	DefaultResourcesPath = "/report/v1/resources"
	DefaultOutputPath    = "/report/v1/jobs/{command_id}/output"
)

// DefaultTimeout bounds one POST.
const DefaultTimeout = 15 * time.Second

// ErrNoSender means reporting is not configured (report_url is empty). The
// events are still journalled: an operator who fills in report_url later
// gets everything that happened in the meantime.
var ErrNoSender = fmt.Errorf("reporting is not configured: set report_url in agent.conf")

// Sender delivers one event. An implementation must respect ctx and must not
// retry internally - retrying is the Reporter's job, because only it knows
// what is durable.
type Sender interface {
	Send(ctx context.Context, e Event) error
}

// BatchSender is a Sender that can take several progress reports in one
// request (REST_API_ENDPOINTS.md §3.3: "여러 건을 배열로 받는다"). The HTTP
// sender is one; a test double need not be.
type BatchSender interface {
	SendProgress(ctx context.Context, batch []Event) error
}

// SendError is a failed delivery.
type SendError struct {
	Status int // HTTP status, 0 for a transport error
	URL    string
	Body   string
	Err    error
}

// Error implements error.
func (e *SendError) Error() string {
	if e.Status == 0 {
		return fmt.Sprintf("report %s: %v", e.URL, e.Err)
	}
	return fmt.Sprintf("report %s: HTTP %d: %s", e.URL, e.Status, e.Body)
}

// Unwrap exposes the transport error.
func (e *SendError) Unwrap() error { return e.Err }

// Permanent reports whether retrying this report can ever work.
//
// A 4xx means rest-api understood us and refused: retrying forever would keep
// a bad report at the head of the queue and block every good one behind it
// (plan §9 risk 5, the same reasoning as "unknown kind is still acked").
// 408, 425 and 429 are the exceptions - they are "later", not "no".
func (e *SendError) Permanent() bool {
	switch e.Status {
	case 0:
		return false
	case http.StatusRequestTimeout, http.StatusTooEarly, http.StatusTooManyRequests:
		return false
	case http.StatusUnauthorized:
		// The token was revoked or expired. The report is kept and goes out
		// again once registration has produced a new token.
		return false
	}
	return e.Status >= 300 && e.Status < 500
}

// Unauthorized reports whether the token was refused.
func (e *SendError) Unauthorized() bool { return e.Status == http.StatusUnauthorized }

// HTTPSender POSTs to <BaseURL><Path>.
//
// Path is a template so a path-parameter API needs no code change:
//
//	{vm_id} {command_id} {type} {request} {seq} {key}
type HTTPSender struct {
	BaseURL string
	// Path is the lifecycle-event path; ProgressPath takes a batch and
	// ReadyPath is the post-reboot call.
	Path          string
	ProgressPath  string
	ReadyPath     string
	ResourcesPath string
	OutputPath    string
	Client        *http.Client
	Timeout       time.Duration

	UserAgent string
	// Token returns the VM's current token (state/token). Registration
	// issues it; until then it is the one-time enrolment token.
	Token func() string
	// OnRotate is called with a replacement token from X-MIG-Token-Rotate.
	OnRotate func(string)
	// Headers are sent on every request; the place a signature goes if
	// rest-api ever wants one on top of the bearer token.
	Headers map[string]string
}

// NewHTTPSender builds the default sender. An empty base yields a sender that
// always answers ErrNoSender, which keeps the caller free of nil checks.
func NewHTTPSender(base, path, userAgent string, timeout time.Duration) *HTTPSender {
	if path == "" {
		path = DefaultPath
	}
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	if userAgent == "" {
		userAgent = version.UserAgent()
	}
	return &HTTPSender{
		BaseURL:       strings.TrimRight(base, "/"),
		Path:          path,
		ProgressPath:  DefaultProgressPath,
		ReadyPath:     DefaultReadyPath,
		ResourcesPath: DefaultResourcesPath,
		OutputPath:    DefaultOutputPath,
		UserAgent:     userAgent,
		Timeout:       timeout,
		// A 3xx is never followed: it would hand the bearer token to
		// whatever host the redirect names.
		Client: &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}},
	}
}

// Configured reports whether anything would actually be sent.
func (s *HTTPSender) Configured() bool { return s != nil && s.BaseURL != "" }

// URL is the endpoint one event goes to (also used in log lines).
func (s *HTTPSender) URL(e Event) string {
	path := s.Path
	switch e.Type {
	case TypeProgress:
		path = s.progressPath()
	case TypeReady:
		path = s.readyPath()
	case TypeResources:
		path = s.resourcesPath()
	case TypeOutput:
		path = s.outputPath()
	}
	return s.expand(path, e)
}

func (s *HTTPSender) progressPath() string {
	if s.ProgressPath == "" {
		return DefaultProgressPath
	}
	return s.ProgressPath
}

func (s *HTTPSender) outputPath() string {
	if s.OutputPath == "" {
		return DefaultOutputPath
	}
	return s.OutputPath
}

func (s *HTTPSender) resourcesPath() string {
	if s.ResourcesPath == "" {
		return DefaultResourcesPath
	}
	return s.ResourcesPath
}

func (s *HTTPSender) readyPath() string {
	if s.ReadyPath == "" {
		return DefaultReadyPath
	}
	return s.ReadyPath
}

func (s *HTTPSender) expand(path string, e Event) string {
	for from, to := range map[string]string{
		"{vm_id}":      e.VMID,
		"{command_id}": strconv.FormatInt(e.CommandID, 10),
		"{seq}":        strconv.FormatInt(e.Seq, 10),
		"{type}":       e.Type,
		"{request}":    e.Request,
		"{key}":        e.Key,
	} {
		path = strings.ReplaceAll(path, from, to)
	}
	if path != "" && !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return s.BaseURL + path
}

// body is the request document of REST_API_ENDPOINTS.md §3.3.
func (s *HTTPSender) body(e Event) ([]byte, error) {
	if e.Type == TypeProgress {
		return json.Marshal(map[string]interface{}{"items": []interface{}{progressItem(e)}})
	}
	if e.Type == TypeOutput {
		// The document is built whole by report.Output; the key is already
		// inside it, so nothing is merged here.
		return e.Payload, nil
	}
	if e.Type == TypeResources {
		// The inventory is its own document (inventory.Report). It is sent
		// as it was collected, with only the idempotency key merged in, so
		// rest-api can fold a re-send of the same machine.
		return withKey(e.Payload, e.Key)
	}
	doc := map[string]interface{}{
		"schema":          "mig.agent.event.v1",
		"idempotency_key": e.Key,
		"event":           e.Type,
		"at":              e.At,
		"vm_id":           e.VMID,
		"command_id":      e.CommandID,
	}
	put := func(k string, v interface{}) {
		switch t := v.(type) {
		case string:
			if t == "" {
				return
			}
		case int64:
			if t == 0 {
				return
			}
		case int:
			if t == 0 {
				return
			}
		}
		doc[k] = v
	}
	put("seq", e.Seq)
	put("kind", e.Kind)
	put("request", e.Request)
	put("phase", e.Phase)
	put("message", e.Message)
	put("reason", e.Reason)
	put("detail", e.Detail)
	put("signal", e.Signal)
	put("exit_code", e.ExitCode)
	put("duration_ms", e.DurationMS)
	if e.RebootExpected {
		doc["reboot_expected"] = true
	}
	if e.Attempts > 0 {
		doc["attempt"] = e.Attempts + 1
	}
	if len(e.Result) > 0 {
		doc["result"] = e.Result
	}
	return json.Marshal(doc)
}

// withKey adds idempotency_key to a document the agent did not build field by
// field. A document that will not parse is sent unchanged rather than
// dropped - the receiver's error is more useful than ours.
func withKey(doc []byte, key string) ([]byte, error) {
	var m map[string]interface{}
	if err := json.Unmarshal(doc, &m); err != nil || m == nil {
		return doc, nil
	}
	m["idempotency_key"] = key
	return json.Marshal(m)
}

// progressItem is one element of the progress batch. The names are the ones
// §3.3 lists; the agent fills what it has and leaves out what the portable
// program did not report.
func progressItem(e Event) map[string]interface{} {
	item := map[string]interface{}{
		"idempotency_key": e.Key,
		"vm_id":           e.VMID,
		"command_id":      e.CommandID,
		"at":              e.At,
	}
	if e.Stream != "" {
		item["stream"] = e.Stream
	}
	// **stderr sends no percent.** The receiver leaves the percentage column
	// alone when the field is absent; sending 0 would overwrite a value that
	// has already climbed. Same for phase and message - a stderr line is not
	// the job's current state.
	// 값을 담지 않는 줄은 숫자를 싣지 않는다 — 받는 쪽이 `COALESCE` 로 있던 값을
	// 지키므로, 필드가 없으면 그 칸은 그대로 남는다.
	// **A source-read item carries no percent either.** It measures bytes,
	// not a stage, and `percent: 0` beside a climbing percentage is the
	// 2026-10-02 defect.
	if e.Stream != "stderr" && !e.TextOnly && e.SourceReadBytes == 0 {
		item["percent"] = e.Percent
	}
	if e.SourceReadBytes > 0 {
		item["source_read_bytes"] = e.SourceReadBytes
	}
	if e.Request != "" {
		item["request"] = e.Request
	}
	if e.Stream != "stderr" {
		// `phase` 는 파싱된 문서에서만 온다. 평문 줄에는 단계가 없다.
		if e.Phase != "" && !e.TextOnly && e.SourceReadBytes == 0 {
			item["phase"] = e.Phase
		}
		// **문장은 평문 줄에도 싣는다.** 단계 줄에 보여 줄 것이 그것뿐이고,
		// `recoveryready` 는 JSON 진행률을 아예 내지 않아 다른 후보가 없다.
		if e.Message != "" {
			item["message"] = e.Message
		}
	}
	// The vendor's own line, passed through. rest-api builds the progress
	// history from this and not from message/phase, which carry the
	// current-value correction (see Event.Raw). Its absence is meaningful:
	// an item with no raw is a keepalive repeat, not something the program
	// said, and must not become a history row.
	if e.Keepalive {
		// The receiver uses this to advance its progress clock without
		// writing the value columns (see Event.Keepalive).
		item["keepalive"] = true
	}
	if len(e.Raw) > 0 {
		// **A string, not a nested object.** The receiver stores this in a
		// LONGTEXT column and parses it on read, and the same field has to
		// carry a stderr line, which is plain text and not JSON at all. So
		// the wire type is text: "the line as the program printed it".
		//
		// Measured 2026-10-02: sending it as an object made rest-api's
		// `str()` return null for every item (`typeof raw !== 'string'`), the
		// history row was skipped, and the table stayed empty while the
		// current-value columns updated normally - a failure with no error
		// anywhere. Agreeing on a field's **name** is not agreeing on its
		// **type**.
		item["raw"] = string(e.Raw)
	}
	return item
}

// SendProgress delivers a batch of progress items in one request (§3.3:
// "여러 건을 배열로 받는다"). An empty batch is a no-op.
func (s *HTTPSender) SendProgress(ctx context.Context, batch []Event) error {
	if len(batch) == 0 {
		return nil
	}
	if !s.Configured() {
		return ErrNoSender
	}
	items := make([]interface{}, 0, len(batch))
	for _, e := range batch {
		items = append(items, progressItem(e))
	}
	body, err := json.Marshal(map[string]interface{}{"items": items})
	if err != nil {
		return err
	}
	return s.post(ctx, s.expand(s.progressPath(), batch[0]), body, batch[0])
}

// Send implements Sender.
func (s *HTTPSender) Send(ctx context.Context, e Event) error {
	if !s.Configured() {
		return ErrNoSender
	}
	body, err := s.body(e)
	if err != nil {
		return err
	}
	return s.post(ctx, s.URL(e), body, e)
}

// post is the one place a request actually leaves the agent.
func (s *HTTPSender) post(ctx context.Context, url string, body []byte, e Event) error {
	timeout := s.Timeout
	if timeout <= 0 {
		timeout = DefaultTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return &SendError{URL: url, Err: err}
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set(ProtocolHeader, version.Protocol)
	req.Header.Set(IdempotencyHeader, e.Key)
	if e.VMID != "" {
		req.Header.Set(VMIDHeader, e.VMID)
	}
	if s.UserAgent != "" {
		req.Header.Set("User-Agent", s.UserAgent)
	}
	if s.Token != nil {
		if tok := s.Token(); tok != "" {
			req.Header.Set("Authorization", "Bearer "+tok)
		}
	}
	for k, v := range s.Headers {
		req.Header.Set(k, v)
	}
	client := s.Client
	if client == nil {
		client = &http.Client{}
	}
	resp, err := client.Do(req)
	if err != nil {
		return &SendError{URL: url, Err: err}
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
		_ = resp.Body.Close()
	}()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if rotated := resp.Header.Get(RotateHeader); rotated != "" && s.OnRotate != nil {
		s.OnRotate(rotated)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return &SendError{Status: resp.StatusCode, URL: url, Body: snippet(raw)}
	}
	return nil
}

// CloseIdle drops keep-alive connections (called at shutdown).
func (s *HTTPSender) CloseIdle() {
	if s == nil || s.Client == nil {
		return
	}
	if tr, ok := s.Client.Transport.(*http.Transport); ok {
		tr.CloseIdleConnections()
	}
}

// Unauthorized reports whether err means the token was refused, which is the
// agent's cue to register again (§3.3: "폐기·만료는 401 → 재등록").
func Unauthorized(err error) bool {
	var se *SendError
	return errors.As(err, &se) && se.Unauthorized()
}

// Permanent reports whether err is a refusal rather than a hiccup.
func Permanent(err error) bool {
	var se *SendError
	if errors.As(err, &se) {
		return se.Permanent()
	}
	return errors.Is(err, ErrNoSender)
}

func snippet(b []byte) string {
	s := strings.TrimSpace(string(b))
	if len(s) > 200 {
		return s[:200] + "..."
	}
	return s
}
