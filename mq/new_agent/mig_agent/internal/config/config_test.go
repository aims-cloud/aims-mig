package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "agent.conf")
	if err := os.WriteFile(p, []byte(body), 0o640); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestDefaultsWhenFileMissing(t *testing.T) {
	cfg, err := Load(filepath.Join(t.TempDir(), "absent.conf"), true)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.PollWaitSec != 30 || cfg.WorkRetentionDays != 7 || cfg.LogLevel != "info" || cfg.ProgressSource != "agent" {
		t.Fatalf("unexpected defaults: %+v", cfg)
	}
	if cfg.VMIDFile != filepath.Join(DefaultRoot, "state", "vm.json") {
		t.Fatalf("vm_id_file %q", cfg.VMIDFile)
	}
	if cfg.TokenFile != filepath.Join(DefaultRoot, "state", "token") {
		t.Fatalf("token_file %q", cfg.TokenFile)
	}
	if len(cfg.Warnings) != 1 {
		t.Fatalf("expected a warning about the missing file, got %v", cfg.Warnings)
	}
	if _, err := Load(filepath.Join(t.TempDir(), "absent.conf"), false); err == nil {
		t.Fatal("a required file that is missing must be an error")
	}
}

func TestParseAllKeys(t *testing.T) {
	p := write(t, `
# the MQ server
command_url = http://10.0.0.5:8000/
report_url  = "http://10.0.0.5:3000"
root_dir = /srv/mig
vm_id_file = /srv/mig/state/vm.json
poll_wait_sec = 25   # clamped by the server at 30
inbox_limit = 8
progress_source = both
progress_interval_sec = 5
work_retention_days = 14
log_level = DEBUG
log_file = /var/log/mig/agent.log

; semicolons are comments too
`)
	cfg, err := Load(p, false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.CommandURL != "http://10.0.0.5:8000" {
		t.Fatalf("command_url %q (trailing slash must be trimmed)", cfg.CommandURL)
	}
	if cfg.ReportURL != "http://10.0.0.5:3000" {
		t.Fatalf("report_url %q (quotes must be stripped)", cfg.ReportURL)
	}
	if cfg.PollWaitSec != 25 {
		t.Fatalf("poll_wait_sec %d (inline comment must be stripped)", cfg.PollWaitSec)
	}
	if cfg.LogLevel != "debug" {
		t.Fatalf("log_level %q (must be lowercased)", cfg.LogLevel)
	}
	if cfg.ProgressSource != "both" || cfg.ProgressIntervalSec != 5 || cfg.WorkRetentionDays != 14 || cfg.InboxLimit != 8 {
		t.Fatalf("unexpected: %+v", cfg)
	}
	if cfg.TokenFile != "/srv/mig/state/token" {
		t.Fatalf("token_file must follow root_dir, got %q", cfg.TokenFile)
	}
	if len(cfg.Warnings) != 0 {
		t.Fatalf("unexpected warnings %v", cfg.Warnings)
	}
}

func TestEnvOverrides(t *testing.T) {
	p := write(t, "command_url = http://from-file:8000\npoll_wait_sec = 30\n")
	t.Setenv("MIG_COMMAND_URL", "http://from-env:8000")
	t.Setenv("MIG_POLL_WAIT_SEC", "5")
	t.Setenv("MIG_VM_ID", "vm-env-1")
	cfg, err := Load(p, false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.CommandURL != "http://from-env:8000" || cfg.PollWaitSec != 5 || cfg.VMID != "vm-env-1" {
		t.Fatalf("env override failed: %+v", cfg)
	}
}

func TestSecretsAreRefused(t *testing.T) {
	for _, line := range []string{"token = abc", "api_key=abc", "registration_secret = x", "db_password = x"} {
		if _, err := Load(write(t, line+"\n"), false); err == nil {
			t.Fatalf("%q must be refused", line)
		} else if !strings.Contains(err.Error(), "secrets live in state/") {
			t.Fatalf("%q: unexpected error %v", line, err)
		}
	}
	// ...but a path to a secret is fine.
	cfg, err := Load(write(t, "token_file = /srv/mig/state/token\n"), false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.TokenFile != "/srv/mig/state/token" {
		t.Fatalf("token_file %q", cfg.TokenFile)
	}
}

func TestUnknownKeyWarnsButLoads(t *testing.T) {
	cfg, err := Load(write(t, "command_url = http://h:8000\nfuture_key = 1\n"), false)
	if err != nil {
		t.Fatalf("an unknown key must not stop the agent from starting: %v", err)
	}
	if len(cfg.Warnings) != 1 || !strings.Contains(cfg.Warnings[0], "future_key") {
		t.Fatalf("warnings %v", cfg.Warnings)
	}
}

func TestInvalidValues(t *testing.T) {
	cases := map[string]string{
		"no equals sign":  "command_url\n",
		"not a number":    "poll_wait_sec = soon\n",
		"out of range":    "inbox_limit = 1000\n",
		"bad log level":   "log_level = loud\n",
		"bad progress":    "progress_source = telepathy\n",
		"bad scheme":      "command_url = ftp://h/\n",
		"no host":         "command_url = http:///x\n",
		"empty url":       "command_url =\n",
		"negative number": "poll_wait_sec = -1\n",
	}
	for name, body := range cases {
		if _, err := Load(write(t, body), false); err == nil {
			t.Fatalf("%s: expected an error for %q", name, body)
		}
	}
}

// ---------------------------------------------------------------------------
// V4 / V5 keys
// ---------------------------------------------------------------------------

func TestIdentityAndProgramDefaults(t *testing.T) {
	cfg, err := Load(filepath.Join(t.TempDir(), "absent.conf"), true)
	if err != nil {
		t.Fatal(err)
	}
	if !cfg.IdentityCheck {
		t.Fatal("the identity self-check must be on unless it is switched off")
	}
	if cfg.MetadataURL != DefaultMetadataURL || cfg.MetadataTimeoutSec != 2 {
		t.Fatalf("metadata defaults: %q %d", cfg.MetadataURL, cfg.MetadataTimeoutSec)
	}
	if cfg.RegisterPath != DefaultRegisterPath {
		t.Fatalf("register_path %q", cfg.RegisterPath)
	}
	if cfg.ProgramsFile != filepath.Join(DefaultRoot, "programs.conf") {
		t.Fatalf("programs_file %q", cfg.ProgramsFile)
	}
	if cfg.ProgressMode != "file" || cfg.ProgressStallTimeoutSec != 0 {
		t.Fatalf("progress defaults: %q %d", cfg.ProgressMode, cfg.ProgressStallTimeoutSec)
	}
	if cfg.ProgramKillGraceSec != 10 {
		t.Fatalf("program_kill_grace_sec %d, the plan says 10", cfg.ProgramKillGraceSec)
	}
	if cfg.ProgramLogMaxBytes != 64<<20 || cfg.ProgramLogKeep != 2 {
		t.Fatalf("log rotation defaults: %d x %d", cfg.ProgramLogMaxBytes, cfg.ProgramLogKeep)
	}
	if got := len(cfg.ConfigDriveList()); got < 2 {
		t.Fatalf("%d config drive candidates", got)
	}
}

func TestIdentityAndProgramKeysAreRead(t *testing.T) {
	p := write(t, `
identity_check = off
metadata_url = http://169.254.169.254/openstack/2018-08-27/meta_data.json
metadata_timeout_sec = 5
config_drive_paths = /mnt/config/openstack/latest/meta_data.json, /media/cd/meta_data.json
machine_id_file = /etc/machine-id
product_uuid_file = /sys/class/dmi/id/product_uuid
register_path = /requests/{request}/vms/{seq}/register
programs_file = /srv/mig/programs.conf
progress_mode = both
progress_stall_timeout_sec = 900
program_kill_grace_sec = 30
program_log_max_bytes = 1048576
program_log_keep = 3
`)
	cfg, err := Load(p, false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.IdentityCheck {
		t.Fatal("identity_check = off was not honoured")
	}
	if cfg.MetadataTimeoutSec != 5 || cfg.ProgressMode != "both" || cfg.ProgressStallTimeoutSec != 900 ||
		cfg.ProgramKillGraceSec != 30 || cfg.ProgramLogMaxBytes != 1048576 || cfg.ProgramLogKeep != 3 {
		t.Fatalf("%+v", cfg)
	}
	if cfg.RegisterPath != "/requests/{request}/vms/{seq}/register" {
		t.Fatalf("register_path %q", cfg.RegisterPath)
	}
	if cfg.ProgramsFile != "/srv/mig/programs.conf" {
		t.Fatalf("programs_file %q", cfg.ProgramsFile)
	}
	list := cfg.ConfigDriveList()
	if len(list) != 2 || list[1] != "/media/cd/meta_data.json" {
		t.Fatalf("config drive list %v (spaces around the commas must be trimmed)", list)
	}
}

func TestInvalidIdentityAndProgramValues(t *testing.T) {
	for _, body := range []string{
		"identity_check = maybe",
		"progress_mode = sometimes",
		"metadata_url = ftp://169.254.169.254/x",
		"register_path = api/v1/register",
		"program_kill_grace_sec = 0",
		"program_log_max_bytes = 10",
	} {
		if _, err := Load(write(t, body), false); err == nil {
			t.Fatalf("%q should not load", body)
		}
	}
}
