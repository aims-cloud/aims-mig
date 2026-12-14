//go:build linux

package inventory

import (
	"bufio"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Sources is where the facts come from. Production uses Default(); the tests
// point it at a synthetic /proc and /sys tree, which is the only way to
// assert what a CentOS 6 box or a disk-less VM produces without owning one.
type Sources struct {
	Proc string // /proc
	Sys  string // /sys
	Etc  string // /etc
	Dev  string // /dev

	Hostname   func() (string, error)
	Interfaces func() ([]net.Interface, error)
	// Addrs is separate from Interfaces so a test can describe an interface
	// without the host's real one leaking in through the kernel.
	Addrs func(net.Interface) ([]net.Addr, error)
	// Statfs answers size/free for a mounted filesystem.
	Statfs func(path string) (sizeBytes, freeBytes uint64, err error)
	// PartitionTable reads the label type of a whole disk ("gpt"/"mbr"/"")
	// and, when it reads none, **why** - the two reasons are not the same
	// thing and the note used to claim the wrong one (see collectStorage).
	// It opens the block device, so it can fail for want of root; failure is
	// not an error.
	PartitionTable func(devPath string) (label, why string)
	Now            func() time.Time
}

// Default reads the real machine.
func Default() Sources {
	return Sources{
		Proc: "/proc", Sys: "/sys", Etc: "/etc", Dev: "/dev",
		Hostname:       os.Hostname,
		Interfaces:     net.Interfaces,
		Addrs:          func(i net.Interface) ([]net.Addr, error) { return i.Addrs() },
		Statfs:         statfs,
		PartitionTable: partitionTable,
		Now:            time.Now,
	}
}

// Collect reads everything it can and never fails: a machine that hides its
// DMI or has no mounted filesystems still produces a usable report. What
// could not be read lands in Notes.
func Collect(s Sources, vmID, agentVersion string) Report {
	r := Report{
		Schema: "mig.agent.inventory.v1",
		VMID:   vmID,
		At:     s.Now().UTC().Format(time.RFC3339),
	}
	r.Basic = collectBasic(s, &r)
	r.Basic.AgentVersion = agentVersion
	r.Disks, r.Partitions = collectStorage(s, &r)
	r.Networks = collectNetworks(s, &r)
	r.Basic.PrivateIPs = joinIPs(r.Networks)
	if r.Basic.PrivateIPs == "" && hasAddress(r.Networks) {
		// Every interface looked virtual. That happens in a container, and
		// it could happen on a VM whose NIC driver exposes no sysfs device
		// link. Reporting no address at all would be worse than reporting
		// one that might be a bridge, so the filter steps aside and says so.
		r.Basic.PrivateIPs = joinAll(r.Networks)
		r.note("addresses: no interface has hardware behind it; every address is listed, " +
			"including ones that may be virtual")
	}
	return r
}

// ---------------------------------------------------------------------------
// server_basic
// ---------------------------------------------------------------------------

func collectBasic(s Sources, r *Report) Basic {
	b := Basic{Arch: runtime.GOARCH}
	if s.Hostname != nil {
		if host, err := s.Hostname(); err == nil {
			b.Hostname = host
		} else {
			r.note("hostname: " + err.Error())
		}
	}
	b.OSName, b.OSVersion = osRelease(s, r)
	b.KernelVersion = strings.TrimSpace(readFile(filepath.Join(s.Proc, "sys/kernel/osrelease")))
	if b.KernelVersion == "" {
		r.note("kernel version: /proc/sys/kernel/osrelease not readable")
	}
	b.CPUModel, b.CPUCount = cpuInfo(s, r)
	b.MemoryBytes = memTotal(s, r)

	// DMI is 0400 root on modern kernels and absent in containers. Missing
	// values are normal, not an error.
	b.Manufacturer = strings.TrimSpace(readFile(filepath.Join(s.Sys, "class/dmi/id/sys_vendor")))
	b.Model = strings.TrimSpace(readFile(filepath.Join(s.Sys, "class/dmi/id/product_name")))
	b.ProductUUID = strings.ToLower(strings.TrimSpace(readFile(filepath.Join(s.Sys, "class/dmi/id/product_uuid"))))
	if b.Manufacturer == "" && b.Model == "" {
		r.note("hardware model: DMI not readable (normal without root, or in a container)")
	}
	b.SystemType = systemType(s, b)
	b.MachineUUID = strings.TrimSpace(readFile(filepath.Join(s.Etc, "machine-id")))
	return b
}

// osRelease prefers /etc/os-release and falls back to the RHEL-family single
// line file, which is all CentOS 6 has.
func osRelease(s Sources, r *Report) (name, version string) {
	kv := map[string]string{}
	for _, line := range lines(readFile(filepath.Join(s.Etc, "os-release"))) {
		parts := strings.SplitN(line, "=", 2)
		if len(parts) != 2 {
			continue
		}
		kv[parts[0]] = strings.Trim(strings.TrimSpace(parts[1]), `"'`)
	}
	name = kv["NAME"]
	version = kv["VERSION_ID"]
	if version == "" {
		version = kv["VERSION"]
	}
	if name != "" {
		return name, version
	}
	// CentOS 6: "CentOS release 6.10 (Final)"
	for _, file := range []string{"redhat-release", "system-release", "centos-release"} {
		text := strings.TrimSpace(readFile(filepath.Join(s.Etc, file)))
		if text == "" {
			continue
		}
		return parseReleaseLine(text)
	}
	r.note("os: neither /etc/os-release nor /etc/redhat-release is readable")
	return "", ""
}

// parseReleaseLine splits "CentOS release 6.10 (Final)" into name and version.
func parseReleaseLine(text string) (name, version string) {
	fields := strings.Fields(text)
	for i, f := range fields {
		if _, err := strconv.ParseFloat(strings.SplitN(f, ".", 2)[0], 64); err == nil {
			return strings.Join(fields[:max(0, i-1)], " "), f
		}
	}
	return text, ""
}

func cpuInfo(s Sources, r *Report) (model string, count int) {
	text := readFile(filepath.Join(s.Proc, "cpuinfo"))
	if text == "" {
		r.note("cpu: /proc/cpuinfo not readable")
		return "", 0
	}
	for _, line := range lines(text) {
		key, value := splitKV(line, ":")
		switch key {
		case "model name", "Processor", "cpu model":
			if model == "" {
				model = value
			}
		case "processor":
			count++
		}
	}
	if count == 0 {
		// Some architectures do not print "processor" lines.
		count = runtime.NumCPU()
	}
	return model, count
}

func memTotal(s Sources, r *Report) uint64 {
	text := readFile(filepath.Join(s.Proc, "meminfo"))
	if text == "" {
		r.note("memory: /proc/meminfo not readable")
		return 0
	}
	for _, line := range lines(text) {
		key, value := splitKV(line, ":")
		if key != "MemTotal" {
			continue
		}
		fields := strings.Fields(value)
		if len(fields) == 0 {
			break
		}
		kb, err := strconv.ParseUint(fields[0], 10, 64)
		if err != nil {
			break
		}
		return kb * 1024
	}
	return 0
}

// systemType says physical or virtual, and which hypervisor when it can tell.
// It is a hint: the honest answer on a machine that hides its DMI is "".
func systemType(s Sources, b Basic) string {
	if t := strings.TrimSpace(readFile(filepath.Join(s.Sys, "hypervisor/type"))); t != "" {
		return "virtual/" + t
	}
	haystack := strings.ToLower(b.Manufacturer + " " + b.Model)
	for _, hint := range []string{"kvm", "qemu", "vmware", "virtualbox", "xen", "openstack", "hyper-v", "bochs"} {
		if strings.Contains(haystack, hint) {
			return "virtual/" + hint
		}
	}
	if b.Manufacturer == "" && b.Model == "" {
		return ""
	}
	return "physical"
}

// ---------------------------------------------------------------------------
// server_disk / server_partition
// ---------------------------------------------------------------------------

// skipDisk drops the block devices that are not storage a migration cares
// about: loopback files, ramdisks, optical drives and floppies. Device-mapper
// (LVM) volumes are left out too - their contents already show up as the
// partitions underneath them, and counting both doubles the reported size.
func skipDisk(name string) bool {
	for _, prefix := range []string{"loop", "ram", "sr", "fd", "dm-", "md", "zram"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

func collectStorage(s Sources, r *Report) ([]Disk, []Partition) {
	blockDir := filepath.Join(s.Sys, "block")
	entries, err := os.ReadDir(blockDir)
	if err != nil {
		r.note("disks: " + blockDir + " not readable: " + err.Error())
		return nil, nil
	}
	mounts := readMounts(s)

	var names []string
	for _, e := range entries {
		if !skipDisk(e.Name()) {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)

	var disks []Disk
	var parts []Partition
	for i, name := range names {
		diskDir := filepath.Join(blockDir, name)
		d := Disk{
			Device:    name,
			Number:    i,
			SizeBytes: sectors(readFile(filepath.Join(diskDir, "size"))),
			Model:     strings.TrimSpace(readFile(filepath.Join(diskDir, "device/model"))),
			Vendor:    strings.TrimSpace(readFile(filepath.Join(diskDir, "device/vendor"))),
		}
		if rot := strings.TrimSpace(readFile(filepath.Join(diskDir, "queue/rotational"))); rot != "" {
			value := rot == "1"
			d.Rotational = &value
		}
		// **The note has to say which of the two it was.** It said
		// "(needs root)" unconditionally, and that reason is almost never
		// the real one: this unit runs as root (install/mig-agent.service
		// `User=root`, which it needs for the device nodes anyway), so the
		// open succeeds and the disk simply has no partition table.
		// Measured 2026-10-14 over every inventory this platform has
		// stored: `vda` read a label 24/24 and `vdb` read none 21/21 - in
		// the *same* report, from the *same* process. A permission problem
		// cannot do that. Migration 68's note cost rest-api an
		// investigation that ended at "needs root" and found nothing
		// wrong, because nothing was wrong.
		var why string
		if s.PartitionTable != nil {
			d.Label, why = s.PartitionTable(filepath.Join(s.Dev, name))
		} else {
			why = "this build does not read partition tables"
		}
		if d.Label == "" {
			r.note("disk " + name + ": no partition table label (" + why + ")")
		}
		disks = append(disks, d)
		parts = append(parts, partitionsOf(s, diskDir, name, i, mounts)...)
	}
	return disks, parts
}

func partitionsOf(s Sources, diskDir, diskName string, diskNum int, mounts map[string]mount) []Partition {
	entries, err := os.ReadDir(diskDir)
	if err != nil {
		return nil
	}
	var out []Partition
	for _, e := range entries {
		if !strings.HasPrefix(e.Name(), diskName) {
			continue
		}
		partDir := filepath.Join(diskDir, e.Name())
		number, err := strconv.Atoi(strings.TrimSpace(readFile(filepath.Join(partDir, "partition"))))
		if err != nil {
			continue // not a partition directory
		}
		p := Partition{
			Device:     e.Name(),
			DiskNumber: diskNum,
			Number:     number,
			SizeBytes:  sectors(readFile(filepath.Join(partDir, "size"))),
		}
		// Used and free are only knowable for a mounted filesystem. An
		// unmounted partition reports its size and nothing else, which is
		// the truth rather than a zero that looks like "empty".
		if m, ok := mounts[e.Name()]; ok {
			p.FileSystem, p.MountPoint = m.fstype, m.mountpoint
			if s.Statfs != nil {
				if size, free, err := s.Statfs(m.mountpoint); err == nil && size > 0 {
					p.FreeBytes = free
					p.UsedBytes = size - free
					if p.SizeBytes == 0 {
						p.SizeBytes = size
					}
				}
			}
		}
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Number < out[j].Number })
	return out
}

type mount struct {
	fstype     string
	mountpoint string
}

// readMounts maps a partition's kernel name ("sda1") to where it is mounted.
// /proc/self/mounts is used rather than /etc/mtab: mtab is a stale file on
// some systems and a symlink on others.
func readMounts(s Sources) map[string]mount {
	out := map[string]mount{}
	text := readFile(filepath.Join(s.Proc, "self/mounts"))
	if text == "" {
		text = readFile(filepath.Join(s.Proc, "mounts"))
	}
	for _, line := range lines(text) {
		fields := strings.Fields(line)
		if len(fields) < 3 || !strings.HasPrefix(fields[0], "/dev/") {
			continue
		}
		name := strings.TrimPrefix(fields[0], "/dev/")
		if _, seen := out[name]; seen {
			continue // first mount wins; bind mounts repeat the device
		}
		out[name] = mount{fstype: fields[2], mountpoint: unescapeMount(fields[1])}
	}
	return out
}

// unescapeMount undoes the octal escapes the kernel writes for spaces and
// tabs in a mount point ("/mnt/my\040disk").
func unescapeMount(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+3 < len(s) {
			if n, err := strconv.ParseUint(s[i+1:i+4], 8, 8); err == nil {
				b.WriteByte(byte(n))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// sectors turns a /sys "size" file (512-byte sectors, always) into bytes.
func sectors(text string) uint64 {
	n, err := strconv.ParseUint(strings.TrimSpace(text), 10, 64)
	if err != nil {
		return 0
	}
	return n * 512
}

// partitionTable reads the label type straight off the disk: "EFI PART" at
// the start of LBA 1 means GPT, otherwise the 0x55AA signature at the end of
// LBA 0 means MBR. This is why the agent runs as root; without it the field
// is simply empty.
// partitionTable returns the disk's label type and, when there is none, the
// reason in words a reader can act on. **An empty label is not one event.**
// Opening the device can fail (no root, no such device), reading it can fail
// (no media, a device shorter than 1,024 bytes), and both of those are
// different from the common case: the read works and there is no partition
// table there at all - a whole-disk filesystem, an LVM PV, or a volume
// nobody has partitioned yet. Collapsing them into "" made the note guess,
// and it guessed wrong (see collectStorage).
func partitionTable(devPath string) (string, string) {
	f, err := os.Open(devPath)
	if err != nil {
		if os.IsPermission(err) {
			return "", "cannot open " + devPath + ": needs root"
		}
		return "", "cannot open " + devPath + ": " + err.Error()
	}
	defer f.Close()
	head := make([]byte, 1024)
	if _, err := io.ReadFull(f, head); err != nil {
		return "", "cannot read the first 1024 bytes of " + devPath + ": " + err.Error()
	}
	if string(head[512:520]) == "EFI PART" {
		return "gpt", ""
	}
	if head[510] == 0x55 && head[511] == 0xAA {
		return "mbr", ""
	}
	return "", "read fine, but there is no GPT or MBR signature: the disk is " +
		"not partitioned (whole-disk filesystem, LVM PV, or a blank volume)"
}

func statfs(path string) (sizeBytes, freeBytes uint64, err error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return 0, 0, err
	}
	// Bavail, not Bfree: the reserved blocks are not free to anyone who
	// would be restoring data here.
	return uint64(st.Blocks) * uint64(st.Bsize), uint64(st.Bavail) * uint64(st.Bsize), nil
}

// ---------------------------------------------------------------------------
// server_network
// ---------------------------------------------------------------------------

// virtualInterface asks sysfs rather than guessing from the name: an
// interface with no device symlink has no hardware behind it. Names come and
// go (docker0, br-9b94…, cni0, tailscale0), the symlink does not.
func virtualInterface(s Sources, name string) bool {
	if _, err := os.Stat(filepath.Join(s.Sys, "class/net", name, "device")); err == nil {
		return false
	}
	// No sysfs at all (a test tree, an unusual kernel): fall back to the
	// names that are virtual everywhere.
	if _, err := os.Stat(filepath.Join(s.Sys, "class/net")); err != nil {
		for _, prefix := range []string{"docker", "br-", "veth", "virbr", "tun", "tap", "cni", "flannel", "kube", "wg"} {
			if strings.HasPrefix(name, prefix) {
				return true
			}
		}
		return false
	}
	return true
}

func collectNetworks(s Sources, r *Report) []Network {
	if s.Interfaces == nil {
		return nil
	}
	ifaces, err := s.Interfaces()
	if err != nil {
		r.note("network: interfaces not readable: " + err.Error())
		return nil
	}
	gateways := defaultGateways(s)
	var out []Network
	for _, iface := range ifaces {
		if iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		var addrs []net.Addr
		var err error
		if s.Addrs != nil {
			addrs, err = s.Addrs(iface)
		}
		if err != nil || len(addrs) == 0 {
			// An interface with no address still matters: a migration has to
			// recreate it.
			out = append(out, Network{Name: iface.Name, MAC: iface.HardwareAddr.String(),
				Gateway: gateways[iface.Name], Virtual: virtualInterface(s, iface.Name)})
			continue
		}
		for _, addr := range addrs {
			ipnet, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			// Link-local and loopback addresses describe no route anyone can
			// migrate. The interface flag is checked above, but an address
			// can be loopback on an interface that is not - and 127.0.0.1
			// in server_basic.sPrivateIPAddress would be worse than useless.
			if ipnet.IP.IsLinkLocalUnicast() || ipnet.IP.IsLinkLocalMulticast() || ipnet.IP.IsLoopback() {
				continue
			}
			n := Network{
				Name:    iface.Name,
				MAC:     iface.HardwareAddr.String(),
				IP:      ipnet.IP.String(),
				Gateway: gateways[iface.Name],
				Virtual: virtualInterface(s, iface.Name),
			}
			if v4 := ipnet.IP.To4(); v4 != nil {
				n.Netmask = net.IP(ipnet.Mask).String()
			} else {
				ones, _ := ipnet.Mask.Size()
				n.Netmask = "/" + strconv.Itoa(ones)
			}
			out = append(out, n)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Name != out[j].Name {
			return out[i].Name < out[j].Name
		}
		return out[i].IP < out[j].IP
	})
	return out
}

// defaultGateways reads /proc/net/route, which is the only gateway source
// that needs no tools. Columns are Iface Destination Gateway ... and the
// addresses are little-endian hex.
func defaultGateways(s Sources) map[string]string {
	out := map[string]string{}
	f := readFile(filepath.Join(s.Proc, "net/route"))
	scanner := bufio.NewScanner(strings.NewReader(f))
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 3 || fields[1] == "Destination" {
			continue
		}
		if fields[1] != "00000000" { // not the default route
			continue
		}
		if ip := hexLEtoIP(fields[2]); ip != "" && ip != "0.0.0.0" {
			if _, seen := out[fields[0]]; !seen {
				out[fields[0]] = ip
			}
		}
	}
	return out
}

func hexLEtoIP(hex string) string {
	n, err := strconv.ParseUint(hex, 16, 32)
	if err != nil {
		return ""
	}
	return net.IPv4(byte(n), byte(n>>8), byte(n>>16), byte(n>>24)).String()
}

// joinIPs fills server_basic.sPrivateIPAddress: this machine's addresses,
// "|" separated, which is the format that column already uses. Virtual
// interfaces are left out - a docker bridge address in the field an operator
// reads as "the server's IP" is worse than a short list.
func joinIPs(networks []Network) string {
	var ips []string
	seen := map[string]bool{}
	for _, n := range networks {
		if n.IP == "" || seen[n.IP] || n.Virtual {
			continue
		}
		seen[n.IP] = true
		ips = append(ips, n.IP)
	}
	return strings.Join(ips, "|")
}

// hasAddress reports whether anything at all was found.
func hasAddress(networks []Network) bool {
	for _, n := range networks {
		if n.IP != "" {
			return true
		}
	}
	return false
}

func joinAll(networks []Network) string {
	var ips []string
	seen := map[string]bool{}
	for _, n := range networks {
		if n.IP == "" || seen[n.IP] {
			continue
		}
		seen[n.IP] = true
		ips = append(ips, n.IP)
	}
	return strings.Join(ips, "|")
}

// ---------------------------------------------------------------------------
// small readers
// ---------------------------------------------------------------------------

// readFile returns "" for anything unreadable. Every caller treats a missing
// fact as "unknown", so there is nothing an error would add.
func readFile(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return string(data)
}

func lines(text string) []string {
	if text == "" {
		return nil
	}
	return strings.Split(strings.TrimRight(text, "\n"), "\n")
}

func splitKV(line, sep string) (key, value string) {
	parts := strings.SplitN(line, sep, 2)
	if len(parts) != 2 {
		return strings.TrimSpace(line), ""
	}
	return strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
}

func max(a, b int) int {
	if a > b {
		return a
	}
	return b
}
