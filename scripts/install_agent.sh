#!/bin/sh
# install_agent.sh — client VM 에 mig-agent 를 설치한다 (번들 내려받기 + 무결성 확인 + 설치).
#
# 프로비저닝된 VM 은 cloud-init user_data 가 같은 일을 자동으로 한다
# (api/tofu-prov/prov/run.py 의 render_user_data). 이 스크립트는 **손으로 해야 할 때**를 위한 것이다:
#   - 이미 떠 있는 VM 에 나중에 agent 를 넣을 때
#   - cloud-init 이 없거나 user_data 가 돌지 않은 이미지
#   - 설치 과정을 눈으로 보며 확인할 때
#
# user_data 와 **같은 순서·같은 규칙**을 따른다. 달라지면 "자동은 되는데 수동은 안 된다"(또는 그 반대)가
# 생기고, 그 차이는 현장에서 찾기 어렵다.
#
# 사용법
#   sudo ./install_agent.sh --bundle-url URL --bundle-sha256 HEX --from-metadata
#   sudo ./install_agent.sh --bundle-url URL --bundle-sha256 HEX \
#        --server http://10.0.0.5:8000 --report-url http://10.0.0.5:3000
#
# 옵션
#   --bundle-url URL       번들(tar.gz) 주소                                   [필수]
#   --bundle-sha256 HEX    그 번들의 sha256 (소문자 64자)                      [필수]
#   --from-metadata        주소를 메타데이터에서 읽는다 (프로비저닝된 VM)
#   --server URL           MQ 서버 주소 (명령 수신).   --from-metadata 없을 때
#   --report-url URL       rest-api 주소 (보고).       --from-metadata 없을 때
#   --root DIR             설치 위치 (기본 /opt/mig/agent)
#   --init systemd|sysv|none   init 방식을 강제한다 (기본 auto)
#   --force                이미 설치돼 있어도 다시 설치한다
#   --dry-run              무엇을 할지만 출력한다
#   -h, --help             이 도움말
#
# 종료 코드: 0 성공 / 1 실패 / 2 사용법 오류
#
# **토큰은 이 스크립트가 다루지 않는다.** 프로세스 인자는 같은 호스트의 누구나 `ps` 로 본다.
# 토큰이 agent 에 닿는 길은 둘뿐이다 — 프로비저닝 VM 은 메타데이터(`mig_token`), 수동 설치는
# 설치 뒤 `<root>/state/token` 에 0600 으로 직접 넣는다.

set -eu

PROG=$(basename "$0")
BUNDLE_URL=""
BUNDLE_SHA=""
FROM_METADATA=0
SERVER=""
REPORT_URL=""
ROOT=/opt/mig/agent
INIT_WANT=""
FORCE=0
DRY_RUN=0

say()  { printf '%s\n' "$*"; }
die()  { printf '%s: %s\n' "$PROG" "$1" >&2; exit "${2:-1}"; }
run()  { if [ "$DRY_RUN" -eq 1 ]; then printf '  (dry-run) %s\n' "$*"; else eval "$@"; fi; }
# 도움말은 머리말 전체를 그대로 쓴다. **줄 번호를 박지 않는다** — 박아 두면 머리말이 자라거나
# 줄어들 때 조용히 틀린다(2026-10-06 전수 점검: 이 저장소 13곳 중 9곳이 어긋나 있었고, 넘친
# 쪽은 `set -eu` 같은 코드가 도움말처럼 보여 읽는 사람이 자기를 의심하게 된다). 주석이
# 끝나는 곳까지 읽으면 머리말이 바뀌어도 따라온다.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-2}"; }

while [ $# -gt 0 ]; do
	case $1 in
		--bundle-url)    [ $# -ge 2 ] || die "--bundle-url 에 값이 없습니다" 2; BUNDLE_URL=$2; shift ;;
		--bundle-sha256) [ $# -ge 2 ] || die "--bundle-sha256 에 값이 없습니다" 2; BUNDLE_SHA=$2; shift ;;
		--server)        [ $# -ge 2 ] || die "--server 에 값이 없습니다" 2; SERVER=$2; shift ;;
		--report-url)    [ $# -ge 2 ] || die "--report-url 에 값이 없습니다" 2; REPORT_URL=$2; shift ;;
		--root)          [ $# -ge 2 ] || die "--root 에 값이 없습니다" 2; ROOT=$2; shift ;;
		--init)          [ $# -ge 2 ] || die "--init 에 값이 없습니다" 2; INIT_WANT=$2; shift ;;
		--from-metadata) FROM_METADATA=1 ;;
		--force)         FORCE=1 ;;
		--dry-run)       DRY_RUN=1 ;;
		-h|--help)       usage 0 ;;
		# install.sh 가 거부하는 것을 여기서 먼저 거부한다. 여기까지 와서야 막히면
		# 그때는 이미 토큰이 셸 히스토리와 ps 에 남은 뒤다.
		--token|--token=*)
			die "토큰은 인자로 받지 않습니다 (ps 로 노출됩니다).
  프로비저닝 VM: 메타데이터의 mig_token 을 agent 가 직접 읽습니다 (--from-metadata)
  수동 설치:     설치 뒤 ${ROOT}/state/token 에 0600 으로 직접 넣으십시오" 2 ;;
		*) die "모르는 인자: $1" 2 ;;
	esac
	shift
done

# --- 인자 검사 -------------------------------------------------------------

[ -n "$BUNDLE_URL" ] || die "--bundle-url 이 필요합니다" 2
# 해시를 선택으로 두지 않는다. 번들이 http 로 올 수도 있어 무결성 장치가 이것뿐이고,
# 검사 없이 받아 설치하는 것은 "설치했다" 보다 나쁘다 — 무엇을 설치했는지 모른다.
[ -n "$BUNDLE_SHA" ] || die "--bundle-sha256 이 필요합니다 (해시 없이 받으면 무엇을 설치했는지 알 수 없습니다)" 2
case $BUNDLE_SHA in
	*[!0-9a-f]* | "") die "--bundle-sha256 은 소문자 hex 여야 합니다" 2 ;;
esac
[ ${#BUNDLE_SHA} -eq 64 ] || die "--bundle-sha256 은 64자여야 합니다 (받은 값 ${#BUNDLE_SHA}자)" 2

if [ "$FROM_METADATA" -eq 0 ] && [ -z "$SERVER" ] && [ -z "$REPORT_URL" ]; then
	die "--from-metadata 를 주거나 --server / --report-url 을 주십시오" 2
fi

[ "$DRY_RUN" -eq 1 ] || [ "$(id -u)" = 0 ] || die "root 로 실행해야 합니다 (sudo)" 2

# --- 이미 설치돼 있나 -------------------------------------------------------
#
# user_data 의 `test -x` 게이트와 같은 판정이다. 복원된 디스크에는 원본의 agent 가 이미
# 있으므로 다시 내려받지 않는다. 다시 깔아야 하면 --force 를 준다.
if [ -x "${ROOT}/bin/mig-agent" ] && [ "$FORCE" -eq 0 ]; then
	say "이미 설치돼 있습니다: ${ROOT}/bin/mig-agent"
	say "다시 설치하려면 --force 를 주십시오."
	exit 0
fi

# --- 받을 수단 --------------------------------------------------------------

if command -v curl >/dev/null 2>&1; then
	FETCH='curl -fsSL -o'
elif command -v wget >/dev/null 2>&1; then
	FETCH='wget -qO'
else
	die "curl 도 wget 도 없습니다 — 번들을 내려받을 수 없습니다"
fi

# CentOS 6 을 포함해 coreutils 에 sha256sum 이 있지만, 없는 이미지를 위해 물러설 곳을 둔다.
if command -v sha256sum >/dev/null 2>&1; then
	SHA_CHECK='sha256sum -c -'
elif command -v openssl >/dev/null 2>&1; then
	SHA_CHECK=''   # 아래에서 따로 처리한다
else
	die "sha256sum 도 openssl 도 없습니다 — 번들 무결성을 확인할 수 없습니다"
fi

# --- 작업 디렉토리 ----------------------------------------------------------
#
# /tmp 에 남기지 않는다. user_data 는 cloud-init 이 정리하지만 손으로 돌릴 때는 아무도 안 치운다.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mig-agent-install.XXXXXX")
cleanup() { [ -n "${WORK:-}" ] && rm -rf -- "$WORK"; }
trap cleanup EXIT INT TERM

TARBALL="${WORK}/mig-agent.tgz"

say "1) 번들 내려받기: ${BUNDLE_URL}"
run "$FETCH '$TARBALL' '$BUNDLE_URL'"

say "2) 무결성 확인 (sha256)"
if [ "$DRY_RUN" -eq 1 ]; then
	say "  (dry-run) echo '${BUNDLE_SHA}  ${TARBALL}' | sha256sum -c -"
elif [ -n "$SHA_CHECK" ]; then
	printf '%s  %s\n' "$BUNDLE_SHA" "$TARBALL" | $SHA_CHECK
else
	got=$(openssl dgst -sha256 "$TARBALL" | sed 's/.*= *//')
	[ "$got" = "$BUNDLE_SHA" ] || die "번들 해시가 맞지 않습니다
  기대: $BUNDLE_SHA
  실제: $got"
	say "${TARBALL}: OK"
fi

say "3) 풀기"
run "mkdir -p '${WORK}/bundle'"
run "tar xzf '$TARBALL' -C '${WORK}/bundle' --strip-components=1"

say "4) 설치"
set -- install --root "$ROOT"
[ "$FROM_METADATA" -eq 1 ] && set -- "$@" --from-metadata
[ -n "$SERVER" ]     && set -- "$@" --server "$SERVER"
[ -n "$REPORT_URL" ] && set -- "$@" --report-url "$REPORT_URL"
[ -n "$INIT_WANT" ]  && set -- "$@" --init "$INIT_WANT"
if [ "$DRY_RUN" -eq 1 ]; then
	say "  (dry-run) sh ${WORK}/bundle/install.sh $*"
else
	[ -f "${WORK}/bundle/install.sh" ] || die "번들 안에 install.sh 가 없습니다 (번들이 맞습니까?)"
	sh "${WORK}/bundle/install.sh" "$@"
fi

# --- 재시작 -----------------------------------------------------------------
#
# install.sh 가 init 을 감지해 등록하고 띄운다. 그래도 한 번 더 거는 이유는 --force 로
# 덮어쓴 경우 옛 프로세스가 돌고 있을 수 있기 때문이다.
#
# **실패를 삼키지 않는다.** `|| true` 를 붙이면 "설치는 됐는데 agent 만 안 뜬" 상태가
# 성공으로 보인다 — 가장 찾기 어려운 형태다.
# CentOS 6 에는 systemd 가 없다(upstart/SysV).
say "5) 서비스 확인"
if [ "$DRY_RUN" -eq 1 ]; then
	say "  (dry-run) systemd 가 돌고 있으면 systemctl restart, 아니면 service mig-agent restart"
elif [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
	# `command -v systemctl` 만으로는 안 된다 — 컨테이너·chroot·복구 환경에는 systemctl
	# 바이너리가 있어도 systemd 가 PID 1 로 돌지 않아 D-Bus 연결이 실패한다(실측).
	# `/run/systemd/system` 은 systemd 가 **실제로 돌고 있을 때만** 생긴다. install.sh 도
	# 같은 판정을 쓴다 — 두 곳이 갈리면 "설치는 됐는데 기동이 안 된" 상태가 된다.
	systemctl restart mig-agent.service
elif [ -x /etc/init.d/mig-agent ]; then
	# init 스크립트를 **직접** 부른다. `service` 는 그 래퍼일 뿐이고 최소 설치 이미지에는
	# 없다(centos:6·centos:7 컨테이너 실측 — `service: command not found`).
	/etc/init.d/mig-agent restart
else
	say "  init 스크립트를 찾지 못했습니다 — install.sh 의 경고를 확인하십시오"
fi

say ""
say "완료. 설치 위치: ${ROOT}"
if [ "$FROM_METADATA" -eq 0 ]; then
	say ""
	say "수동 설치는 토큰을 직접 넣어야 합니다:"
	say "  install -m 0600 -o root -g root /dev/null ${ROOT}/state/token"
	say "  printf '%s' '<등록 토큰>' > ${ROOT}/state/token"
	say "  # 그 뒤 서비스를 다시 시작하십시오"
fi
