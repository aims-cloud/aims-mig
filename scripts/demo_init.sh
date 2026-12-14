#!/usr/bin/env bash
# demo_init.sh — setup.sh 뒤에 1회. 설치 후 수동이던 초기화를 한 번에 접는다.
#
#   NFS   저장소 export
#   mus_  rest-api 관리자 토큰 발급 → /root/mus_token.txt · test/token 저장
#   mgt_  MQ operator 키 발급 → env/root.env 의 MIG_CMD_API_KEY 기입 + /root/mgt_cmd_key.txt → api 재기동
#   repo  저장소를 API(/repositories)에 등록 → id 출력
#   (옵션) --openstack-rc 를 주면: OpenStack 자격 등록 + 인벤토리 동기화까지 이어서 한다
#
# **멱등하다.** 이미 끝난 단계는 [건너뜀]. 끝에 두 토큰 파일 위치와 mus_ 원문·저장소 id 를 보여준다.
#
# 사용법:
#   scripts/demo_init.sh --ip <관리 VM IP> --subnet <소스 대역> [--openstack-rc <openrc.sh 경로>]
#   예:  scripts/demo_init.sh --ip 192.168.3.167 --subnet 192.168.3.0/24
#        scripts/demo_init.sh --ip 192.168.3.167 --subnet 192.168.3.0/24 --openstack-rc /root/openrc.sh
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
[[ -n "$SUBNET" ]] || die "--subnet <소스 대역> 가 필요하다 (예: 192.168.3.0/24)"

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)
cd "$ROOT"

API="http://$IP:3000/api/v1"

echo "demo_init — 관리 VM $IP · 소스 대역 $SUBNET"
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

# ── 결과 ────────────────────────────────────────────────────────────────────
echo
echo "========================================================"
echo " demo_init 완료 — 저장한 것"
echo "   mus_ (rest-api 토큰) : $MUS_FILE · test/token"
echo "   mgt_ (MQ CMD 키)     : $MGT_FILE  (env/root.env 에도 기입)"
echo "   저장소 id            : $REPO_ID   → env/config.env 의 REPO= 에 넣는다"
echo
echo "   mus_ = $MUS"
echo "========================================================"
if [[ -n "$OPENRC" && "$CRED_DONE" -eq 1 ]]; then
  echo " 매니저 준비 완료 — OpenStack 자격·인벤토리까지. 남은 건 소스 등록·이동뿐."
elif [[ -n "$OPENRC" ]]; then
  echo " 자격/동기화를 시도했다 — 인벤토리가 비면 위 ⚠ 를 확인. 남은 건 소스 등록·이동."
else
  echo " 남은 수동: OpenStack 자격·인벤토리 동기화 — '--openstack-rc <경로>' 로 이 스크립트에 접을 수 있다."
fi
