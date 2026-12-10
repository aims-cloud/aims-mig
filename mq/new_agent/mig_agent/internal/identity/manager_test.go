package identity

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mig-agent/internal/state"
)

// containsName reports whether a name is in the list, exactly.
func containsName(list []string, want string) bool {
	for _, got := range list {
		if got == want {
			return true
		}
	}
	return false
}

// readTrimmedFile is the test's own reader so the assertion does not depend
// on the helper the code under test uses.
func readTrimmedFile(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(data)), nil
}

// Increment V4. The vm/fakeRegistrar/metadataServer harness lives in
// harness_test.go; every test below is one rule of plan §2.6 or §5.5.

const (
	testUUID  = "aaaa-1111-bbbb-2222"
	testToken = "enrol-secret-token"
)

func goodMeta() string { return metaDoc(testUUID, "web-01", testToken, "req-8f3c12", "1") }

// ---------------------------------------------------------------------------
// the vm_id acquisition chain (plan §2.6)
// ---------------------------------------------------------------------------

func TestMetadataServiceLeadsToRegistrationAndVMJSON(t *testing.T) {
	v := newVM(t)
	srv := metadataServer(t, goodMeta(), 0)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	tokenFile := filepath.Join(v.layout.StateDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("file-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var secrets []string

	m := v.manager(Options{
		Sources:   []Source{NewHTTPSource(srv.URL, 2*time.Second)},
		Registrar: reg, Enabled: true,
		AddSecret: func(s string) { secrets = append(secrets, s) },
	})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if res.VMID != "vm-0142" || !res.Registered || res.Source != "registration" {
		t.Fatalf("result %+v", res)
	}
	if v.readVMID() != "vm-0142" {
		t.Fatalf("vm.json holds %q", v.readVMID())
	}
	if reg.count() != 1 {
		t.Fatalf("%d registration calls", reg.count())
	}
	call := reg.last()
	// The metadata token wins over state/token, and the four provisioning
	// values (TOFU_PROV.md §3) reach rest-api.
	if call.Token != testToken {
		t.Fatalf("token %q: the metadata token must be used", call.Token)
	}
	if call.Request != "req-8f3c12" || call.Seq != "1" || call.InstanceUUID != testUUID {
		t.Fatalf("registration request %+v", call)
	}
	// A first boot has no stored identity to compare, so rest-api is told
	// no_vm_id rather than startup (REST_API_ENDPOINTS.md §3.3).
	if call.MachineUUID == "" || call.Hostname != "web-01" || call.Reason != ReasonNoVMID {
		t.Fatalf("registration request %+v", call)
	}
	if call.OS == "" || call.Arch == "" || call.AgentVersion == "" {
		t.Fatalf("registration request %+v", call)
	}
	// A token that came from the metadata is not the agent's to delete.
	if _, err := os.Stat(tokenFile); err != nil {
		t.Fatalf("state/token was removed although the token came from the metadata: %v", err)
	}
	st := v.readIdentityFile()
	if st.Request != "req-8f3c12" || st.Seq != "1" || st.Hostname != "web-01" || st.MachineUUID == "" {
		t.Fatalf("identity.json %+v", st)
	}
	if st.VMID != "vm-0142" || st.WrittenAt == "" {
		t.Fatalf("identity.json %+v", st)
	}
	if len(secrets) == 0 || secrets[0] != testToken {
		t.Fatalf("the enrolment token was not registered for redaction: %v", secrets)
	}
	if strings.Contains(v.logText(), testToken) {
		t.Fatalf("the enrolment token reached the log:\n%s", v.logText())
	}
}

func TestStateTokenIsUsedAndRemovedWhenTheMetadataHasNone(t *testing.T) {
	v := newVM(t)
	tokenFile := filepath.Join(v.layout.StateDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("file-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	reg := &fakeRegistrar{}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if reg.count() != 1 || reg.last().Token != "file-token" {
		t.Fatalf("calls %d, token %q", reg.count(), reg.last().Token)
	}
	// Plan §6: the enrolment token is deleted once it has been used.
	if _, err := os.Stat(tokenFile); !os.IsNotExist(err) {
		t.Fatalf("state/token still exists after a successful registration: %v", err)
	}
}

func TestConfigDriveIsUsedWhenTheMetadataServiceIsUnreachable(t *testing.T) {
	v := newVM(t)
	drive := filepath.Join(v.root, "mnt", "config", "openstack", "latest")
	if err := os.MkdirAll(drive, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(drive, "meta_data.json"), []byte(goodMeta()), 0o644); err != nil {
		t.Fatal(err)
	}
	// Nothing answers on 169.254.169.254 here. The short timeout is what
	// keeps a hand-installed VM from stalling at boot.
	dead := NewHTTPSource("http://127.0.0.1:1/openstack/latest/meta_data.json", 300*time.Millisecond)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0143"}}

	start := time.Now()
	m := v.manager(Options{
		Sources: []Source{dead, NewConfigDriveSource([]string{
			filepath.Join(v.root, "nope", "meta_data.json"),
			filepath.Join(drive, "meta_data.json"),
		})},
		Registrar: reg, Enabled: true,
	})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if elapsed := time.Since(start); elapsed > 5*time.Second {
		t.Fatalf("falling through to the config drive took %v", elapsed)
	}
	if res.VMID != "vm-0143" || !res.Registered {
		t.Fatalf("result %+v", res)
	}
	if reg.last().Request != "req-8f3c12" {
		t.Fatalf("the config drive metadata did not reach registration: %+v", reg.last())
	}
	if !strings.Contains(v.logText(), "metadata source failed") {
		t.Fatalf("the unreachable metadata service was not reported:\n%s", v.logText())
	}
}

func TestMetadataTimeoutIsShortAndNotFatal(t *testing.T) {
	v := newVM(t)
	// A metadata service that answers far too slowly is the same as none.
	slow := metadataServer(t, goodMeta(), 3*time.Second)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0144"}}
	start := time.Now()
	m := v.manager(Options{
		Sources:   []Source{NewHTTPSource(slow.URL, 300*time.Millisecond)},
		Registrar: reg, Enabled: true,
	})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("the metadata timeout was not honoured: %v", elapsed)
	}
	if res.VMID != "vm-0144" {
		t.Fatalf("the agent did not carry on without metadata: %+v", res)
	}
	if reg.last().Request != "" {
		t.Fatalf("registration invented metadata: %+v", reg.last())
	}
}

func TestExistingVMJSONWinsAndNothingIsRegistered(t *testing.T) {
	v := newVM(t)
	v.writeVMID("vm-9999")
	reg := &fakeRegistrar{}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if res.VMID != "vm-9999" || res.Source != "state/vm.json" || res.Registered {
		t.Fatalf("result %+v", res)
	}
	if reg.count() != 0 {
		t.Fatal("an existing vm id must not be re-registered")
	}
}

func TestUnusableVMJSONFallsThroughToRegistration(t *testing.T) {
	v := newVM(t)
	if err := os.WriteFile(v.layout.VMFile(), []byte(`{"vm_id":"not a valid id!"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	reg := &fakeRegistrar{vmIDs: []string{"vm-0150"}}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if res.VMID != "vm-0150" || !res.Registered {
		t.Fatalf("result %+v", res)
	}
}

func TestConfigVMIDIsTheLastStepAndPinsTheIdentity(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{}
	m := v.manager(Options{Registrar: reg, Enabled: true, ConfigVMID: "vm-manual-1"})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if res.VMID != "vm-manual-1" || res.Source != "agent.conf" {
		t.Fatalf("result %+v", res)
	}
	if reg.count() != 0 {
		t.Fatal("a configured vm id must never be registered")
	}
	if st := v.readIdentityFile(); st.VMID != "vm-manual-1" {
		t.Fatalf("identity.json %+v", st)
	}
}

func TestRegistrationAnswerIsCheckedAgainstTheServerRegex(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"not a valid id!"}}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err == nil {
		t.Fatalf("a vm id the MQ would reject was accepted: %+v", res)
	}
	if !strings.Contains(err.Error(), state.VMIDRe.String()) {
		t.Fatalf("error %v", err)
	}
	if v.readVMID() != "" {
		t.Fatalf("an invalid vm id was stored: %q", v.readVMID())
	}
}

func TestRegistrationFailureIsReportedNotInvented(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{err: fmt.Errorf("connection refused")}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err == nil || res.VMID != "" {
		t.Fatalf("res %+v err %v", res, err)
	}
	if v.readVMID() != "" {
		t.Fatal("a vm id appeared out of a failed registration")
	}
}

func TestNoRegistrarIsAClearError(t *testing.T) {
	v := newVM(t)
	m := v.manager(Options{Enabled: true})
	if _, err := m.Verify(context.Background(), ReasonStartup); err == nil ||
		!strings.Contains(err.Error(), "registrar") {
		t.Fatalf("error %v", err)
	}
}

// ---------------------------------------------------------------------------
// the self-check (plan §5.5 layer 2)
// ---------------------------------------------------------------------------

func TestTamperedIdentityQuarantinesStateAndReRegisters(t *testing.T) {
	v := newVM(t)
	srv := metadataServer(t, goodMeta(), 0)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142", "vm-0777"}}
	opts := func() Options {
		return Options{Sources: []Source{NewHTTPSource(srv.URL, 2*time.Second)}, Registrar: reg, Enabled: true}
	}
	if _, err := v.manager(opts()).Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	// State the restored disk would carry with it.
	if err := os.WriteFile(v.layout.SeenFile(),
		[]byte(`{"command_id":1,"outcome":"done","at":"2026-09-21T00:00:00Z"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := state.SaveInbox(v.layout.InboxFile(), state.Inbox{After: 7}, time.Now()); err != nil {
		t.Fatal(err)
	}

	// The restore: the same disk, a different machine.
	v.setMachineID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
	res, err := v.manager(opts()).Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if res.Quarantined == "" {
		t.Fatalf("state was not quarantined: %+v\n%s", res, v.logText())
	}
	if len(res.Mismatches) != 1 || res.Mismatches[0].Field != "machine_uuid" {
		t.Fatalf("mismatches %+v", res.Mismatches)
	}
	if res.VMID != "vm-0777" || !res.Registered || !res.Changed {
		t.Fatalf("the VM did not re-register: %+v", res)
	}
	// The self-check found a mismatch, which is exactly what rest-api counts
	// as "the agent's first defence did not run" (§3.3).
	if reg.last().PreviousVMID != "vm-0142" || reg.last().Reason != ReasonIdentityMismatch {
		t.Fatalf("rest-api was not told which identity was abandoned: %+v", reg.last())
	}
	if len(reg.last().Mismatch) != 1 || reg.last().Mismatch[0].Field != "machine_uuid" ||
		reg.last().Mismatch[0].Stored == "" || reg.last().Mismatch[0].Now == "" {
		t.Fatalf("the mismatch detail did not reach rest-api: %+v", reg.last().Mismatch)
	}
	orphans := v.orphanDirs()
	if len(orphans) != 1 {
		t.Fatalf("orphan directories %v", orphans)
	}
	// The old cursor and journal are out of state/ but kept as evidence.
	if _, err := os.Stat(v.layout.InboxFile()); !os.IsNotExist(err) {
		t.Fatalf("the old cursor survived in state/: %v", err)
	}
	for _, name := range []string{"inbox.json", "seen.jsonl", "vm.json"} {
		if _, err := os.Stat(filepath.Join(orphans[0], name)); err != nil {
			t.Fatalf("%s was not kept in the orphan directory: %v", name, err)
		}
	}
	if v.readVMID() != "vm-0777" {
		t.Fatalf("vm.json holds %q", v.readVMID())
	}
	if !strings.Contains(v.logText(), "MISMATCH machine_uuid") {
		t.Fatalf("log:\n%s", v.logText())
	}
}

func TestUnreadableDMIUUIDIsExcludedFromTheVerdict(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	if _, err := v.manager(Options{Registrar: reg, Enabled: true}).Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	if st := v.readIdentityFile(); st.ProductUUID == "" {
		t.Fatalf("the DMI uuid was not recorded: %+v", st)
	}
	// It becomes unreadable - the normal case on a modern kernel (0400 root).
	v.hideProductUUID()
	res, err := v.manager(Options{Registrar: reg, Enabled: true}).Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if res.Quarantined != "" || len(res.Mismatches) != 0 {
		t.Fatalf("an unreadable DMI uuid was treated as a difference: %+v\n%s", res, v.logText())
	}
	// The field is named in the log and, more importantly, in the
	// registration body - rest-api exempts a skipped field from its verdict
	// by matching the name, so the name has to travel bare.
	if !strings.Contains(v.logText(), "not compared: [product_uuid]") {
		t.Fatalf("the skipped field was not reported:\n%s", v.logText())
	}
	// (The wire format is asserted in TestAFirstRegistrationStillSaysWhatItCouldNotRead:
	// this second Verify finds the stored vm id and does not register at all.)
	// The known value is kept, so the check works again once it is readable.
	if st := v.readIdentityFile(); st.ProductUUID == "" {
		t.Fatalf("the known value was lost: %+v", st)
	}
}

// CentOS 6 is inside the support floor (2026-09-21) and has no
// /etc/machine-id. The self-check must keep working on the other facts.
func TestMissingMachineIDStillAllowsTheSelfCheck(t *testing.T) {
	v := newVM(t)
	if err := os.Remove(v.machineIDPath); err != nil {
		t.Fatal(err)
	}
	srv := metadataServer(t, goodMeta(), 0)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142", "vm-0777"}}
	m := v.manager(Options{Sources: []Source{NewHTTPSource(srv.URL, 2*time.Second)}, Registrar: reg, Enabled: true})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("a VM without /etc/machine-id could not start: %v\n%s", err, v.logText())
	}
	if res.VMID != "vm-0142" {
		t.Fatalf("result %+v", res)
	}
	if st := v.readIdentityFile(); st.MachineUUID != "" {
		t.Fatalf("a machine uuid was invented: %+v", st)
	}
	if !strings.Contains(v.logText(), "machine-id unknown") {
		t.Fatalf("the missing machine-id was not reported:\n%s", v.logText())
	}

	// A restore is still caught - by mig_request this time.
	other := metadataServer(t, metaDoc(testUUID, "web-01", testToken, "req-otherreq", "1"), 0)
	res2, err := v.manager(Options{
		Sources: []Source{NewHTTPSource(other.URL, 2*time.Second)}, Registrar: reg, Enabled: true,
	}).Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatalf("%v\n%s", err, v.logText())
	}
	if res2.Quarantined == "" || len(res2.Mismatches) == 0 || res2.Mismatches[0].Field != "mig_request" {
		t.Fatalf("a VM without machine-id was not checked by its other facts: %+v\n%s", res2, v.logText())
	}
	if res2.VMID != "vm-0777" {
		t.Fatalf("the VM did not re-register: %+v", res2)
	}
}

func TestInstanceUUIDChangeIsAMismatch(t *testing.T) {
	v := newVM(t)
	first := metadataServer(t, goodMeta(), 0)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142", "vm-0777"}}
	if _, err := v.manager(Options{
		Sources: []Source{NewHTTPSource(first.URL, 2*time.Second)}, Registrar: reg, Enabled: true,
	}).Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	// Same disk, same machine-id file, but the cloud says it is another
	// instance: exactly what a restore into a new VM looks like.
	second := metadataServer(t, metaDoc("cccc-9999", "web-01", testToken, "req-8f3c12", "1"), 0)
	res, err := v.manager(Options{
		Sources: []Source{NewHTTPSource(second.URL, 2*time.Second)}, Registrar: reg, Enabled: true,
	}).Verify(context.Background(), ReasonVMIDMismatch)
	if err != nil {
		t.Fatal(err)
	}
	if res.Quarantined == "" || res.VMID != "vm-0777" {
		t.Fatalf("result %+v\n%s", res, v.logText())
	}
	if reg.last().Reason != ReasonIdentityMismatch {
		t.Fatalf("the re-registration did not carry the reason: %+v", reg.last())
	}
	if len(reg.last().Mismatch) != 1 || reg.last().Mismatch[0].Field != "instance_uuid" {
		t.Fatalf("mismatch detail %+v", reg.last().Mismatch)
	}
}

func TestHostnameChangeAloneIsAMismatch(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0001", "vm-0002"}}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	v.hostname = "web-02"
	res, err := m.Verify(context.Background(), ReasonVMIDMismatch)
	if err != nil {
		t.Fatal(err)
	}
	if res.Quarantined == "" || res.VMID != "vm-0002" || !res.Changed {
		t.Fatalf("result %+v\n%s", res, v.logText())
	}
	if m.Calls() != 2 || m.VMID() != "vm-0002" || m.Last().VMID != "vm-0002" {
		t.Fatalf("manager state: calls %d vmid %q last %+v", m.Calls(), m.VMID(), m.Last())
	}
}

func TestFirstBootWithoutStoredIdentityIsNotAMismatch(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	res, err := v.manager(Options{Registrar: reg, Enabled: true}).Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if res.Quarantined != "" || len(res.Mismatches) != 0 {
		t.Fatalf("a first boot was treated as a restore: %+v", res)
	}
}

func TestSelfCheckCanBeDisabled(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	if _, err := v.manager(Options{Registrar: reg, Enabled: true}).Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	v.setMachineID("cccccccccccccccccccccccccccccccc")
	res, err := v.manager(Options{Registrar: reg, Enabled: false}).Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if res.Quarantined != "" {
		t.Fatalf("identity_check = off still quarantined the state: %+v", res)
	}
	if res.VMID != "vm-0142" {
		t.Fatalf("the stored id was not kept: %+v", res)
	}
	if !strings.Contains(v.logText(), "self-check disabled") {
		t.Fatalf("log:\n%s", v.logText())
	}
}

func TestManagerSatisfiesCheckerAndVerifier(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	var c Checker = v.manager(Options{Registrar: reg, Enabled: true})
	if err := c.Recheck(context.Background(), ReasonVMIDMismatch); err != nil {
		t.Fatal(err)
	}
	var vf Verifier = v.manager(Options{Registrar: reg, Enabled: true})
	if _, err := vf.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
}

func TestVMIDFileOverrideIsHonoured(t *testing.T) {
	v := newVM(t)
	custom := filepath.Join(v.root, "elsewhere-vm.json")
	reg := &fakeRegistrar{vmIDs: []string{"vm-0142"}}
	m := v.manager(Options{Registrar: reg, Enabled: true, VMIDFile: custom})
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	if id, err := state.ReadVMID(custom); err != nil || id != "vm-0142" {
		t.Fatalf("vm_id_file override ignored: %q %v", id, err)
	}
	if _, err := os.Stat(v.layout.VMFile()); !os.IsNotExist(err) {
		t.Fatalf("state/vm.json was written although vm_id_file points elsewhere: %v", err)
	}
}

// REST_API_ENDPOINTS.md §3.3: the registration answer issues this VM's
// long-lived token, and every later report carries it. Before that contract
// existed the agent deleted state/token after registering - doing that now
// would leave it unable to report at all.
func TestTheTokenIssuedByRestAPIReplacesTheEnrolmentToken(t *testing.T) {
	v := newVM(t)
	md := metadataServer(t, goodMeta(), 0)
	reg := &fakeRegistrar{token: "vm-long-lived-token"}
	tokenFile := filepath.Join(v.layout.StateDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("enrol-secret-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m := v.manager(Options{
		Sources: []Source{NewHTTPSource(md.URL, time.Second)}, Registrar: reg,
		TokenFile: tokenFile, Enabled: true,
	})
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	got, err := readTrimmedFile(tokenFile)
	if err != nil {
		t.Fatalf("%s was removed although rest-api issued a token: %v", tokenFile, err)
	}
	if got != "vm-long-lived-token" {
		t.Fatalf("token file holds %q", got)
	}
	info, err := os.Stat(tokenFile)
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("%s is %o, a token must not be readable by others", tokenFile, perm)
	}
}

// Without a token in the answer the old rule still applies: the one-time
// enrolment token has done its job and is removed (plan §6).
func TestWithoutAnIssuedTokenTheEnrolmentTokenIsStillRemoved(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{}
	tokenFile := filepath.Join(v.layout.StateDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("enrol-secret-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	m := v.manager(Options{Registrar: reg, TokenFile: tokenFile, Enabled: true})
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(tokenFile); !os.IsNotExist(err) {
		t.Fatalf("%s survived a registration that issued nothing (err %v)", tokenFile, err)
	}
}

// A first registration has nothing to compare against, but rest-api still has
// to learn which facts this machine could not produce: CentOS 6 has no
// /etc/machine-id, so "machine_uuid is unknown" is a permanent property of
// that VM, not a one-off. Sending nothing would read as "the agent did not
// mention it this time" (rest-api's own note, 2026-09-22).
func TestAFirstRegistrationStillSaysWhatItCouldNotRead(t *testing.T) {
	v := newVM(t)
	v.hideProductUUID()
	if err := os.Remove(v.machineIDPath); err != nil {
		t.Fatal(err)
	}
	reg := &fakeRegistrar{}
	m := v.manager(Options{Registrar: reg, Enabled: true})
	m.opts.Prober.MachineIDFallback = ""
	if _, err := m.Verify(context.Background(), ReasonStartup); err != nil {
		t.Fatal(err)
	}
	last := reg.last()
	for _, want := range []string{"machine_uuid", "product_uuid", "instance_uuid"} {
		if !containsName(last.Skipped, want) {
			t.Fatalf("skipped %v does not name %q", last.Skipped, want)
		}
	}
	// Bare names only: a decorated string would never match the field names
	// rest-api knows, and its exemption would silently stop working.
	for _, got := range last.Skipped {
		if strings.ContainsAny(got, " ()") {
			t.Fatalf("skipped entry %q is decorated; rest-api matches bare field names", got)
		}
	}
	if len(last.Mismatch) != 0 {
		t.Fatalf("a first registration cannot have mismatches: %+v", last.Mismatch)
	}
}

// A refused token must lead to a new one. The agent stores its vm_id in
// state/vm.json and normally stops there - but on token_rejected that shortcut
// is a deadlock: the report keeps getting 401, the 401 asks for a
// re-registration, and the re-registration returns the stored id without ever
// talking to rest-api. The real VM sat in that loop for three minutes on
// 2026-09-28 before this was found.
func TestARefusedTokenRegistersAgainInsteadOfReusingTheStoredID(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{token: "vm-token-2"}
	v.writeVMID("vm-0142")

	m := v.manager(Options{Registrar: reg, Enabled: false})
	res, err := m.Verify(context.Background(), ReasonTokenRejected)
	if err != nil {
		t.Fatal(err)
	}
	if reg.count() != 1 {
		t.Fatalf("%d registration(s): a refused token must produce a new one", reg.count())
	}
	if last := reg.last(); last.Reason != ReasonTokenRejected {
		t.Fatalf("reason %q", last.Reason)
	}
	// rest-api matches the VM by the id it already gave us, so it has to be
	// in the request.
	if last := reg.last(); last.PreviousVMID != "vm-0142" {
		t.Fatalf("previous_vm_id %q - rest-api cannot tell which VM this is", last.PreviousVMID)
	}
	if !res.Registered {
		t.Fatalf("result %+v", res)
	}
}

// Every other reason still takes the shortcut: registering on each boot would
// churn tokens and rows for nothing.
func TestAStartupCheckStillUsesTheStoredID(t *testing.T) {
	v := newVM(t)
	reg := &fakeRegistrar{}
	v.writeVMID("vm-0142")

	m := v.manager(Options{Registrar: reg, Enabled: false})
	res, err := m.Verify(context.Background(), ReasonStartup)
	if err != nil {
		t.Fatal(err)
	}
	if reg.count() != 0 {
		t.Fatalf("%d registration(s) on a normal start", reg.count())
	}
	if res.VMID != "vm-0142" || res.Source != "state/vm.json" {
		t.Fatalf("result %+v", res)
	}
}
