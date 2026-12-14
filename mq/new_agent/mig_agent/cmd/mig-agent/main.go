// Command mig-agent is the agent installed on a client VM.
//
//	mig-agent run      [-c agent.conf]   poll the MQ inbox and run commands
//	mig-agent version  [--json]          print the version and the User-Agent
//	mig-agent status   [-c agent.conf]   print the persisted state, offline
//
// Increments V1-V6 are implemented: configuration, logging, atomic state,
// signals, the inbox long-poll with ack and backoff, duplicate suppression,
// the identity chain (metadata, registration, boot-time self-check), the
// execution of the bundled portable programs and the reporting pipeline
// (started / progress / done / failed / interrupted, queued in
// state/outbox.jsonl until rest-api takes them). A kind with no program in
// programs.conf is still acknowledged with a failure rather than left to
// block the VM's queue.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"mig-agent/internal/agent"
	"mig-agent/internal/backoff"
	"mig-agent/internal/config"
	"mig-agent/internal/fileutil"
	"mig-agent/internal/identity"
	"mig-agent/internal/inventory"
	"mig-agent/internal/logging"
	"mig-agent/internal/mqclient"
	"mig-agent/internal/program"
	"mig-agent/internal/report"
	"mig-agent/internal/sigctx"
	"mig-agent/internal/state"
	"mig-agent/internal/version"
)

const usage = `mig-agent %s

usage:
  mig-agent run     [-c <agent.conf>] [-foreground]
  mig-agent version [--json]
  mig-agent status  [-c <agent.conf>] [--json]
  mig-agent inventory [-c <agent.conf>] [--json]   이 VM 의 하드웨어·OS·디스크·네트워크

Configuration file: %s (every key can be overridden by MIG_<KEY>).
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintf(os.Stderr, usage, version.String(), config.DefaultPath)
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "run":
		err = runCmd(os.Args[2:])
	case "version", "--version", "-version", "-v":
		err = versionCmd(os.Args[2:])
	case "inventory":
		err = inventoryCmd(os.Args[2:])
	case "status":
		err = statusCmd(os.Args[2:])
	case "help", "--help", "-h":
		fmt.Printf(usage, version.String(), config.DefaultPath)
		return
	default:
		fmt.Fprintf(os.Stderr, "mig-agent: unknown subcommand %q\n", os.Args[1])
		fmt.Fprintf(os.Stderr, usage, version.String(), config.DefaultPath)
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "mig-agent: %v\n", err)
		os.Exit(1)
	}
}

// ---------------------------------------------------------------------------
// version
// ---------------------------------------------------------------------------

func versionCmd(args []string) error {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	asJSON := fs.Bool("json", false, "print as JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *asJSON {
		return printJSON(map[string]string{
			"product":    version.Product,
			"version":    version.Version,
			"build":      version.Build,
			"user_agent": version.UserAgent(),
			"protocol":   version.Protocol,
		})
	}
	fmt.Println(version.Long())
	fmt.Printf("user_agent: %s\n", version.UserAgent())
	fmt.Printf("protocol:   %s\n", version.Protocol)
	return nil
}

// ---------------------------------------------------------------------------
// run
// ---------------------------------------------------------------------------

func runCmd(args []string) error {
	fs := flag.NewFlagSet("run", flag.ContinueOnError)
	confPath := fs.String("c", defaultConfPath(), "path to agent.conf")
	foreground := fs.Bool("foreground", false, "also write the log to stderr")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := config.Load(*confPath, true)
	if err != nil {
		return err
	}
	level, err := logging.ParseLevel(cfg.LogLevel)
	if err != nil {
		return err
	}
	layout := state.NewLayout(cfg.RootDir)
	if err := layout.Ensure(); err != nil {
		return fmt.Errorf("cannot prepare %s: %w", cfg.RootDir, err)
	}
	opts := logging.Options{Path: cfg.LogFile, Level: level}
	if *foreground {
		opts.Stderr = os.Stderr
	}
	log, err := logging.New(opts)
	if err != nil {
		return fmt.Errorf("cannot open the log: %w", err)
	}
	defer log.Close()

	// The enrolment token is never logged. It is registered for redaction
	// before anything else can put it in a message.
	if token, rerr := fileutil.ReadTrimmed(cfg.TokenFile); rerr == nil && token != "" {
		log.AddSecret(token)
		log.Infof("enrolment token present at %s (not shown)", cfg.TokenFile)
	}

	log.Infof("%s starting: %s", version.Long(), cfg)
	if cfg.Path == "" {
		log.Warnf("no configuration file was read; running on defaults")
	}
	for _, w := range cfg.Warnings {
		log.Warnf("%s: %s", *confPath, w)
	}

	ctx, stop := sigctx.WithSignals(context.Background(), func(s os.Signal, n int) {
		if n == 1 {
			log.Infof("signal %s received; finishing the current command and stopping", s)
			return
		}
		log.Warnf("signal %s received again (%d); exiting now", s, n)
		_ = log.Close()
		os.Exit(1)
	})
	defer stop()

	// V4. The identity check runs before any state is read: if this disk is a
	// restore of another VM, state/ is moved aside here and everything below
	// starts from an empty one (plan §5.5 layer 2).
	ident := newIdentityManager(cfg, layout, log)
	idRes, err := resolveIdentity(ctx, cfg, ident, log)
	if err != nil {
		return err
	}
	vmID := idRes.VMID

	// **A restored disk carries the source VM's addresses.** Everything below
	// is built from cfg.CommandURL / cfg.ReportURL, so this is the last
	// moment at which they can still be corrected.
	recoverAddressesFromMetadata(ctx, cfg, idRes, log)

	inbox, err := state.LoadInbox(layout.InboxFile())
	if err != nil {
		dst, qerr := state.Quarantine(layout.InboxFile(), time.Now())
		log.Errorf("%v; moved to %s and restarting from seq 0", err, dst)
		if qerr != nil {
			return fmt.Errorf("corrupt %s and it cannot be moved aside: %v", layout.InboxFile(), qerr)
		}
		inbox = state.Inbox{}
	}

	// A cursor counted against another management VM is not a cursor. Drop it
	// before the first poll, or `nSeq > after` hides every command the new
	// queue issues and the job hangs without an error line (state.Inbox).
	if next, why := inbox.ForBackend(cfg.CommandURL); why != "" {
		log.Warnf("inbox: starting from seq 0 - %s", why)
		if err := state.SaveInbox(layout.InboxFile(), next, time.Now()); err != nil {
			log.Errorf("cannot store the reset cursor in %s: %v", layout.InboxFile(), err)
		}
		inbox = next
	} else {
		inbox = next
	}

	retention := time.Duration(cfg.WorkRetentionDays) * 24 * time.Hour
	seen, err := state.OpenSeen(layout.SeenFile(), retention, time.Now)
	if err != nil {
		return fmt.Errorf("cannot read %s: %w", layout.SeenFile(), err)
	}
	if seen.BadLines() > 0 {
		log.Warnf("%s: %d unreadable line(s) skipped", layout.SeenFile(), seen.BadLines())
	}
	if dropped, err := seen.Prune(); err != nil {
		log.Errorf("cannot prune %s: %v", layout.SeenFile(), err)
	} else if dropped > 0 {
		log.Infof("%s: %d record(s) older than %d day(s) removed", layout.SeenFile(), dropped, cfg.WorkRetentionDays)
	}
	log.Infof("state: after=%d, %d command(s) remembered", inbox.After, seen.Len())

	// V6. The reporter is built before the restart sweep, because the sweep's
	// verdicts are themselves reports: whatever the previous run left running
	// is told to rest-api before this run takes a single new command.
	reporter, closeReport := newReporter(cfg, layout, log, vmID, ident)
	defer closeReport()
	reporter.Start(ctx)

	// V5. Commands that were running when the agent stopped are settled now,
	// before the first poll can redeliver them.
	if done, interrupted := agent.RecoverJobs(layout, seen, reporter, vmID, log, time.Now, state.RootUUID()); done+interrupted > 0 {
		log.Infof("restart recovery: %d command(s) completed by an expected reboot, %d interrupted",
			done, interrupted)
	}
	// The "재부팅 완료 콜" of REST_API_ENDPOINTS.md §3.3 - /report/v1/ready, not
	// a registration. **This is not inside the branch above**: a recovery that
	// reboots does so after its program has exited, so the restart sweep finds
	// nothing to recover and would send nothing (measured 2026-09-29).
	agent.ReportReadyAfterReboot(layout, reporter, vmID, log, time.Now, state.RootUUID())
	if removed, err := state.PruneJobs(layout.JobsDir(), retention, time.Now()); err != nil {
		log.Errorf("cannot prune %s: %v", layout.JobsDir(), err)
	} else if removed > 0 {
		log.Infof("%s: %d finished job record(s) removed", layout.JobsDir(), removed)
	}

	// V11. What this machine is made of - the platform's server_basic /
	// server_disk / server_partition / server_network rows. It runs here,
	// right after the agent knows its vm_id, so a fresh install describes
	// itself without anyone asking. Collection is cheap (files under /proc
	// and /sys) and sending is the outbox's problem, so this never blocks
	// the poll loop.
	if cfg.Inventory {
		inv := &inventory.Service{
			Sources:      inventory.Default(),
			Sink:         reporter,
			StatePath:    layout.InventoryFile(),
			VMID:         vmID,
			AgentVersion: version.String(),
			Interval:     time.Duration(cfg.InventoryIntervalSec) * time.Second,
			Log:          log.Infof,
			Now:          time.Now,
		}
		go inv.Run(ctx)
	} else {
		log.Infof("inventory: off (inventory = off)")
	}

	handlers, err := buildHandlers(cfg, layout, log, ident, reporter)
	if err != nil {
		return err
	}

	client := mqclient.New(mqclient.Options{BaseURL: cfg.CommandURL, VMID: vmID})
	runner := agent.New(agent.Options{
		Config:   cfg,
		Log:      log,
		Client:   client,
		Layout:   layout,
		Seen:     seen,
		Identity: ident,
		Handlers: handlers,
		Report:   reporter,
		After:    inbox.After,
		// 0 in the config means "off"; the runner reads a negative value as
		// off, so translate here rather than overloading 0 in two places.
		CancelPollInterval: cancelInterval(cfg.CancelPollSec),
	})

	// The handlers need the id the client is actually using: a 403
	// vm_id_mismatch can replace it while the loop is running.
	for _, h := range handlers {
		if ph, ok := h.(*agent.ProgramHandler); ok {
			ph.VMID = client.VMID
		}
	}

	err = runner.Run(ctx)
	client.CloseIdle()
	closeReport()
	if err != nil {
		return err
	}
	log.Infof("stopped cleanly at seq %d", runner.After())
	return nil
}

// ---------------------------------------------------------------------------
// status
// ---------------------------------------------------------------------------

// inventoryCmd prints what the agent would report about this machine. It
// sends nothing: it is for the operator standing on a VM asking "what does
// the agent see here?", which is the first question when a row in
// server_basic looks wrong.
func inventoryCmd(args []string) error {
	fs := flag.NewFlagSet("inventory", flag.ContinueOnError)
	confPath := fs.String("c", defaultConfPath(), "path to agent.conf")
	asJSON := fs.Bool("json", false, "print the document that would be sent")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := config.Load(*confPath, true)
	if err != nil {
		return err
	}
	layout := state.NewLayout(cfg.RootDir)
	vmID := cfg.VMID
	if vmID == "" {
		if id, err := state.ReadVMID(layout.VMFile()); err == nil {
			vmID = id
		}
	}
	svc := &inventory.Service{
		Sources: inventory.Default(), VMID: vmID, AgentVersion: version.String(),
		StatePath: layout.InventoryFile(), Now: time.Now,
	}
	r := svc.Collect()
	if *asJSON {
		data, err := json.MarshalIndent(r, "", "  ")
		if err != nil {
			return err
		}
		fmt.Println(string(data))
		return nil
	}
	fmt.Printf("%-14s %s\n", "hostname", r.Basic.Hostname)
	fmt.Printf("%-14s %s %s\n", "os", r.Basic.OSName, r.Basic.OSVersion)
	fmt.Printf("%-14s %s\n", "kernel", r.Basic.KernelVersion)
	fmt.Printf("%-14s %s x%d\n", "cpu", r.Basic.CPUModel, r.Basic.CPUCount)
	fmt.Printf("%-14s %s\n", "memory", humanBytes(r.Basic.MemoryBytes))
	fmt.Printf("%-14s %s %s (%s)\n", "hardware", r.Basic.Manufacturer, r.Basic.Model, r.Basic.SystemType)
	fmt.Printf("%-14s %s\n", "product uuid", orNone(r.Basic.ProductUUID))
	fmt.Printf("%-14s %s\n", "addresses", orNone(r.Basic.PrivateIPs))
	for _, d := range r.Disks {
		fmt.Printf("disk  %-8s %10s  %-6s %s %s\n", d.Device, humanBytes(d.SizeBytes),
			orNone(d.Label), d.Vendor, d.Model)
	}
	for _, p := range r.Partitions {
		usage := ""
		if p.MountPoint != "" {
			usage = fmt.Sprintf("  %s on %s, %s used", p.FileSystem, p.MountPoint, humanBytes(p.UsedBytes))
		}
		fmt.Printf("part  %-8s %10s%s\n", p.Device, humanBytes(p.SizeBytes), usage)
	}
	for _, n := range r.Networks {
		fmt.Printf("nic   %-8s %-16s %-16s gw %s  %s\n", n.Name, orNone(n.IP), orNone(n.Netmask),
			orNone(n.Gateway), n.MAC)
	}
	for _, note := range r.Notes {
		fmt.Println("note: " + note)
	}
	return nil
}

// progressSelector turns the two configuration keys into the filter the
// stdout progress mode uses. Nil means "every parsable line is progress",
// which is the old behaviour and right for a program that prints nothing but
// progress.
func progressSelector(cfg *config.Config) *program.LineSelector {
	if cfg.ProgressEventKey == "" || len(cfg.ProgressEventValues) == 0 {
		return nil
	}
	return &program.LineSelector{Key: cfg.ProgressEventKey, Values: cfg.ProgressEventValues}
}

// failureSelector recognises the lines by which a program announces its own
// failure. Without it a program that exits 0 after failing is recorded as a
// success - and the first time anyone finds out is the restore.
func failureSelector(cfg *config.Config) *program.LineSelector {
	sel := &program.LineSelector{}
	if cfg.ProgramFailureKey != "" && len(cfg.ProgramFailureValues) > 0 {
		sel.Key, sel.Values = cfg.ProgramFailureKey, cfg.ProgramFailureValues
	}
	for _, rule := range cfg.ProgramFailureWhen {
		eq := strings.Index(rule, "=")
		if eq <= 0 {
			continue // a rule without "=" says nothing; the config check reports it
		}
		sel.Rules = append(sel.Rules, program.LineRule{
			Key:   strings.TrimSpace(rule[:eq]),
			Value: strings.TrimSpace(rule[eq+1:]),
		})
	}
	if sel.Key == "" && len(sel.Rules) == 0 {
		return nil
	}
	return sel
}

func humanBytes(n uint64) string {
	switch {
	case n == 0:
		return "-"
	case n >= 1<<40:
		return fmt.Sprintf("%.1f TiB", float64(n)/float64(uint64(1)<<40))
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GiB", float64(n)/float64(uint64(1)<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MiB", float64(n)/float64(uint64(1)<<20))
	}
	return fmt.Sprintf("%d B", n)
}

func orNone(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func statusCmd(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	confPath := fs.String("c", defaultConfPath(), "path to agent.conf")
	asJSON := fs.Bool("json", false, "print as JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := config.Load(*confPath, true)
	if err != nil {
		return err
	}
	layout := state.NewLayout(cfg.RootDir)
	out := map[string]interface{}{
		"version":     version.String(),
		"user_agent":  version.UserAgent(),
		"config_file": cfg.Path,
		"command_url": cfg.CommandURL,
		"report_url":  cfg.ReportURL,
		"report_path": cfg.ReportPath,
		"root_dir":    cfg.RootDir,
		"log_file":    cfg.LogFile,
	}
	vmID, verr := resolveVMID(cfg)
	if verr != nil {
		out["vm_id_error"] = verr.Error()
	} else {
		out["vm_id"] = vmID
	}
	if inbox, err := state.LoadInbox(layout.InboxFile()); err != nil {
		out["after_error"] = err.Error()
	} else {
		out["after"] = inbox.After
		out["cursor_updated_at"] = inbox.UpdatedAt
		out["last_command_id"] = inbox.LastCommandID
		out["cursor_backend"] = inbox.Backend
	}
	if seen, err := state.OpenSeen(layout.SeenFile(), 0, time.Now); err != nil {
		out["seen_error"] = err.Error()
	} else {
		out["seen"] = seen.Len()
	}
	if outbox, err := report.OpenOutbox(layout.OutboxFile(), cfg.OutboxMaxEvents, 0, time.Now); err != nil {
		out["outbox_error"] = err.Error()
	} else {
		out["outbox"] = outbox.Len()
		if outbox.BadLines() > 0 {
			out["outbox_unreadable"] = outbox.BadLines()
		}
	}
	if data, rerr := os.ReadFile(layout.IdentityFile()); rerr == nil {
		var stored identity.Stored
		if json.Unmarshal(data, &stored) == nil {
			out["identity_hostname"] = stored.Hostname
			out["identity_request"] = stored.Request
			out["identity_seq"] = stored.Seq
			out["identity_written_at"] = stored.WrittenAt
		}
	} else {
		out["identity_file"] = "absent"
	}
	if jobs, bad, jerr := state.LoadJobs(layout.JobsDir()); jerr == nil {
		running := 0
		for _, j := range jobs {
			if j.Status == state.JobRunning {
				running++
			}
		}
		out["jobs"] = len(jobs)
		out["jobs_running"] = running
		if bad > 0 {
			out["jobs_unreadable"] = bad
		}
	}
	verifier := program.NewVerifier(layout.BinDir(), layout.PortableDir(), layout.ManifestFile())
	if reg, rerr := program.LoadRegistry(cfg.ProgramsFile, verifier); rerr == nil {
		out["programs_file"] = cfg.ProgramsFile
		out["kinds"] = strings.Join(reg.Kinds(), ",")
	} else {
		out["programs_error"] = rerr.Error()
	}

	// The token is only ever reported as present/absent, never printed.
	if _, err := os.Stat(cfg.TokenFile); err == nil {
		out["token_file"] = "present"
	} else {
		out["token_file"] = "absent"
	}
	if *asJSON {
		return printJSON(out)
	}
	for _, k := range []string{"version", "user_agent", "config_file", "root_dir", "command_url", "report_url", "report_path",
		"vm_id", "vm_id_error", "identity_hostname", "identity_request", "identity_seq",
		"identity_written_at", "identity_file", "after", "cursor_updated_at", "last_command_id",
		"seen", "seen_error", "after_error", "outbox", "outbox_error", "outbox_unreadable",
		"jobs", "jobs_running", "jobs_unreadable",
		"programs_file", "kinds", "programs_error", "token_file", "log_file"} {
		if v, ok := out[k]; ok {
			fmt.Printf("%-18s %v\n", k, v)
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

func defaultConfPath() string {
	if p := os.Getenv("MIG_AGENT_CONF"); p != "" {
		return p
	}
	return config.DefaultPath
}

// recoverAddressesFromMetadata puts the addresses back after a restore.
//
// ## The problem
//
// A recovery writes the source VM's disk image onto the target and the
// machine boots **that** filesystem, so everything the agent keeps on disk
// becomes the source's copy - `agent.conf` included. The clone then polls and
// reports to the *source's* addresses. Measured 2026-10-15 (migration 74,
// first run with source and target on different networks): the recovery
// succeeded, but the restored VM long-polled `http://127.0.0.1:8000` because
// that is what the source was installed with, so it never came back and the
// migration failed with "waited 627s for the reboot". The VM was alive the
// whole time. **This is not a tunnel artefact**: with source `10.1.1.6` and
// target `10.77.0.102` no single address works for both.
//
// ## Why metadata, and why not the registration answer
//
// Instance metadata belongs to the **instance**, not to the disk, so
// `mig_server`/`mig_report` survive the restore - that is also why the clone
// still knows its own vm_id. A server-sent redirect cannot help here: the
// clone would have to reach the server to be told, and its report_url is the
// source's too (74 was installed with `--report-url http://127.0.0.1:13000`).
// Metadata is the only address that can bootstrap from nothing.
//
// ## Why only on a restored boot
//
// `Quarantined` is set when the self-check found this disk is not the machine
// its state was written on and moved state/ aside. Keying on that keeps the
// rule as narrow as it can be: an ordinary VM behaves exactly as before, a
// hand-installed VM has no metadata at all (ErrNoMetadata is "nothing here",
// not a failure), and a VM whose metadata is stale stays fixable from
// agent.conf. Preferring metadata always would take that last escape away.
func recoverAddressesFromMetadata(ctx context.Context, cfg *config.Config, res identity.Result, log *logging.Logger) {
	if res.Quarantined == "" {
		return // not a restored disk: agent.conf is this machine's own
	}
	md := identity.FirstMetadata(ctx, metadataSources(cfg))
	if md == nil {
		log.Errorf("this disk is a restore (state moved to %s) and no instance metadata "+
			"could be read, so the addresses in agent.conf are the source VM's: "+
			"command_url %q, report_url %q. They are almost certainly wrong here.",
			res.Quarantined, cfg.CommandURL, cfg.ReportURL)
		return
	}
	// **Said out loud, both when it changes something and when it does not.**
	// A silent address swap is worse than a wrong address: the next person
	// reads agent.conf, sees one value and watches another one being used.
	if md.Server != "" && md.Server != cfg.CommandURL {
		log.Infof("restored disk: command_url %q (agent.conf, the source VM's) -> %q (metadata mig_server)",
			cfg.CommandURL, md.Server)
		cfg.CommandURL = strings.TrimRight(md.Server, "/")
	}
	if md.Report != "" && md.Report != cfg.ReportURL {
		log.Infof("restored disk: report_url %q (agent.conf, the source VM's) -> %q (metadata mig_report)",
			cfg.ReportURL, md.Report)
		cfg.ReportURL = strings.TrimRight(md.Report, "/")
	}
	if md.Server == "" && md.Report == "" {
		log.Errorf("this disk is a restore (state moved to %s) and its metadata carries no "+
			"mig_server/mig_report, so agent.conf keeps the source VM's addresses: "+
			"command_url %q, report_url %q", res.Quarantined, cfg.CommandURL, cfg.ReportURL)
	}
}

// metadataSources is the acquisition order of plan §2.6. It is its own
// function because the restored-image address recovery reads the same sources
// a second time (recoverAddressesFromMetadata).
func metadataSources(cfg *config.Config) []identity.Source {
	var sources []identity.Source
	if cfg.MetadataURL != "" {
		sources = append(sources, identity.NewHTTPSource(cfg.MetadataURL,
			time.Duration(cfg.MetadataTimeoutSec)*time.Second))
	}
	if paths := cfg.ConfigDriveList(); len(paths) > 0 {
		sources = append(sources, identity.NewConfigDriveSource(paths))
	}
	return sources
}

// newIdentityManager assembles increment V4 from its interchangeable parts:
// the metadata sources in the order of plan §2.6, the registration adapter
// (one file, because the rest-api contract is not agreed yet) and the prober
// that reads this machine's fingerprints.
func newIdentityManager(cfg *config.Config, layout state.Layout, log *logging.Logger) *identity.Manager {
	return identity.NewManager(identity.Options{
		Layout:       layout,
		Sources:      metadataSources(cfg),
		Prober:       identity.NewProber(cfg.MachineIDFile, cfg.ProductUUIDFile),
		Registrar:    identity.NewHTTPRegistrar(cfg.ReportURL, cfg.RegisterPath, version.UserAgent()),
		ConfigVMID:   cfg.VMID,
		TokenFile:    cfg.TokenFile,
		VMIDFile:     cfg.VMIDFile,
		AgentVersion: version.String(),
		Enabled:      cfg.IdentityCheck,
		Log:          log.Infof,
		AddSecret:    log.AddSecret,
	})
}

// newReporter assembles increment V6: the durable queue (state/outbox.jsonl),
// the one adapter that knows the wire format, and the retry loop.
//
// An agent with no report_url still journals everything: the events stay in
// the outbox (bounded by outbox_max_events) so that filling in report_url
// later is all it takes to see what happened in the meantime.
func newReporter(cfg *config.Config, layout state.Layout, log *logging.Logger, vmID string,
	ident *identity.Manager) (*report.Reporter, func()) {
	retention := time.Duration(cfg.ReportRetentionDays) * 24 * time.Hour
	outbox, err := report.OpenOutbox(layout.OutboxFile(), cfg.OutboxMaxEvents, retention, time.Now)
	if err != nil {
		// A journal that cannot be read must not stop the agent from working:
		// move it aside and carry on with an empty one.
		dst, qerr := state.Quarantine(layout.OutboxFile(), time.Now())
		log.Errorf("cannot read %s: %v; moved to %s", layout.OutboxFile(), err, dst)
		if qerr != nil {
			log.Errorf("cannot move %s aside: %v", layout.OutboxFile(), qerr)
		}
		outbox, _ = report.OpenOutbox(layout.OutboxFile(), cfg.OutboxMaxEvents, retention, time.Now)
	}
	if outbox != nil && outbox.BadLines() > 0 {
		log.Warnf("%s: %d unreadable line(s) skipped", layout.OutboxFile(), outbox.BadLines())
	}
	var sender report.Sender
	http := report.NewHTTPSender(cfg.ReportURL, cfg.ReportPath, version.UserAgent(),
		time.Duration(cfg.ReportTimeoutSec)*time.Second)
	http.ProgressPath, http.ReadyPath = cfg.ReportProgressPath, cfg.ReportReadyPath
	http.ResourcesPath = cfg.ReportResourcesPath
	// Every report carries the VM's token; registration issues it and
	// rest-api may hand back a replacement at any time (§3.3).
	http.Token = func() string {
		tok, err := fileutil.ReadTrimmed(cfg.TokenFile)
		if err != nil {
			return ""
		}
		return tok
	}
	http.OnRotate = func(tok string) {
		log.AddSecret(tok)
		if err := state.WriteToken(cfg.TokenFile, tok); err != nil {
			log.Errorf("rest-api rotated this VM's token but it cannot be stored in %s: %v "+
				"(the old one keeps being sent until it is refused)", cfg.TokenFile, err)
			return
		}
		log.Infof("rest-api rotated this VM's token (stored in %s)", cfg.TokenFile)
	}
	if http.Configured() {
		sender = http
		// The path is a template ({command_id} and friends), so the log shows
		// it as configured rather than filled in with a zero command id.
		log.Infof("reports go to %s%s (progress %s, queued in %s)",
			cfg.ReportURL, cfg.ReportPath, cfg.ReportProgressPath, layout.OutboxFile())
	} else {
		log.Warnf("report_url is not set: nothing is sent to rest-api, reports only pile up in %s",
			layout.OutboxFile())
	}
	b := backoff.New()
	b.Max = time.Duration(cfg.ReportRetryMaxSec) * time.Second
	r := report.New(report.Options{
		Outbox: outbox, Sender: sender, Log: log.Warnf, Now: time.Now, Backoff: b,
		ProgressInterval:       time.Duration(cfg.ProgressSendSec) * time.Second,
		ProgressKeepalive:      time.Duration(cfg.ProgressKeepaliveSec) * time.Second,
		ProgressQueueMax:       cfg.ProgressQueueMax,
		ProgressStderrQueueMax: cfg.ProgressStderrQueueMax,
		ProgressBatchMax:       cfg.ProgressBatchMax,
		// 401 means the token was revoked or expired: register again, which
		// issues a new one. The queued reports stay queued and go out with it.
		OnUnauthorized: func() {
			ctx, cancel := context.WithTimeout(context.Background(), identityRecheckTimeout)
			defer cancel()
			if _, err := ident.Verify(ctx, identity.ReasonTokenRejected); err != nil {
				log.Errorf("registering again after a 401 failed: %v", err)
			}
		},
	})
	r.Prune()
	if n := r.Pending(); n > 0 {
		log.Infof("%d report(s) from the previous run are waiting in %s", n, layout.OutboxFile())
	}
	return r, func() {
		r.Close()
		http.CloseIdle()
	}
}

// identityRecheckTimeout bounds the re-registration triggered by a 401. It is
// generous: the alternative is reports piling up in the outbox.
const identityRecheckTimeout = 60 * time.Second

// identityAttempts is how often startup registration is retried before the
// process gives up and lets the service manager restart it. rest-api may
// simply not be up yet when a freshly provisioned VM boots.
const identityAttempts = 5

func resolveIdentity(ctx context.Context, cfg *config.Config, mgr *identity.Manager, log *logging.Logger) (identity.Result, error) {
	b := backoff.New()
	for attempt := 1; ; attempt++ {
		res, err := mgr.Verify(ctx, identity.ReasonStartup)
		if err == nil && res.VMID != "" {
			log.Infof("vm id %s (from %s)%s", res.VMID, res.Source, quarantineNote(res))
			return res, nil
		}
		if ctx.Err() != nil {
			return identity.Result{}, fmt.Errorf("stopped before a vm id could be obtained")
		}
		if err == nil {
			err = fmt.Errorf("no vm id could be obtained")
		}
		if attempt >= identityAttempts {
			return identity.Result{}, fmt.Errorf("cannot establish this VM's identity after %d attempts: %w "+
				"(vm_id_file %s, report_url %q, metadata_url %q)",
				attempt, err, cfg.VMIDFile, cfg.ReportURL, cfg.MetadataURL)
		}
		d := b.Next()
		log.Errorf("identity: %v; retrying in %s (attempt %d of %d)", err, d.Round(time.Second), attempt, identityAttempts)
		if agent.SleepCtx(ctx, d) != nil {
			return identity.Result{}, fmt.Errorf("stopped before a vm id could be obtained")
		}
	}
}

func quarantineNote(res identity.Result) string {
	if res.Quarantined == "" {
		return ""
	}
	return " after the previous state was quarantined in " + res.Quarantined
}

// buildHandlers turns programs.conf into the handler registry (V5). A kind
// without a program is simply absent, which the poll loop answers with
// "unknown kind" + ack - never with silence, because silence blocks the
// whole queue of this VM (plan §9 risk 5).
func buildHandlers(cfg *config.Config, layout state.Layout, log *logging.Logger, ident *identity.Manager,
	sink report.Sink) (map[string]agent.Handler, error) {
	verifier := program.NewVerifier(layout.BinDir(), layout.PortableDir(), layout.ManifestFile())
	reg, err := program.LoadRegistry(cfg.ProgramsFile, verifier)
	if err != nil {
		return nil, fmt.Errorf("cannot read %s: %w", cfg.ProgramsFile, err)
	}
	for _, w := range reg.Warnings {
		log.Warnf("%s", w)
	}
	runner := program.NewRunner(program.Options{
		Verifier:         verifier,
		ProgressInterval: time.Duration(cfg.ProgressIntervalSec) * time.Second,
		ProgressMode:     cfg.ProgressMode,
		ProgressSelector: progressSelector(cfg),
		FailureWhen:      failureSelector(cfg),

		DirectReport: cfg.ProgressSource == "program" || cfg.ProgressSource == "both",
		ReportURL:    cfg.ReportURL,
		StallTimeout: time.Duration(cfg.ProgressStallTimeoutSec) * time.Second,
		KillGrace:    time.Duration(cfg.ProgramKillGraceSec) * time.Second,
		LogMaxBytes:  int64(cfg.ProgramLogMaxBytes),
		LogKeep:      cfg.ProgramLogKeep,
		Log:          log.Infof,
	})
	handlers := map[string]agent.Handler{}
	for _, kind := range reg.Kinds() {
		prog, _ := reg.Lookup(kind)
		handlers[kind] = &agent.ProgramHandler{
			Program: prog, Runner: runner, Layout: layout, Log: log,
			VMID: ident.VMID, AgentRoot: cfg.RootDir,
			Report: sink,
			// "program" means the program POSTs its own progress; the agent
			// still owns started/done/failed (decision D-C).
			ForwardProgress:   cfg.ProgressSource == "agent" || cfg.ProgressSource == "both",
			ForwardStderr:     cfg.StderrReport,
			ForwardStdoutText: cfg.StdoutTextReport,
			UploadOutput:      cfg.OutputUpload,
			OutputMaxBytes:    int64(cfg.OutputMaxBytes),
			MountPointMax:     cfg.MountPointMax,
		}
	}
	if len(handlers) == 0 {
		log.Warnf("no command kind is mapped to a program in %s; every command will be acknowledged "+
			"with \"unknown kind\"", cfg.ProgramsFile)
	} else {
		log.Infof("%d command kind(s) from %s: %v", len(handlers), cfg.ProgramsFile, reg.Kinds())
	}
	return handlers, nil
}

// resolveVMID reads the VM id and checks it against the server's VM_ID_RE, so
// that a bad id is a clear startup error instead of an endless 400 loop.
func resolveVMID(cfg *config.Config) (string, error) {
	id := cfg.VMID
	if id == "" {
		var err error
		id, err = state.ReadVMID(cfg.VMIDFile)
		if err != nil {
			if os.IsNotExist(err) {
				return "", fmt.Errorf("no vm id: %s does not exist. Registration with rest-api arrives in "+
					"increment V4; until then write it there (or set MIG_VM_ID)", cfg.VMIDFile)
			}
			return "", fmt.Errorf("cannot read %s: %w", cfg.VMIDFile, err)
		}
	}
	if !state.ValidVMID(id) {
		return "", fmt.Errorf("vm id %q does not match the server's %s", id, state.VMIDRe.String())
	}
	return id, nil
}

func printJSON(v interface{}) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	fmt.Println(string(data))
	return nil
}

// cancelInterval maps the config's seconds to the runner's duration, where
// **0 means off**. The runner uses a negative value for off so that a zero
// Options value still gets the default - two different conventions on purpose,
// translated in one place.
func cancelInterval(sec int) time.Duration {
	if sec <= 0 {
		return -1
	}
	return time.Duration(sec) * time.Second
}
