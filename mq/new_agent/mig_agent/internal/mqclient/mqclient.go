// Package mqclient speaks the two endpoints the MQ server exposes to a VM
// (AGENT_HTTP_CONTRACT.md v3):
//
//	GET  {command_url}/agent/v1/inbox?after=<seq>&wait=<sec>&limit=<n>
//	POST {command_url}/agent/v1/inbox/ack   {"command_id": n}
//
// Everything else a VM has to say goes to rest-api, not here (contract §5).
//
// The three headers are checked by the server before it reads the body and in
// this order: X-MIG-Protocol, User-Agent, X-MIG-VM-ID (deps.py check_client +
// vm_principal), so they are set on every request, always.
//
// The transport is deliberately behind this one type: TLS is out of scope
// today (plan §9 risk 1) and when it arrives only this file changes.
package mqclient

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"mig-agent/internal/version"
)

// Wire constants.
const (
	ProtocolHeader = "X-MIG-Protocol"
	VMIDHeader     = "X-MIG-VM-ID"
	EnvelopeSchema = "mig.command.v1"

	inboxPath = "/agent/v1/inbox"
	ackPath   = "/agent/v1/inbox/ack"

	// TimeoutSlack is added to the long-poll "wait" to get the HTTP timeout:
	// the server holds the request for up to wait seconds, so anything less
	// would cancel healthy requests.
	TimeoutSlack = 10 * time.Second
	// AckTimeout bounds POST /inbox/ack, which never blocks server-side.
	AckTimeout = 30 * time.Second
	// maxBody caps a response body (MIG_REQUEST_MAX_BYTES is 4MiB for the
	// request direction; a fetch of 100 commands can legitimately be larger).
	maxBody = 64 << 20
)

// Message is one mig.command.v1 envelope.
type Message struct {
	Schema    string  `json:"schema"`
	ID        string  `json:"id"`
	CommandID int64   `json:"command_id"`
	Seq       int64   `json:"seq"`
	VMID      string  `json:"vm_id"`
	Request   string  `json:"request"`
	Kind      string  `json:"kind"`
	IssuedAt  string  `json:"issued_at"`
	ExpiresAt *string `json:"expires_at"`
	// Payload is kept raw: the server splices the bytes rest-api enqueued
	// into the envelope without re-serialising them, and so does the agent.
	Payload json.RawMessage `json:"payload"`
}

// InboxResult is the outcome of one long-poll.
type InboxResult struct {
	ServerTime string
	Messages   []Message
	// NoContent is true when the server answered 204 (it saw the connection
	// go away). Treated exactly like an empty message list.
	NoContent bool
	// Elapsed is how long the request took, used to avoid hot-looping.
	Elapsed time.Duration
}

// AckResult is the body of a successful POST /inbox/ack.
type AckResult struct {
	CommandID int64 `json:"command_id"`
	Seq       int64 `json:"seq"`
	Acked     bool  `json:"acked"`
}

// APIError is a non-2xx answer. Reason is the server's {"reason": ...} code;
// the remaining fields of the body are kept in Fields.
type APIError struct {
	Op     string
	Status int
	Reason string
	Fields map[string]interface{}
	Body   string // trimmed raw body, only when it was not a JSON object
}

// Error implements error.
func (e *APIError) Error() string {
	if e.Reason != "" {
		if d, ok := e.Fields["detail"].(string); ok && d != "" {
			return fmt.Sprintf("%s: HTTP %d %s (%s)", e.Op, e.Status, e.Reason, d)
		}
		return fmt.Sprintf("%s: HTTP %d %s", e.Op, e.Status, e.Reason)
	}
	return fmt.Sprintf("%s: HTTP %d %s", e.Op, e.Status, e.Body)
}

// Retryable reports whether simply waiting and asking again can help.
func (e *APIError) Retryable() bool { return e.Status >= 500 || e.Status == 429 }

// Field returns a string field of the error body.
func (e *APIError) Field(name string) string {
	switch v := e.Fields[name].(type) {
	case string:
		return v
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	case []interface{}:
		parts := make([]string, 0, len(v))
		for _, item := range v {
			parts = append(parts, fmt.Sprint(item))
		}
		return strings.Join(parts, ",")
	case nil:
		return ""
	default:
		return fmt.Sprint(v)
	}
}

// Reason codes the contract defines (§4).
const (
	ReasonUnsupportedProtocol = "unsupported_protocol"
	ReasonBadUserAgent        = "bad_user_agent"
	ReasonBadVMID             = "bad_vm_id"
	ReasonBadRequest          = "bad_request"
	ReasonBadJSON             = "bad_json"
	ReasonVMIDMismatch        = "vm_id_mismatch"
	ReasonUnknownCommand      = "unknown_command"
	ReasonNotFound            = "not_found"
	ReasonBodyTooLarge        = "body_too_large"
	ReasonUpgradeRequired     = "agent_upgrade_required"
)

// Client is safe for concurrent use.
type Client struct {
	base string
	ua   string
	hc   *http.Client

	mu   sync.RWMutex
	vmID string
}

// Options configures New.
type Options struct {
	BaseURL     string // command_url, without a trailing slash
	VMID        string
	UserAgent   string // defaults to version.UserAgent()
	Transport   http.RoundTripper
	DialTimeout time.Duration
}

// New builds a client. No per-client timeout is set on http.Client: each call
// applies its own context deadline, because the long-poll and the ack have
// very different shapes.
func New(opts Options) *Client {
	ua := opts.UserAgent
	if ua == "" {
		ua = version.UserAgent()
	}
	rt := opts.Transport
	if rt == nil {
		dial := opts.DialTimeout
		if dial <= 0 {
			dial = 10 * time.Second
		}
		rt = &http.Transport{
			Proxy:                 nil, // a proxy has no business inside the platform network
			DialContext:           (&net.Dialer{Timeout: dial, KeepAlive: 30 * time.Second}).DialContext,
			MaxIdleConns:          4,
			MaxIdleConnsPerHost:   4,
			IdleConnTimeout:       90 * time.Second,
			TLSHandshakeTimeout:   10 * time.Second,
			ExpectContinueTimeout: 1 * time.Second,
		}
	}
	return &Client{
		base: strings.TrimRight(opts.BaseURL, "/"),
		ua:   ua,
		vmID: opts.VMID,
		hc:   &http.Client{Transport: rt},
	}
}

// VMID returns the id sent in X-MIG-VM-ID.
func (c *Client) VMID() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.vmID
}

// SetVMID replaces the id (V4 re-registration).
func (c *Client) SetVMID(id string) {
	c.mu.Lock()
	c.vmID = id
	c.mu.Unlock()
}

// UserAgent returns the User-Agent header value.
func (c *Client) UserAgent() string { return c.ua }

// BaseURL returns the configured command_url.
func (c *Client) BaseURL() string { return c.base }

func (c *Client) newRequest(ctx context.Context, method, url string, body []byte) (*http.Request, error) {
	var rdr io.Reader
	if body != nil {
		rdr = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rdr)
	if err != nil {
		return nil, err
	}
	req.Header.Set(ProtocolHeader, version.Protocol)
	req.Header.Set("User-Agent", c.ua)
	req.Header.Set(VMIDHeader, c.VMID())
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
		req.ContentLength = int64(len(body))
	}
	return req, nil
}

// Inbox performs one long-poll. after is the last *processed* seq.
func (c *Client) Inbox(ctx context.Context, after int64, wait int, limit int) (*InboxResult, error) {
	if wait < 0 {
		wait = 0
	}
	url := fmt.Sprintf("%s%s?after=%d&wait=%d", c.base, inboxPath, after, wait)
	if limit > 0 {
		url += "&limit=" + strconv.Itoa(limit)
	}
	ctx, cancel := context.WithTimeout(ctx, time.Duration(wait)*time.Second+TimeoutSlack)
	defer cancel()

	start := time.Now()
	req, err := c.newRequest(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return nil, fmt.Errorf("inbox: %w", err)
	}
	defer drainClose(resp)

	if resp.StatusCode == http.StatusNoContent {
		return &InboxResult{NoContent: true, Elapsed: time.Since(start)}, nil
	}
	body, err := readBody(resp)
	if err != nil {
		return nil, fmt.Errorf("inbox: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, apiError("inbox", resp.StatusCode, body)
	}
	var out struct {
		ServerTime string    `json:"server_time"`
		Messages   []Message `json:"messages"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, fmt.Errorf("inbox: malformed response: %w", err)
	}
	return &InboxResult{ServerTime: out.ServerTime, Messages: out.Messages, Elapsed: time.Since(start)}, nil
}

// Peek reads pending commands **without leasing them**.
//
// It exists because the agent runs commands strictly serially, so while a
// backup is running (minutes to hours) the next command is not fetched at all -
// a cancel that arrives then would only be seen after the thing it cancels has
// finished. Polling Inbox instead is not an option: the server increments
// nDeliveryCount on every fetch and drops a command after 10, so **the polling
// itself would kill the queue**.
//
// A command seen here is NOT delivered. Execution and ack still go through
// Inbox, and the cursor is untouched.
func (c *Client) Peek(ctx context.Context, after int64, limit int) (*InboxResult, error) {
	url := fmt.Sprintf("%s%s/peek?after=%d", c.base, inboxPath, after)
	if limit > 0 {
		url += "&limit=" + strconv.Itoa(limit)
	}
	ctx, cancel := context.WithTimeout(ctx, TimeoutSlack)
	defer cancel()

	start := time.Now()
	req, err := c.newRequest(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return nil, fmt.Errorf("peek: %w", err)
	}
	defer drainClose(resp)

	body, err := readBody(resp)
	if err != nil {
		return nil, fmt.Errorf("peek: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, apiError("peek", resp.StatusCode, body)
	}
	var out struct {
		ServerTime string    `json:"server_time"`
		Messages   []Message `json:"messages"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, fmt.Errorf("peek: malformed response: %w", err)
	}
	return &InboxResult{ServerTime: out.ServerTime, Messages: out.Messages, Elapsed: time.Since(start)}, nil
}

// Ack acknowledges one command.
func (c *Client) Ack(ctx context.Context, commandID int64) (*AckResult, error) {
	body, err := json.Marshal(map[string]int64{"command_id": commandID})
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, AckTimeout)
	defer cancel()
	req, err := c.newRequest(ctx, http.MethodPost, c.base+ackPath, body)
	if err != nil {
		return nil, err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ack: %w", err)
	}
	defer drainClose(resp)
	raw, err := readBody(resp)
	if err != nil {
		return nil, fmt.Errorf("ack: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, apiError("ack", resp.StatusCode, raw)
	}
	var out AckResult
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, fmt.Errorf("ack: malformed response: %w", err)
	}
	return &out, nil
}

// Health calls GET /health (no headers required). Used by "mig-agent status".
func (c *Client) Health(ctx context.Context) (map[string]interface{}, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base+"/health", nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return nil, err
	}
	defer drainClose(resp)
	body, err := readBody(resp)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, apiError("health", resp.StatusCode, body)
	}
	var out map[string]interface{}
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// CloseIdle releases pooled connections (shutdown).
func (c *Client) CloseIdle() {
	if tr, ok := c.hc.Transport.(*http.Transport); ok {
		tr.CloseIdleConnections()
	}
}

func readBody(resp *http.Response) ([]byte, error) {
	return io.ReadAll(io.LimitReader(resp.Body, maxBody))
}

func drainClose(resp *http.Response) {
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	_ = resp.Body.Close()
}

func apiError(op string, status int, body []byte) *APIError {
	e := &APIError{Op: op, Status: status}
	var fields map[string]interface{}
	if err := json.Unmarshal(body, &fields); err == nil && fields != nil {
		e.Fields = fields
		if reason, ok := fields["reason"].(string); ok {
			e.Reason = reason
		}
	}
	if e.Reason == "" {
		snippet := strings.TrimSpace(string(body))
		if len(snippet) > 200 {
			snippet = snippet[:200] + "..."
		}
		e.Body = snippet
	}
	if e.Fields == nil {
		e.Fields = map[string]interface{}{}
	}
	return e
}
