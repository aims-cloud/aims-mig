#!/usr/bin/env bash
# demo_init.sh — setup.sh 뒤에 1회. 런북 2·3·4·6 을 한 번에 접는다.
#
#   2  저장소(NFS) export
#   3  rest-api 관리자 토큰 mus_ 발급 → /root/mus_token.txt · test/token 저장
#   4  MQ operator 키 mgt_ 발급 → env/root.env 의 MIG_CMD_API_KEY 기입 + /root/mgt_cmd_key.txt 저장 → api 재기동
#   6  저장소를 API(/repositories)에 등록 → id 출력
#
# **멱등하다.** 이미 끝난 단계는 [건너뜀]. 끝에 두 토큰 파일 위치와 mus_ 원문·저장소 id 를 보여준다.
#
# 남는 수동은 5(OpenStack 자격)·7(인벤토리 동기화)뿐 — RC 파일·순서 때문에 자연스레 수동이다.
#
# 사용법:
#   scripts/demo_init.sh --ip <관리 VM IP> --subnet <소스 대역>
#   예:  scripts/demo_init.sh --ip 192.168.3.167 --subnet 192.168.3.0/24
#   (MGR 환경변수가 있으면 --ip 생략 가능)
set -euo pipefail

IP="${MGR:-}"
SUBNET=""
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
    --ip)      IP="${2:-}"; shift 2 ;;
    --subnet)  SUBNET="${2:-}"; shift 2 ;;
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
echo " 남은 수동: 5(OpenStack 자격 등록) · 7(인벤토리 동기화) — RC 파일/순서 때문."
