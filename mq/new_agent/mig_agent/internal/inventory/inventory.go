// Server inventory: what this machine is, collected at install time and sent
// to rest-api (increment V11).
//
// ==========================================================================
//
//	THE SHAPE OF THIS DOCUMENT IS NOT OURS TO INVENT.
//
// ==========================================================================
//
// The platform already has tables for it - `server_basic`, `server_disk`,
// `server_partition`, `server_network` in cloud_dr_manager (db/init/
// 10-api-server-schema.sql). Every field below exists because one of those
// columns needs filling. When a column has no field here, it is because the
// agent cannot honestly know it:
//
//   - `sIPAddress` ("접속된 Public IP") is what rest-api sees as the source
//     address of the request. A VM behind NAT cannot know it.
//   - `nUserID`/`nGroupID`/`nCenterID`/`nLicenseID` are the platform's own
//     bookkeeping, and the 2026-09-21 decision removed the user concept.
//   - `nSystemMode`/`nCSMType` describe the VM's role in a migration, which
//     rest-api decides, not the VM.
//
// Everything is read from /proc and /sys. No shell, no external tools: the
// agent must run on a stripped CentOS 6 image where `lsblk`, `dmidecode` and
// `ip` may all be missing, and shelling out is forbidden anyway (plan §5).
// Anything unreadable is left empty rather than guessed - an empty field
// means "this VM could not tell", which is different from a wrong value.
package inventory

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"sort"
	"strings"
)

// Report is the whole document sent to POST /report/v1/resources.
type Report struct {
	Schema     string      `json:"schema"`
	VMID       string      `json:"vm_id"`
	At         string      `json:"at"`
	Basic      Basic       `json:"basic"`
	Disks      []Disk      `json:"disks"`
	Partitions []Partition `json:"partitions"`
	Networks   []Network   `json:"networks"`

	// Notes say what could not be read and why. They are for the operator
	// looking at a half-empty inventory, not for the machine.
	Notes []string `json:"notes,omitempty"`
}

// Basic fills server_basic.
type Basic struct {
	Hostname      string `json:"hostname"`                 // sHostName
	OSName        string `json:"os_name,omitempty"`        // nOS is a code; rest-api maps this
	OSVersion     string `json:"os_version,omitempty"`     // sOSVersion
	KernelVersion string `json:"kernel_version,omitempty"` // sKernelVersion
	Arch          string `json:"arch,omitempty"`
	CPUModel      string `json:"cpu_model,omitempty"`     // sCPUName
	CPUCount      int    `json:"cpu_count,omitempty"`     // sNumberOfProcessors
	MemoryBytes   uint64 `json:"memory_bytes,omitempty"`  // sTotalPhysicalMemory
	Manufacturer  string `json:"manufacturer,omitempty"`  // sManufacturer (DMI sys_vendor)
	Model         string `json:"model,omitempty"`         // sModel (DMI product_name)
	SystemType    string `json:"system_type,omitempty"`   // sSystemType (physical/virtual)
	ProductUUID   string `json:"product_uuid,omitempty"`  // sProductID (DMI UUID)
	MachineUUID   string `json:"machine_uuid,omitempty"`  // /etc/machine-id
	AgentVersion  string `json:"agent_version,omitempty"` // sAgentVersion
	PrivateIPs    string `json:"private_ips,omitempty"`   // sPrivateIPAddress, "|" separated
}

// Disk fills server_disk. One entry per whole block device.
type Disk struct {
	Device     string `json:"device"`           // sDevice, e.g. "sda"
	Number     int    `json:"number"`           // nDiskNum, the order we found it in
	SizeBytes  uint64 `json:"size_bytes"`       // sDiskSize
	Label      string `json:"label,omitempty"`  // nDiskType: "gpt" | "mbr" | ""
	Model      string `json:"model,omitempty"`  // sDiskCaption / sProduct
	Vendor     string `json:"vendor,omitempty"` // sVender
	Rotational *bool  `json:"rotational,omitempty"`
}

// Partition fills server_partition.
type Partition struct {
	Device     string `json:"device"`                // sDevice, e.g. "sda1"
	DiskNumber int    `json:"disk_number"`           // nDiskNum - which Disk it sits on
	Number     int    `json:"number"`                // nPartitionNum
	SizeBytes  uint64 `json:"size_bytes"`            // nPartSize
	UsedBytes  uint64 `json:"used_bytes,omitempty"`  // nPartUsed - mounted only
	FreeBytes  uint64 `json:"free_bytes,omitempty"`  // nPartFree - mounted only
	FileSystem string `json:"filesystem,omitempty"`  // sFileSystem
	MountPoint string `json:"mount_point,omitempty"` // sLetter on Windows, path here
}

// Network fills server_network. One entry per interface address.
type Network struct {
	Name    string `json:"name"`              // sNetworkName
	MAC     string `json:"mac,omitempty"`     // sMacaddress
	IP      string `json:"ip,omitempty"`      // sIPAddress
	Netmask string `json:"netmask,omitempty"` // sSubnet
	Gateway string `json:"gateway,omitempty"` // sGateway
	// Virtual marks an interface with no hardware behind it - a docker
	// bridge, a VPN tunnel, a veth pair. They are reported (someone
	// debugging a VM wants to see them) but kept out of the machine's
	// address list, because "this server's IP" must not come back as
	// 172.17.0.1.
	Virtual bool `json:"virtual,omitempty"`
}

// Fingerprint is a hash of everything except the timestamp. It answers the
// only question worth asking on every start: "is this still the machine we
// already told rest-api about?" - so an unchanged VM sends nothing.
func (r Report) Fingerprint() string {
	copy := r
	copy.At = ""
	copy.VMID = ""
	copy.Notes = nil
	data, err := json.Marshal(copy)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// note appends a reason something is missing, keeping the list sorted and
// free of duplicates so the fingerprint of two equal machines matches.
func (r *Report) note(text string) {
	for _, existing := range r.Notes {
		if existing == text {
			return
		}
	}
	r.Notes = append(r.Notes, text)
	sort.Strings(r.Notes)
}

// String is the one-line summary the agent logs.
func (r Report) String() string {
	parts := []string{
		"host=" + orDash(r.Basic.Hostname),
		"os=" + orDash(strings.TrimSpace(r.Basic.OSName+" "+r.Basic.OSVersion)),
		"kernel=" + orDash(r.Basic.KernelVersion),
	}
	return strings.Join(parts, " ") +
		" disks=" + itoa(len(r.Disks)) +
		" partitions=" + itoa(len(r.Partitions)) +
		" nics=" + itoa(len(r.Networks))
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}
