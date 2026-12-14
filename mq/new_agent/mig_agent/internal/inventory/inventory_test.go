//go:build linux

package inventory

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeMachine builds a /proc + /sys + /etc tree on disk. Everything the
// collector reads is a file, which is what makes a CentOS 6 box, a container
// and a hardened VM all testable from here.
type fakeMachine struct {
	t    *testing.T
	root string
}

func newMachine(t *testing.T) *fakeMachine {
	t.Helper()
	return &fakeMachine{t: t, root: t.TempDir()}
}

func (m *fakeMachine) write(path, content string) {
	m.t.Helper()
	full := filepath.Join(m.root, path)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		m.t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
		m.t.Fatal(err)
	}
}

func (m *fakeMachine) sources() Sources {
	s := Sources{
		Proc:       filepath.Join(m.root, "proc"),
		Sys:        filepath.Join(m.root, "sys"),
		Etc:        filepath.Join(m.root, "etc"),
		Dev:        filepath.Join(m.root, "dev"),
		Hostname:   func() (string, error) { return "web-01", nil },
		Interfaces: func() ([]net.Interface, error) { return nil, nil },
		Now:        func() time.Time { return time.Date(2026, 9, 22, 1, 0, 0, 0, time.UTC) },
	}
	return s
}

// modern is a present-day Linux VM with one GPT disk.
func (m *fakeMachine) modern() {
	m.write("etc/os-release", "NAME=\"Ubuntu\"\nVERSION_ID=\"22.04\"\nVERSION=\"22.04.3 LTS\"\n")
	m.write("etc/machine-id", "384766bffa37433491b4409bf7e849fe\n")
	m.write("proc/sys/kernel/osrelease", "5.15.0-88-generic\n")
	m.write("proc/cpuinfo", "processor\t: 0\nmodel name\t: Intel(R) Xeon(R) Gold 6248\n\nprocessor\t: 1\nmodel name\t: Intel(R) Xeon(R) Gold 6248\n")
	m.write("proc/meminfo", "MemTotal:        8153412 kB\nMemFree:         1234567 kB\n")
	m.write("sys/class/dmi/id/sys_vendor", "OpenStack Foundation\n")
	m.write("sys/class/dmi/id/product_name", "OpenStack Nova\n")
	m.write("sys/class/dmi/id/product_uuid", "12345678-1234-1234-1234-123456789ABC\n")
	// one disk, two partitions
	m.write("sys/block/sda/size", "209715200\n") // 100 GiB in 512B sectors
	m.write("sys/block/sda/device/model", "QEMU HARDDISK\n")
	m.write("sys/block/sda/device/vendor", "QEMU\n")
	m.write("sys/block/sda/queue/rotational", "0\n")
	m.write("sys/block/sda/sda1/partition", "1\n")
	m.write("sys/block/sda/sda1/size", "2097152\n") // 1 GiB
	m.write("sys/block/sda/sda2/partition", "2\n")
	m.write("sys/block/sda/sda2/size", "207618048\n")
	// devices that must not be counted as disks
	m.write("sys/block/loop0/size", "2048\n")
	m.write("sys/block/sr0/size", "2048\n")
	m.write("sys/block/dm-0/size", "207618048\n")
	m.write("proc/self/mounts", "/dev/sda2 / ext4 rw,relatime 0 0\n/dev/sda1 /boot ext2 rw 0 0\nproc /proc proc rw 0 0\n")
	m.write("proc/net/route", "Iface\tDestination\tGateway\tFlags\n"+
		"eth0\t00000000\t0101A8C0\t0003\n"+
		"eth0\t0001A8C0\t00000000\t0001\n")
}

func TestAModernVMIsDescribedFromProcAndSys(t *testing.T) {
	m := newMachine(t)
	m.modern()
	s := m.sources()
	s.Statfs = func(path string) (uint64, uint64, error) {
		switch path {
		case "/":
			return 106_300_440_576, 50_000_000_000, nil
		case "/boot":
			return 1_073_741_824, 800_000_000, nil
		}
		return 0, 0, os.ErrNotExist
	}
	s.PartitionTable = func(string) (string, string) { return "gpt", "" }

	r := Collect(s, "vm-0142", "2.0.0+b0")

	if r.Basic.Hostname != "web-01" || r.Basic.OSName != "Ubuntu" || r.Basic.OSVersion != "22.04" {
		t.Fatalf("basic %+v", r.Basic)
	}
	if r.Basic.KernelVersion != "5.15.0-88-generic" || r.Basic.CPUCount != 2 {
		t.Fatalf("basic %+v", r.Basic)
	}
	if !strings.Contains(r.Basic.CPUModel, "Xeon") {
		t.Fatalf("cpu %q", r.Basic.CPUModel)
	}
	if r.Basic.MemoryBytes != 8153412*1024 {
		t.Fatalf("memory %d", r.Basic.MemoryBytes)
	}
	// The DMI UUID is lower-cased so it can be compared with the metadata
	// service's value, which is lower case.
	if r.Basic.ProductUUID != "12345678-1234-1234-1234-123456789abc" {
		t.Fatalf("product uuid %q", r.Basic.ProductUUID)
	}
	if r.Basic.SystemType != "virtual/openstack" {
		t.Fatalf("system type %q - the DMI says OpenStack", r.Basic.SystemType)
	}
	if r.Basic.AgentVersion != "2.0.0+b0" {
		t.Fatalf("agent version %q", r.Basic.AgentVersion)
	}

	// loop0, sr0 and dm-0 are not disks a migration copies.
	if len(r.Disks) != 1 || r.Disks[0].Device != "sda" {
		t.Fatalf("disks %+v", r.Disks)
	}
	d := r.Disks[0]
	if d.SizeBytes != 209715200*512 || d.Model != "QEMU HARDDISK" || d.Label != "gpt" {
		t.Fatalf("disk %+v", d)
	}
	if d.Rotational == nil || *d.Rotational {
		t.Fatalf("rotational %+v", d.Rotational)
	}

	if len(r.Partitions) != 2 {
		t.Fatalf("partitions %+v", r.Partitions)
	}
	root := r.Partitions[1]
	if root.Device != "sda2" || root.Number != 2 || root.MountPoint != "/" || root.FileSystem != "ext4" {
		t.Fatalf("partition %+v", root)
	}
	// used is derived from statfs, not from the partition size: a filesystem
	// smaller than its partition is normal.
	if root.FreeBytes != 50_000_000_000 || root.UsedBytes != 106_300_440_576-50_000_000_000 {
		t.Fatalf("partition usage %+v", root)
	}
}

func TestAnUnmountedPartitionReportsSizeButNotUsage(t *testing.T) {
	m := newMachine(t)
	m.modern()
	m.write("proc/self/mounts", "proc /proc proc rw 0 0\n") // nothing mounted
	s := m.sources()
	s.Statfs = func(string) (uint64, uint64, error) { return 0, 0, os.ErrNotExist }

	r := Collect(s, "vm-0142", "2.0.0+b0")
	for _, p := range r.Partitions {
		if p.SizeBytes == 0 {
			t.Fatalf("partition %s lost its size", p.Device)
		}
		// Zero used/free would read as "empty disk", which is a lie. The
		// fields stay absent instead.
		if p.UsedBytes != 0 || p.FreeBytes != 0 || p.MountPoint != "" {
			t.Fatalf("unmounted partition claims usage: %+v", p)
		}
	}
}

// CentOS 6 is the support floor: no /etc/os-release, no /etc/machine-id, and
// a kernel old enough that its DMI may not be readable either.
func TestCentOS6IsDescribedFromWhatItHas(t *testing.T) {
	m := newMachine(t)
	m.write("etc/redhat-release", "CentOS release 6.10 (Final)\n")
	m.write("proc/sys/kernel/osrelease", "2.6.32-754.35.1.el6.x86_64\n")
	m.write("proc/cpuinfo", "processor\t: 0\nmodel name\t: AMD EPYC 7401P\n")
	m.write("proc/meminfo", "MemTotal:        2048000 kB\n")
	m.write("sys/block/vda/size", "41943040\n")
	m.write("sys/block/vda/vda1/partition", "1\n")
	m.write("sys/block/vda/vda1/size", "41940992\n")
	m.write("proc/self/mounts", "/dev/vda1 / ext4 rw 0 0\n")
	s := m.sources()
	s.Statfs = func(string) (uint64, uint64, error) { return 21_000_000_000, 15_000_000_000, nil }
	s.PartitionTable = func(string) (string, string) { return "", "cannot open /dev/vda: needs root" } // not root

	r := Collect(s, "vm-0142", "2.0.0+b0")
	if r.Basic.OSName != "CentOS" || r.Basic.OSVersion != "6.10" {
		t.Fatalf("os %q %q from /etc/redhat-release", r.Basic.OSName, r.Basic.OSVersion)
	}
	if !strings.HasPrefix(r.Basic.KernelVersion, "2.6.32") {
		t.Fatalf("kernel %q", r.Basic.KernelVersion)
	}
	if r.Basic.MachineUUID != "" {
		t.Fatalf("machine-id %q - CentOS 6 has none", r.Basic.MachineUUID)
	}
	if len(r.Disks) != 1 || r.Disks[0].Device != "vda" {
		t.Fatalf("disks %+v", r.Disks)
	}
	// What could not be read is said out loud rather than guessed.
	joined := strings.Join(r.Notes, "; ")
	for _, want := range []string{"partition table", "DMI"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("notes %q do not mention %q", joined, want)
		}
	}
	if r.Disks[0].Label != "" {
		t.Fatalf("label %q was guessed", r.Disks[0].Label)
	}
}

func TestAMachineThatHidesEverythingStillProducesAReport(t *testing.T) {
	m := newMachine(t) // empty tree: no /proc, no /sys, no /etc
	s := m.sources()
	r := Collect(s, "vm-0142", "2.0.0+b0")
	if r.Basic.Hostname != "web-01" {
		t.Fatalf("hostname %q", r.Basic.Hostname)
	}
	if len(r.Notes) < 3 {
		t.Fatalf("notes %v - a report this empty must say why", r.Notes)
	}
	if r.Fingerprint() == "" {
		t.Fatal("even an empty report must have a fingerprint")
	}
}

func TestTheFingerprintIgnoresTimeAndNoticesChange(t *testing.T) {
	m := newMachine(t)
	m.modern()
	s := m.sources()
	s.Statfs = func(string) (uint64, uint64, error) { return 100, 50, nil }
	s.PartitionTable = func(string) (string, string) { return "gpt", "" }

	first := Collect(s, "vm-0142", "2.0.0+b0")
	s.Now = func() time.Time { return time.Date(2026, 9, 23, 5, 0, 0, 0, time.UTC) }
	later := Collect(s, "vm-0142", "2.0.0+b0")
	if first.Fingerprint() != later.Fingerprint() {
		t.Fatal("the same machine an hour later looks different; it would re-send for ever")
	}

	// A new disk is a real change and must be noticed.
	m.write("sys/block/sdb/size", "1048576\n")
	changed := Collect(s, "vm-0142", "2.0.0+b0")
	if changed.Fingerprint() == first.Fingerprint() {
		t.Fatal("a new disk did not change the fingerprint")
	}
}

func TestAddressesAreListedAndLoopbackIsNot(t *testing.T) {
	m := newMachine(t)
	m.modern()
	s := m.sources()
	s.Interfaces = func() ([]net.Interface, error) {
		return []net.Interface{{Index: 1, Name: "eth0", MTU: 1500,
			HardwareAddr: net.HardwareAddr{0xfa, 0x16, 0x3e, 0x01, 0x02, 0x03}}}, nil
	}
	s.Addrs = func(net.Interface) ([]net.Addr, error) {
		_, v4, _ := net.ParseCIDR("192.168.1.42/24")
		v4.IP = net.ParseIP("192.168.1.42")
		return []net.Addr{v4, &net.IPNet{IP: net.ParseIP("127.0.0.1"), Mask: net.CIDRMask(8, 32)}}, nil
	}
	r := Collect(s, "vm-0142", "2.0.0+b0")
	// One address survives: the loopback one is dropped even though it came
	// from an interface that is not flagged loopback.
	if len(r.Networks) != 1 || r.Networks[0].Name != "eth0" || r.Networks[0].IP != "192.168.1.42" {
		t.Fatalf("networks %+v", r.Networks)
	}
	if r.Networks[0].Netmask != "255.255.255.0" {
		t.Fatalf("netmask %q", r.Networks[0].Netmask)
	}
	if r.Basic.PrivateIPs != "192.168.1.42" {
		t.Fatalf("private ips %q - loopback must not be listed", r.Basic.PrivateIPs)
	}
	if r.Networks[0].MAC != "fa:16:3e:01:02:03" {
		t.Fatalf("mac %q", r.Networks[0].MAC)
	}
	if r.Networks[0].Gateway != "192.168.1.1" {
		t.Fatalf("gateway %q - /proc/net/route is little-endian hex", r.Networks[0].Gateway)
	}
}

func TestMountPointsWithSpacesAreDecoded(t *testing.T) {
	m := newMachine(t)
	m.modern()
	m.write("proc/self/mounts", `/dev/sda1 /mnt/my\040disk xfs rw 0 0`+"\n")
	s := m.sources()
	s.Statfs = func(path string) (uint64, uint64, error) {
		if path != "/mnt/my disk" {
			t.Fatalf("statfs got %q", path)
		}
		return 100, 40, nil
	}
	r := Collect(s, "vm-0142", "2.0.0+b0")
	if r.Partitions[0].MountPoint != "/mnt/my disk" {
		t.Fatalf("mount point %q", r.Partitions[0].MountPoint)
	}
}

// A source VM being migrated often runs docker or a VPN. Those addresses are
// worth reporting but must not end up in "this server's IP".
func TestVirtualInterfacesAreMarkedAndKeptOutOfTheAddressList(t *testing.T) {
	m := newMachine(t)
	m.modern()
	m.write("sys/class/net/ens3/device/vendor", "0x1af4\n") // real NIC
	m.write("sys/class/net/docker0/mtu", "1500\n")          // bridge: no device link
	s := m.sources()
	s.Interfaces = func() ([]net.Interface, error) {
		return []net.Interface{
			{Index: 1, Name: "ens3", HardwareAddr: net.HardwareAddr{0xfa, 0x16, 0x3e, 1, 2, 3}},
			{Index: 2, Name: "docker0", HardwareAddr: net.HardwareAddr{0x02, 0x42, 1, 2, 3, 4}},
		}, nil
	}
	s.Addrs = func(i net.Interface) ([]net.Addr, error) {
		switch i.Name {
		case "ens3":
			return []net.Addr{&net.IPNet{IP: net.ParseIP("10.77.0.102"), Mask: net.CIDRMask(24, 32)}}, nil
		default:
			return []net.Addr{&net.IPNet{IP: net.ParseIP("172.17.0.1"), Mask: net.CIDRMask(16, 32)}}, nil
		}
	}
	r := Collect(s, "vm-0142", "2.0.0+b0")
	if len(r.Networks) != 2 {
		t.Fatalf("networks %+v - both are reported", r.Networks)
	}
	byName := map[string]Network{}
	for _, n := range r.Networks {
		byName[n.Name] = n
	}
	if byName["ens3"].Virtual {
		t.Fatal("a NIC with a device link was called virtual")
	}
	if !byName["docker0"].Virtual {
		t.Fatal("a bridge with no device link was not called virtual")
	}
	if r.Basic.PrivateIPs != "10.77.0.102" {
		t.Fatalf("private ips %q - the docker bridge must not be in there", r.Basic.PrivateIPs)
	}
}

// A VM whose NIC exposes no sysfs device link would otherwise report no
// address at all - worse than reporting one that might be virtual.
func TestWhenEveryInterfaceLooksVirtualTheAddressesAreListedAnyway(t *testing.T) {
	m := newMachine(t)
	m.modern()
	m.write("sys/class/net/eth0/mtu", "1500\n") // sysfs exists, no device link
	s := m.sources()
	s.Interfaces = func() ([]net.Interface, error) {
		return []net.Interface{{Index: 1, Name: "eth0"}}, nil
	}
	s.Addrs = func(net.Interface) ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.ParseIP("10.0.0.5"), Mask: net.CIDRMask(24, 32)}}, nil
	}
	r := Collect(s, "vm-0142", "2.0.0+b0")
	if r.Basic.PrivateIPs != "10.0.0.5" {
		t.Fatalf("private ips %q", r.Basic.PrivateIPs)
	}
	if !strings.Contains(strings.Join(r.Notes, ";"), "may be virtual") {
		t.Fatalf("notes %v - the fallback must say it happened", r.Notes)
	}
}

// An unpartitioned disk and an unreadable one both end with no label, and the
// note used to call both of them "(needs root)". That reason sent rest-api
// looking for a permission problem on migration 68 when there was none: this
// unit runs as root, and the second disk simply had no partition table.
// Measured on 2026-10-14 over every stored inventory - `vda` read a label
// 24/24 while `vdb` read none 21/21, from the same process in the same
// report, which no permission problem can produce.
func TestTheNoteSaysWhichReasonItWas(t *testing.T) {
	disks := func(s Sources) Report {
		return Collect(s, "vm-0142", "2.0.0+b0")
	}
	m := newMachine(t)
	m.modern()
	m.write("sys/block/vdb/size", "41943040\n")
	base := m.sources()
	base.Statfs = func(string) (uint64, uint64, error) { return 100, 50, nil }

	// vdb opens and reads fine; there is no table on it.
	unpartitioned := base
	unpartitioned.PartitionTable = func(dev string) (string, string) {
		if strings.HasSuffix(dev, "vdb") {
			return "", "read fine, but there is no GPT or MBR signature: the disk is not partitioned"
		}
		return "gpt", ""
	}
	note := noteFor(t, disks(unpartitioned), "vdb")
	if strings.Contains(note, "needs root") {
		t.Fatalf("an unpartitioned disk is blamed on permissions: %q", note)
	}
	if !strings.Contains(note, "not partitioned") {
		t.Fatalf("the note does not say the disk has no table: %q", note)
	}

	// The permission case still says so - the fix must not lose the reason
	// that was there before, only stop claiming it when it is false.
	denied := base
	denied.PartitionTable = func(dev string) (string, string) {
		return "", "cannot open " + dev + ": needs root"
	}
	note = noteFor(t, disks(denied), "vdb")
	if !strings.Contains(note, "needs root") {
		t.Fatalf("a permission failure no longer says so: %q", note)
	}
}

func noteFor(t *testing.T, r Report, device string) string {
	t.Helper()
	for _, n := range r.Notes {
		if strings.Contains(n, "disk "+device+":") {
			return n
		}
	}
	t.Fatalf("no note for %q in %q", device, strings.Join(r.Notes, "; "))
	return ""
}
