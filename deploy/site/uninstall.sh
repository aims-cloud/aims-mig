#!/usr/bin/env bash
#
# uninstall.sh — 설치를 되돌린다. **새 VM 에서 root 로 돌린다.**
#
#   sudo ./uninstall.sh --check                  무엇을 지울지만 보여준다 (바꾸지 않음)
#   sudo ./uninstall.sh                          상태만 지운다 → install.sh 를 깨끗이 다시
#   sudo ./uninstall.sh --all                    소스 트리·적재한 이미지·exports 줄까지
#   sudo ./uninstall.sh --all --repository       저장소의 백업 이미지까지 (되돌릴 수 없다)
#
# ## 세 단계로 나눈 이유
#
# 설치를 다시 하려고 지우는 것과, 이 VM 을 비우는 것과, **백업 이미지를 버리는 것**은
# 전혀 다른 일이다. 기본값이 제일 약한 것이어야 한다 — 되돌릴 수 없는 쪽이 기본이면
# 실수 한 번에 복구 시험을 다시 못 돌린다.
#
# | 범위 | 지우는 것 | 남기는 것 |
# |---|---|---|
# | 기본 | 컨테이너·볼륨(DB 포함)·생성된 설정과 비밀 | 소스 트리 · 적재한 이미지 · 저장소 · exports |
# | `--all` | + 소스 트리 · 적재한 이미지 · exports 줄 | 저장소 |
# | `--repository` | + `/srv/mig-repository` 의 내용 | — |
#
# **`--repository` 는 백업 이미지를 버린다.** 그것이 없으면 복구 시험을 다시 못 돌린다.
# 2026-10-12 에 이름 충돌로 이미지 네 파일이 사라져 migration 58 을 다시 못 썼다.
set -euo pipefail

TARGET=/project
SCOPE_ALL=0; SCOPE_REPO=0; CHECK=0; ASSUME_YES=0
REPO_DIR=/srv/mig-repository

die()  { echo "✗ $*" >&2; exit 1; }
ok()   { echo "  ✓ $*"; }
say()  { echo "  $*"; }
warn() { echo "  ⚠ $*"; }
plan() { echo "  · $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --target)      [ $# -ge 2 ] || die "--target 에 값이 없습니다"; TARGET=$2; shift ;;
    --all)         SCOPE_ALL=1 ;;
    --repository)  SCOPE_REPO=1 ;;
    --check|--dry-run) CHECK=1 ;;
    --yes|-y)      ASSUME_YES=1 ;;
    -h|--help)     awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)             die "모르는 옵션: $1" ;;
  esac
  shift
done

# `install.sh` 와 같은 규칙 — 입구는 root 하나다.
[ "$(id -u)" -eq 0 ] || [ "$CHECK" -eq 1 ] || die "root 로 돌려야 합니다:  sudo ./uninstall.sh $*"
command -v docker >/dev/null || warn "docker 가 없습니다 — 컨테이너 정리는 건너뜁니다"

PROJECT=$(basename "$TARGET")   # compose 프로젝트 이름은 디렉토리 이름이다 (실측: /project → project)

# **지우기 전에 센다.** 무엇이 사라지는지 숫자로 보여 주지 않으면 확인을 받는 의미가 없다.
dps()  { docker ps -a  --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Names}}' 2>/dev/null || true; }
dvol() { docker volume ls --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Name}}' 2>/dev/null || true; }
dnet() { docker network ls --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Name}}' 2>/dev/null || true; }

# **이 설치가 만든 이미지.** 둘로 나뉘는데 전에는 앞의 것만 셌다 — `--all` 이 소스 트리를
# 지우고도 `project-api`·`project-mq` 를 남겨, 다시 깔 때 옛 계층이 재사용됐다
# (2026-12-03 실측: 관리 VM 에 `project-api:latest`·`project-mq:latest`·
# `mig-mq-server:2.0.0-b1`·`tofu-prov:2.0.0-b17` 네 개가 있었다).
#
#   이름 고정  mig-mq-server · tofu-prov        — 스크립트가 태그를 붙인다
#   compose    <프로젝트>-<서비스>              — compose 가 `build:` 서비스에 붙인다
#
# 받아온 공개 이미지(mariadb·nginx·rabbitmq·golang)는 **건드리지 않는다.** 이 설치가
# 만든 것이 아니고, 지우면 다시 깔 때 내려받느라 느려진다.
site_images() {
  docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
    | grep -E "^(mig-mq-server|tofu-prov|${PROJECT}-[a-z0-9_-]+):" || true
}

STATE_PATHS=(
  "$TARGET/env/root.env" "$TARGET/.env" "$TARGET/.env.bak" "$TARGET/.env.broken-backup"
  "$TARGET/test/token" "$TARGET/test/config.env"
  "$TARGET/first-run-keys.txt" "$TARGET/first-run.log"
  "$TARGET/mq/new_agent/mq_server/secrets" "$TARGET/test/out"
)

echo "── 지울 것 ───────────────────────────────────────────────"
echo "  대상: $TARGET  (compose 프로젝트 '$PROJECT')"
echo
n_c=$(dps | grep -c . || true); n_v=$(dvol | grep -c . || true); n_n=$(dnet | grep -c . || true)
plan "컨테이너 ${n_c}개 · 볼륨 ${n_v}개(DB 데이터 포함) · 네트워크 ${n_n}개"
dps  | sed 's/^/       /'
dvol | sed 's/^/       /'
n_s=0
for p in "${STATE_PATHS[@]}"; do [ -e "$p" ] && { plan "${p#$TARGET/}"; n_s=$((n_s+1)); }; done
[ "$n_s" -eq 0 ] && plan "생성된 설정·비밀 파일 없음"

if [ "$SCOPE_ALL" -eq 1 ]; then
  echo
  plan "--all: 소스 트리 전체  $TARGET"
  plan "--all: /etc/exports 의 $REPO_DIR 줄"
  for img in $(site_images); do
    plan "--all: 이미지 $img"
  done
fi
if [ "$SCOPE_REPO" -eq 1 ]; then
  echo
  sz=$(du -sh "$REPO_DIR" 2>/dev/null | cut -f1 || echo '?')
  plan "--repository: $REPO_DIR 의 내용 ($sz) — **백업 이미지입니다. 되돌릴 수 없습니다.**"
  find "$REPO_DIR" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | sed 's/^/       /' | head -10
fi

if [ "$CHECK" -eq 1 ]; then
  # **DB 가 사라지는 것의 뒷일도 「지울 것」에 든다.** 원본·대상 VM 의 재등록이 필요해지는데
  # 그것은 이 VM 밖의 일이라 위 목록에 안 나온다. 먼저 보는 사람이 알아야 한다.
  echo
  plan "뒷일: 원본·대상 VM 을 다시 등록해야 합니다 (DB 가 지워져 옛 vm id 가 무효)"
  plan "      sudo ./enroll_agent.sh <새 관리 VM IP> --reset-state"
  echo; echo "점검만 했습니다 — 아무것도 지우지 않았습니다."
  exit 0
fi

# ── 확인 ──────────────────────────────────────────────────────────────────
# **되돌릴 수 없는 범위는 낱말을 치게 한다.** y 한 글자는 손이 먼저 간다 —
# 이 저장소의 `control.sh` 가 같은 이유로 그렇게 한다.
confirm() { # 안내, 쳐야 할 낱말
  [ "$ASSUME_YES" -eq 1 ] && return 0
  printf '  %s\n  계속하려면 %s 를 입력하세요: ' "$1" "$2"
  local got; read -r got || true
  [ "$got" = "$2" ] || { echo "  취소했습니다 — 아무것도 지우지 않았습니다."; exit 1; }
}
if [ "$SCOPE_REPO" -eq 1 ]; then
  confirm "저장소의 백업 이미지를 버립니다. 복구 시험을 다시 못 돌립니다." "DELETE-IMAGES"
elif [ "$SCOPE_ALL" -eq 1 ]; then
  confirm "$TARGET 를 통째로 지웁니다." "$(basename "$TARGET")"
else
  confirm "컨테이너·볼륨(DB 포함)과 생성된 설정을 지웁니다. 소스와 저장소는 남습니다." "yes"
fi

echo
echo "── 1. 컨테이너·볼륨 ──────────────────────────────────────"
down_ok=0
if [ -f "$TARGET/compose.yaml" ] && command -v docker >/dev/null; then
  # env 가 깨져 있으면 interpolation 에서 죽는다. 그때는 라벨로 지운다.
  if docker compose --project-directory "$TARGET" --env-file "$TARGET/.env" \
       -f "$TARGET/compose.yaml" down -v --remove-orphans >/dev/null 2>&1; then
    ok "docker compose down -v"
    down_ok=1
  else
    warn "compose down 이 실패했습니다(env 가 깨졌을 수 있습니다) — 라벨로 지웁니다"
  fi
fi
if [ "$down_ok" -eq 0 ] && command -v docker >/dev/null; then
  for c in $(dps); do docker rm -f "$c" >/dev/null 2>&1 && say "컨테이너 $c"; done
  for v in $(dvol); do docker volume rm -f "$v" >/dev/null 2>&1 && say "볼륨 $v"; done
  for n in $(dnet); do docker network rm "$n" >/dev/null 2>&1 && say "네트워크 $n"; done
  ok "라벨로 정리했습니다"
fi

echo
echo "── 2. 생성된 설정·비밀 ───────────────────────────────────"
for p in "${STATE_PATHS[@]}"; do
  [ -e "$p" ] || [ -L "$p" ] || continue
  rm -rf -- "$p" && say "지움 ${p#$TARGET/}"
done
rm -f -- "$TARGET"/.env.bak.* 2>/dev/null || true
ok "완료"

if [ "$SCOPE_REPO" -eq 1 ]; then
  echo
  echo "── 3. 저장소 이미지 ──────────────────────────────────────"
  find "$REPO_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  ok "$REPO_DIR 를 비웠습니다"
fi

if [ "$SCOPE_ALL" -eq 1 ]; then
  echo
  echo "── 4. 소스 트리·이미지·exports ───────────────────────────"
  if [ -f /etc/exports ] && grep -qF "$REPO_DIR" /etc/exports; then
    sed -i "\\#^$REPO_DIR[[:space:]]#d" /etc/exports
    exportfs -ra 2>/dev/null || true
    ok "/etc/exports 에서 $REPO_DIR 줄을 뺐습니다"
  fi
  for img in $(site_images); do
    docker rmi -f "$img" >/dev/null 2>&1 && say "이미지 $img"
  done
  rm -rf -- "$TARGET" && ok "$TARGET 를 지웠습니다"
fi

# **`/var/lib/mig/prov` 는 어느 범위에서도 지우지 않는다.**
#
# 거기 tofu state 가 들어 있고, 그것이 **만들어 둔 VM 을 지울 수 있는 유일한 근거**다.
# 지우면 클라우드에 VM 이 남은 채 아무 기록에도 안 잡힌다 — `migrations.ts` 가
# `vm_prov_run` 을 삭제에서 빼 두는 것과 같은 이유다. 말은 해 준다.
if [ -d /var/lib/mig/prov ]; then
  n=$(find /var/lib/mig/prov -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
  if [ "$n" -gt 0 ]; then
    echo
    warn "/var/lib/mig/prov 에 state 가 ${n}건 남아 있습니다 — **지우지 않았습니다.**"
    say  "  그것이 그 VM 들을 destroy 할 수 있는 유일한 근거입니다."
    say  "  클라우드에 남은 VM 이 없는 것을 확인한 뒤에만 직접 지우십시오."
  fi
fi

echo
echo "── 끝 ────────────────────────────────────────────────────"

# **다시 깔 명령은 설치 경로에 따라 다르다.** 전에는 `install.sh`(꾸러미 경로)만 찍었는데
# 이 저장소를 clone 해서 `scripts/setup.sh` 로 깐 관리 VM 이 더 흔하고, 그쪽에는
# `install.sh` 가 애초에 없다 — 칠 수 없는 명령을 안내하고 있었다(2026-12-03).
# 판정은 **남아 있는 파일**로 한다: `--all` 이면 트리가 없으니 둘 다 적는다.
if [ "$SCOPE_ALL" -eq 1 ]; then
  echo "  처음부터 (clone 경로):   git clone <저장소> $TARGET  →  cd $TARGET && scripts/setup.sh --yes"
  echo "  처음부터 (꾸러미 경로):  sudo ./prereq.sh  →  sudo ./install.sh --target $TARGET"
elif [ -f "$TARGET/scripts/setup.sh" ]; then
  echo "  다시 설치:  cd $TARGET && scripts/setup.sh --yes"
  echo "  (소스 트리와 적재한 이미지가 남아 있어 빠릅니다)"
else
  echo "  다시 설치:  sudo ./install.sh --target $TARGET"
  echo "  (소스 트리와 적재한 이미지가 남아 있어 빠릅니다)"
fi

# **DB 를 지웠으면 원본·대상 VM 도 손봐야 한다.** 어느 범위에서도 DB 볼륨은 지워지므로
# 항상 해당한다. 그 VM 들의 agent 는 `state/` 에 **옛 vm id 와 명령 커서**를 들고 있고,
# 새 관리 VM 은 그 id 를 모른다. 주소가 그대로면 `enroll_agent.sh` 가 그것을 **가릴 수
# 없어서**(관리 VM 의 DB 를 볼 수단이 없다) 비키지 않는다 — 그대로 두면 작업이
# imaging 에서 멈추고 **오류가 한 줄도 안 난다**(2026-10-18 실측).
#
# 여기서 말해 주는 이유: 지우는 쪽은 DB 가 사라지는 것을 알지만, 나중에 등록하는 쪽은
# 모른다. **아는 쪽이 말해야 한다.**
echo
echo "  ⚠ 원본·대상 VM 은 **다시 등록해야 합니다** — DB 를 지웠으므로 옛 vm id 가 무효입니다."
echo "    같은 주소로 다시 깔면 agent 가 스스로 알지 못하므로 --reset-state 를 주십시오:"
echo "         sudo ./enroll_agent.sh <새 관리 VM IP> --reset-state"
echo "    (빠뜨리면 등록은 성공으로 보이고 작업이 imaging 에서 멈춥니다.)"
