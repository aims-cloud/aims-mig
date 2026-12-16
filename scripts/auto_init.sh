#!/usr/bin/env bash
# auto_init.sh — setup.sh 뒤에 1회. 설치 후 수동이던 초기화를 한 번에 접는다.
#
#   NFS   저장소 export
#   mus_  rest-api 관리자 토큰 발급 → /root/mus_token.txt · test/token 저장
#   mgt_  MQ operator 키 발급 → env/root.env 의 MIG_CMD_API_KEY 기입 + /root/mgt_cmd_key.txt → api 재기동
#   gid   호스트 docker 그룹 gid → env/root.env 의 DOCKER_GID 기입(소켓 권한) → api 재생성
#   repo  저장소를 API(/repositories)에 등록 → id 출력
#   config env/config.env 생성·채움(API·TOKEN·REPO·REPO_PATH, 자격 있으면 PLATFORM) — IMAGE·NETWORK 만 사람이
#         (인벤토리 있으면 끝에 IMAGE 개수·고르는 명령과 NETWORK 후보를 안내하고, 네트워크가 1개면 자동 기입)
#   (옵션) --openstack-rc 를 주면: OpenStack 자격 등록 + 인벤토리 동기화까지 이어서 한다
#
# **멱등하다.** 이미 끝난 단계는 [건너뜀]. 끝에 두 토큰 파일 위치와 mus_ 원문·저장소 id 를 보여준다.
#
# 사용법:
#   scripts/auto_init.sh --ip <관리 VM IP> --subnet <소스 대역> [--openstack-rc <openrc.sh 경로>]
#   예:  scripts/auto_init.sh --ip 192.0.2.10 --subnet 192.0.2.0/24
#        scripts/auto_init.sh --ip 192.0.2.10 --subnet 192.0.2.0/24 --openstack-rc /root/openrc.sh
#   (MGR 환경변수가 있으면 --ip 생략 가능)
#
# **--openstack-rc 는 콘솔에서(사람이) 돌려라** — RC 를 source 할 때 OpenStack 비밀번호를
# 한 번 물어본다(파일·인자에 안 남긴다). 무인(非TTY)으로 돌리면 비번 입력이 안 돼 멈춘다.
set -euo pipefail

IP="${MGR:-}"
SUBNET=""
OPENRC=""
REPO_PATH="/srv/mig-repository"
MOUNT_PATH="/mnt/repository"
MUS_FILE="/root/mus_token.txt"
MGT_FILE="/root/mgt_cmd_key.txt"

say() { printf '  %s\n' "$*"; }
ok()  { printf '  ✓ %s\n' "$*"; }
skip(){ printf '  · [건너뜀] %s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }

RULE='========================================================================'
# framed "제목" "값" ["안내"] — 필수 값을 =테두리+여백으로 띄워 찍는다.
# 색(ANSI)을 쓰지 않는다: 터미널·로케일마다 깨져 오히려 더 지저분해진다(사용자 지정 2026-12-15).
framed() {
  printf '\n%s\n  %s\n\n      %s\n' "$RULE" "$1" "$2"
  [[ -n "${3:-}" ]] && printf '\n  %s\n' "$3"
  printf '%s\n\n' "$RULE"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ip)          IP="${2:-}"; shift 2 ;;
    --subnet)      SUBNET="${2:-}"; shift 2 ;;
    --openstack-rc) OPENRC="${2:-}"; shift 2 ;;
    -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
    *) die "모르는 인자: $1 (-h 로 사용법)" ;;
  esac
done
[[ -n "$IP" ]]     || die "--ip <관리 VM IP> 가 필요하다 (또는 MGR 환경변수)"
[[ -n "$SUBNET" ]] || die "--subnet <소스 대역> 가 필요하다 (예: 192.0.2.0/24)"

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)
cd "$ROOT"

API="http://$IP:3000/api/v1"

echo "auto_init — 관리 VM $IP · 소스 대역 $SUBNET"
echo

# ── 2. 저장소(NFS) export ───────────────────────────────────────────────────
echo "[2] 저장소(NFS)"
if grep -qF "$REPO_PATH " /etc/exports 2>/dev/null; then
  skip "NFS 이미 export 됨 ($REPO_PATH)"
else
  sudo mkdir -p "$REPO_PATH"
  echo "$REPO_PATH ${SUBNET}(rw,sync,no_subtree_check,no_root_squash)" | sudo tee -a /etc/exports >/dev/null
  sudo exportfs -ra
  ok "export: $REPO_PATH → $SUBNET"
fi

# ── 3. rest-api 관리자 토큰 mus_ ────────────────────────────────────────────
echo "[3] rest-api 관리자 토큰(mus_)"
if [[ -s "$MUS_FILE" ]]; then
  MUS=$(cat "$MUS_FILE")
  skip "이미 있음 ($MUS_FILE)"
else
  out=$(scripts/bootstrap_admin_token.sh) || die "bootstrap_admin_token.sh 실패"
  MUS=$(printf '%s\n' "$out" | grep -oE 'mus_[A-Za-z0-9_-]{43}' | head -1 || true)
  [[ -n "$MUS" ]] || die "bootstrap 출력에서 mus_ 토큰을 못 찾았다"
  printf '%s' "$MUS" | sudo tee "$MUS_FILE" >/dev/null && sudo chmod 600 "$MUS_FILE"
  printf '%s' "$MUS" > test/token
  ok "발급 → $MUS_FILE · test/token"
fi

# ── 4. MQ operator 키 mgt_ → MIG_CMD_API_KEY ────────────────────────────────
echo "[4] MQ operator 키(mgt_) → MIG_CMD_API_KEY"
if grep -qE '^MIG_CMD_API_KEY=mgt_' env/root.env; then
  MGT=$(grep -E '^MIG_CMD_API_KEY=' env/root.env | grep -oE 'mgt_[A-Za-z0-9_-]{20,}' | head -1 || true)
  skip "env/root.env 에 이미 설정됨"
else
  # stdout 에 키, stderr 에 "created … hint=…". 2>&1 로 합쳐 받아 실패 사유도 보이게 한다.
  # (hint 는 mgt_ 뒤가 6자뿐이라 {20,} 에 안 걸린다 — 전체 키만 뽑힌다.)
  cmd_name="rest-api"
  run_out=$(docker compose run --rm -T mig-mq-cli create-api-key --role operator --name "$cmd_name" 2>&1 || true)
  MGT=$(printf '%s\n' "$run_out" | grep -oE 'mgt_[A-Za-z0-9_-]{20,}' | head -1 || true)
  if [[ -z "$MGT" ]]; then
    # 이름 충돌('rest-api' 키가 이미 있음) 등 — 원문은 한 번만 보여 복구 불가이므로 고유 이름으로 새로 발급
    cmd_name="rest-api-$(date +%Y%m%d%H%M%S)"
    run_out=$(docker compose run --rm -T mig-mq-cli create-api-key --role operator --name "$cmd_name" 2>&1 || true)
    MGT=$(printf '%s\n' "$run_out" | grep -oE 'mgt_[A-Za-z0-9_-]{20,}' | head -1 || true)
  fi
  [[ -n "$MGT" ]] || die "create-api-key 가 키를 못 냈다 — 마지막 출력: $(printf '%s' "$run_out" | tail -2)"
  # env/root.env 는 실파일이다(.env 심링크가 아님) — 직접 기입해도 링크는 안 깨진다.
  if grep -qE '^MIG_CMD_API_KEY=' env/root.env; then
    sed -i "s|^MIG_CMD_API_KEY=.*|MIG_CMD_API_KEY=${MGT}|" env/root.env
  else
    printf 'MIG_CMD_API_KEY=%s\n' "$MGT" >> env/root.env
  fi
  docker compose up -d api >/dev/null
  ok "MIG_CMD_API_KEY 기입 (키 이름 '$cmd_name') + api 재기동"
fi
if [[ -n "${MGT:-}" ]]; then
  printf '%s' "$MGT" | sudo tee "$MGT_FILE" >/dev/null && sudo chmod 600 "$MGT_FILE"
fi

# ── 5. DOCKER_GID (호스트 docker 그룹 gid) → env/root.env ────────────────────
# rest-api 가 tofu-prov 컨테이너를 **호스트 docker 소켓**으로 띄운다. compose 의
# group_add 기본값은 988 인데, 호스트 docker gid 가 다르면 소켓 권한이 없어
# provisioning 이 "컨테이너를 만들지 못했다(/var/run/docker.sock 권한 없음)"로 실패한다.
# setup.sh 경로는 이 값을 안 맞춘다(deploy/site/install.sh 만 했다) — 여기서 맞춘다.
echo "[5] DOCKER_GID (호스트 docker 그룹)"
HGID=$(getent group docker | cut -d: -f3 || true)
if [[ -z "$HGID" ]]; then
  skip "호스트에 docker 그룹이 없다 — 건너뜀"
else
  cur=$(grep -E '^DOCKER_GID=' env/root.env | tail -1 | cut -d= -f2 || true)
  if [[ "$cur" == "$HGID" ]]; then
    skip "이미 DOCKER_GID=$HGID"
  else
    # env/root.env 는 실파일(.env 심링크가 아님) — sed 해도 링크 안 깨진다.
    if grep -qE '^#?DOCKER_GID=' env/root.env; then
      sed -i "s|^#\?DOCKER_GID=.*|DOCKER_GID=$HGID|" env/root.env
    else
      printf 'DOCKER_GID=%s\n' "$HGID" >> env/root.env
    fi
    docker compose up -d api >/dev/null 2>&1 || true
    ok "DOCKER_GID=$HGID 기입 + api 재생성 (compose 기본 988 → 호스트값)"
  fi
fi

# ── 6. 저장소 API 등록 ──────────────────────────────────────────────────────
echo "[6] 저장소 API 등록"
# 4단계에서 api 를 재기동했을 수 있다 — 응답할 때까지 기다린다(그렇지 않으면 바로 아래 호출이 race 로 실패).
for i in $(seq 1 30); do
  curl -fsS -o /dev/null "$API/repositories" -H "Authorization: Bearer $MUS" 2>/dev/null && break
  [[ $i -eq 30 ]] && die "api 가 60초 안에 응답하지 않는다 ($API) — docker compose ps 로 상태 확인"
  sleep 2
done
REPO_ID=$(curl -fsS "$API/repositories" -H "Authorization: Bearer $MUS" 2>/dev/null \
  | python3 -c 'import sys,json
d=json.load(sys.stdin)
print(next((str(i["id"]) for i in d.get("items",[]) if i.get("remote_path")=="'"$REPO_PATH"'"), ""))' 2>/dev/null || true)
if [[ -n "$REPO_ID" ]]; then
  skip "이미 등록됨 (id=$REPO_ID)"
else
  REPO_ID=$(curl -fsS -X POST "$API/repositories" -H "Authorization: Bearer $MUS" \
    -H 'Content-Type: application/json' \
    -d "{\"type\":\"nfs\",\"system_name\":\"mig-repository\",\"ip\":\"$IP\",\"remote_path\":\"$REPO_PATH\",\"local_path\":\"$MOUNT_PATH\"}" 2>/dev/null \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["id"])' 2>/dev/null || true)
  [[ -n "$REPO_ID" ]] || die "저장소 등록 실패 — api 가 떠 있고 mus_ 가 유효한지 확인하라"
  ok "등록 id=$REPO_ID"
fi

# ── (옵션) OpenStack 자격 + 인벤토리 동기화 ── (--openstack-rc 줄 때만) ────────
CRED_DONE=0
if [[ -n "$OPENRC" ]]; then
  echo "[+] OpenStack 자격 + 인벤토리 동기화 (--openstack-rc)"
  have=$(curl -fsS "$API/cloud-credentials" -H "Authorization: Bearer $MUS" 2>/dev/null \
    | python3 -c 'import sys,json; print(json.load(sys.stdin).get("total",0))' 2>/dev/null || echo 0)
  if [[ "${have:-0}" -gt 0 ]]; then
    skip "자격 이미 등록됨 (total=$have)"
  else
    [[ -r "$OPENRC" ]] || die "openrc 파일을 못 읽는다: $OPENRC"
    say "openrc source — OpenStack 비밀번호를 입력하세요:"
    set +u; source "$OPENRC"; set -u
    [[ -n "${OS_PASSWORD:-}" ]] || die "OS_PASSWORD 가 비었다 — RC source 시 비번 입력이 필요하다(콘솔에서 실행)"
    code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$API/cloud-credentials" \
      -H "Authorization: Bearer $MUS" -H 'Content-Type: application/json' \
      -d "{\"display_name\":\"openstack\",\"auth_type\":\"v3password\",
           \"auth_url\":\"$OS_AUTH_URL\",\"username\":\"$OS_USERNAME\",\"password\":\"$OS_PASSWORD\",
           \"project_id\":\"$OS_PROJECT_ID\",\"project_name\":\"$OS_PROJECT_NAME\",
           \"user_domain_name\":\"${OS_USER_DOMAIN_NAME:-Default}\",\"project_domain_id\":\"${OS_PROJECT_DOMAIN_ID:-default}\",
           \"region\":\"${OS_REGION_NAME:-RegionOne}\",\"interface\":\"${OS_INTERFACE:-public}\"}")
    [[ "$code" =~ ^2 ]] || die "자격 등록 실패 (HTTP $code) — auth_url·비번 확인"
    ok "자격 등록 (HTTP $code)"
  fi
  # 인벤토리 동기화: api 재기동(기동 60초 뒤 동기화) → /policies/image 가 찰 때까지 대기
  docker compose restart api >/dev/null
  say "인벤토리 동기화 대기(최대 ~3분)…"
  inv=0
  for i in $(seq 1 60); do
    n=$(curl -fsS "$API/policies/image?platform=1" -H "Authorization: Bearer $MUS" 2>/dev/null \
      | python3 -c 'import sys,json; print(len(json.load(sys.stdin).get("items",[])))' 2>/dev/null || echo 0)
    [[ "${n:-0}" -gt 0 ]] && { inv=$n; break; }
    sleep 3
  done
  if [[ "$inv" -gt 0 ]]; then ok "인벤토리 채워짐 (이미지 $inv 개)"; CRED_DONE=1
  else say "⚠ 인벤토리가 아직 비어 있다 — 1~2분 뒤 policies/image 다시 확인(자격·네트워크 점검)"; fi
fi

# ── 7. 시연용 config.env 생성 (control.sh·migrate_full.sh 가 읽는 값) ──────────
# clone 에는 env/config.env 가 없다(gitignore). 없으면 control.sh 의 CAN_ACT 이 꺼져
# TUI 에서 신규 작업(n)이 막힌다. **아는 값은 여기서 채우고**(API·TOKEN·REPO·REPO_PATH,
# 자격을 등록했으면 PLATFORM), 사람이 골라야 하는 **IMAGE·NETWORK 만 비워** 둔다.
echo "[7] 시연 config.env"
CFG="env/config.env"
# PLATFORM id — 자격을 등록했으면 1개 나온다(없으면 빈 값). 아래 7-b 도 이 값을 쓴다.
PLAT=$(curl -fsS "$API/platforms" -H "Authorization: Bearer $MUS" 2>/dev/null \
  | python3 -c 'import sys,json; its=json.load(sys.stdin).get("items",[]); print(its[0]["id"] if its else "")' 2>/dev/null || true)
if [[ -f "$CFG" ]]; then
  skip "$CFG 이미 있음 — 값은 건드리지 않는다(사람이 채운 IMAGE·NETWORK 보존)"
else
  cp env/config.env.example "$CFG"
  # IMAGE·NETWORK·SOURCE 는 예시의 타 환경 값이 남으면 늦게 실패하므로 비운다(사람이 채운다).
  sed -i \
    -e "s|^API=.*|API=$API|" \
    -e "s|^REPO=.*|REPO=$REPO_ID|" \
    -e "s|^REPO_PATH=.*|REPO_PATH=$IP:$REPO_PATH|" \
    -e "s|^REPO_MOUNT_PATH=.*|REPO_MOUNT_PATH=$MOUNT_PATH|" \
    -e "s|^IMAGE=.*|IMAGE=|" \
    -e "s|^NETWORK=.*|NETWORK=|" \
    -e "s|^SOURCE=.*|SOURCE=|" \
    "$CFG"
  [[ -n "$PLAT" ]] && sed -i "s|^PLATFORM=.*|PLATFORM=$PLAT|" "$CFG"
  if [[ -n "$PLAT" ]]; then
    ok "$CFG 생성 (API·TOKEN·REPO·PLATFORM=$PLAT 채움) — 남은 건 IMAGE·NETWORK"
  else
    ok "$CFG 생성 (API·TOKEN·REPO 채움) — PLATFORM·IMAGE·NETWORK 는 자격 등록 후 직접"
  fi
fi

# ── 7-b. IMAGE·NETWORK 고르기 도움 (인벤토리가 있을 때만) ──────────────────────
# 이미지는 수십 개가 될 수 있어 **덤프하지 않는다** — 개수와 고르는 명령만 보여준다(아래 요약).
# 네트워크는 적으니 나열하고, **딱 1개면 config.env 의 빈 NETWORK 에 자동 기입**한다.
NET_LIST=""; NIMG=""
if [[ -n "$PLAT" ]]; then
  NET_LIST=$(curl -fsS "$API/policies/network?platform=$PLAT" -H "Authorization: Bearer $MUS" 2>/dev/null \
    | python3 -c 'import sys,json; print("\n".join(i.get("name","") for i in json.load(sys.stdin).get("items",[]) if i.get("name")))' 2>/dev/null || true)
  NIMG=$(curl -fsS "$API/policies/image?platform=$PLAT" -H "Authorization: Bearer $MUS" 2>/dev/null \
    | python3 -c 'import sys,json; print(len(json.load(sys.stdin).get("items",[])))' 2>/dev/null || true)
  net_n=$(printf '%s\n' "$NET_LIST" | grep -c . || true)
  if [[ "${net_n:-0}" -eq 1 && -f "$CFG" ]] && grep -qE '^NETWORK=$' "$CFG"; then
    sed -i "s|^NETWORK=.*|NETWORK=$NET_LIST|" "$CFG"
    ok "NETWORK 자동 기입: $NET_LIST (후보가 1개뿐이라 모호하지 않음)"
  fi
fi

# ── 결과 ────────────────────────────────────────────────────────────────────
# 필수 값은 =테두리+여백으로 하나씩 띄운다 — 사진처럼 한 줄에 흘러가 놓치지 않게.
echo
echo "$RULE"
echo "  auto_init 완료 — 아래 값들을 보관하라"
framed "mus_ (rest-api 관리자 토큰)   파일: $MUS_FILE · test/token" \
       "$MUS"
framed "mgt_ (MQ CMD 키)              파일: $MGT_FILE · env/root.env 에 기입" \
       "${MGT:-(env/root.env 의 기존 값 유지)}"
echo "  저장소 id = $REPO_ID   ·   env/config.env = 생성됨(API·TOKEN·REPO 채움)"
echo "$RULE"
echo
# IMAGE·NETWORK 고르기 — 인벤토리가 있을 때만. 이미지는 많을 수 있어 덤프하지 않고 개수+명령만.
if [[ -n "$NIMG" ]]; then
  echo " [config.env 에 채울 IMAGE·NETWORK]"
  net_n=$(printf '%s\n' "$NET_LIST" | grep -c . || true)
  if [[ "${net_n:-0}" -eq 1 ]]; then
    echo "   NETWORK = $NET_LIST   (후보 1개 → 이미 자동 기입)"
  elif [[ "${net_n:-0}" -gt 1 ]]; then
    echo "   NETWORK 후보: $(echo $NET_LIST)   → 매니저·대상이 서로 닿는 망으로 골라 넣어라"
  fi
  echo "   IMAGE : 총 ${NIMG}개 — 소스 OS·부팅모드(UEFI/BIOS) 맞는 uuid 를 골라 넣어라(이름에 uefi/bios 표시됨):"
  echo "     curl -sS '$API/policies/image?platform=$PLAT' -H \"Authorization: Bearer \$(sudo cat $MUS_FILE)\""
  echo
fi
if [[ -n "$OPENRC" && "$CRED_DONE" -eq 1 ]]; then
  echo " 매니저 준비 완료 — 자격·인벤토리까지. 남은 건: ① 소스 등록  ② config.env 의 IMAGE·NETWORK 채우기  ③ 이동."
elif [[ -n "$OPENRC" ]]; then
  echo " 자격/동기화를 시도했다 — 인벤토리가 비면 위 ⚠ 확인. 남은 건: ① 소스 등록  ② config.env 의 IMAGE·NETWORK  ③ 이동."
else
  echo " 남은 수동: OpenStack 자격·인벤토리 동기화 — '--openstack-rc <경로>' 로 접을 수 있다. (그 뒤 config.env 의 IMAGE·NETWORK 채우기)"
fi
