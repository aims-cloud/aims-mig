// Package config loads agent.conf.
//
// Format: one "key = value" per line, "#" starts a comment, blank lines are
// ignored. Chosen over JSON because agent.conf is a file that installers,
// cloud-init user_data and humans edit in place (sed/append), it has to carry
// comments explaining each knob, and a stray comma in a JSON file would stop
// the agent from starting at boot. Values are flat scalars, so JSON's nesting
// would buy nothing. The state files the agent writes are JSON - there the
// writer is a program, and a schema matters more than editability.
//
// Every key can be overridden by the environment as MIG_<KEY IN CAPITALS>,
// which is what the systemd unit and the tests use.
//
// **No secrets live here** (plan §6). agent.conf is 0640; the enrolment token
// is state/token (0600) and is referenced by path only. A key that looks like
// an inline secret is rejected outright rather than quietly honoured.
package config

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// DefaultRoot is the install root (plan §6).
const DefaultRoot = "/opt/mig/agent"

// DefaultPath is where "mig-agent run" looks for agent.conf.
const DefaultPath = DefaultRoot + "/agent.conf"

// EnvPrefix is prepended to the capitalised key name for env overrides.
const EnvPrefix = "MIG_"

// DefaultMetadataURL is the OpenStack metadata service (plan §2.6). It is
// read with a short timeout: on a manually installed VM nothing answers on
// 169.254.169.254 and the agent must fall through to the next source.
const DefaultMetadataURL = "http://169.254.169.254/openstack/latest/meta_data.json"

// DefaultConfigDrivePaths are the usual mount points of an OpenStack config
// drive. The agent only reads what is already mounted - mounting would mean
// shelling out, which the agent never does.
const DefaultConfigDrivePaths = "/mnt/config/openstack/latest/meta_data.json," +
	"/media/configdrive/openstack/latest/meta_data.json," +
	"/mnt/config-2/openstack/latest/meta_data.json," +
	"/config-drive/openstack/latest/meta_data.json"

// DefaultRegisterPath is the registration endpoint agreed with rest-api
// on 2026-09-21. It stays a
// configuration key, and the request/response shape stays behind
// identity.Registrar - one file to change if it moves again.
const DefaultRegisterPath = "/report/v1/register"

// The reporting endpoints of REST_API_ENDPOINTS.md §3.3. {command_id},
// {vm_id}, {type}, {seq}, {request} and {key} are substituted by the sender.
// Progress has no {command_id}: the batch may carry several commands, so
// each item names its own.
const (
	DefaultReportPath         = "/report/v1/jobs/{command_id}/events"
	DefaultReportProgressPath = "/report/v1/jobs/progress"
	DefaultReportReadyPath    = "/report/v1/ready"
	// DefaultReportResourcesPath takes the server inventory - what this
	// machine is made of (server_basic/disk/partition/network).
	DefaultReportResourcesPath = "/report/v1/resources"
)

// Config is the whole of agent.conf after defaults, env overrides and
// validation. Zero secrets by construction: only paths to them.
type Config struct {
	RootDir string // root_dir: install root, everything else hangs off it

	CommandURL string // command_url: MQ server base, "/agent/v1/..." is appended
	ReportURL  string // report_url: rest-api base for reports (V6; may be empty)

	VMIDFile string // vm_id_file: file holding this VM's id
	VMID     string // vm_id: stopgap override until V4 registration exists

	PollWaitSec int    // poll_wait_sec: long-poll "wait" parameter
	InboxLimit  int    // inbox_limit: long-poll "limit" parameter
	LogLevel    string // log_level: debug|info|warn|error
	LogFile     string // log_file: rotating agent log

	ProgressSource      string // progress_source: agent|program|both (V6/V7)
	ProgressIntervalSec int    // progress_interval_sec (V6/V7)
	WorkRetentionDays   int    // work_retention_days: work/ and seen.jsonl retention

	// V6 - reporting to rest-api (plan §2 "보고"). The path is provisional:
	// the contract lives in internal/report/sender.go, one file.
	ReportPath           string // report_path: lifecycle event path
	ReportProgressPath   string // report_progress_path: progress batch path
	ReportReadyPath      string // report_ready_path: post-reboot call
	ReportResourcesPath  string // report_resources_path: server inventory
	Inventory            bool   // inventory: collect and report what this machine is
	InventoryIntervalSec int    // inventory_interval_sec: re-check period, 0 = only at start
	ProgressSendSec      int    // progress_send_interval_sec: how often progress is sent
	// CancelPollSec: how often a *running* command is checked for a cancel
	// that arrived after it started. Commands are strictly serial, so without
	// this a cancel is only seen after the thing it cancels has finished.
	// 0 turns the watch off.
	CancelPollSec          int  // cancel_poll_interval_sec
	ProgressKeepaliveSec   int  // progress_keepalive_sec: repeat of an unchanged percentage, 0 = off
	ProgressQueueMax       int  // progress_queue_max: lines of one command held in memory between sends
	ProgressBatchMax       int  // progress_batch_max: items in one request, under rest-api's own limit
	ProgressStderrQueueMax int  // progress_stderr_queue_max: stderr lines held per command
	StderrReport           bool // stderr_report: send each stderr line to rest-api
	StdoutTextReport       bool // stdout_text_report: send non-JSON stdout lines as text
	OutputUpload           bool // output_upload: upload each command's log files (record layer)
	OutputMaxBytes         int  // output_max_bytes: cap on one uploaded file
	ReportTimeoutSec       int  // report_timeout_sec: one POST
	ReportRetryMaxSec      int  // report_retry_max_sec: backoff ceiling
	ReportRetentionDays    int  // report_retention_days: how long an undelivered report is kept
	OutboxMaxEvents        int  // outbox_max_events: cap on state/outbox.jsonl

	TokenFile string // token_file: enrolment token path, never its value

	// V4 - identity (plan §2.6, §5.5).
	IdentityCheck      bool   // identity_check: run the boot-time self-check
	MetadataURL        string // metadata_url: OpenStack metadata service
	MetadataTimeoutSec int    // metadata_timeout_sec: short, failure is normal
	ConfigDrivePaths   string // config_drive_paths: comma separated meta_data.json candidates
	MachineIDFile      string // machine_id_file: /etc/machine-id
	ProductUUIDFile    string // product_uuid_file: DMI UUID, often unreadable
	RegisterPath       string // register_path: rest-api registration path (PROVISIONAL)

	// V5 - programs (plan §5).
	ProgramsFile string // programs_file: kind -> portable program mapping
	ProgressMode string // progress_mode: file|stdout|both
	// ProgressEventKey/Values pick which NDJSON lines carry progress at all.
	// Some programs print log lines with a percent field of their own, and
	// reading those drags the percentage backwards (PORTABLE_BACKUP_FACTS.md
	// §2: ZConLinuxCloudAgent logs "percent":1 for ever).
	ProgressEventKey    string   // progress_event_key
	ProgressEventValues []string // progress_event_values
	// ProgramFailureKey/Values recognise a program that announces its own
	// failure and then exits 0 (PORTABLE_BACKUP_FACTS.md §3 - measured).
	MountPointMax        int      // mount_point_max: 벤더 절단 방어, 0 = 끄기
	ProgramFailureKey    string   // program_failure_key
	ProgramFailureValues []string // program_failure_values
	// ProgramFailureWhen holds extra "key=value" rules; a line matching any
	// of them means the program failed. Two are needed for the vendor
	// program: an engine failure is type=failed, a command-level error is
	// status=ERROR (measured 2026-09-22).
	ProgramFailureWhen      []string // program_failure_when
	ProgressStallTimeoutSec int      // progress_stall_timeout_sec: watchdog, 0 = off
	ProgramKillGraceSec     int      // program_kill_grace_sec: TERM -> KILL grace
	ProgramLogMaxBytes      int      // program_log_max_bytes: per stdout/stderr file
	ProgramLogKeep          int      // program_log_keep: rotated files kept

	// Path is the file this came from ("" when defaults only).
	Path string
	// Warnings are non-fatal complaints (unknown keys, clamped values).
	Warnings []string
}

// Defaults returns the configuration used when agent.conf says nothing.
func Defaults() *Config {
	c := &Config{
		RootDir:             DefaultRoot,
		CommandURL:          "http://127.0.0.1:8000",
		ReportURL:           "",
		PollWaitSec:         30,
		InboxLimit:          16,
		LogLevel:            "info",
		ProgressSource:      "agent",
		ProgressIntervalSec: 1,
		WorkRetentionDays:   7,

		ReportPath:             DefaultReportPath,
		ReportProgressPath:     DefaultReportProgressPath,
		ReportReadyPath:        DefaultReportReadyPath,
		ReportResourcesPath:    DefaultReportResourcesPath,
		Inventory:              true,
		InventoryIntervalSec:   86400,
		ProgressSendSec:        1,
		CancelPollSec:          10,
		ProgressKeepaliveSec:   30,
		ProgressQueueMax:       512,
		ProgressBatchMax:       200,
		ProgressStderrQueueMax: 128,
		StderrReport:           true,
		StdoutTextReport:       true,
		OutputUpload:           true,
		OutputMaxBytes:         8 * 1024 * 1024,
		ReportTimeoutSec:       15,
		ReportRetryMaxSec:      60,
		ReportRetentionDays:    7,
		OutboxMaxEvents:        1000,

		IdentityCheck:      true,
		MetadataURL:        DefaultMetadataURL,
		MetadataTimeoutSec: 2,
		ConfigDrivePaths:   DefaultConfigDrivePaths,
		MachineIDFile:      "/etc/machine-id",
		ProductUUIDFile:    "/sys/class/dmi/id/product_uuid",
		RegisterPath:       DefaultRegisterPath,

		ProgressMode:            "file",
		ProgressStallTimeoutSec: 0,
		ProgramKillGraceSec:     10,
		ProgramLogMaxBytes:      64 << 20,
		ProgramLogKeep:          2,
	}
	return c
}

var knownKeys = []string{
	"root_dir", "command_url", "report_url", "vm_id_file", "vm_id",
	"poll_wait_sec", "inbox_limit", "log_level", "log_file",
	"progress_source", "progress_interval_sec", "work_retention_days", "token_file",
	"report_path", "report_progress_path", "report_ready_path", "report_resources_path",
	"inventory", "inventory_interval_sec",
	"report_timeout_sec", "report_retry_max_sec", "report_retention_days",
	"outbox_max_events", "progress_send_interval_sec", "progress_keepalive_sec",
	"cancel_poll_interval_sec",
	"progress_queue_max", "progress_batch_max",
	"progress_stderr_queue_max", "stderr_report", "stdout_text_report",
	"output_upload", "output_max_bytes",
	"identity_check", "metadata_url", "metadata_timeout_sec", "config_drive_paths",
	"machine_id_file", "product_uuid_file", "register_path",
	"programs_file", "progress_mode", "progress_stall_timeout_sec",
	"mount_point_max", "progress_event_key", "progress_event_values",
	"program_failure_key", "program_failure_values", "program_failure_when",
	"program_kill_grace_sec", "program_log_max_bytes", "program_log_keep",
}

// secretKeyHints reject an inline secret in a 0640 file. "*_file" is fine:
// that is a path, not a secret.
var secretKeyHints = []string{"token", "secret", "password", "passwd", "apikey", "api_key", "credential"}

// Load reads path (missing file is not an error when optional), applies the
// environment overrides and validates the result.
func Load(path string, optional bool) (*Config, error) {
	cfg := Defaults()
	values := map[string]string{}
	if path != "" {
		data, err := os.ReadFile(path)
		switch {
		case err == nil:
			cfg.Path = path
			parsed, warn, perr := parse(string(data))
			if perr != nil {
				return nil, fmt.Errorf("%s: %w", path, perr)
			}
			cfg.Warnings = append(cfg.Warnings, warn...)
			values = parsed
		case os.IsNotExist(err) && optional:
			cfg.Warnings = append(cfg.Warnings, fmt.Sprintf("%s does not exist; using defaults", path))
		default:
			return nil, err
		}
	}
	for _, key := range knownKeys {
		if v, ok := os.LookupEnv(envName(key)); ok {
			values[key] = strings.TrimSpace(v)
		}
	}
	if err := cfg.apply(values); err != nil {
		return nil, err
	}
	cfg.derive()
	if err := cfg.validate(); err != nil {
		return nil, err
	}
	return cfg, nil
}

func envName(key string) string { return EnvPrefix + strings.ToUpper(key) }

// parse turns the file text into key/value pairs.
func parse(text string) (map[string]string, []string, error) {
	out := map[string]string{}
	var warnings []string
	for n, raw := range strings.Split(text, "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		eq := strings.Index(line, "=")
		if eq < 0 {
			return nil, nil, fmt.Errorf("line %d: expected key = value, got %q", n+1, line)
		}
		key := strings.ToLower(strings.TrimSpace(line[:eq]))
		value := strings.TrimSpace(line[eq+1:])
		if key == "" {
			return nil, nil, fmt.Errorf("line %d: empty key", n+1)
		}
		if i := strings.Index(value, " #"); i >= 0 {
			value = strings.TrimSpace(value[:i])
		}
		value = unquote(value)
		if isSecretKey(key) {
			return nil, nil, fmt.Errorf("line %d: %q must not be in agent.conf - secrets live in state/ (plan §6)", n+1, key)
		}
		if !known(key) {
			warnings = append(warnings, fmt.Sprintf("line %d: unknown key %q ignored", n+1, key))
			continue
		}
		out[key] = value
	}
	return out, warnings, nil
}

func unquote(v string) string {
	if len(v) >= 2 && (v[0] == '"' && v[len(v)-1] == '"' || v[0] == '\'' && v[len(v)-1] == '\'') {
		return v[1 : len(v)-1]
	}
	return v
}

func known(key string) bool {
	for _, k := range knownKeys {
		if k == key {
			return true
		}
	}
	return false
}

func isSecretKey(key string) bool {
	if strings.HasSuffix(key, "_file") || strings.HasSuffix(key, "_path") {
		return false
	}
	for _, hint := range secretKeyHints {
		if strings.Contains(key, hint) {
			return true
		}
	}
	return false
}

func (c *Config) apply(values map[string]string) error {
	keys := make([]string, 0, len(values))
	for k := range values {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		v := values[k]
		var err error
		switch k {
		case "root_dir":
			c.RootDir = v
		case "command_url":
			c.CommandURL = strings.TrimRight(v, "/")
		case "report_url":
			c.ReportURL = strings.TrimRight(v, "/")
		case "vm_id_file":
			c.VMIDFile = v
		case "vm_id":
			c.VMID = v
		case "log_level":
			c.LogLevel = strings.ToLower(v)
		case "log_file":
			c.LogFile = v
		case "progress_source":
			c.ProgressSource = strings.ToLower(v)
		case "token_file":
			c.TokenFile = v
		case "metadata_url":
			c.MetadataURL = v
		case "config_drive_paths":
			c.ConfigDrivePaths = v
		case "machine_id_file":
			c.MachineIDFile = v
		case "product_uuid_file":
			c.ProductUUIDFile = v
		case "register_path":
			c.RegisterPath = v
		case "report_path":
			c.ReportPath = v
		case "report_progress_path":
			c.ReportProgressPath = v
		case "report_ready_path":
			c.ReportReadyPath = v
		case "report_resources_path":
			c.ReportResourcesPath = v
		case "inventory":
			c.Inventory, err = boolean(k, v)
		case "inventory_interval_sec":
			c.InventoryIntervalSec, err = num(k, v, 0, 30*86400)
		case "progress_send_interval_sec":
			c.ProgressSendSec, err = num(k, v, 1, 3600)
		case "cancel_poll_interval_sec":
			// 0 is "off". The upper bound is a day: a longer value is a typo,
			// not a choice - nothing is worth cancelling that slowly.
			c.CancelPollSec, err = num(k, v, 0, 86400)
		case "progress_keepalive_sec":
			c.ProgressKeepaliveSec, err = num(k, v, 0, 86400)
		case "progress_queue_max":
			c.ProgressQueueMax, err = num(k, v, 1, 100000)
		case "progress_stderr_queue_max":
			c.ProgressStderrQueueMax, err = num(k, v, 1, 100000)
		case "stderr_report":
			c.StderrReport, err = boolean(k, v)
		case "stdout_text_report":
			c.StdoutTextReport, err = boolean(k, v)
		case "output_upload":
			c.OutputUpload, err = boolean(k, v)
		case "output_max_bytes":
			// 상한은 받는 쪽의 MAX_BYTES(8MB)다. 더 크게 잡으면 서버가 자르고,
			// 그러면 우리가 보낸 바이트 수가 저장된 것과 달라진다.
			c.OutputMaxBytes, err = num(k, v, 1024, 8*1024*1024)
		case "progress_batch_max":
			// The ceiling is rest-api's own batch limit
			// (REPORT_PROGRESS_BATCH_MAX = 500). A larger value here would
			// build a request it answers 422 to, losing every item in it.
			c.ProgressBatchMax, err = num(k, v, 1, 500)
		case "report_timeout_sec":
			c.ReportTimeoutSec, err = num(k, v, 1, 300)
		case "report_retry_max_sec":
			c.ReportRetryMaxSec, err = num(k, v, 1, 3600)
		case "report_retention_days":
			c.ReportRetentionDays, err = num(k, v, 0, 3650)
		case "outbox_max_events":
			c.OutboxMaxEvents, err = num(k, v, 10, 1000000)
		case "programs_file":
			c.ProgramsFile = v
		case "mount_point_max":
			c.MountPointMax, err = num(k, v, 0, 4096)
		case "program_failure_key":
			c.ProgramFailureKey = v
		case "program_failure_values":
			c.ProgramFailureValues = splitAndTrim(v)
		case "program_failure_when":
			c.ProgramFailureWhen = splitAndTrim(v)
		case "progress_event_key":
			c.ProgressEventKey = v
		case "progress_event_values":
			c.ProgressEventValues = splitAndTrim(v)
		case "progress_mode":
			c.ProgressMode = strings.ToLower(v)
		case "identity_check":
			c.IdentityCheck, err = boolean(k, v)
		case "metadata_timeout_sec":
			c.MetadataTimeoutSec, err = num(k, v, 1, 60)
		case "progress_stall_timeout_sec":
			c.ProgressStallTimeoutSec, err = num(k, v, 0, 86400)
		case "program_kill_grace_sec":
			c.ProgramKillGraceSec, err = num(k, v, 1, 3600)
		case "program_log_max_bytes":
			c.ProgramLogMaxBytes, err = num(k, v, 4096, 1<<30)
		case "program_log_keep":
			c.ProgramLogKeep, err = num(k, v, 0, 100)
		case "poll_wait_sec":
			c.PollWaitSec, err = num(k, v, 0, 300)
		case "inbox_limit":
			c.InboxLimit, err = num(k, v, 1, 100)
		case "progress_interval_sec":
			c.ProgressIntervalSec, err = num(k, v, 1, 3600)
		case "work_retention_days":
			c.WorkRetentionDays, err = num(k, v, 0, 3650)
		default:
			continue
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func boolean(key, value string) (bool, error) {
	switch strings.ToLower(value) {
	case "1", "true", "yes", "on":
		return true, nil
	case "0", "false", "no", "off":
		return false, nil
	}
	return false, fmt.Errorf("%s: %q is not a boolean (true|false|on|off|yes|no|1|0)", key, value)
}

func num(key, value string, min, max int) (int, error) {
	n, err := strconv.Atoi(value)
	if err != nil {
		return 0, fmt.Errorf("%s: %q is not a number", key, value)
	}
	if n < min || n > max {
		return 0, fmt.Errorf("%s: %d out of range %d..%d", key, n, min, max)
	}
	return n, nil
}

// derive fills the paths that hang off root_dir.
func (c *Config) derive() {
	if c.VMIDFile == "" {
		c.VMIDFile = filepath.Join(c.RootDir, "state", "vm.json")
	}
	if c.LogFile == "" {
		c.LogFile = filepath.Join(c.RootDir, "logs", "agent.log")
	}
	if c.TokenFile == "" {
		c.TokenFile = filepath.Join(c.RootDir, "state", "token")
	}
	if c.ProgramsFile == "" {
		c.ProgramsFile = filepath.Join(c.RootDir, "programs.conf")
	}
}

// ConfigDriveList splits config_drive_paths into candidate files.
func (c *Config) ConfigDriveList() []string {
	var out []string
	for _, part := range strings.Split(c.ConfigDrivePaths, ",") {
		if p := strings.TrimSpace(part); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func (c *Config) validate() error {
	if c.RootDir == "" {
		return fmt.Errorf("root_dir must not be empty")
	}
	if err := checkURL("command_url", c.CommandURL, true); err != nil {
		return err
	}
	if err := checkURL("report_url", c.ReportURL, false); err != nil {
		return err
	}
	switch c.LogLevel {
	case "debug", "info", "warn", "error":
	default:
		return fmt.Errorf("log_level: %q is not one of debug|info|warn|error", c.LogLevel)
	}
	switch c.ProgressSource {
	case "agent", "program", "both":
	default:
		return fmt.Errorf("progress_source: %q is not one of agent|program|both", c.ProgressSource)
	}
	switch c.ProgressMode {
	case "file", "stdout", "both":
	default:
		return fmt.Errorf("progress_mode: %q is not one of file|stdout|both", c.ProgressMode)
	}
	if c.MetadataURL != "" {
		if err := checkURL("metadata_url", c.MetadataURL, false); err != nil {
			return err
		}
	}
	if c.RegisterPath != "" && !strings.HasPrefix(c.RegisterPath, "/") {
		return fmt.Errorf("register_path: %q must start with /", c.RegisterPath)
	}
	for _, p := range []struct{ key, value string }{
		{"report_path", c.ReportPath},
		{"report_progress_path", c.ReportProgressPath},
		{"report_ready_path", c.ReportReadyPath},
		{"report_resources_path", c.ReportResourcesPath},
	} {
		if p.value != "" && !strings.HasPrefix(p.value, "/") {
			return fmt.Errorf("%s: %q must start with /", p.key, p.value)
		}
	}
	if c.ProgressKeepaliveSec > 0 && c.ProgressKeepaliveSec < c.ProgressSendSec {
		return fmt.Errorf("progress_keepalive_sec (%d) must not be shorter than progress_send_interval_sec (%d)",
			c.ProgressKeepaliveSec, c.ProgressSendSec)
	}
	return nil
}

func checkURL(key, value string, required bool) error {
	if value == "" {
		if required {
			return fmt.Errorf("%s must not be empty", key)
		}
		return nil
	}
	u, err := url.Parse(value)
	if err != nil {
		return fmt.Errorf("%s: %v", key, err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return fmt.Errorf("%s: scheme must be http or https, got %q", key, u.Scheme)
	}
	if u.Host == "" {
		return fmt.Errorf("%s: no host in %q", key, value)
	}
	return nil
}

// StateDir, WorkDir and friends are on state.Layout; Config only knows the root.
func (c *Config) String() string {
	return fmt.Sprintf("root=%s command_url=%s report_url=%s vm_id_file=%s wait=%ds limit=%d level=%s retention=%dd",
		c.RootDir, c.CommandURL, c.ReportURL, c.VMIDFile, c.PollWaitSec, c.InboxLimit, c.LogLevel, c.WorkRetentionDays)
}

// splitAndTrim turns "a, b ,c" into ["a" "b" "c"], dropping empty entries.
func splitAndTrim(v string) []string {
	var out []string
	for _, part := range strings.Split(v, ",") {
		if part = strings.TrimSpace(part); part != "" {
			out = append(out, part)
		}
	}
	return out
}
