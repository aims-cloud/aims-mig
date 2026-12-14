#!/usr/bin/env bash
#
# test_reset.sh — 실사용 테스트 산출물을 비운다
#
# 왜 스크립트인가: **MQ 의 seq 와 agent 의 커서는 짝으로 비워야 한다.** 한쪽만 비우면
# 조용히 깨지고, 증상이 원인을 가리키지 않는다(아래 "짝 규칙" 참고). 손으로 하면 반드시
# 한쪽을 잊는다.
#
# 근거 (2026-09-28 실측 + DB 에서 직접 확인)
#   - mig_manager.vm_command_seq 가 VM 마다 마지막 seq 를 기억한다 (실측: vm-6fc305013d54 → 3)
#   - agent 는 자기 커서를 state/inbox.json(after) · state/seen.jsonl 에 따로 들고 있다
#   - 지울 표와 남길 표 목록은 DB 에서 실재를 확인했다
#
# 기본은 **드라이런**이다. 실제로 지우려면 --yes 를 줘야 한다.
# 여러 번 돌려도 같은 결과가 된다(멱등).
#
# 표준 도구만 쓴다: bash, docker compose, ssh.
#
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd)

# --- 기본값 ---------------------------------------------------------------
ASSUME_YES=0
FORCE=0
SCOPES=""
AGENT_SSH=""
KEEP_BACKUPS=0
AGENT_STOPPED=0
AGENT_ROOT="/opt/mig/agent"
BACKUP_DIR="/backup"

API_DB="cloud_dr_manager"
MQ_DB="mig_manager"

OK_N=0
FAIL_N=0
SKIP_N=0

EXIT_OK=0        # 정상
EXIT_VERIFY=1    # 실행 중 실패
EXIT_USAGE=2     # 사용법·사전 점검 실패

# 환경 파일은 뒤에 오는 것이 이긴다(stack.sh 와 같은 순서).
ENV_FILES=(
  "${ROOT}/env/root.env"
  "${ROOT}/env/deploy-data.env"
  "${ROOT}/env/deploy-app.env"
  "${ROOT}/.env"
)

# --- 지울 것 --------------------------------------------------------------
#
# 순서가 중요하다: 자식 표를 먼저 지운다. FK 가 걸려 있지 않은 표도 있지만, 순서를
# 지켜 두면 나중에 FK 가 생겨도 이 스크립트를 고칠 일이 없다.
API_TABLES=(
  report_dedup
  # 진행률 보고 이력(0012·0013). **한 실행에 수십~수백 행이 쌓이고 저절로 줄지 않는다** —
  # 운영 보관 정책은 아직 없다. 여기서는 다른 표와 함께 비운다.
  migration_progress_log
  migration_command
  migration_target
  migration
  vm_identity_event
  vm_identity
  server_disk
  server_partition
  server_network
  server_basic
  vm_server
)

# MQ 쪽. vm_command_seq 가 이 스크립트의 존재 이유다.
MQ_TABLES=(
  command_report
  vm_command
  vm_command_seq
  security_event
)

# agent 의 state. **bin/ · agent.conf · programs.conf · bin/portable/ 는 건드리지 않는다** —
# 설치와 벤더 프로그램은 유지해야 한다(지우면 테스트 1 부터 다시 해야 한다).
AGENT_STATE_FILES=(
  inbox.json
  seen.jsonl
  outbox.jsonl
  vm.json
  token
  identity.json
  inventory.json
)

# --- 남길 것 (지우지 않는다) ----------------------------------------------
#
# 테스트 산출물이 아니라 **환경 설정**이다. 지우면 테스트를 다시 깔아야 한다.
#
#   api_token 의 sKind='user'      — 지우면 SQL 부트스트랩을 다시 해야 한다.
#                                    rest-api 에 부트스트랩 API 가 아직 없다.
#   center_repository              — test-local (id 27, /backup)
#   mig_manager.api_key            — rest-api → MQ 호출용 키
#   cloud_auth_openstack           — 클라우드 자격증명
#   cloud_inventory_openstack      — 인벤토리 캐시 (자격증명이 있으면 다시 찬다)
#   대상 VM 의 agent 설치 자체     — bin/ · *.conf · bin/portable/
#
# api_token 은 표 전체를 지우지 않고 종류로 좁힌다.
API_TOKEN_KINDS="'enroll','vm'"

# --- 출력 -----------------------------------------------------------------
ok()   { printf '[OK] %s\n' "$*"; OK_N=$((OK_N + 1)); }
bad()  { printf '[실패] %s\n' "$*"; FAIL_N=$((FAIL_N + 1)); }
skip() { printf '[건너뜀] %s\n' "$*"; SKIP_N=$((SKIP_N + 1)); }
hint() { printf '         → %s\n' "$*"; }
say()  { printf '%s\n' "$*"; }
head1() { printf '\n== %s ==\n' "$*"; }

die() { printf '[실패] %s\n' "$*" >&2; exit "$EXIT_USAGE"; }

usage() {
  cat <<'USAGE'
사용법: scripts/test_reset.sh [옵션]

  실사용 테스트가 남긴 행·파일을 비운다. **기본은 드라이런** — 무엇을 지울지만 보여 준다.

옵션
  --yes                실제로 지운다. 이것을 주지 않으면 아무것도 지우지 않는다
  --scope <목록>       비울 범위. 쉼표로 여러 개. 기본은 db,mq,agent
                         db     rest-api DB (cloud_dr_manager)
                         mq     MQ DB (mig_manager) — seq 를 비운다
                         agent  대상 VM 의 agent state · 백업 산출물
                         prov   프로비저닝 산출물 (아직 자리만 있다)
  --agent-ssh <대상>   agent 를 ssh 로 비운다 (예: ubuntu@10.77.0.53).
                       주지 않으면 VM 에서 실행할 명령만 출력한다
  --agent-root <경로>  agent 설치 경로 (기본 /opt/mig/agent)
  --backup-dir <경로>  백업 산출물 경로 (기본 /backup)
  --keep-backups       백업 산출물은 남긴다
  --agent-stopped      agent 를 이미 세워 뒀다고 알린다 (ssh 없이 --yes 로 돌릴 때 필요)
  --force              짝 규칙 위반을 밀어붙인다 (아래 참고 — 권하지 않는다)
  --env-file <파일>    환경 파일을 추가로 읽는다
  -h, --help           이 도움말

짝 규칙 — mq 와 agent 는 함께 비워야 한다
  MQ 는 VM 마다 마지막 seq 를 기억하고(vm_command_seq) agent 도 자기 커서를 따로 들고
  있다(state/inbox.json 의 after). 한쪽만 비우면:

    MQ 만 비움     → 두 가지로 깨진다.
                     ① 커서: 다음 명령이 seq 1 부터 시작하는데 agent 는 "22 까지 봤다"
                        고 알고 있어 그만큼 건너뛴다. 10회 재배달되다 만료되고, 증상은
                        "명령을 보냈는데 agent 가 안 받는다" 로만 보인다
                     ② seen: 옛 seen.jsonl 에 남은 command_id 와 새 명령의 id 가 겹치면
                        **새 명령을 "이미 처리했다" 로 보고 실행하지 않고 그냥 ack 한다.**
                        ①은 만료로라도 드러나지만 ②는 ack 이 정상으로 나가 "명령이 즉시
                        완료로 찍히는데 아무 일도 안 일어났다" 가 된다 — 이 저장소에서
                        가장 조용한 실패다.

                        **이 스크립트가 DELETE 를 쓰는 것이 ②를 막는다.** DELETE 는
                        AUTO_INCREMENT 를 그대로 두므로 새 명령 id 가 옛 id 보다 커서
                        겹치지 않는다(2026-09-30 실측: 초기화 뒤 vm_command 가 50 부터
                        이어졌다). **TRUNCATE 로 바꾸면 id 가 1 부터 시작해 ②가 실제로
                        터진다.** 빠르다는 이유로 바꾸지 마라 — 그 차이가 이 결함을
                        막고 있다.
    agent 만 비움  → vm_id·토큰이 사라져 재등록하면서 새 vm_id 를 받고, DB 에 유령 VM 이
                     하나 더 생긴다

  그래서 mq 와 agent 중 하나만 고르면 거부한다. --force 로 넘길 수 있지만, 넘긴 뒤
  깨지는 모양이 위와 같다는 것을 알고 넘겨야 한다.

순서 — agent 를 먼저 세운다
  ① agent 정지 → ② rest-api DB → ③ MQ DB → ④ agent state 삭제·기동

  agent 가 살아 있는 채로 DB 를 비우면, 그 사이에 agent 가 보고를 시도해 401 을 받고
  재등록한다. 그러면 삭제가 이미 지나간 표에 새 행이 생겨 **초기화했는데 유령 행이 남는다.**
  타이밍이 맞을 때만 생겨서 더 찾기 어렵다.

  그래서 ① 에 실패하면 DB 를 건드리지 않고 끝낸다. ssh 없이 --yes 로 돌리려면 VM 에서
  직접 서비스를 세운 뒤 --agent-stopped 를 붙여라.

예
  scripts/test_reset.sh                                   # 드라이런 (무엇을 지울지 본다)
  scripts/test_reset.sh --yes --agent-ssh ubuntu@10.77.0.53
  scripts/test_reset.sh --scope db --yes                   # DB 만 (agent 는 재등록한다)
USAGE
}

# --- 인자 ------------------------------------------------------------------
while (($#)); do
  case "$1" in
    --yes) ASSUME_YES=1 ;;
    --force) FORCE=1 ;;
    --keep-backups) KEEP_BACKUPS=1 ;;
    --agent-stopped) AGENT_STOPPED=1 ;;
    --scope) SCOPES="${2:-}"; shift || die "--scope 에 값이 없다" ;;
    --scope=*) SCOPES="${1#*=}" ;;
    --agent-ssh) AGENT_SSH="${2:-}"; shift || die "--agent-ssh 에 값이 없다" ;;
    --agent-ssh=*) AGENT_SSH="${1#*=}" ;;
    --agent-root) AGENT_ROOT="${2:-}"; shift || die "--agent-root 에 값이 없다" ;;
    --agent-root=*) AGENT_ROOT="${1#*=}" ;;
    --backup-dir) BACKUP_DIR="${2:-}"; shift || die "--backup-dir 에 값이 없다" ;;
    --backup-dir=*) BACKUP_DIR="${1#*=}" ;;
    --env-file) ENV_FILES+=("${2:-}"); shift || die "--env-file 에 값이 없다" ;;
    --env-file=*) ENV_FILES+=("${1#*=}") ;;
    -h|--help) usage; exit "$EXIT_OK" ;;
    *) die "모르는 인자: $1 (--help 참고)" ;;
  esac
  shift
done

SCOPES="${SCOPES:-db,mq,agent}"

# --- 경로 검증 -------------------------------------------------------------
#
# 이 스크립트는 `rm -rf <경로>/*` 를 만든다. 경로가 비거나 `/` 면 그 한 줄이 `rm -rf /*`
# 가 된다. 지우는 스크립트에서 이 검사를 빠뜨리면 오타 한 번에 VM 이 사라진다.
check_path() {
  local name="$1" p="$2"
  [[ -n "$p" ]]        || die "$name 이 비었다"
  [[ "$p" == /* ]]     || die "$name 은 절대 경로여야 한다: $p"
  [[ "$p" != "/" ]]    || die "$name 이 / 다 — 거부한다"
  [[ "$p" != */ ]]     || die "$name 끝에 / 를 붙이지 마라 (rm 대상이 달라진다): $p"
  case "$p" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/proc|/root|/run|/sbin|/sys|/usr|/var)
      die "$name 이 시스템 디렉토리다 — 거부한다: $p" ;;
  esac
  # 경로 조각이 2개 미만이면(/foo 같은 최상위 한 칸) 실수일 가능성이 높다.
  # /backup 이 기본값이라 한 칸은 허용하되, 위 목록으로 시스템 경로만 막는다.
}
check_path "--agent-root" "$AGENT_ROOT"
check_path "--backup-dir" "$BACKUP_DIR"

DO_DB=0 DO_MQ=0 DO_AGENT=0 DO_PROV=0
IFS=',' read -r -a _scope_list <<<"$SCOPES"
for s in "${_scope_list[@]}"; do
  case "${s// /}" in
    db) DO_DB=1 ;;
    mq) DO_MQ=1 ;;
    agent) DO_AGENT=1 ;;
    prov) DO_PROV=1 ;;
    "") ;;
    *) die "모르는 범위: $s (db·mq·agent·prov)" ;;
  esac
done
(( DO_DB || DO_MQ || DO_AGENT || DO_PROV )) || die "비울 범위가 없다"

# --- 짝 규칙 ---------------------------------------------------------------
if (( DO_MQ != DO_AGENT )); then
  if (( FORCE )); then
    say "[경고] 짝 규칙을 --force 로 넘긴다 — mq=$DO_MQ agent=$DO_AGENT"
    if (( DO_MQ )); then
      hint "agent 커서가 남는다. 다음 명령의 seq 1.. 을 agent 가 건너뛴다"
      hint "증상은 '명령을 보냈는데 agent 가 안 받는다' 로만 보인다"
    else
      hint "MQ seq 가 남는다. agent 가 새 vm_id 로 재등록해 유령 VM 이 생긴다"
    fi
  else
    bad "mq 와 agent 는 함께 비워야 한다 (지금 mq=$DO_MQ agent=$DO_AGENT)"
    hint "왜 그런지는 --help 의 '짝 규칙' 을 보라. 정말 한쪽만 비우려면 --force"
    exit "$EXIT_USAGE"
  fi
fi

if (( DO_AGENT && ! DO_DB )); then
  say "[경고] agent 를 비우는데 db 는 남긴다 — agent 가 새 vm_id 로 등록해 DB 에 옛 행이 남는다"
fi

# --- 환경 ------------------------------------------------------------------
env_get() {
  local key="$1" f line value=""
  if [[ -n "${!key+x}" && -n "${!key}" ]]; then
    printf '%s' "${!key}"; return 0
  fi
  for f in "${ENV_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$f" | tail -n 1) || true
    [[ -n "$line" ]] || continue
    value="${line#*=}"
    value="${value%$'\r'}"
    value="${value#"${value%%[![:space:]]*}"}"
    if [[ ${#value} -ge 2 && "$value" == \"*\" ]]; then
      value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "$value" == \'*\' ]]; then
      value="${value:1:${#value}-2}"
    fi
  done
  printf '%s' "$value"
}

DB_PW=""
if (( DO_DB || DO_MQ )); then
  DB_PW=$(env_get DB_ROOT_PASSWORD)
  [[ -n "$DB_PW" ]] || die "DB_ROOT_PASSWORD 를 env 파일에서 못 찾았다 (--env-file 로 지정)"
  command -v docker >/dev/null 2>&1 || die "docker 가 없다"
  docker compose version >/dev/null 2>&1 || die "docker compose 를 쓸 수 없다"
fi

# stdout = 결과, 반환값 = mariadb 종료 코드. 경고 줄은 지운다.
db_sql() {
  local db="$1" sql="$2" out rc=0
  out=$(cd "$ROOT" && docker compose exec -T db \
        mariadb -uroot -p"$DB_PW" "$db" -N -B -e "$sql" 2>&1) || rc=$?
  printf '%s\n' "$out" | grep -v '^mariadb: Deprecated program name' \
                       | grep -v '^Warning: Using a password' || true
  return "$rc"
}

row_count() {  # $1=db $2=표 [$3=WHERE]
  local db="$1" t="$2" where="${3:-}" sql out
  sql="SELECT COUNT(*) FROM \`$t\`"
  [[ -n "$where" ]] && sql="$sql WHERE $where"
  out=$(db_sql "$db" "$sql" 2>/dev/null) || { printf '?'; return 0; }
  printf '%s' "${out//[^0-9]/}"
}

# --- DB 를 비운다 ----------------------------------------------------------
wipe_db() {
  head1 "② rest-api DB ($API_DB)"
  local t n
  for t in "${API_TABLES[@]}"; do
    n=$(row_count "$API_DB" "$t")
    if [[ "$n" == "?" ]]; then
      skip "$t — 표가 없다"
      continue
    fi
    if (( ASSUME_YES )); then
      if db_sql "$API_DB" "DELETE FROM \`$t\`;" >/dev/null; then
        ok "$t — ${n}행 지웠다"
      else
        bad "$t — 삭제 실패"
      fi
    else
      say "  [드라이런] $t — ${n}행 지운다"
    fi
  done

  # api_token 은 표 전체를 지우지 않는다. sKind='user' 는 남긴다.
  n=$(row_count "$API_DB" api_token "sKind IN ($API_TOKEN_KINDS)")
  local keep; keep=$(row_count "$API_DB" api_token "sKind NOT IN ($API_TOKEN_KINDS)")
  if (( ASSUME_YES )); then
    if db_sql "$API_DB" "DELETE FROM api_token WHERE sKind IN ($API_TOKEN_KINDS);" >/dev/null; then
      ok "api_token — ${n}행 지웠다 (sKind=user ${keep}행은 남겼다)"
    else
      bad "api_token — 삭제 실패"
    fi
  else
    say "  [드라이런] api_token — ${n}행 지운다 (sKind=user ${keep}행은 남긴다)"
  fi

  say ""
  say "  남기는 것: api_token(sKind=user) · center_repository · cloud_auth_openstack ·"
  say "             cloud_inventory_openstack"
}

wipe_mq() {
  head1 "③ MQ DB ($MQ_DB)"
  local t n
  for t in "${MQ_TABLES[@]}"; do
    n=$(row_count "$MQ_DB" "$t")
    if [[ "$n" == "?" ]]; then
      skip "$t — 표가 없다"
      continue
    fi
    if (( ASSUME_YES )); then
      if db_sql "$MQ_DB" "DELETE FROM \`$t\`;" >/dev/null; then
        ok "$t — ${n}행 지웠다"
      else
        bad "$t — 삭제 실패"
      fi
    else
      say "  [드라이런] $t — ${n}행 지운다"
    fi
  done
  say ""
  say "  남기는 것: api_key (rest-api → MQ 호출용)"
}

# --- agent (2단계) ---------------------------------------------------------
#
# **순서가 중요하다.** agent 를 세우지 않고 DB 를 비우면 그 사이에 agent 가 보고를 시도해
# 401 을 받고 **재등록**한다(2026-09-28 agent 수정으로 그렇게 동작한다). 그러면
# vm_identity·server_basic·api_token 에 새 행이 생기는데, 삭제는 이미 그 표를 지나간 뒤라
# **새 행이 살아남는다** — "초기화했는데 유령 행이 하나 남는" 상태다. 타이밍이 맞을 때만
# 생겨서 더 찾기 어렵다.
#
# 그래서 ① 정지 → ② DB → ③ MQ → ④ state 삭제·기동 으로 쪼갠다.
#
# 명령 문자열은 ssh 로 보내든 사람이 붙여 넣든 같은 것이 돌아야 한다 — 함수 하나에서
# 만들어 두 경로가 공유한다.

# systemd 판정은 디렉토리로 한다. systemctl 이 있어도 systemd 가 안 도는 환경이 있다
# (컨테이너·chroot·복구 환경 — 2026-09-28 실측으로 확인된 함정).
agent_svc() {  # $1 = start|stop
  printf 'if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then\n'
  printf '  systemctl %s mig-agent\n' "$1"
  printf 'else\n'
  printf '  /etc/init.d/mig-agent %s\n' "$1"
  printf 'fi\n'
}

agent_stop_script() {
  printf 'set -e\n'
  agent_svc stop
}

agent_clear_script() {
  local st="${AGENT_ROOT}/state" f
  printf 'set -e\n'
  for f in "${AGENT_STATE_FILES[@]}"; do
    printf 'rm -f %s/%s\n' "$st" "$f"
  done
  printf 'rm -rf %s/jobs/* %s/work/*\n' "$st" "$AGENT_ROOT"
  if (( KEEP_BACKUPS )); then
    printf '# 백업 산출물은 --keep-backups 로 남긴다\n'
  else
    printf 'rm -rf %s/*\n' "$BACKUP_DIR"
  fi
  agent_svc start
}

# ssh 로 실행한다. 반환값 = ssh 종료 코드.
agent_ssh_run() {
  "$1" | ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
              "$AGENT_SSH" 'sudo sh -s'
}

# ① agent 정지 — DB 를 비우기 전에 반드시 끝나야 한다.
agent_stop() {
  head1 "① 대상 VM 의 agent 정지"

  if (( AGENT_STOPPED )); then
    ok "--agent-stopped — 이미 세워 둔 것으로 본다"
    return 0
  fi

  if [[ -n "$AGENT_SSH" ]]; then
    if (( ! ASSUME_YES )); then
      say "  [드라이런] ssh $AGENT_SSH 로 아래를 실행한다"
      say ""
      agent_stop_script | sed 's/^/    /'
      return 0
    fi
    command -v ssh >/dev/null 2>&1 || { bad "ssh 가 없다"; return 1; }
    if agent_ssh_run agent_stop_script; then
      ok "agent 를 세웠다 ($AGENT_SSH)"
      return 0
    fi
    bad "agent 정지 실패 ($AGENT_SSH) — DB 를 비우지 않고 멈춘다"
    hint "비밀번호 인증만 되는 VM 이면 아래를 직접 실행하고 --agent-stopped 로 다시 돌려라"
    say ""
    agent_stop_script | sed 's/^/    /'
    return 1
  fi

  # ssh 가 없다. 드라이런이면 안내만, 실제 삭제면 멈춘다 — 순서를 보장할 수 없다.
  if (( ! ASSUME_YES )); then
    skip "--agent-ssh 가 없다 — VM 에서 먼저 아래를 실행해야 한다"
    say ""
    agent_stop_script | sed 's/^/    /'
    return 0
  fi

  bad "agent 를 세울 방법이 없다 — DB 를 비우지 않고 멈춘다"
  hint "VM 에서 아래를 실행한 뒤 --agent-stopped 를 붙여 다시 돌려라"
  hint "(또는 --agent-ssh 로 ssh 접속을 주어라)"
  say ""
  agent_stop_script | sed 's/^/    /'
  return 1
}

# ④ state·작업 디렉토리·백업 산출물 삭제 후 기동.
agent_clear() {
  head1 "④ 대상 VM 의 agent state 삭제·기동"
  say "  건드리지 않는 것: bin/ · agent.conf · programs.conf · bin/portable/"
  say ""

  if [[ -z "$AGENT_SSH" ]]; then
    skip "--agent-ssh 가 없다 — VM 에서 아래를 직접 실행하라"
    say ""
    agent_clear_script | sed 's/^/    /'
    say ""
    hint "다 돌면 agent 가 재등록하고 인벤토리를 새로 보낸다"
    return 0
  fi

  if (( ! ASSUME_YES )); then
    say "  [드라이런] ssh $AGENT_SSH 로 아래를 실행한다"
    say ""
    agent_clear_script | sed 's/^/    /'
    return 0
  fi

  command -v ssh >/dev/null 2>&1 || { bad "ssh 가 없다"; return 0; }
  if agent_ssh_run agent_clear_script; then
    ok "agent state · 작업 디렉토리를 비우고 기동했다 ($AGENT_SSH)"
    if (( KEEP_BACKUPS )); then
      hint "백업 산출물은 남겼다"
    else
      hint "$BACKUP_DIR 도 비웠다"
    fi
  else
    bad "ssh 실행 실패 ($AGENT_SSH) — agent 가 멈춘 채로 남았다"
    hint "VM 에서 위 블록을 직접 실행해 기동까지 마쳐라"
  fi
}

wipe_prov() {
  head1 "프로비저닝 산출물"
  skip "아직 정리할 것이 없다 — 프로비저닝이 꺼져 있어 /var/lib/mig/prov/ 가 없다"
  hint "docker 소켓이 열려 테스트 3·4·5 가 돌면 그 디렉토리와 실제 OpenStack VM 이"
  hint "정리 대상에 들어온다. 그 정리는 테스트 4 의 주제이기도 하다"
}

# --- 실행 ------------------------------------------------------------------
if (( ASSUME_YES )); then
  say "실제로 지운다 (--yes)"
else
  say "드라이런 — 아무것도 지우지 않는다. 실제로 지우려면 --yes"
fi
say "범위: $SCOPES"

# `(( X )) && f` 로 쓰면 안 된다 — X 가 0 일 때 목록이 1 을 반환해 set -e 가 스크립트를
# 끝낸다(범위를 하나만 골랐을 때 조용히 아무것도 안 하고 종료됐다).
# 순서를 지킨다: agent 를 세운 뒤에 DB 를 비우고, 마지막에 state 를 지우고 기동한다.
# 정지에 실패하면 DB 를 건드리지 않고 끝낸다 — 살아 있는 agent 가 재등록해 유령 행을
# 만드는 것보다 아무것도 안 하는 편이 낫다.
if (( DO_AGENT )); then
  if ! agent_stop; then
    head1 "결과"
    say "agent 를 세우지 못해 아무것도 지우지 않았다."
    say "OK ${OK_N} · 실패 ${FAIL_N} · 건너뜀 ${SKIP_N}"
    exit "$EXIT_VERIFY"
  fi
fi
if (( DO_DB ));    then wipe_db;    fi
if (( DO_MQ ));    then wipe_mq;    fi
if (( DO_AGENT )); then agent_clear; fi
if (( DO_PROV ));  then wipe_prov;  fi

head1 "결과"
say "OK ${OK_N} · 실패 ${FAIL_N} · 건너뜀 ${SKIP_N}"
if (( FAIL_N > 0 )); then
  exit "$EXIT_VERIFY"
fi
if (( ! ASSUME_YES )); then
  say ""
  say "드라이런이었다. 실제로 지우려면 같은 명령에 --yes 를 붙여라."
fi
exit "$EXIT_OK"
