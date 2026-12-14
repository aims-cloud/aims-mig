package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"mig-agent/internal/config"
	"mig-agent/internal/identity"
	"mig-agent/internal/logging"
)

// metadataServer answers the one document the agent reads at boot.
func metadataServer(t *testing.T, body string) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	return srv.URL
}

func testLogger(t *testing.T) *logging.Logger {
	t.Helper()
	log, err := logging.New(logging.Options{
		Level: logging.LevelInfo, Path: filepath.Join(t.TempDir(), "agent.log"), Stderr: io.Discard,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = log.Close() })
	return log
}

func testConfig(metadataURL string) *config.Config {
	cfg := config.Defaults()
	cfg.MetadataURL = metadataURL
	cfg.CommandURL = "http://127.0.0.1:8000" // what a restore leaves behind
	cfg.ReportURL = "http://127.0.0.1:13000" // migration 74's real values
	cfg.ConfigDrivePaths = ""                // metadata service only, in this test
	return cfg
}

const metadataWithAddresses = `{"uuid": "inst-1", "hostname": "mig-target",
  "meta": {"mig_token": "t", "mig_server": "http://10.77.0.102:8000",
           "mig_report": "http://10.77.0.102:3000", "mig_request": "req-1"}}`

// **The rule is deliberately narrow: only a restored disk.** An ordinary VM
// must behave exactly as it did before this existed, because agent.conf is
// the escape hatch for a VM whose metadata is stale or wrong. Keying on
// anything broader would take that away.
func TestAnOrdinaryBootKeepsTheAddressesInAgentConf(t *testing.T) {
	cfg := testConfig(metadataServer(t, metadataWithAddresses))
	// Quarantined == "": the self-check found nothing to move aside.
	recoverAddressesFromMetadata(context.Background(), cfg, identity.Result{VMID: "vm-1"}, testLogger(t))

	if cfg.CommandURL != "http://127.0.0.1:8000" || cfg.ReportURL != "http://127.0.0.1:13000" {
		t.Fatalf("an ordinary boot had its addresses rewritten: command_url %q, report_url %q",
			cfg.CommandURL, cfg.ReportURL)
	}
}

// A recovery replaces the root filesystem, so agent.conf on the restored disk
// holds the **source** VM's addresses. Measured 2026-10-15 (migration 74):
// the restored VM long-polled 127.0.0.1:8000 because that is what the source
// was installed with, and never came back. Instance metadata belongs to the
// instance rather than to the disk, so it is the one copy that survives.
func TestARestoredBootTakesTheAddressesFromMetadata(t *testing.T) {
	cfg := testConfig(metadataServer(t, metadataWithAddresses))
	res := identity.Result{VMID: "vm-1", Quarantined: "state.orphan.20261015T0509Z"}
	recoverAddressesFromMetadata(context.Background(), cfg, res, testLogger(t))

	if cfg.CommandURL != "http://10.77.0.102:8000" {
		t.Fatalf("command_url %q, want the metadata's mig_server", cfg.CommandURL)
	}
	if cfg.ReportURL != "http://10.77.0.102:3000" {
		t.Fatalf("report_url %q, want the metadata's mig_report", cfg.ReportURL)
	}
}

// Metadata that cannot be read, or that carries no addresses, must leave
// agent.conf alone rather than blank the addresses out. A hand-installed VM
// has no metadata service at all and that is not a failure - but if such a
// disk is ever restored somewhere, an empty command_url would turn a wrong
// address into no address, and the agent would not start.
func TestARestoredBootWithoutMetadataChangesNothing(t *testing.T) {
	for _, tc := range []struct{ name, body string }{
		{"no metadata service", ""}, // the server answers nothing usable
		{"metadata without the mig keys", `{"uuid": "inst-1", "meta": {"other": "x"}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			url := metadataServer(t, tc.body)
			if tc.body == "" {
				url = "http://127.0.0.1:1" // nothing listening
			}
			cfg := testConfig(url)
			res := identity.Result{VMID: "vm-1", Quarantined: "state.orphan.20261015T0509Z"}
			recoverAddressesFromMetadata(context.Background(), cfg, res, testLogger(t))

			if cfg.CommandURL != "http://127.0.0.1:8000" || cfg.ReportURL != "http://127.0.0.1:13000" {
				t.Fatalf("addresses changed with nothing to change them to: "+
					"command_url %q, report_url %q", cfg.CommandURL, cfg.ReportURL)
			}
		})
	}
}
