package config

import (
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The shipped agent.conf.example is what an installer copies and what an
// operator reads. If a key is renamed in code and not there, the agent starts
// with a warning nobody sees and the wrong value; this test makes that a
// build failure instead.
func TestShippedExampleParsesWithoutWarnings(t *testing.T) {
	_, thisFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Skip("cannot locate the source tree")
	}
	example := filepath.Join(filepath.Dir(thisFile), "..", "..", "agent.conf.example")
	cfg, err := Load(example, false)
	if err != nil {
		t.Fatalf("%s does not load: %v", example, err)
	}
	for _, w := range cfg.Warnings {
		if strings.Contains(w, "unknown key") {
			t.Fatalf("%s: %s", example, w)
		}
	}
	// A few values that the example documents as the defaults.
	if cfg.RootDir != DefaultRoot {
		t.Fatalf("root_dir %q", cfg.RootDir)
	}
	if !cfg.IdentityCheck {
		t.Fatal("the example must not ship with the identity self-check off")
	}
	if cfg.RegisterPath != DefaultRegisterPath {
		t.Fatalf("register_path %q, the example and the default have drifted", cfg.RegisterPath)
	}
	if cfg.MetadataURL != DefaultMetadataURL {
		t.Fatalf("metadata_url %q", cfg.MetadataURL)
	}
	// **`stdout` since 2026-09-28, not `file`.** The vendor program writes its
	// progress as stdout NDJSON and writes no progress file, so `file` made a
	// backup succeed with the progress stuck at 0 (measured: 1m46s, 0 updates).
	// The watchdog stays off by default - a program that is slow but alive must
	// not be killed for being quiet.
	if cfg.ProgressMode != "stdout" || cfg.ProgressStallTimeoutSec != 0 {
		t.Fatalf("progress_mode %q, stall %d", cfg.ProgressMode, cfg.ProgressStallTimeoutSec)
	}
	if cfg.ProgramLogMaxBytes != 64<<20 || cfg.ProgramLogKeep != 2 {
		t.Fatalf("program log %d x %d", cfg.ProgramLogMaxBytes, cfg.ProgramLogKeep)
	}
	// V6: the example and the code must agree on where reports go, or an
	// operator copying it reports into thin air.
	if cfg.ReportPath != DefaultReportPath || cfg.ReportProgressPath != DefaultReportProgressPath ||
		cfg.ReportReadyPath != DefaultReportReadyPath {
		t.Fatalf("report paths %q %q %q", cfg.ReportPath, cfg.ReportProgressPath, cfg.ReportReadyPath)
	}
	// b18 에서 5초 → 1초. 받는 쪽이 느렸을 때 묶어 둔 값이고 그 근거가 사라졌다
	// (왕복 5~6회 · 중앙값 6ms, 2026-10-06 실측). 이 값이 다시 5 로 보이면 되돌린
	// 것이므로 그 이유를 함께 적어야 한다.
	if cfg.ProgressSendSec != 1 || cfg.ProgressKeepaliveSec != 30 {
		t.Fatalf("progress cadence %ds / %ds", cfg.ProgressSendSec, cfg.ProgressKeepaliveSec)
	}
	// b18 에서 켠 둘. 꺼지면 그 명령의 출력이 화면에서 사라진다.
	if !cfg.StdoutTextReport || !cfg.StderrReport {
		t.Fatalf("stdout_text_report=%v stderr_report=%v", cfg.StdoutTextReport, cfg.StderrReport)
	}
	if !cfg.OutputUpload || cfg.OutputMaxBytes != 8*1024*1024 {
		t.Fatalf("output_upload=%v max=%d", cfg.OutputUpload, cfg.OutputMaxBytes)
	}
}
