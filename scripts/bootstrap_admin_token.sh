#!/usr/bin/env bash
#
# bootstrap_admin_token.sh — 첫 admin 토큰을 SQL 로 만든다
#
# **왜 스크립트인가**: `POST /api/v1/tokens` 는 `requireRole('admin')` 이라 **admin 토큰이
# 이미 있어야** 토큰을 낼 수 있다. 그래서 첫 키는 그 API 로 만들 수 없고, `api/src/api/tokens.ts`
# 주석이 *"부트스트랩은 SQL 로 한다"* 고 적어 둔 그 SQL 이 이것이다.
#
# 이것이 없어서 2026-09-29 까지 **토큰을 하나도 발급할 수 없었다.** 막힌 것이 넓다 —
# service 토큰(MQ 전달 보고 인증), enroll 토큰, API 시험 경로가 전부 여기서 걸린다.
# (`bootstrap-admin` 이라는 행이 DB 에 있었지만 원문이 한 번만 출력되는 설계라 잃어버렸다.)
#
# **원문은 이 실행에서 한 번만 출력된다.** DB 에는 sha256 만 들어가므로 다시 볼 방법이 없다 —
# 잃으면 이 스크립트를 다시 돌려 새 토큰을 만들어야 한다(옛 행은 폐기하면 된다).
#
# 토큰 형식은 `api/src/tokens.ts` 의 `generate()` 와 **바이트 단위로 같아야 한다**:
#   raw  = 'mus_' + base64url(랜덤 32바이트)      PREFIX.user
#   hash = sha256(raw) 의 hex 소문자             sKeyHash
#   hint = raw 의 앞 8자                         sKeyHint (목록에서 사람이 구분하는 용도)
# 접두어나 해시 방식이 달라지면 `verify()` 가 이 토큰을 못 찾는다. 그 파일을 고치면 여기도 본다.
#
# 표준 도구만 쓴다: bash, docker compose, openssl.
#
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd)

NAME="bootstrap-admin"
ROLE="admin"
FORCE=0
SHOW_SQL=0

API_DB="cloud_dr_manager"
#: `api/src/tokens.ts` 의 PREFIX.user. 이 값이 바뀌면 verify() 가 못 찾는다.
PREFIX="mus_"

ENV_FILES=(
  "${ROOT}/env/root.env"
  "${ROOT}/env/deploy-data.env"
  "${ROOT}/env/deploy-app.env"
  "${ROOT}/.env"
)

EXIT_OK=0
EXIT_VERIFY=1
EXIT_USAGE=2

say()  { printf '%s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
bad()  { printf '[실패] %s\n' "$*" >&2; }
hint() { printf '         → %s\n' "$*"; }
die()  { bad "$*"; exit "$EXIT_USAGE"; }

usage() {
  cat <<'USAGE'
사용법: scripts/bootstrap_admin_token.sh [옵션]

  첫 admin 토큰을 만든다. **원문은 이 실행에서 한 번만 출력된다.**

옵션
  --name <이름>     토큰 이름 (기본 bootstrap-admin). api_token.sName 이고 목록에 보인다
  --role <역할>     readonly | operator | admin (기본 admin)
  --force           살아 있는 admin 토큰이 이미 있어도 하나 더 만든다
  --show-sql        실행할 SQL 을 보여 주고 끝낸다 (아무것도 만들지 않는다)
  --env-file <파일> 환경 파일을 추가로 읽는다
  -h, --help        이 도움말

무엇을 하는가
  raw  = mus_ + base64url(랜덤 32바이트)      ← api/src/tokens.ts 의 generate() 와 같은 형식
  DB   = sha256(raw) 와 앞 8자 힌트만 넣는다  ← 원문은 저장되지 않는다
  출력 = raw 한 번

받은 뒤
  이 토큰으로 나머지를 발급한다:
    curl -sS -X POST http://<host>:<port>/api/v1/tokens \
      -H 'Authorization: Bearer <원문>' -H 'Content-Type: application/json' \
      -d '{"name":"mq-report","kind":"service"}'
  service 토큰을 낸 뒤 순서: ① 여기서 받은 원문 → ② env/root.env 의 MIG_RESTAPI_TOKEN
  → ③ MQ_REPORT_AUTH=token. **이 순서를 어기면 401 이 되고 MQ 는 4xx 를 영구 폐기로
  취급해 전달 보고가 조용히 사라진다.**
USAGE
}

while (($#)); do
  case "$1" in
    --name) NAME="${2:-}"; shift || die "--name 에 값이 없다" ;;
    --name=*) NAME="${1#*=}" ;;
    --role) ROLE="${2:-}"; shift || die "--role 에 값이 없다" ;;
    --role=*) ROLE="${1#*=}" ;;
    --force) FORCE=1 ;;
    --show-sql) SHOW_SQL=1 ;;
    --env-file) ENV_FILES+=("${2:-}"); shift || die "--env-file 에 값이 없다" ;;
    --env-file=*) ENV_FILES+=("${1#*=}") ;;
    -h|--help) usage; exit "$EXIT_OK" ;;
    *) die "모르는 인자: $1 (--help 참고)" ;;
  esac
  shift
done

case "$ROLE" in
  readonly|operator|admin) ;;
  *) die "--role 은 readonly · operator · admin 중 하나여야 한다 (받은 값: $ROLE)" ;;
esac
# api_token.sName 의 CHECK 와 tokens.ts 의 NAME_RE 가 같은 모양을 요구한다.
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._:-]{0,127}$ ]] \
  || die "--name 은 영숫자로 시작하고 [A-Za-z0-9 ._:-] 만 쓸 수 있다 (받은 값: $NAME)"

env_get() {
  local key="$1" f line value=""
  if [[ -n "${!key+x}" && -n "${!key}" ]]; then printf '%s' "${!key}"; return 0; fi
  for f in "${ENV_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$f" | tail -n 1) || true
    [[ -n "$line" ]] || continue
    value="${line#*=}"; value="${value%$'\r'}"
    value="${value#"${value%%[![:space:]]*}"}"
    if [[ ${#value} -ge 2 && "$value" == \"*\" ]]; then value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "$value" == \'*\' ]]; then value="${value:1:${#value}-2}"; fi
  done
  printf '%s' "$value"
}

command -v openssl >/dev/null 2>&1 || die "openssl 이 없다"

# raw: base64url = base64 에서 +/ 를 -_ 로 바꾸고 패딩(=)을 뗀다. tokens.ts 의
# `randomBytes(32).toString('base64url')` 과 같은 결과여야 한다.
RAW="${PREFIX}$(openssl rand 32 | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
HASH=$(printf '%s' "$RAW" | openssl dgst -sha256 -hex | awk '{print $NF}')
HINT="${RAW:0:8}"

# 자체 점검: 형식이 깨지면 verify() 가 못 찾는다 — 만들기 전에 막는다.
[[ ${#HASH} -eq 64 && "$HASH" =~ ^[0-9a-f]+$ ]] || { bad "sha256 이 64자 hex 가 아니다"; exit "$EXIT_VERIFY"; }
[[ "$RAW" =~ ^mus_[A-Za-z0-9_-]{43}$ ]] || { bad "raw 형식이 tokens.ts 의 generate() 와 다르다: ${RAW:0:12}…"; exit "$EXIT_VERIFY"; }

SQL_INSERT=$(cat <<SQL
INSERT INTO api_token (sName, sKind, sKeyHash, sKeyHint, sRole, bSingleUse, sCreatedBy)
VALUES ('${NAME}', 'user', '${HASH}', '${HINT}', '${ROLE}', 0, 'bootstrap_admin_token.sh');
SQL
)

if (( SHOW_SQL )); then
  say "아래 SQL 을 ${API_DB} 에 넣는다. **원문은 출력하지 않는다** — 이 모드는 만들지 않는다."
  say ""
  printf '%s\n' "$SQL_INSERT" | sed 's/^/  /'
  say ""
  hint "실제로 만들려면 --show-sql 없이 다시 돌려라"
  exit "$EXIT_OK"
fi

DB_PW=$(env_get DB_ROOT_PASSWORD)
[[ -n "$DB_PW" ]] || die "DB_ROOT_PASSWORD 를 env 파일에서 못 찾았다 (--env-file 로 지정)"
command -v docker >/dev/null 2>&1 || die "docker 가 없다"
docker compose version >/dev/null 2>&1 || die "docker compose 를 쓸 수 없다"

db_sql() {
  local sql="$1" out rc=0
  # **stderr 를 함께 받는다.** mariadb 는 오류를 stderr 로 내고 stdout 을 비우므로, 이것을
  # 빼면 쿼리 오류와 "0행" 이 구분되지 않는다(2026-09-29 에 다섯 번 겪은 함정).
  out=$(cd "$ROOT" && docker compose exec -T db \
        mariadb -uroot -p"$DB_PW" "$API_DB" -N -B -e "$sql" 2>&1) || rc=$?
  printf '%s\n' "$out" | grep -v '^mariadb: Deprecated program name' \
                       | grep -v '^Warning: Using a password' || true
  return "$rc"
}

# 이미 살아 있는 admin 이 있으면 멈춘다. 여러 개를 두는 것 자체가 문제는 아니지만,
# 원문을 잃어 다시 돌리는 것과 실수로 또 만드는 것을 구분해야 한다.
#
# **이 가드는 `--role admin` 일 때만 본다.** 2026-10-02 에 범위를 좁혔다 — 그 전에는
# 요청한 역할과 무관하게 걸려서, **admin 보다 좁은 `operator` 를 달라고 해도 막혔다.**
# 가드의 목적은 "admin 을 실수로 또 만드는 것" 을 막는 것인데, 그 목적에 비해 범위가
# 넓었다. 실제로 막힌 상황: 테스트를 던질 `operator` 토큰이 필요한데 살아 있는 admin
# 두 개(`bootstrap-admin` · `ops-admin`) 때문에 발급이 안 됐고, 그 둘의 원문은 들고 있던
# 대화가 끝나 사라진 상태였다(DB 에는 sha256 만 남는다).
#
# `admin` 은 그대로 막는다 — 권한이 가장 넓고, 실수로 하나 더 만들면 회수할 대상이
# 늘어난다. 그쪽은 여전히 `--force` 가 필요하다.
if [[ "$ROLE" == "admin" ]]; then
existing=$(db_sql "SELECT COUNT(*) FROM api_token
                    WHERE sKind='user' AND sRole='admin' AND dtRevokedAt IS NULL
                      AND (dtExpiresAt IS NULL OR dtExpiresAt > UTC_TIMESTAMP(3));") || {
  bad "DB 조회에 실패했다"; printf '%s\n' "$existing" | sed -n 's/^/         /p' | head -5
  exit "$EXIT_VERIFY"
}
existing="${existing//[^0-9]/}"
if [[ -n "$existing" && "$existing" != "0" ]] && (( ! FORCE )); then
  bad "살아 있는 admin 토큰이 이미 ${existing}개 있다"
  hint "원문을 잃어 새로 만드는 것이면 --force 로 하나 더 만들고, 옛 행은 그 토큰으로"
  hint "DELETE /api/v1/tokens/<id> 로 폐기하라(행은 지워지지 않고 dtRevokedAt 만 박힌다)"
  hint "목록: docker compose exec db mariadb ... -e \"SELECT nID,sName,sKeyHint FROM api_token WHERE sRole='admin'\""
  exit "$EXIT_VERIFY"
fi
fi

db_sql "$SQL_INSERT" >/dev/null || { bad "INSERT 에 실패했다"; exit "$EXIT_VERIFY"; }

# 넣은 것이 실제로 있는지 되읽는다 — 넣었다고 말하고 없으면 최악이다.
got=$(db_sql "SELECT nID FROM api_token WHERE sKeyHash='${HASH}';") || true
got="${got//[^0-9]/}"
[[ -n "$got" ]] || { bad "INSERT 뒤에 그 행을 되읽지 못했다"; exit "$EXIT_VERIFY"; }

ok "admin 토큰을 만들었다 — api_token.nID=${got}, 이름 '${NAME}', 역할 ${ROLE}"
say ""
say "  ┌─────────────────────────────────────────────────────────────────────────┐"
say "  │ 원문은 지금 한 번만 보인다. DB 에는 sha256 만 있어 다시 볼 수 없다.     │"
say "  └─────────────────────────────────────────────────────────────────────────┘"
say ""
printf '  %s\n' "$RAW"
say ""
hint "안전한 곳에 옮긴 뒤 이 화면을 지워라. 메시지로 주고받지 마라"
hint "쓰는 법: curl -H 'Authorization: Bearer <원문>' http://<host>:<port>/api/v1/tokens"
say ""
say "다음: service 토큰을 내고 순서를 지켜 잠근다"
say "  ① POST /api/v1/tokens {\"name\":\"mq-report\",\"kind\":\"service\"}"
say "  ② 그 원문을 env/root.env 의 MIG_RESTAPI_TOKEN 에 넣고 mig-mq-* 재기동"
say "  ③ MQ_REPORT_AUTH=token"
hint "순서를 어기면 401 이 되고 **MQ 는 4xx 를 영구 폐기로 취급해 전달 보고가 사라진다**"
exit "$EXIT_OK"
