#!/bin/sh
# install.sh - install, upgrade and remove mig-agent on a client VM.
#
#   install.sh install   [options]
#   install.sh upgrade   [options]
#   install.sh uninstall [--keep-state]
#   install.sh status
#
# Options
#   --root DIR          install root (default /opt/mig/agent)
#   --server URL        MQ server base url  -> command_url
#   --report-url URL    rest-api base url   -> report_url
#   --from-metadata     read mig_server (and mig_report when present) from the
#                       OpenStack metadata service or a mounted config drive
#   --init NAME         systemd | sysv | none | auto (default auto)
#   --no-start          install everything but do not start the service
#   --wait SECONDS      upgrade: wait this long for a running command (default 300)
#   --force             upgrade: replace the binary even while a command runs
#   --keep-state        uninstall: keep <root>/state (vm id, token, journals)
#   --dry-run           print what would happen, change nothing
#
# Two things this script will not do:
#
#  - **It never takes a token on the command line.** Process arguments are
#    world-readable on every system this runs on. The enrolment token comes
#    from the instance metadata (the agent reads it itself) or from a file an
#    operator puts at <root>/state/token with mode 0600.
#  - **It never overwrites an existing agent.conf.** A second `install` writes
#    agent.conf.new beside it and says so; the operator decides what to merge.
#    **`upgrade` does not even do that** - it never calls install_configs, so
#    agent.conf and programs.conf are left exactly as they are and no `.new`
#    appears. That is deliberate (an upgrade must not change a working VM's
#    settings) but it means **a bundle whose defaults changed does not reach an
#    already-installed VM**: a new command kind in programs.conf.example, or a
#    new progress filter value in agent.conf.example, has to be merged by hand.
#    Measured three times on 2026-09-30 (b4->b6, b4->b8, and by reading the
#    call sites); two sessions read this comment as covering `upgrade` and were
#    wrong, which is why it says so here.
#
# Not every supported system runs systemd, so the
# init system is detected and both branches are real (plan §4).
#
# Exit codes: 0 ok, 1 failure, 2 usage, 3 upgrade refused (command running).

set -eu

PROG=$(basename "$0")
HERE=$(cd -- "$(dirname -- "$0")" && pwd)

ROOT=/opt/mig/agent
SERVER=""
REPORT_URL=""
FROM_METADATA=0
INIT_WANT=auto
NO_START=0
WAIT_SECONDS=300
FORCE=0
KEEP_STATE=0
DRY_RUN=0

# Test seams: the container tests install into a throw-away tree instead of
# the real /etc. Nothing else reads these.
SYSTEMD_DIR=${MIG_SYSTEMD_DIR:-/etc/systemd/system}
INITD_DIR=${MIG_INITD_DIR:-/etc/init.d}
# The vendor recovery program hardcodes this path: setupbootdisk writes its
# boot log to <dir>/log and refuses to start when the directory is missing.
# It is not under --root because the program does not know about --root.
VENDOR_DIR=${MIG_VENDOR_DIR:-/ZConverterAgent}
METADATA_URL=${MIG_METADATA_URL:-http://169.254.169.254/openstack/latest/meta_data.json}
CONFIG_DRIVE_PATHS=${MIG_CONFIG_DRIVE_PATHS:-/mnt/config/openstack/latest/meta_data.json:/media/configdrive/openstack/latest/meta_data.json:/mnt/config-2/openstack/latest/meta_data.json:/config-drive/openstack/latest/meta_data.json}

say()  { echo "[install] $*"; }
warn() { echo "[install] 경고: $*" >&2; }
die()  { echo "[install] $*" >&2; exit "${2:-1}"; }
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-2}"; }

run() {
	if [ "$DRY_RUN" = 1 ]; then
		echo "[dry-run] $*"
		return 0
	fi
	"$@"
}

# ---------------------------------------------------------------------------
# arguments
# ---------------------------------------------------------------------------

[ $# -ge 1 ] || usage 2
ACTION=$1
shift

while [ $# -gt 0 ]; do
	case "$1" in
		--root)        [ $# -ge 2 ] || die "--root 에 값이 없습니다" 2; ROOT=$2; shift ;;
		--server)      [ $# -ge 2 ] || die "--server 에 값이 없습니다" 2; SERVER=$2; shift ;;
		--report-url)  [ $# -ge 2 ] || die "--report-url 에 값이 없습니다" 2; REPORT_URL=$2; shift ;;
		--init)        [ $# -ge 2 ] || die "--init 에 값이 없습니다" 2; INIT_WANT=$2; shift ;;
		--wait)        [ $# -ge 2 ] || die "--wait 에 값이 없습니다" 2; WAIT_SECONDS=$2; shift ;;
		--from-metadata) FROM_METADATA=1 ;;
		--no-start)    NO_START=1 ;;
		--force)       FORCE=1 ;;
		--keep-state)  KEEP_STATE=1 ;;
		--dry-run)     DRY_RUN=1 ;;
		-h|--help)     usage 0 ;;
		--token|--token=*)
			die "토큰은 인자로 받지 않습니다. 메타데이터에 두거나 $ROOT/state/token (0600) 에 넣으십시오" 2 ;;
		*)             die "알 수 없는 인자: $1 (--help)" 2 ;;
	esac
	shift
done

case "$INIT_WANT" in
	auto|systemd|sysv|none) : ;;
	*) die "--init 은 systemd|sysv|none|auto 중 하나입니다: $INIT_WANT" 2 ;;
esac

need_root() {
	[ "$DRY_RUN" = 1 ] && return 0
	[ "$(id -u)" = 0 ] || die "root 권한이 필요합니다 (sudo $PROG $ACTION ...)"
}

# ---------------------------------------------------------------------------
# init system
# ---------------------------------------------------------------------------

# detect_init answers what this machine actually runs. The order matters:
# CentOS 6 has /etc/init.d and no /run/systemd/system, a modern distro has
# both, so systemd is checked first.
detect_init() {
	if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
		echo systemd
	elif [ -d "$INITD_DIR" ]; then
		echo sysv
	else
		echo none
	fi
}

INIT=$INIT_WANT
[ "$INIT" = auto ] && INIT=$(detect_init)

SERVICE_FILE=$SYSTEMD_DIR/mig-agent.service
INIT_SCRIPT=$INITD_DIR/mig-agent

# service_cmd runs one service action in whichever init system is in use. A
# missing systemctl/chkconfig is not fatal: the files are in place and an
# operator (or the test) can act on them.
# systemd_start_flags decides whether the start may block.
#
# **`mig-agent.service` is ordered `After=cloud-final.service`, and on a
# provisioned VM this script runs *inside* cloud-final** (cloud-init `runcmd`).
# A plain `systemctl start` then deadlocks: systemd queues the job behind
# cloud-final, `systemctl` waits for the job, `install.sh` waits for
# `systemctl`, and cloud-final can never finish. Measured on a real VM
# (2026-09-29): cloud-final `activating` forever, `systemctl start` blocked,
# `list-jobs` showing `mig-agent.service start waiting` behind
# `cloud-final.service start running`. The agent was enabled and never ran, and
# nothing in its journal said why - the unit was never reached at all.
#
# `--no-block` breaks the cycle without weakening the ordering: the job stays
# queued and systemd starts the agent the moment cloud-final completes, which is
# exactly when the token and agent.conf are guaranteed to be in place.
#
# Outside cloud-init nothing is given up either - but the wait is worth keeping
# there, because a synchronous start is what reports a broken unit to the
# operator while they are still looking.
systemd_start_flags() {
	case $(systemctl is-active cloud-final.service 2>/dev/null) in
		activating|reloading)
			say "cloud-init 이 아직 도는 중입니다 — 기동을 예약합니다 (cloud-final 이 끝나면 시작됩니다)"
			echo "--no-block" ;;
		*) : ;;
	esac
}

service_cmd() {
	action=$1
	case "$INIT" in
		systemd)
			command -v systemctl >/dev/null 2>&1 || { warn "systemctl 이 없어 $action 을 건너뜁니다"; return 0; }
			case "$action" in
				enable)  run systemctl enable mig-agent.service >/dev/null 2>&1 || warn "enable 실패" ;;
				disable) run systemctl disable mig-agent.service >/dev/null 2>&1 || true ;;
				start)   run systemctl start $(systemd_start_flags) mig-agent.service ;;
				stop)    run systemctl stop mig-agent.service || true ;;
				reload)  run systemctl daemon-reload || true ;;
				status)  systemctl is-active mig-agent.service 2>/dev/null || true ;;
			esac
			;;
		sysv)
			case "$action" in
				enable)
					if command -v chkconfig >/dev/null 2>&1; then
						run chkconfig --add mig-agent >/dev/null 2>&1 || warn "chkconfig --add 실패"
						run chkconfig mig-agent on >/dev/null 2>&1 || warn "chkconfig on 실패"
					elif command -v update-rc.d >/dev/null 2>&1; then
						run update-rc.d mig-agent defaults >/dev/null 2>&1 || warn "update-rc.d 실패"
					else
						warn "chkconfig 도 update-rc.d 도 없어 부팅 등록을 건너뜁니다"
					fi
					;;
				disable)
					if command -v chkconfig >/dev/null 2>&1; then
						run chkconfig mig-agent off >/dev/null 2>&1 || true
						run chkconfig --del mig-agent >/dev/null 2>&1 || true
					elif command -v update-rc.d >/dev/null 2>&1; then
						run update-rc.d -f mig-agent remove >/dev/null 2>&1 || true
					fi
					;;
				start)  [ -x "$INIT_SCRIPT" ] && run "$INIT_SCRIPT" start ;;
				stop)   [ -x "$INIT_SCRIPT" ] && run "$INIT_SCRIPT" stop || true ;;
				reload) : ;;
				status) [ -x "$INIT_SCRIPT" ] && "$INIT_SCRIPT" status || true ;;
			esac
			;;
		none)
			[ "$action" = status ] || warn "init 시스템이 없어 $action 을 건너뜁니다 (수동 실행: $ROOT/bin/mig-agent run)"
			;;
	esac
}

# ---------------------------------------------------------------------------
# configuration file
# ---------------------------------------------------------------------------

# conf_set rewrites one "key = value" line in place, uncommenting it if it was
# commented out, and appends it when the key is absent. agent.conf is a file
# installers and cloud-init edit in place - that is why it is key=value and
# not JSON (config.go's package comment).
conf_set() {
	file=$1; key=$2; value=$3
	[ -f "$file" ] || die "$file 이 없습니다"
	if [ "$DRY_RUN" = 1 ]; then
		echo "[dry-run] $file: $key = $value"
		return 0
	fi
	# The rewrite is tmp + rename, so the mode has to be carried over
	# explicitly: a fresh temp file is born with the umask's mode and the
	# rename would silently turn agent.conf into 0644.
	perm=$(stat -c %a "$file" 2>/dev/null || echo 640)
	tmp=$file.tmp.$$
	awk -v k="$key" -v v="$value" '
		BEGIN { done = 0 }
		{
			line = $0
			probe = line
			sub(/^[ \t]*#[ \t]*/, "", probe)
			split(probe, parts, "=")
			name = parts[1]
			gsub(/^[ \t]+|[ \t]+$/, "", name)
			if (!done && name == k) { print k " = " v; done = 1; next }
			print line
		}
		END { if (!done) print k " = " v }
	' "$file" > "$tmp"
	chmod "$perm" "$tmp"
	mv -- "$tmp" "$file"
}

conf_get() {
	file=$1; key=$2
	[ -f "$file" ] || return 1
	sed -n "s/^[ \t]*$key[ \t]*=[ \t]*//p" "$file" | tail -1
}

# json_field pulls one value out of a flat-ish JSON document without a JSON
# parser: the metadata documents this reads are written by OpenStack and have
# no nesting inside the values we want (TOFU_PROV.md §3.1 constrains them to
# [A-Za-z0-9._:/-]).
json_field() {
	key=$1
	sed -n 's/.*"'"$key"'"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1
}

fetch_metadata() {
	if command -v curl >/dev/null 2>&1; then
		curl -fsS --max-time 3 "$METADATA_URL" 2>/dev/null && return 0
	elif command -v wget >/dev/null 2>&1; then
		wget -qO- --timeout=3 "$METADATA_URL" 2>/dev/null && return 0
	fi
	# The metadata service is not the only source: a config drive may already
	# be mounted. The agent reads the same list at runtime.
	oldifs=$IFS
	IFS=:
	for path in $CONFIG_DRIVE_PATHS; do
		if [ -f "$path" ]; then
			IFS=$oldifs
			cat "$path"
			return 0
		fi
	done
	IFS=$oldifs
	return 1
}

apply_metadata() {
	conf=$1
	doc=$(fetch_metadata || true)
	if [ -z "$doc" ]; then
		warn "메타데이터를 읽지 못했습니다 ($METADATA_URL, config-drive 도 없음). command_url 을 --server 로 지정하십시오"
		return 0
	fi
	mig_server=$(printf '%s' "$doc" | json_field mig_server)
	mig_report=$(printf '%s' "$doc" | json_field mig_report)
	mig_request=$(printf '%s' "$doc" | json_field mig_request)
	if [ -n "$mig_server" ]; then
		say "메타데이터의 mig_server: $mig_server"
		conf_set "$conf" command_url "$mig_server"
	else
		warn "메타데이터에 mig_server 가 없습니다"
	fi
	if [ -n "$mig_report" ]; then
		say "메타데이터의 mig_report: $mig_report"
		conf_set "$conf" report_url "$mig_report"
	fi
	[ -n "$mig_request" ] && say "이 VM 의 프로비저닝 요청: $mig_request"
	# The token is deliberately not copied here. The agent reads mig_token
	# from the same metadata at startup, so it never has to touch the disk.
	return 0
}

# ---------------------------------------------------------------------------
# source bundle
# ---------------------------------------------------------------------------

# find_source locates the files to install. The bundle layout is
#   mig-agent  install.sh  agent.conf.example  programs.conf.example
#   mig-agent.service  mig-agent.init  SHA256SUMS
# but a developer tree (install/ next to dist/) works too.
SRC_BIN=""; SRC_CONF=""; SRC_PROGRAMS=""; SRC_UNIT=""; SRC_INIT=""
SRC_PORTABLE=""; SRC_MANIFEST=""

find_source() {
	for dir in "$HERE" "$HERE/.." "$HERE/../dist"; do
		[ -f "$dir/mig-agent" ] && [ -z "$SRC_BIN" ] && SRC_BIN=$dir/mig-agent
		[ -f "$dir/agent.conf.example" ] && [ -z "$SRC_CONF" ] && SRC_CONF=$dir/agent.conf.example
		[ -f "$dir/programs.conf.example" ] && [ -z "$SRC_PROGRAMS" ] && SRC_PROGRAMS=$dir/programs.conf.example
		[ -f "$dir/mig-agent.service" ] && [ -z "$SRC_UNIT" ] && SRC_UNIT=$dir/mig-agent.service
		[ -f "$dir/mig-agent.init" ] && [ -z "$SRC_INIT" ] && SRC_INIT=$dir/mig-agent.init
		[ -d "$dir/bin/portable" ] && [ -z "$SRC_PORTABLE" ] && SRC_PORTABLE=$dir/bin/portable
		[ -f "$dir/bin/MANIFEST.sha256" ] && [ -z "$SRC_MANIFEST" ] && SRC_MANIFEST=$dir/bin/MANIFEST.sha256
	done
	[ -n "$SRC_BIN" ] || die "mig-agent 실행 파일을 찾지 못했습니다 ($HERE 또는 $HERE/../dist)"
	[ -n "$SRC_CONF" ] || die "agent.conf.example 을 찾지 못했습니다"
	[ -x "$SRC_BIN" ] || die "$SRC_BIN 에 실행 권한이 없습니다"
}

# verify_bundle checks the binary against SHA256SUMS when the bundle carries
# one, and that it is the architecture this machine can run.
verify_bundle() {
	sums=$(dirname "$SRC_BIN")/SHA256SUMS
	if [ -f "$sums" ] && command -v sha256sum >/dev/null 2>&1; then
		want=$(awk '$2 ~ /mig-agent$/ {print $1}' "$sums" | head -1)
		if [ -n "$want" ]; then
			got=$(sha256sum "$SRC_BIN" | cut -d' ' -f1)
			[ "$want" = "$got" ] || die "번들이 손상됐습니다: $SRC_BIN 의 sha256 이 SHA256SUMS 와 다릅니다"
			# **Say which hash this is.** It is the hash of the extracted
			# tree, not of the tar.gz - so it never equals
			# MIG_AGENT_BUNDLE_SHA256, which is what cloud-init checks
			# against the published tarball. Both are right and they are
			# different numbers; printing a bare "번들 해시" made readers
			# think the env value had drifted (2026-09-30, twice).
			say "추출된 트리 해시 확인: $got  (번들 tar.gz 해시와 다른 값이다 - MIG_AGENT_BUNDLE_SHA256 은 tar.gz 쪽이다)"
		fi
	fi
	if ! "$SRC_BIN" version >/dev/null 2>&1; then
		die "$SRC_BIN 이 이 커널에서 실행되지 않습니다 (아키텍처·커널 확인)"
	fi
}

# ---------------------------------------------------------------------------
# install
# ---------------------------------------------------------------------------

# running_command answers the one question an upgrade has to ask: is this VM
# in the middle of a migration? state/jobs/<id>.json is written before the
# program starts, so it is the only honest source (plan §5, V5).
running_command() {
	dir=$ROOT/state/jobs
	[ -d "$dir" ] || return 1
	for f in "$dir"/*.json; do
		[ -f "$f" ] || continue
		if grep -q '"status"[ ]*:[ ]*"running"' "$f" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

install_tree() {
	run mkdir -p "$ROOT/bin" "$ROOT/logs"
	run mkdir -p "$ROOT/state" "$ROOT/state/jobs" "$ROOT/work" "$ROOT/bin/portable"
	run chmod 755 "$ROOT" "$ROOT/bin" "$ROOT/bin/portable"
	# state/ and work/ hold this VM's identity, its token and the output of
	# whatever the portable programs printed: 0700, never group-readable.
	run chmod 700 "$ROOT/state" "$ROOT/state/jobs" "$ROOT/work"
	run chmod 750 "$ROOT/logs"
}

install_binary() {
	# tmp + rename, so a VM that loses power mid-install has either the old
	# binary or the new one - never half of one.
	run cp -f "$SRC_BIN" "$ROOT/bin/mig-agent.new"
	run chmod 755 "$ROOT/bin/mig-agent.new"
	run mv -f "$ROOT/bin/mig-agent.new" "$ROOT/bin/mig-agent"
}

# install_portable puts the bundled portable programs and their manifest in
# place. **The agent runs nothing that is not in bin/MANIFEST.sha256** (plan
# §5.1), so the two travel together or neither is installed.
#
# A bundle without them is not an error here: an operator may have staged the
# programs by hand, and wiping that on an upgrade would take a working VM apart.
# The build refuses to make such a bundle, so reaching this branch means someone
# assembled one deliberately.
install_portable() {
	if [ -z "$SRC_PORTABLE" ] || [ -z "$SRC_MANIFEST" ]; then
		if [ -f "$ROOT/bin/MANIFEST.sha256" ]; then
			say "번들에 포터블 프로그램이 없습니다. 이미 설치된 것을 그대로 둡니다"
		else
			warn "번들에 포터블 프로그램이 없습니다 — backup·recovery 명령을 실행할 수 없습니다"
		fi
		return 0
	fi

	# The whole tree is replaced, not merged: a program that the new manifest
	# does not list must not stay behind, or the next release keeps running an
	# old binary that nothing vouches for.
	run rm -rf "$ROOT/bin/portable.new"
	run cp -R "$SRC_PORTABLE" "$ROOT/bin/portable.new"
	run find "$ROOT/bin/portable.new" -type d -exec chmod 755 {} +
	run find "$ROOT/bin/portable.new" -type f -exec chmod 755 {} +
	run rm -rf "$ROOT/bin/portable"
	run mv -f "$ROOT/bin/portable.new" "$ROOT/bin/portable"
	run cp -f "$SRC_MANIFEST" "$ROOT/bin/MANIFEST.sha256"
	run chmod 644 "$ROOT/bin/MANIFEST.sha256"

	# Fail here rather than at command time. The agent would refuse the program
	# anyway, but then the symptom is "the job failed on the VM" long after
	# install said it succeeded.
	if [ "$DRY_RUN" != 1 ] && command -v sha256sum >/dev/null 2>&1; then
		if ( cd "$ROOT/bin" && sha256sum -c --quiet MANIFEST.sha256 ) >/dev/null 2>&1; then
			say "포터블 프로그램 $(grep -c . "$ROOT/bin/MANIFEST.sha256")개, 해시 확인"
		else
			die "포터블 프로그램이 $ROOT/bin/MANIFEST.sha256 와 맞지 않습니다" 1
		fi
	fi
}

# install_vendor_dir creates the directory the vendor recovery program writes
# its boot log to. **This is not our layout choice** - ZConLinuxCloudAgent
# v5.0 build 5005 has the path compiled in and there is no setting for it
# (vendor answer, 2026-09-30), so a machine without it cannot run the second
# preparation step of a recovery:
#
#   [Critical]BOOT_LOG_CREATE_FAILED: directory=/ZConverterAgent/log;
#            error=No such file or directory
#
# Measured on 2026-09-30: recoveryready does not need it, setupbootdisk does,
# and setupbootdisk is what hands the boot over to the recovered disk. Failing
# there leaves a VM that copied its root and then could not switch to it.
#
# Creating it is cheap and idempotent, so it is not conditional on whether a
# portable program is installed - an operator who stages the program by hand
# still needs the directory.
install_vendor_dir() {
	if ! run mkdir -p "$VENDOR_DIR/log" 2>/dev/null; then
		warn "$VENDOR_DIR/log 을 만들 수 없습니다 - 복구의 setupbootdisk 단계가 실패합니다"
		return 0
	fi
	run chmod 755 "$VENDOR_DIR" "$VENDOR_DIR/log"
}

# check_repository_tools warns when this machine cannot mount a remote
# repository.
#
# **The backup images do not belong on this VM.** The design keeps the
# repository as its own component (`(4) Repository`) and the backup writes
# *outward* to it — one VM must not become the file server that every later
# recovery reads from, or its own performance goes with it. So the repository is
# normally `nfs` or `cifs`, and **the portable program mounts it itself** at
# `repository_mount_path`. That needs a mount helper from the OS.
#
# Nothing in the product installs one, and a cloud image usually has none:
# measured 2026-09-29 on both a hand-installed VM and a provisioned one, neither
# had `mount.nfs` and `/proc/filesystems` listed no nfs at all.
#
# This only warns. The installer does not know which repository a job will name,
# and a local repository needs no helper — refusing here would block a valid
# setup. But staying silent is worse than it looks: the failure then surfaces
# when a backup or recovery command runs, where it reads as "the job failed on
# the VM" and not as "this VM cannot reach the repository".
check_repository_tools() {
	for helper in mount.nfs mount.nfs4 mount.cifs; do
		command -v "$helper" >/dev/null 2>&1 && return 0
	done
	warn "원격 저장소를 마운트할 수 없습니다 (mount.nfs · mount.cifs 가 없습니다)."
	warn "  저장소가 nfs·cifs 면 backup·recovery 가 실행 시점에 실패합니다."
	warn "  설치하십시오 — Debian·Ubuntu: nfs-common · cifs-utils / RHEL 계열: nfs-utils · cifs-utils"
	return 0
}

install_configs() {
	conf=$ROOT/agent.conf
	if [ -f "$conf" ]; then
		# A second install must not undo what an operator (or cloud-init)
		# wrote. The new example goes beside it and the difference is theirs.
		run cp -f "$SRC_CONF" "$conf.new"
		run chmod 640 "$conf.new"
		say "$conf 은 그대로 두었습니다. 새 기본값은 $conf.new 에 있습니다"
		CONF_IS_NEW=0
	else
		run cp -f "$SRC_CONF" "$conf"
		run chmod 640 "$conf"
		CONF_IS_NEW=1
	fi
	if [ -n "$SRC_PROGRAMS" ]; then
		if [ -f "$ROOT/programs.conf" ]; then
			run cp -f "$SRC_PROGRAMS" "$ROOT/programs.conf.new"
			run chmod 640 "$ROOT/programs.conf.new"
		else
			run cp -f "$SRC_PROGRAMS" "$ROOT/programs.conf"
			run chmod 640 "$ROOT/programs.conf"
		fi
	fi
	# root_dir is the one key that must match where we just put everything.
	[ "$ROOT" = /opt/mig/agent ] || conf_set "$conf" root_dir "$ROOT"
	[ -n "$SERVER" ] && conf_set "$conf" command_url "$SERVER"
	[ -n "$REPORT_URL" ] && conf_set "$conf" report_url "$REPORT_URL"
	[ "$FROM_METADATA" = 1 ] && apply_metadata "$conf"
	if [ "$ROOT" != /opt/mig/agent ]; then
		for key in vm_id_file log_file token_file programs_file; do
			current=$(conf_get "$conf" "$key" || true)
			case "$current" in
				/opt/mig/agent/*)
					conf_set "$conf" "$key" "$ROOT${current#/opt/mig/agent}" ;;
			esac
		done
	fi
	return 0
}

install_service() {
	case "$INIT" in
		systemd)
			[ -n "$SRC_UNIT" ] || die "mig-agent.service 템플릿을 찾지 못했습니다"
			run mkdir -p "$SYSTEMD_DIR"
			if [ "$DRY_RUN" = 1 ]; then
				echo "[dry-run] $SERVICE_FILE 작성 (__ROOT__ -> $ROOT)"
			else
				sed "s|__ROOT__|$ROOT|g" "$SRC_UNIT" > "$SERVICE_FILE"
				chmod 644 "$SERVICE_FILE"
			fi
			say "systemd unit: $SERVICE_FILE"
			service_cmd reload
			service_cmd enable
			;;
		sysv)
			[ -n "$SRC_INIT" ] || die "mig-agent.init 템플릿을 찾지 못했습니다"
			run mkdir -p "$INITD_DIR"
			if [ "$DRY_RUN" = 1 ]; then
				echo "[dry-run] $INIT_SCRIPT 작성 (__ROOT__ -> $ROOT)"
			else
				sed "s|__ROOT__|$ROOT|g" "$SRC_INIT" > "$INIT_SCRIPT"
				chmod 755 "$INIT_SCRIPT"
			fi
			say "SysV init 스크립트: $INIT_SCRIPT (systemd 없음)"
			service_cmd enable
			;;
		none)
			warn "init 시스템을 찾지 못했습니다. 서비스 등록 없이 파일만 설치했습니다"
			;;
	esac
}

# report_config_drift says what the bundle's defaults have that this machine's
# configuration does not. It changes nothing.
#
# **`upgrade` deliberately never touches agent.conf or programs.conf** - an
# upgrade must not change a working VM's settings - and it does not even leave
# a `.new` beside them, because it never calls install_configs. The cost is
# that **a bundle whose defaults changed does not reach an already-installed
# VM, and nothing says so.** The operator finds out later, from a symptom:
#
#   - a new command kind missing from programs.conf is answered `unknown_kind`,
#     so the command fails and the queue keeps moving - it looks like a bad
#     request, not a stale file;
#   - a new progress filter value missing from agent.conf silently drops the
#     lines it would have admitted. Measured 2026-09-30: every backup ran with
#     no progress text at all because `log` was not in progress_event_values,
#     and it took reading a 43,755-byte stdout to find out.
#
# Three separate times on 2026-09-30 someone (including this session) read the
# upgrade as having merged the new defaults. So the upgrade now prints the
# difference. **Warning, never merging**: the settings are the operator's, and
# an upgrade that edits them is the thing this design refuses to do.
report_config_drift() {
	[ "$DRY_RUN" = 1 ] && return 0

	# Command kinds: the left-hand side of every "kind = program" line.
	if [ -n "$SRC_PROGRAMS" ] && [ -f "$ROOT/programs.conf" ]; then
		missing=""
		for kind in $(sed -n 's/^[ 	]*\([a-z][a-z0-9_.-]*\)[ 	]*=.*/\1/p' "$SRC_PROGRAMS"); do
			if ! grep -qE "^[ 	]*$kind[ 	]*=" "$ROOT/programs.conf"; then
				missing="$missing $kind"
			fi
		done
		if [ -n "$missing" ]; then
			warn "이 번들의 programs.conf.example 에는 있는데 $ROOT/programs.conf 에는 없는 kind:$missing"
			warn "  업그레이드는 설정을 건드리지 않습니다. 그 kind 로 온 명령은 unknown_kind 로 실패합니다."
			warn "  필요하면 손으로 넣으십시오 - 본보기는 $SRC_PROGRAMS 입니다."
		fi
	fi

	# Settings: report a key whose value differs, not every key.
	if [ -n "$SRC_CONF" ] && [ -f "$ROOT/agent.conf" ]; then
		drift=""
		for key in $(sed -n 's/^[ 	]*\([a-z][a-z0-9_]*\)[ 	]*=.*/\1/p' "$SRC_CONF" | sort -u); do
			# Site-specific by nature: these are meant to differ.
			case "$key" in
				command_url|report_url|vm_id|log_level|progress_mode) continue ;;
			esac
			want=$(conf_get "$SRC_CONF" "$key" || true)
			have=$(conf_get "$ROOT/agent.conf" "$key" || true)
			[ "$want" = "$have" ] && continue
			# A key the machine does not set at all falls back to the built-in
			# default, which is what the example states - so that is not drift.
			[ -z "$have" ] && continue
			drift="$drift
    $key: 번들 기본값 '$want' · 이 기계 '$have'"
		done
		if [ -n "$drift" ]; then
			warn "번들 기본값과 다른 설정이 있습니다 (그대로 둡니다):$drift"
			warn "  의도한 값이면 무시하십시오. 번들 쪽이 바뀐 것이라면 손으로 맞추십시오."
		fi
	fi
}

do_install() {
	need_root
	find_source
	verify_bundle
	version=$("$SRC_BIN" version 2>/dev/null | head -1)
	say "설치: $version -> $ROOT (init: $INIT)"
	install_tree
	install_binary
	install_portable
	install_vendor_dir
	install_configs
	install_service
	if [ "$NO_START" = 1 ]; then
		say "--no-start: 서비스를 시작하지 않았습니다"
	else
		service_cmd start
	fi
	say "완료. 설정 $ROOT/agent.conf, 로그 $ROOT/logs/agent.log"
	check_repository_tools
	if [ "${CONF_IS_NEW:-1}" = 1 ]; then
		cmd_url=$(conf_get "$ROOT/agent.conf" command_url || true)
		rep_url=$(conf_get "$ROOT/agent.conf" report_url || true)
		[ -n "$cmd_url" ] || warn "command_url 이 비어 있습니다"
		[ -n "$rep_url" ] || warn "report_url 이 비어 있습니다 - 등록도 보고도 할 수 없습니다"
	fi
}

# ---------------------------------------------------------------------------
# upgrade
# ---------------------------------------------------------------------------

do_upgrade() {
	need_root
	[ -f "$ROOT/bin/mig-agent" ] || die "$ROOT 에 설치돼 있지 않습니다. install 을 쓰십시오"
	find_source
	verify_bundle
	old=$("$ROOT/bin/mig-agent" version 2>/dev/null | head -1)
	new=$("$SRC_BIN" version 2>/dev/null | head -1)
	say "업그레이드: $old -> $new"

	# Plan §9 risk 4: "업그레이드 중 중단 - 실행 중 명령 없을 때만 교체".
	waited=0
	while running_command; do
		if [ "$FORCE" = 1 ]; then
			warn "명령이 실행 중인데 --force 라 교체합니다. 그 명령은 중단(interrupted)으로 보고되고 MQ 가 재배달합니다"
			break
		fi
		if [ "$waited" -ge "$WAIT_SECONDS" ]; then
			die "명령이 아직 실행 중이라 업그레이드를 멈췄습니다 (${WAIT_SECONDS}초 대기). --wait 을 늘리거나 --force 를 쓰십시오" 3
		fi
		[ "$waited" = 0 ] && say "실행 중인 명령이 끝나기를 기다립니다 (최대 ${WAIT_SECONDS}초)"
		sleep 5
		waited=$((waited + 5))
	done

	service_cmd stop
	install_binary
	# The portable programs are versioned with the agent, not with the VM: a new
	# bundle may carry a new program, and leaving the old one behind would run a
	# binary the new manifest does not list. The configuration is never touched.
	install_portable
	install_vendor_dir
	# **Say what the new bundle's defaults have that this machine does not.**
	# Nothing is merged; see report_config_drift.
	report_config_drift
	# The service files can change between versions; the configuration never
	# is touched by an upgrade.
	install_service
	if [ "$NO_START" = 1 ]; then
		say "--no-start: 서비스를 다시 시작하지 않았습니다"
	else
		service_cmd start
	fi
	say "완료. 설정은 그대로입니다 ($ROOT/agent.conf)"
}

# ---------------------------------------------------------------------------
# uninstall
# ---------------------------------------------------------------------------

do_uninstall() {
	need_root
	say "제거: $ROOT (init: $INIT)"
	service_cmd stop
	service_cmd disable
	case "$INIT" in
		systemd)
			run rm -f "$SERVICE_FILE"
			service_cmd reload
			;;
		sysv)
			run rm -f "$INIT_SCRIPT"
			;;
	esac
	run rm -f /var/run/mig-agent.pid /var/lock/subsys/mig-agent /var/log/mig-agent.out
	if [ "$KEEP_STATE" = 1 ]; then
		# Everything except state/: the vm id, the token and the journals are
		# what a re-install would otherwise have to get by registering again.
		for path in "$ROOT/bin" "$ROOT/work" "$ROOT/logs" "$ROOT/agent.conf" \
		            "$ROOT/agent.conf.new" "$ROOT/programs.conf" "$ROOT/programs.conf.new"; do
			run rm -rf "$path"
		done
		say "--keep-state: $ROOT/state 를 남겨 두었습니다"
	else
		run rm -rf "$ROOT"
		# Only remove the parent when it is ours and empty.
		parent=$(dirname "$ROOT")
		if [ "$parent" = /opt/mig ] && [ -d "$parent" ]; then
			rmdir "$parent" 2>/dev/null || true
		fi
	fi
	say "완료"
}

# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------

do_status() {
	echo "root_dir       $ROOT"
	echo "init           $INIT"
	if [ -x "$ROOT/bin/mig-agent" ]; then
		echo "binary         $ROOT/bin/mig-agent ($("$ROOT/bin/mig-agent" version 2>/dev/null | head -1))"
	else
		echo "binary         (없음)"
	fi
	case "$INIT" in
		systemd) [ -f "$SERVICE_FILE" ] && echo "service        $SERVICE_FILE" || echo "service        (없음)" ;;
		sysv)    [ -f "$INIT_SCRIPT" ] && echo "service        $INIT_SCRIPT" || echo "service        (없음)" ;;
	esac
	echo "service state  $(service_cmd status)"
	if running_command; then
		echo "running command  있음 (업그레이드는 기다립니다)"
	else
		echo "running command  없음"
	fi
	# Everything else the agent itself can say, offline.
	if [ -x "$ROOT/bin/mig-agent" ] && [ -f "$ROOT/agent.conf" ]; then
		echo
		"$ROOT/bin/mig-agent" status -c "$ROOT/agent.conf" 2>/dev/null || true
	fi
}

case "$ACTION" in
	install)   do_install ;;
	upgrade)   do_upgrade ;;
	uninstall) do_uninstall ;;
	status)    do_status ;;
	-h|--help|help) usage 0 ;;
	*)         die "알 수 없는 동작: $ACTION (install|upgrade|uninstall|status)" 2 ;;
esac
