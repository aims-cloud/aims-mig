#!/bin/sh
# install_cases.sh - the assertions for install.sh, run INSIDE a container.
#
# scripts/test_install.sh starts this in centos:6 (the SysV branch, which is
# the one CentOS 6 actually uses) and in a modern image (the systemd branch,
# with systemctl absent so only the file work is exercised).
#
# The bundle is mounted read-only at /bundle; everything is installed into
# /opt/mig/agent and torn down again.
#
# There is no "set -e" on purpose: a failing assertion must be reported and
# the rest of the cases must still run.
set -u

BUNDLE=${BUNDLE:-/bundle}
ROOT=/opt/mig/agent
INIT=${INIT_SYSTEM:-sysv}
fails=0
n=0

ok()   { n=$((n+1)); echo "  ok   $*"; }
bad()  { n=$((n+1)); fails=$((fails+1)); echo "  FAIL $*"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
case_() { echo; echo "== $*"; }

install_sh() { sh "$BUNDLE/install.sh" "$@"; }
mode() { stat -c %a "$1" 2>/dev/null || echo "?"; }

# ---------------------------------------------------------------------------
case_ "install (init=$INIT)"
if ! install_sh install --init "$INIT" --no-start --server http://10.0.0.5:8000 \
	--report-url http://10.0.0.5:3000 >/tmp/install.log 2>&1; then
	cat /tmp/install.log
	echo "install 이 실패했습니다 - 나머지 검사는 의미가 없습니다"
	exit 1
fi

[ -x "$ROOT/bin/mig-agent" ]; check $? "바이너리가 설치됐다"
"$ROOT/bin/mig-agent" version >/dev/null 2>&1; check $? "설치한 바이너리가 이 커널에서 실행된다"
[ -f "$ROOT/agent.conf" ]; check $? "agent.conf 이 놓였다"
[ "$(mode "$ROOT/agent.conf")" = 640 ]; check $? "agent.conf 0640 (비밀은 없지만 남이 읽을 것도 아니다)"
[ "$(mode "$ROOT/state")" = 700 ]; check $? "state/ 0700 (토큰·신원이 들어간다)"
[ "$(mode "$ROOT/work")" = 700 ]; check $? "work/ 0700 (프로그램 출력이 들어간다)"
[ "$(mode "$ROOT/bin")" = 755 ]; check $? "bin/ 0755"
grep -q "^command_url = http://10.0.0.5:8000$" "$ROOT/agent.conf"; check $? "--server 가 command_url 에 들어갔다"
grep -q "^report_url = http://10.0.0.5:3000$" "$ROOT/agent.conf"; check $? "--report-url 이 report_url 에 들어갔다"
[ "$(grep -c '^command_url' "$ROOT/agent.conf")" = 1 ]; check $? "키가 중복되지 않았다"

if [ "$INIT" = sysv ]; then
	[ -x /etc/init.d/mig-agent ]; check $? "SysV init 스크립트가 설치됐다"
	grep -q "^ROOT=$ROOT$" /etc/init.d/mig-agent; check $? "init 스크립트의 __ROOT__ 가 치환됐다"
	sh -n /etc/init.d/mig-agent; check $? "init 스크립트 문법이 올바르다"
	/etc/init.d/mig-agent status >/dev/null 2>&1; rc=$?; [ "$rc" = 3 ]; check $? "status 가 '멈춤'(3)을 보고한다 (실제 $rc)"
	[ ! -f /etc/systemd/system/mig-agent.service ]; check $? "systemd unit 은 만들지 않았다"
else
	[ -f /etc/systemd/system/mig-agent.service ]; check $? "systemd unit 이 설치됐다"
	grep -q "ExecStart=$ROOT/bin/mig-agent run" /etc/systemd/system/mig-agent.service; check $? "unit 의 __ROOT__ 가 치환됐다"
	grep -q "After=network-online.target cloud-final.service" /etc/systemd/system/mig-agent.service; check $? "cloud-final 뒤에 뜨도록 돼 있다"
	[ ! -f /etc/init.d/mig-agent ]; check $? "SysV 스크립트는 만들지 않았다"
fi

# ---------------------------------------------------------------------------
case_ "두 번째 설치는 멱등이고 설정을 덮지 않는다"
echo "poll_wait_sec = 7" >> "$ROOT/agent.conf"
before=$(cat "$ROOT/agent.conf")
install_sh install --init "$INIT" --no-start >/tmp/install2.log 2>&1
check $? "두 번째 설치가 성공한다"
[ "$(cat "$ROOT/agent.conf")" = "$before" ]; check $? "운영자가 고친 agent.conf 이 그대로다"
[ -f "$ROOT/agent.conf.new" ]; check $? "새 기본값은 agent.conf.new 로 따로 놓였다"
grep -q "agent.conf.new" /tmp/install2.log; check $? "덮지 않았다고 말해 준다"
if [ "$INIT" = sysv ]; then
	[ "$(ls /etc/init.d/ | grep -c '^mig-agent$')" = 1 ]; check $? "init 스크립트가 늘어나지 않았다"
fi

# ---------------------------------------------------------------------------
case_ "토큰은 인자로 받지 않는다"
install_sh install --token secret-token --init "$INIT" --no-start >/tmp/token.log 2>&1
rc=$?; [ "$rc" != 0 ]; check $? "--token 을 거부한다 (종료코드 $rc)"
grep -q "인자로 받지 않습니다" /tmp/token.log; check $? "어디에 두라고 알려 준다"

# ---------------------------------------------------------------------------
case_ "업그레이드는 실행 중인 명령을 기다린다"
mkdir -p "$ROOT/state/jobs"
cat > "$ROOT/state/jobs/1.json" <<'J'
{"command_id":1,"seq":1,"kind":"migrate.start","status":"running","started_at":"2026-09-21T08:00:00Z"}
J
install_sh upgrade --init "$INIT" --no-start --wait 0 >/tmp/upgrade.log 2>&1
rc=$?
[ "$rc" = 3 ]; check $? "명령이 실행 중이면 종료코드 3 으로 멈춘다 (실제 $rc)"
grep -q "force" /tmp/upgrade.log; check $? "강제 방법을 알려 준다"

install_sh upgrade --init "$INIT" --no-start --force >/tmp/upgrade2.log 2>&1
check $? "--force 면 진행한다"
grep -q "중단(interrupted)" /tmp/upgrade2.log; check $? "그 명령이 중단 보고된다고 경고한다"
[ -x "$ROOT/bin/mig-agent" ]; check $? "업그레이드 뒤에도 바이너리가 멀쩡하다"
[ ! -f "$ROOT/bin/mig-agent.new" ]; check $? "임시 파일이 남지 않았다"
grep -q "poll_wait_sec = 7" "$ROOT/agent.conf"; check $? "업그레이드가 설정을 건드리지 않았다"

# ---------------------------------------------------------------------------
case_ "uninstall --keep-state"
printf 'vm-0142\n' > "$ROOT/state/keepme"
install_sh uninstall --init "$INIT" --keep-state >/tmp/uninstall1.log 2>&1
check $? "제거가 성공한다"
[ -f "$ROOT/state/keepme" ]; check $? "state/ 는 남았다"
[ ! -d "$ROOT/bin" ]; check $? "bin/ 은 지워졌다"
[ ! -f "$ROOT/agent.conf" ]; check $? "agent.conf 은 지워졌다"

# ---------------------------------------------------------------------------
case_ "uninstall 은 잔재를 남기지 않는다"
install_sh install --init "$INIT" --no-start >/dev/null 2>&1
install_sh uninstall --init "$INIT" >/tmp/uninstall2.log 2>&1
check $? "제거가 성공한다"
[ ! -d "$ROOT" ]; check $? "$ROOT 가 사라졌다"
[ ! -f /etc/init.d/mig-agent ]; check $? "SysV 스크립트가 사라졌다"
[ ! -f /etc/systemd/system/mig-agent.service ]; check $? "systemd unit 이 사라졌다"
[ ! -f /var/run/mig-agent.pid ]; check $? "pid 파일이 없다"
[ ! -f /var/log/mig-agent.out ]; check $? "로그 잔재가 없다"

# ---------------------------------------------------------------------------
case_ "config-drive 에서 서버 주소를 읽는다"
mkdir -p /tmp/cfgdrive
cat > /tmp/cfgdrive/meta_data.json <<'J'
{"uuid": "aaaa-1111", "hostname": "web-01",
 "meta": {"mig_token": "one-time-token", "mig_server": "http://10.0.0.9:8000",
          "mig_request": "req-8f3c12", "mig_seq": "1"}}
J
MIG_METADATA_URL=http://127.0.0.1:1/none \
MIG_CONFIG_DRIVE_PATHS=/tmp/cfgdrive/meta_data.json \
	install_sh install --init "$INIT" --no-start --from-metadata >/tmp/meta.log 2>&1
check $? "--from-metadata 설치가 성공한다"
grep -q "^command_url = http://10.0.0.9:8000$" "$ROOT/agent.conf"; check $? "mig_server 가 command_url 이 됐다"
[ ! -f "$ROOT/state/token" ]; check $? "토큰은 디스크에 쓰지 않는다 (agent 가 메타데이터에서 직접 읽는다)"
install_sh uninstall --init "$INIT" >/dev/null 2>&1

# ---------------------------------------------------------------------------
case_ "다른 루트로도 설치된다"
install_sh install --init "$INIT" --no-start --root /srv/mig >/tmp/root.log 2>&1
check $? "--root 설치가 성공한다"
grep -q "^root_dir = /srv/mig$" /srv/mig/agent.conf; check $? "root_dir 이 따라간다"
grep -q "^log_file = /srv/mig/logs/agent.log$" /srv/mig/agent.conf; check $? "파생 경로도 따라간다"
install_sh uninstall --init "$INIT" --root /srv/mig >/dev/null 2>&1
[ ! -d /srv/mig ]; check $? "그 루트도 깨끗이 지워진다"

echo
echo "결과: $((n - fails))/$n 통과"
[ "$fails" = 0 ] || exit 1
