package identity

import (
	"os"
	"sort"
	"strings"
)

// Stored is state/identity.json: what this VM was the last time the agent
// looked (plan §5.5 layer 2).
//
// Only fields that a disk restore cannot carry along are useful here. A
// restored image brings the *file* with it, so every field is compared
// against the live machine at boot; one difference means "this disk is not
// the machine it was written on".
type Stored struct {
	MachineUUID string `json:"machine_uuid"` // /etc/machine-id
	Request     string `json:"mig_request"`  // metadata meta.mig_request
	Seq         string `json:"mig_seq"`      // metadata meta.mig_seq
	Hostname    string `json:"hostname"`

	// ProductUUID (DMI) and InstanceUUID (metadata "uuid") are extra
	// evidence. They are optional because both are frequently unreadable -
	// the DMI file is 0400 root on modern kernels and there is no metadata
	// service on a hand-installed VM.
	ProductUUID  string `json:"product_uuid,omitempty"`
	InstanceUUID string `json:"instance_uuid,omitempty"`

	VMID      string `json:"vm_id,omitempty"`
	WrittenAt string `json:"written_at,omitempty"`
	AgentVer  string `json:"agent_version,omitempty"`
}

// Facts are the live values read from this machine.
//
// An empty string means **unknown**, never "empty": an unreadable DMI file
// and a VM without a metadata service both produce "" and both must be left
// out of the verdict rather than counted as a difference (the task's "DMI
// 파일은 권한이 없을 수 있습니다 ... 판정에서 제외").
type Facts struct {
	MachineUUID  string
	ProductUUID  string
	Hostname     string
	Request      string
	Seq          string
	InstanceUUID string

	// Notes records why a fact is unknown, for the log.
	Notes []string
}

// Prober reads the live facts. Every path is a field so that tests can point
// it at a temporary directory instead of /etc and /sys.
type Prober struct {
	MachineIDPath   string
	ProductUUIDPath string
	// MachineIDFallback is /var/lib/dbus/machine-id on distributions that
	// predate systemd (CentOS 6 has no /etc/machine-id).
	MachineIDFallback string
	Hostname          func() (string, error)
}

// NewProber returns a prober for the configured paths.
func NewProber(machineID, productUUID string) *Prober {
	return &Prober{
		MachineIDPath:     machineID,
		ProductUUIDPath:   productUUID,
		MachineIDFallback: "/var/lib/dbus/machine-id",
		Hostname:          os.Hostname,
	}
}

// Probe reads what it can. It never fails: an unreadable file is a note.
func (p *Prober) Probe(md *Metadata) Facts {
	var f Facts
	f.MachineUUID = p.readID(p.MachineIDPath, &f, "machine-id")
	if f.MachineUUID == "" && p.MachineIDFallback != "" {
		f.MachineUUID = p.readID(p.MachineIDFallback, &f, "machine-id(dbus)")
	}
	f.ProductUUID = p.readID(p.ProductUUIDPath, &f, "dmi product_uuid")
	hostname := p.Hostname
	if hostname == nil {
		hostname = os.Hostname
	}
	if h, err := hostname(); err == nil {
		f.Hostname = strings.TrimSpace(h)
	} else {
		f.Notes = append(f.Notes, "hostname unreadable: "+err.Error())
	}
	if md != nil {
		f.Request = md.Request
		f.Seq = md.Seq
		f.InstanceUUID = md.InstanceUUID
		if f.Hostname == "" {
			f.Hostname = md.Hostname
		}
	} else {
		f.Notes = append(f.Notes, "no metadata: mig_request/mig_seq unknown")
	}
	return f
}

func (p *Prober) readID(path string, f *Facts, what string) string {
	if path == "" {
		return ""
	}
	data, err := os.ReadFile(path)
	if err != nil {
		// Unreadable is "unknown", which is excluded from the verdict.
		f.Notes = append(f.Notes, what+" unknown ("+err.Error()+")")
		return ""
	}
	// DMI UUIDs differ in case between sysfs and dmidecode; normalise.
	return strings.ToLower(strings.TrimSpace(string(data)))
}

// Mismatch is one field that disagrees. The JSON names are the ones rest-api
// reads out of the registration body (REST_API_ENDPOINTS.md §3.3).
type Mismatch struct {
	Field  string `json:"field"`
	Stored string `json:"stored"`
	Now    string `json:"now"`
}

func (m Mismatch) String() string {
	return m.Field + ": stored " + quote(m.Stored) + ", now " + quote(m.Now)
}

func quote(s string) string {
	if s == "" {
		return `""`
	}
	return `"` + s + `"`
}

// Compare returns the fields that are known on both sides and differ.
//
// Rules, in order of importance:
//   - unknown now (unreadable DMI, no metadata service) -> skipped, with a
//     note. A fact we cannot read must never condemn the VM.
//   - unknown when stored (written before that source existed) -> skipped;
//     the value is simply learned on the next write.
//
// The returned skipped entries are **bare field names**, because rest-api
// matches them against the field names it knows ("skipped 항목은 불일치로 치지
// 않는다"). A decorated string like "machine_uuid (not readable now)" would
// never match and the whole exemption would silently stop working. The reason
// belongs in the log, not on the wire.
func Compare(stored Stored, now Facts) (diffs []Mismatch, skipped []string) {
	type pair struct {
		field  string
		stored string
		now    string
	}
	for _, p := range []pair{
		{"machine_uuid", stored.MachineUUID, now.MachineUUID},
		{"product_uuid", stored.ProductUUID, now.ProductUUID},
		{"mig_request", stored.Request, now.Request},
		{"mig_seq", stored.Seq, now.Seq},
		{"instance_uuid", stored.InstanceUUID, now.InstanceUUID},
		{"hostname", stored.Hostname, now.Hostname},
	} {
		switch {
		case p.stored == "" && p.now == "":
			continue
		case p.now == "", p.stored == "":
			skipped = append(skipped, p.field)
		case p.stored != p.now:
			diffs = append(diffs, Mismatch{Field: p.field, Stored: p.stored, Now: p.now})
		}
	}
	return diffs, skipped
}

// Unknown lists the facts this machine did not give up, by the same names
// Compare uses. It does not need a stored identity, which is the point: on a
// first registration there is nothing to compare against, but rest-api still
// has to know that machine_uuid was **unreadable** rather than merely absent
// from the comparison. CentOS 6 has no /etc/machine-id at all and reports it
// here on every single registration.
func (f Facts) Unknown() []string {
	var out []string
	for _, p := range []struct{ field, value string }{
		{"machine_uuid", f.MachineUUID},
		{"product_uuid", f.ProductUUID},
		{"instance_uuid", f.InstanceUUID},
		{"mig_request", f.Request},
		{"mig_seq", f.Seq},
		{"hostname", f.Hostname},
	} {
		if p.value == "" {
			out = append(out, p.field)
		}
	}
	return out
}

// mergeNames unions two name lists, keeping them sorted and unique so that
// two identical machines produce an identical registration body.
func mergeNames(a, b []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, list := range [][]string{a, b} {
		for _, name := range list {
			if name == "" || seen[name] {
				continue
			}
			seen[name] = true
			out = append(out, name)
		}
	}
	sort.Strings(out)
	return out
}

// Record turns the live facts into what gets written to state/identity.json.
// Known values overwrite, unknown values keep whatever was there: losing a
// fact because a file was briefly unreadable would weaken the next check.
func Record(prev Stored, now Facts, vmID, agentVersion, at string) Stored {
	out := prev
	if now.MachineUUID != "" {
		out.MachineUUID = now.MachineUUID
	}
	if now.ProductUUID != "" {
		out.ProductUUID = now.ProductUUID
	}
	if now.Hostname != "" {
		out.Hostname = now.Hostname
	}
	if now.Request != "" {
		out.Request = now.Request
	}
	if now.Seq != "" {
		out.Seq = now.Seq
	}
	if now.InstanceUUID != "" {
		out.InstanceUUID = now.InstanceUUID
	}
	out.VMID = vmID
	out.AgentVer = agentVersion
	out.WrittenAt = at
	return out
}
