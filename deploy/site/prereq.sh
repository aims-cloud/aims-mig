#!/usr/bin/env bash
#
# prereq.sh — 맨 Ubuntu VM 을 관리 VM 으로 쓸 수 있게 만든다. **새 VM 에서 먼저 돌린다.**
#
#   sudo ./prereq.sh              설치한다
#   ./prereq.sh --check           아무것도 바꾸지 않고 무엇이 없는지만 본다
#
# 설치 안내서 2절의 명령을 그대로 옮겼고 추측한 것은 없다.
# 설치하는 것은 **플랫폼이 돌기 위해 필요한 것뿐**이다 — `init.md` 2-5 의 Go·gopls·LSP·
# Claude Code 플러그인은 개발 보조 도구라 넣지 않는다.
#
# ## 멱등하다. 되돌릴 수 없는 일은 하지 않는다
#
# 이미 있는 것은 건너뛰고, **`/etc/docker/daemon.json` 이 이미 있으면 덮어쓰지 않는다**
# (그 호스트에 다른 설정이 있을 수 있다 — 경고만 하고 지나간다).
# `/etc/exports` 는 **건드리지 않는다** — 열어 줄 대역을 여기서는 모르기 때문이다.
# `install.sh` 가 끝에 그 한 줄을 정확한 대역과 함께 찍어 준다.
set -euo pipefail

CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1
[ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] && {
  awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "${BASH_SOURCE[0]}"; exit 0; }

die()  { echo "✗ $*" >&2; exit 1; }
ok()   { echo "  ✓ $*"; }
say()  { echo "  $*"; }
warn() { echo "  ⚠ $*"; }
todo() { echo "  · $*"; }

# **root 로만 돌린다 — `install.sh` 와 같은 규칙이다.** 두 길을 열어 두면 둘 다
# 반쯤만 된다(2026-10-18 실측). apt·/etc/docker·usermod 가 어차피 root 를 요구한다.
if [ "$(id -u)" -ne 0 ] && [ "$CHECK" -eq 0 ]; then
  die "root 로 돌려야 합니다:  sudo ./prereq.sh"
fi
SUDO=""
# 플랫폼은 uid 1000 으로 돈다(`compose.yaml` 의 user "1000:1000"). 그 사용자가 소유자다.
OPER_UID=1000
RUN_USER=$(id -nu "$OPER_UID" 2>/dev/null || true)
if [ -z "$RUN_USER" ] && [ "$CHECK" -eq 0 ]; then
  die "uid $OPER_UID 사용자가 없습니다. 만드십시오:
     adduser --uid $OPER_UID --gecos '' --disabled-password mig && usermod -aG docker mig"
fi
RUN_USER=${RUN_USER:-root}

. /etc/os-release 2>/dev/null || die "/etc/os-release 를 못 읽었습니다"
[ "${ID:-}" = "ubuntu" ] || warn "Ubuntu 가 아닙니다 (${ID:-?} ${VERSION_ID:-}) — init.md 2절은 Ubuntu 24.04 기준입니다"

echo "── 지금 상태 ─────────────────────────────────────────────"
have_docker=0; have_compose=0; have_nfs=0
command -v docker >/dev/null && have_docker=1
docker compose version >/dev/null 2>&1 && have_compose=1
command -v exportfs >/dev/null && have_nfs=1
[ "$have_docker" -eq 1 ] && ok "docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ,)" || todo "docker 없음"
[ "$have_compose" -eq 1 ] && ok "docker compose $(docker compose version --short 2>/dev/null)" || todo "docker compose 플러그인 없음"
[ "$have_nfs" -eq 1 ] && ok "nfs-kernel-server 있음" || todo "nfs-kernel-server 없음"
[ -d /project ] && ok "/project 있음 (소유 $(stat -c '%U' /project))" || todo "/project 없음"
if [ -d /var/lib/mig/prov ]; then
  m=$(stat -c '%u:%g %a' /var/lib/mig/prov)
  [ "$m" = "1000:10001 2770" ] && ok "/var/lib/mig/prov  $m" || todo "/var/lib/mig/prov 권한이 $m (1000:10001 2770 이어야 함)"
else todo "/var/lib/mig/prov 없음"; fi

if [ "$CHECK" -eq 1 ]; then
  echo; echo "점검만 했습니다 — 아무것도 바꾸지 않았습니다."
  exit 0
fi

echo
echo "── 1. /project (init.md 2-1) ─────────────────────────────"
$SUDO mkdir -p /project
# **필요할 때만 chown 한다.** 이미 맞는데 재귀로 다시 돌리면, 안에 일부러 다른 소유로
# 둔 파일까지 바꿔 버린다. 멱등이란 「두 번 해도 같다」가 아니라 「두 번째엔 아무것도
# 하지 않는다」에 가깝다.
if [ "$(stat -c '%U' /project)" = "$RUN_USER" ]; then
  ok "/project — 이미 $RUN_USER 소유"
else
  $SUDO chown -R "$RUN_USER":"$RUN_USER" /project    # root 소유면 파일 생성이 막힌다
  ok "/project — 소유를 $RUN_USER 로 바꿨습니다"
fi

echo
echo "── 2. Docker (init.md 2-2) ───────────────────────────────"
if [ "$have_docker" -eq 1 ] && [ "$have_compose" -eq 1 ]; then
  ok "이미 있습니다 — 건너뜁니다"
else
  say "공식 저장소를 등록합니다 (기본 docker.io 는 compose 플러그인이 빠질 수 있습니다)"
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq ca-certificates curl
  $SUDO install -m 0755 -d /etc/apt/keyrings
  $SUDO curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  $SUDO chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    | $SUDO tee /etc/apt/sources.list.d/docker.list > /dev/null
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  ok "docker $(docker --version | awk '{print $3}' | tr -d ,) + compose $(docker compose version --short)"
fi

# 컨테이너 로그가 디스크를 먹지 않게 한다. **있으면 덮어쓰지 않는다.**
if [ -e /etc/docker/daemon.json ]; then
  warn "/etc/docker/daemon.json 이 이미 있어 그대로 둡니다 — 로그 크기 제한이 걸렸는지 확인하십시오"
else
  echo '{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }' \
    | $SUDO tee /etc/docker/daemon.json > /dev/null
  $SUDO systemctl restart docker
  ok "컨테이너 로그 10m×3 으로 제한"
fi

if id -nG "$RUN_USER" | tr ' ' '\n' | grep -qx docker; then
  ok "$RUN_USER 는 이미 docker 그룹입니다"
  REGROUP=0
else
  $SUDO usermod -aG docker "$RUN_USER"
  ok "$RUN_USER 를 docker 그룹에 넣었습니다"
  REGROUP=1
fi

echo
echo "── 3. NFS 저장소 (init.md 2-4) ───────────────────────────"
if [ "$have_nfs" -eq 1 ]; then
  ok "nfs-kernel-server 이미 있습니다"
else
  $SUDO apt-get install -y -qq nfs-kernel-server
  ok "nfs-kernel-server 설치"
fi
$SUDO install -d -m 0755 /srv/mig-repository
ok "/srv/mig-repository"
say "**/etc/exports 는 건드리지 않았습니다** — 열어 줄 대역을 여기서는 모릅니다."
say "  install.sh 가 끝에 그 한 줄을 정확한 대역과 함께 찍어 줍니다."

echo
echo "── 4. 프로비저닝 state 디렉토리 ──────────────────────────"
# **소유권이 까다롭다 — 쓰는 uid 가 둘이다.** api 가 1000(node), tofu-prov 가 10001(mig)
# 이고 둘 다 써야 한다. 그래서 뿌리를 setgid 로 둔다 — api 가 만드는 하위 디렉토리가
# gid 10001 을 물려받는다. 명령은 `compose.yaml` 주석에 적힌 것 그대로다.
#
# **먼저 만들어 두지 않으면 docker 가 bind mount 대상을 root 소유로 만든다**
# 그러면 작업을 걸 때
# `EACCES: permission denied, mkdir '/var/lib/mig/prov/...'` 로 죽는다 —
# 2026-10-18 에 실제로 그렇게 됐다. 컨테이너는 정상으로 뜨고 프로비저닝만 실패한다.
install -d -o 1000 -g 10001 -m 2770 /var/lib/mig/prov
ok "/var/lib/mig/prov  $(stat -c '%u:%g %a' /var/lib/mig/prov)  (setgid)"

echo
echo "── 5. DOCKER_GID (init.md 2-3) ───────────────────────────"
GID=$(getent group docker | cut -d: -f3)
if [ -n "$GID" ]; then
  ok "docker 그룹 GID = $GID"
  # **틀려도 `docker compose up` 은 성공한다.** 컨테이너 안에서 소켓에 닿을 때만
  # EACCES 로 막혀 원인을 찾기 어렵다 — 그래서 여기서 읽어 두고 install.sh 가 env 에 적는다.
  [ "$GID" = "988" ] || say "  기본값 988 과 다릅니다 — install.sh 가 env/root.env 에 DOCKER_GID=$GID 를 넣습니다"
else
  warn "docker 그룹을 못 찾았습니다"
fi

echo
echo "── 끝 ────────────────────────────────────────────────────"
if [ "${REGROUP:-0}" -eq 1 ]; then
  echo "  **다시 로그인하십시오.** docker 그룹은 새 로그인부터 적용됩니다."
  echo "  그 다음:  ./install.sh --check"
else
  echo "  다음:  ./install.sh --check"
fi
