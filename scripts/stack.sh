#!/usr/bin/env bash
#
# stack.sh — compose 스택 기동·검증 스크립트
#
# 근거 (값을 추측하지 않고 아래에서 확인해 옮겼다)
#   - compose.yaml, deploy/data/compose.yaml, deploy/app/compose.yaml
#   - db/init/90-users.sh, db/conf.d/50-binlog.cnf
#   - deploy/data/cdc/register_connector.py (필수 CDC 환경 변수·검증 규칙)
#
# 표준 도구만 쓴다: bash, docker compose, curl, python3.
#
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd)

# --- 기본값 ---------------------------------------------------------------
CMD=""
ARGS=()
ENV_FILE="${ROOT}/.env"
ENV_FILE_SET=0
PROD=0
TIMEOUT=180
NO_BUILD=0
WITH_VOLUMES=0
ASSUME_YES=0
# CDC(kafka·kafka-connect·cdc-init)는 compose profile "cdc" 라 기본 up 에서 뜨지 않는다
# (읽는 쪽이 없다. compose.yaml 의 "CDC" 주석 참고).
# --cdc 를 주면 모든 compose 호출에 --profile cdc 를 붙이고 CDC 필수 변수도 검사한다.
CDC=0

OK_N=0
FAIL_N=0
SKIP_N=0

EXIT_OK=0        # 정상
EXIT_VERIFY=1    # 검증 실패 (그리고 docker 데몬 접근 불가 — 사전 점검 1번 규정)
EXIT_USAGE=2     # 사용법·사전 점검 실패

PING_WAIT=${PING_WAIT:-30}   # ping 왕복 로그 대기 (초)

# MQ 서버 서비스 (2026-09-21 이름 전면 변경 — RESTRUCTURE_PLAN_2026-09-21 §2.1).
# runner·provisioner 는 기능이 없어져 목록에서 뺐다(실행 주체가 rest-api 로 이동).
MIG_SERVICES=(mig-mq-api mig-mq-rest-api mig-mq-sweeper mig-mq-migrate)
# mig-mq-rest-api 가 듣는 포트. 호스트에 게시되지 않아야 한다.
MIG_INTERNAL_PORT=${MIG_INTERNAL_PORT:-54000}
# CDC 커넥터 이름. 새 이름은 mig-job-events 지만 커넥터 JSON 이 CDC_OUTBOX.md §4.2 블록과
# 바이트가 같아야 해서(register_connector.py --check-doc) 문서가 갱신될 때 함께 바뀐다.
# 아래 검증에 나오는 zm-job-events 는 그때 이 값과 같이 고친다.
CDC_CONNECTOR=${CDC_CONNECTOR:-zm-job-events}

# --- 출력 -----------------------------------------------------------------
ok()   { printf '[OK] %s\n' "$*"; OK_N=$((OK_N + 1)); }
bad()  { printf '[실패] %s\n' "$*"; FAIL_N=$((FAIL_N + 1)); }
skip() { printf '[건너뜀] %s\n' "$*"; SKIP_N=$((SKIP_N + 1)); }
hint() { printf '         → %s\n' "$*"; }
say()  { printf '%s\n' "$*"; }
err()  { printf '오류: %s\n' "$*" >&2; }

usage() {
  cat <<'USAGE'
사용법: scripts/stack.sh [공통 옵션] <서브커맨드> [인자...]

서브커맨드
  up                기동: 사전 점검 → docker compose up -d --build → 준비 대기 → verify
  verify            기동된 스택 점검만 (서비스 상태·health·ping 왕복·DB·binlog, --cdc 면 CDC 도)
  status            컨테이너 상태 표 (--cdc 면 CDC 커넥터 한 줄 요약도)
  logs [서비스...]  docker compose logs -f --tail=100 <서비스...>
  down [--volumes]  정지. --volumes 는 볼륨까지 삭제 (yes 확인 필요)
  restart           down 후 up (볼륨 유지)
  help              이 도움말

공통 옵션
  --env-file PATH   env 파일 (기본: <프로젝트 루트>/.env)
  --prod            운영 구성(deploy/data + deploy/app) 대상. 각 계층의 .env 를 그대로 쓴다.
                    up / restart / down 은 실행하지 않고 기동 순서만 안내한다 (아래 설명).
  --cdc             CDC 계층(kafka, kafka-connect, cdc-init)까지 대상에 넣는다 (아래 설명).
  --timeout SEC     up 의 준비 대기 상한 (기본 180)
  --no-build        up 에서 --build 없이 기동
  --yes, -y         확인 프롬프트 없이 진행 (down --volumes 의 비대화형 실행에 필요)

종료 코드
  0  정상
  1  검증 실패, 또는 docker 데몬에 접근할 수 없음
  2  사용법 오류·사전 점검 실패

--cdc 에 대하여
  kafka · kafka-connect · cdc-init 은 compose profile "cdc" 에 들어 있어 기본 up 으로는 뜨지
  않는다. 2026-09-18 설계 변경으로 VM 보고가 rest-api 로 직접 가면서 job 이벤트를 읽는 쪽이
  없어졌기 때문이다 (2026-09-21. 파일은 지우지 않았다).
  --cdc 를 주면 모든 docker compose 호출에 --profile cdc 가 붙어 up / verify / status / logs /
  down 이 이 셋까지 함께 다룬다. --cdc 없이 실행하면 CDC 검증 항목은 [건너뜀] 이 된다.
    ./scripts/stack.sh --cdc up          # CDC 까지 기동 + 검증
    ./scripts/stack.sh --cdc verify
    docker compose --profile cdc up -d   # compose 로 직접 켤 때
  KAFKA_CLUSTER_ID · CDC_SERVER_ID 는 --cdc 일 때만 검사한다. CDC_DB_USER · CDC_DB_PASSWORD 는
  db 서비스가 profile 과 무관하게 받아 가므로(db/init/90-users.sh) --cdc 없이는 경고만 남긴다 —
  기존 db 볼륨에는 영향이 없고, db 볼륨을 새로 만들 때만 문제가 된다.

--prod 에 대하여
  운영은 데이터 계층(deploy/data)과 앱 계층(deploy/app)이 서로 다른 compose 프로젝트이고
  각자 자기 디렉토리의 .env 를 쓴다. 두 계층은 compose
  네트워크가 아니라 사설 IP(BIND_ADDR ↔ DB_HOST/RABBITMQ_HOST)로만 연결되므로 하나의
  -f 조합으로 합쳐 띄우면 안 된다. 그래서 이 스크립트는 --prod 에서
    - status / logs / verify : 계층별로 실행한다 (읽기 전용)
    - up / restart / down    : 실행하지 않고 올바른 기동 순서와 명령만 출력한다
USAGE
}

prod_procedure() {
  cat <<'PROC'
운영 기동 순서. 이 스크립트는 운영 스택을 직접 기동하지 않는다.

  1) 데이터 계층 — db, rabbitmq
     (kafka·kafka-connect·cdc-init 은 profile "cdc" 라 기본으로 뜨지 않는다. 아래 1-b 참고)
     cd deploy/data
     cp .env.example .env            # 최초 1회. BIND_ADDR·비밀번호·CDC_DB_USER/CDC_DB_PASSWORD 설정
                                     # (CDC_DB_* 는 CDC 를 끄더라도 db 볼륨 초기화에 필요하다)
     chmod 600 .env
     grep -n 'change-me' .env        # 출력이 없어야 한다
     docker compose pull
     docker compose up -d
     docker compose ps -a            # db·rabbitmq healthy

  1-b) CDC 를 쓸 때만 (다른 MDC 연동 · 외부 클라우드 · 감사 로그)
     grep -n '^KAFKA_CLUSTER_ID=$' .env   # 출력이 없어야 한다 (비어 있으면 kafka 가 못 뜬다)
     docker compose --profile cdc pull
     docker compose --profile cdc up -d
     docker compose --profile cdc ps -a   # kafka·kafka-connect healthy, cdc-init Exited (0)

  2) 앱 계층 — api, mq (데이터 계층이 healthy 가 된 뒤에)
     cd deploy/app
     cp .env.example .env            # DB_HOST·RABBITMQ_HOST = data 쪽 BIND_ADDR
     chmod 600 .env
     docker compose pull
     docker compose up -d
     docker compose ps

  3) 점검
     scripts/stack.sh --prod verify         # CDC 를 켰으면 scripts/stack.sh --prod --cdc verify

  주의
   - deploy/data/.env 와 deploy/app/.env 의 DB_USER / DB_PASSWORD 는 같은 값이어야 한다.
   - 스키마·계정은 데이터 계층 db 볼륨 최초 생성 시에만 만들어진다.
   - 운영에서는 볼륨을 지우지 않는다 (db-data 삭제 = DB 전체 삭제).
PROC
}

# --- 인자 파싱 ------------------------------------------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-file)
        [[ $# -ge 2 ]] || { err "--env-file 에 경로가 필요하다"; return "$EXIT_USAGE"; }
        ENV_FILE="$2"; ENV_FILE_SET=1; shift 2 ;;
      --env-file=*)
        ENV_FILE="${1#*=}"; ENV_FILE_SET=1; shift ;;
      --prod)   PROD=1; shift ;;
      --timeout)
        [[ $# -ge 2 ]] || { err "--timeout 에 초 단위 값이 필요하다"; return "$EXIT_USAGE"; }
        TIMEOUT="$2"; shift 2 ;;
      --timeout=*) TIMEOUT="${1#*=}"; shift ;;
      --no-build) NO_BUILD=1; shift ;;
      --cdc) CDC=1; shift ;;
      --volumes|-v) WITH_VOLUMES=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      -h|--help) CMD="help"; shift ;;
      --) shift; while [[ $# -gt 0 ]]; do ARGS+=("$1"); shift; done ;;
      -*)
        err "알 수 없는 옵션: $1"; return "$EXIT_USAGE" ;;
      *)
        if [[ -z "$CMD" ]]; then CMD="$1"; else ARGS+=("$1"); fi
        shift ;;
    esac
  done

  [[ -n "$CMD" ]] || CMD="help"

  case "$CMD" in
    up|verify|status|logs|down|restart|help) ;;
    *) err "알 수 없는 서브커맨드: ${CMD}"; say ""; usage; return "$EXIT_USAGE" ;;
  esac

  if [[ ! "$TIMEOUT" =~ ^[0-9]+$ ]] || (( TIMEOUT <= 0 )); then
    err "--timeout 은 양의 정수여야 한다 (받은 값: ${TIMEOUT})"; return "$EXIT_USAGE"
  fi
  if (( WITH_VOLUMES )) && [[ "$CMD" != "down" ]]; then
    err "--volumes 는 down 에서만 쓴다"; return "$EXIT_USAGE"
  fi
  if [[ ${#ARGS[@]} -gt 0 && "$CMD" != "logs" ]]; then
    err "${CMD} 는 추가 인자를 받지 않는다: ${ARGS[*]}"; return "$EXIT_USAGE"
  fi
  return 0
}

# --- 계층 (dev = 루트 compose 1개, prod = data/app 2개) --------------------
LAYERS=()
declare -A LAYER_DIR LAYER_FILE LAYER_ENV

setup_layers() {
  LAYERS=()
  if (( PROD )); then
    if (( ENV_FILE_SET )); then
      say "참고: --prod 에서는 각 계층이 자기 디렉토리의 .env 를 쓴다. --env-file 은 무시한다."
    fi
    local name dir
    for name in data app; do
      dir="${ROOT}/deploy/${name}"
      if [[ ! -f "${dir}/compose.yaml" ]]; then
        say "참고: ${dir}/compose.yaml 이 없어 ${name} 계층을 건너뛴다."
        continue
      fi
      if [[ ! -f "${dir}/.env" ]]; then
        say "참고: ${dir}/.env 가 없어 ${name} 계층을 건너뛴다 (해당 디렉토리에서 cp .env.example .env 후 값 수정)."
        continue
      fi
      LAYERS+=("$name")
      LAYER_DIR["$name"]="$dir"
      LAYER_FILE["$name"]="${dir}/compose.yaml"
      LAYER_ENV["$name"]="${dir}/.env"
    done
    if [[ ${#LAYERS[@]} -eq 0 ]]; then
      err "운영 계층을 찾지 못했다 (deploy/data, deploy/app 의 compose.yaml 과 .env 확인)"
      return "$EXIT_USAGE"
    fi
  else
    LAYERS=(dev)
    LAYER_DIR[dev]="$ROOT"
    LAYER_FILE[dev]="${ROOT}/compose.yaml"
    LAYER_ENV[dev]="$ENV_FILE"
    if [[ ! -f "${LAYER_FILE[dev]}" ]]; then
      err "${LAYER_FILE[dev]} 가 없다"; return "$EXIT_USAGE"
    fi
  fi
  return 0
}

# compose 래퍼. --cdc 면 profile 플래그를 붙인다 (서브커맨드 앞에 와야 한다).
# deploy/app 처럼 cdc profile 서비스가 없는 파일에 붙여도 compose 는 문제 삼지 않는다.
dc() {
  local layer="$1"; shift
  local profile_args=()
  (( CDC )) && profile_args=(--profile cdc)
  docker compose \
    --project-directory "${LAYER_DIR[$layer]}" \
    --env-file "${LAYER_ENV[$layer]}" \
    -f "${LAYER_FILE[$layer]}" "${profile_args[@]}" "$@"
}

# --- env 파일 읽기 --------------------------------------------------------
# compose 와 같은 우선순위: 셸 환경 > env 파일. 값이 없으면 빈 문자열을 돌려준다.
# (sourcing 하지 않는다 — KAFKA_HEAP_OPTS 처럼 따옴표 없는 공백 값이 있어 안전하지 않다)
env_get() {
  local key="$1" layer line value
  if [[ -n "${!key+x}" && -n "${!key}" ]]; then
    printf '%s' "${!key}"; return 0
  fi
  for layer in "${LAYERS[@]}"; do
    [[ -f "${LAYER_ENV[$layer]}" ]] || continue
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "${LAYER_ENV[$layer]}" | tail -n 1) || true
    [[ -n "$line" ]] || continue
    value="${line#*=}"
    value="${value%$'\r'}"
    value="${value#"${value%%[![:space:]]*}"}"          # 앞 공백 제거
    if [[ ${#value} -ge 2 && "$value" == \"*\" ]]; then
      value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "$value" == \'*\' ]]; then
      value="${value:1:${#value}-2}"
    else
      value="${value%%[[:space:]]#*}"                   # 줄 끝 주석 제거
      value="${value%"${value##*[![:space:]]}"}"        # 뒤 공백 제거
    fi
    printf '%s' "$value"; return 0
  done
  printf '%s' ""
  return 0
}

# key 가 env 파일에 "줄 자체가" 있는지 (빈 값이어도 true)
env_defined() {
  local key="$1" layer
  for layer in "${LAYERS[@]}"; do
    [[ -f "${LAYER_ENV[$layer]}" ]] || continue
    if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "${LAYER_ENV[$layer]}"; then
      return 0
    fi
  done
  return 1
}

# --- compose 메타데이터 ---------------------------------------------------
declare -A SERVICE_LAYER SERVICE_HEALTH SERVICE_RESTART
SERVICES_ALL=()
SERVICES_LOADED=0

config_rows() {  # layer -> "name<TAB>healthcheck(0|1)<TAB>restart"
  local layer="$1" json
  json=$(dc "$layer" config --format json 2>/dev/null) || return 1
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    doc = json.loads(sys.stdin.read() or "{}")
except ValueError:
    sys.exit(1)
SEP = "\x1f"
for name, svc in sorted((doc.get("services") or {}).items()):
    svc = svc or {}
    hc = svc.get("healthcheck") or {}
    has = "1" if (hc.get("test") and not hc.get("disable")) else "0"
    print(SEP.join((name, has, svc.get("restart") or "")))
'
}

project_name() {
  local layer="$1"
  dc "$layer" config --format json 2>/dev/null | python3 -c '
import json, sys
try:
    print((json.loads(sys.stdin.read() or "{}") or {}).get("name") or "")
except ValueError:
    print("")
' || printf '%s' ""
}

load_services() {
  local layer name has restart rows
  (( SERVICES_LOADED )) && return 0
  SERVICES_ALL=()
  for layer in "${LAYERS[@]}"; do
    if ! rows=$(config_rows "$layer"); then
      err "docker compose config 실패 (${LAYER_FILE[$layer]})"
      hint "docker compose --env-file ${LAYER_ENV[$layer]} -f ${LAYER_FILE[$layer]} config 로 원인을 본다"
      return 1
    fi
    while IFS=$'\x1f' read -r name has restart; do
      [[ -n "$name" ]] || continue
      SERVICE_LAYER["$name"]="$layer"
      SERVICE_HEALTH["$name"]="$has"
      SERVICE_RESTART["$name"]="$restart"
      SERVICES_ALL+=("$name")
    done <<< "$rows"
  done
  if [[ ${#SERVICES_ALL[@]} -eq 0 ]]; then
    err "compose 에서 서비스를 하나도 찾지 못했다"
    return 1
  fi
  SERVICES_LOADED=1
  return 0
}

has_service() {
  local s="$1"
  [[ -n "${SERVICE_LAYER[$s]:-}" ]]
}

# 일회성 서비스: compose 의 restart 정책이 "no" 이거나 이름이 *-init / *migrate*
is_oneshot() {
  local s="$1"
  if [[ "${SERVICE_RESTART[$s]:-}" == "no" ]]; then return 0; fi
  case "$s" in
    *-init|*migrate*) return 0 ;;
  esac
  return 1
}

# layer -> "service<TAB>state<TAB>health<TAB>exitcode<TAB>status"
ps_rows() {
  local layer="$1" out
  out=$(dc "$layer" ps -a --format json 2>/dev/null) || return 1
  printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
rows = []
if raw:
    try:
        doc = json.loads(raw)
        rows = doc if isinstance(doc, list) else [doc]
    except ValueError:
        for line in raw.splitlines():
            line = line.strip()
            if line:
                try:
                    rows.append(json.loads(line))
                except ValueError:
                    pass
SEP = "\x1f"
for r in rows:
    print(SEP.join("" if r.get(k) is None else str(r.get(k, ""))
                   for k in ("Service", "State", "Health", "ExitCode", "Status")))
'
}

declare -A PS_STATE PS_HEALTH PS_EXIT PS_STATUS
refresh_ps() {
  local layer name state health code status rows
  PS_STATE=(); PS_HEALTH=(); PS_EXIT=(); PS_STATUS=()
  for layer in "${LAYERS[@]}"; do
    rows=$(ps_rows "$layer") || return 1
    while IFS=$'\x1f' read -r name state health code status; do
      [[ -n "$name" ]] || continue
      PS_STATE["$name"]="$state"
      PS_HEALTH["$name"]="$health"
      PS_EXIT["$name"]="$code"
      PS_STATUS["$name"]="$status"
    done <<< "$rows"
  done
  return 0
}

# --- 사전 점검 ------------------------------------------------------------
check_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    err "docker 명령을 찾을 수 없다"
    hint "deploy/site/prereq.sh 가 설치한다 (scripts/setup.sh 가 없으면 물어서 대신 부른다)"
    return "$EXIT_USAGE"
  fi
  if ! docker compose version >/dev/null 2>&1; then
    err "'docker compose' 플러그인을 쓸 수 없다"
    hint "sudo apt-get install -y docker-compose-plugin"
    return "$EXIT_USAGE"
  fi
  local out
  if ! out=$(docker info 2>&1); then
    err "docker 데몬에 접근할 수 없다"
    local reason
    reason=$(printf '%s\n' "$out" | grep -iE 'permission denied|cannot connect|error during connect|ERROR:' | head -n 3) || true
    [[ -n "$reason" ]] || reason=$(printf '%s\n' "$out" | tail -n 3)
    printf '%s\n' "$reason" | sed -n 's/^[[:space:]]*/       /p'
    hint "데몬이 꺼져 있으면: sudo systemctl start docker"
    hint "권한 문제(permission denied ... /var/run/docker.sock)면 현재 계정을 docker 그룹에 넣고 재로그인한다:"
    hint "  sudo usermod -aG docker \$USER   후 로그아웃/로그인 (또는 newgrp docker)"
    hint "일회성으로는 sudo docker ... 로 실행한다. docker 그룹은 root 와 같은 권한이다."
    return "$EXIT_VERIFY"
  fi
  return 0
}

check_env_file() {
  local layer f
  for layer in "${LAYERS[@]}"; do
    f="${LAYER_ENV[$layer]}"
    if [[ ! -f "$f" ]]; then
      err "env 파일이 없다: ${f}"
      if [[ -f "${f}.example" ]]; then
        hint "cp ${f}.example ${f} 후 비밀번호를 직접 채운다 (자동 복사하지 않는다)"
        hint "KAFKA_CLUSTER_ID 는 --cdc 로 CDC 를 켤 때만 필요하다"
        hint "  생성: python3 -c \"import base64,uuid; print(base64.urlsafe_b64encode(uuid.uuid4().bytes).decode().rstrip('='))\""
        hint "chmod 600 ${f}"
      fi
      return "$EXIT_USAGE"
    fi
    # .env 는 env/ 의 실제 파일을 가리키는 심볼릭 링크다. 링크 자체는 언제나 777 이므로
    # 실제 파일(-L 로 따라간 대상)의 권한을 본다.
    local target mode
    target=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
    mode=$(stat -Lc '%a' "$f" 2>/dev/null || printf '%s' "")
    if [[ -n "$mode" && "$mode" != "600" ]]; then
      say "참고: ${target} 권한이 ${mode} 이다. 체크리스트는 600 을 권한다 (chmod 600 ${target})"
    fi
  done
  return 0
}

# db/init/90-users.sh + deploy/data/cdc/register_connector.py 기준
#
# CDC 변수(KAFKA_CLUSTER_ID·CDC_SERVER_ID)는 --cdc 일 때만 필수다. kafka·kafka-connect·cdc-init 이
# compose profile "cdc" 라 기본 up 에서는 아예 만들어지지 않기 때문이다.
# CDC_DB_USER·CDC_DB_PASSWORD 는 예외 — profile 과 무관하게 db 서비스가 받아 가고
# db/init/90-users.sh 가 : "${CDC_DB_USER:?}" 로 검사하므로, CDC 가 꺼져 있어도 **db 볼륨을 새로
# 만들 때는** 값이 있어야 한다. 그래서 CDC off 에서는 실패가 아니라 경고로 남긴다.
# 서비스가 어느 주소에 열려 있는지. compose 가 BIND_ADDR 로 바인드하므로
# 127.0.0.1 이 아니면 localhost 로는 닿지 않는다(검사가 헛되이 실패한다).
probe_host() {
  local v; v=$(env_get BIND_ADDR)
  case "${v:-127.0.0.1}" in
    ""|0.0.0.0|127.0.0.1|localhost) printf 'localhost' ;;
    *) printf '%s' "$v" ;;
  esac
}

check_required_vars() {
  local failed=0 v

  if (( CDC )); then
    # KAFKA_CLUSTER_ID: 비어 있으면 kafka 가 볼륨을 포맷하지 못하고 종료한다.
    # (compose 의 :? 는 profile 이전 단계라 CDC 를 끈 사람까지 막아서 쓰지 않는다 — compose.yaml 주석)
    v=$(env_get KAFKA_CLUSTER_ID)
    if [[ -z "$v" ]]; then
      if env_defined KAFKA_CLUSTER_ID; then
        err "KAFKA_CLUSTER_ID 가 비어 있다 (빈 값도 실패다) — --cdc 로 kafka 를 켜려면 필요하다"
      else
        err "KAFKA_CLUSTER_ID 가 없다 — --cdc 로 kafka 를 켜려면 필요하다"
      fi
      hint "증상: kafka 컨테이너가 cluster.id 없이 기동하지 못하고 재시작을 반복한다"
      hint "생성: python3 -c \"import base64,uuid; print(base64.urlsafe_b64encode(uuid.uuid4().bytes).decode().rstrip('='))\""
      hint "kafka-data 볼륨에 기록되므로 볼륨을 만든 뒤에는 바꾸지 않는다"
      failed=1
    fi
  fi

  # CDC_DB_USER / CDC_DB_PASSWORD: db/init/90-users.sh 가 : "${CDC_DB_USER:?}" 로 검사하고,
  # register_connector.py 는 값이 없으면 exit 2 로 멈춘다
  for v in CDC_DB_USER CDC_DB_PASSWORD; do
    if [[ -z "$(env_get "$v")" ]]; then
      if (( CDC )); then
        err "${v} 가 없거나 비어 있다"
        hint "새 db 볼륨 초기화 때 db/init/90-users.sh 가 'missing ${v}' 로 실패하고, cdc-init 은 exit 2 가 된다"
        failed=1
      else
        say "참고: ${v} 가 없거나 비어 있다. CDC 는 꺼져 있지만 db 볼륨을 **새로 만들 때**"
        say "      db/init/90-users.sh 가 'missing ${v}' 로 실패한다 (기존 볼륨은 영향 없음)."
      fi
    fi
  done

  if (( CDC )); then
    # CDC_SERVER_ID: 있으면 양의 정수 (register_connector.py VALIDATORS).
    # 없으면 compose 기본값 184055 가 쓰여 멈추지는 않는다.
    v=$(env_get CDC_SERVER_ID)
    if [[ -n "$v" ]]; then
      if [[ ! "$v" =~ ^[0-9]+$ ]] || [[ "$v" -le 0 ]]; then
        err "CDC_SERVER_ID 는 양의 정수여야 한다 (받은 값: ${v}) — cdc-init 이 exit 2 로 멈춘다"
        failed=1
      elif [[ "$v" == "1" ]]; then
        err "CDC_SERVER_ID 가 db 의 server_id(1, db/conf.d/50-binlog.cnf) 와 같다. 달라야 한다 (기본 184055)"
        failed=1
      fi
    else
      say "참고: CDC_SERVER_ID 가 없다. compose 기본값 184055 가 쓰인다."
    fi

    if env_defined CDC_SUFFIX; then
      say "참고: CDC_SUFFIX 는 폐기된 변수다 (커넥터 이름·토픽은 고정값). cdc-init 이 경고만 남기고 무시한다."
    fi
  fi

  # MIG_SECRET_KEY: compose 의 :? 구문이라 없으면 compose 명령 자체가 멈춘다.
  # 값은 base64 32바이트여야 한다 (mig_mq_server/core/config.py decode_secret_key).
  if mig_in_compose; then
    v=$(env_get MIG_SECRET_KEY)
    if [[ -z "$v" ]]; then
      if env_defined MIG_SECRET_KEY; then
        err "MIG_SECRET_KEY 가 비어 있다 (빈 값도 실패다)"
      else
        err "MIG_SECRET_KEY 가 없다"
      fi
      hint "증상: docker compose 가 'required variable MIG_SECRET_KEY is missing a value' 로 멈춘다"
      hint "생성: python3 -c \"import base64,os; print(base64.b64encode(os.urandom(32)).decode())\""
      hint "지금 스키마에는 이 키로 암호화하는 컬럼이 없지만(env.example) 배포 계약의 일부다"
      failed=1
    elif ! printf '%s' "$v" | python3 -c '
import base64, sys
raw = sys.stdin.read().strip()
try:
    if len(base64.b64decode(raw, validate=True)) != 32:
        raise ValueError
except Exception:
    raise SystemExit(1)
' 2>/dev/null; then
      err "MIG_SECRET_KEY 가 base64 32바이트가 아니다 — mig-mq 서비스가 종료코드 2 로 멈춘다"
      hint "생성: python3 -c \"import base64,os; print(base64.b64encode(os.urandom(32)).decode())\""
      failed=1
    fi
  fi

  if (( failed )); then return "$EXIT_USAGE"; fi
  return 0
}

# MQ 서버 서비스가 compose 에 들어 있는지 (dev 계층 기준). 아직 없으면 관련 점검을 건너뛴다.
mig_in_compose() {
  (( PROD )) && return 1
  [[ -f "${LAYER_FILE[dev]:-}" ]] || return 1
  grep -qE '^[[:space:]]{2}mig-mq-migrate:' "${LAYER_FILE[dev]}"
}

# (runner 토큰 파일 점검은 삭제했다 — runner·provisioner 가 없어져 compose secrets 도 없다.
#  남은 비밀은 MIG_SECRET_KEY 하나이고 check_required_vars 가 검사한다.)

check_config_quiet() {
  local layer out rc
  for layer in "${LAYERS[@]}"; do
    rc=0
    out=$(dc "$layer" config --quiet 2>&1) || rc=$?
    if (( rc )); then
      err "docker compose config 실패 (${LAYER_FILE[$layer]})"
      printf '%s\n' "$out" | sed -n 's/^/       /p' | head -n 20
      return "$EXIT_USAGE"
    fi
  done
  return 0
}

env_file_list() {
  local layer out=""
  for layer in "${LAYERS[@]}"; do out+="${out:+, }${LAYER_ENV[$layer]}"; done
  printf '%s' "$out"
}

precheck() {
  local rc
  say "== 사전 점검 =="
  rc=0; check_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  ok "docker / docker compose / 데몬 접근"
  rc=0; check_env_file || rc=$?
  if (( rc )); then return "$rc"; fi
  ok "env 파일: $(env_file_list)"
  rc=0; check_required_vars || rc=$?
  if (( rc )); then return "$rc"; fi
  if (( CDC )); then
    ok "필수 변수 (KAFKA_CLUSTER_ID, CDC_DB_USER, CDC_DB_PASSWORD, CDC_SERVER_ID)"
  else
    ok "필수 변수 (CDC 프로파일이 꺼져 있어 KAFKA_CLUSTER_ID·CDC_SERVER_ID 는 검사하지 않는다)"
  fi
  if mig_in_compose; then
    ok "MQ 서버 비밀 (MIG_SECRET_KEY: base64 32바이트)"
  fi
  rc=0; check_config_quiet || rc=$?
  if (( rc )); then return "$rc"; fi
  ok "docker compose config"
  say "(포트 충돌 점검은 하지 않는다 — 환경마다 다르다)"
  say ""
  return 0
}

# 기동 전 최소 점검 (verify / status / logs / down 공용)
light_precheck() {
  local rc
  rc=0; check_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  rc=0; check_env_file || rc=$?
  if (( rc )); then return "$rc"; fi
  return 0
}

# --- 대기 ----------------------------------------------------------------
wait_ready() {
  local deadline=$((SECONDS + TIMEOUT)) last_report=0
  local s pending state health code
  say "== 준비 대기 (최대 ${TIMEOUT}초) =="
  while :; do
    if ! refresh_ps; then
      bad "docker compose ps 를 읽을 수 없다"
      return 1
    fi
    pending=""
    for s in "${SERVICES_ALL[@]}"; do
      state="${PS_STATE[$s]:-}"
      health="${PS_HEALTH[$s]:-}"
      code="${PS_EXIT[$s]:-}"
      if is_oneshot "$s"; then
        if [[ "$state" == "exited" ]]; then
          if [[ "$code" != "0" ]]; then
            bad "${s} 가 Exited (${code}) 로 끝났다 (정상은 Exited (0))"
            say "--- docker compose logs ${s} (마지막 20줄) ---"
            dc "${SERVICE_LAYER[$s]}" logs --tail=20 "$s" 2>&1 | sed -n 's/^/    /p' || true
            say "---"
            hint "다시 시도: docker compose run --rm ${s}  (PUT 방식이라 반복 실행해도 안전)"
            hint "exit 2 = 환경 변수 누락·형식 오류 / exit 1 = 등록 실패·FAILED·시간 초과"
            return 1
          fi
          continue
        fi
        pending+=" ${s}(${state:-없음})"
        continue
      fi
      if [[ "${SERVICE_HEALTH[$s]}" == "1" ]]; then
        if [[ "$state" == "running" && "$health" == "healthy" ]]; then continue; fi
        if [[ "$state" == "exited" ]]; then
          bad "${s} 가 종료됐다 (${PS_STATUS[$s]:-})"
          hint "docker compose logs ${s}"
          return 1
        fi
        pending+=" ${s}(${state:-없음}${health:+/$health})"
        continue
      fi
      if [[ "$state" == "running" ]]; then continue; fi
      if [[ "$state" == "exited" ]]; then
        bad "${s} 가 종료됐다 (${PS_STATUS[$s]:-})"
        hint "docker compose logs ${s}"
        return 1
      fi
      pending+=" ${s}(${state:-없음})"
    done

    if [[ -z "$pending" ]]; then
      ok "모든 서비스 준비 완료"
      say ""
      return 0
    fi
    if (( SECONDS >= deadline )); then
      bad "${TIMEOUT}초 안에 준비되지 않았다:${pending}"
      hint "docker compose ps -a 로 상태를, docker compose logs <서비스> 로 원인을 본다"
      hint "--cdc 로 켠 kafka-connect 는 healthcheck start_period 가 60초라 healthy 까지 시간이 걸린다 (--timeout 으로 늘린다)"
      return 1
    fi
    if (( SECONDS - last_report >= 10 )); then
      say "  대기 중:${pending}"
      last_report=$SECONDS
    fi
    sleep 1
  done
}

# --- 검증 항목 ------------------------------------------------------------
db_sql() {  # $1 = SQL. stdout = 결과(경고 줄 제거), 반환값 = mariadb 종료 코드
  local sql="$1" out rc=0 pw
  pw=$(env_get DB_ROOT_PASSWORD)
  out=$(dc "${SERVICE_LAYER[db]}" exec -T db mariadb -uroot -p"$pw" -N -B -e "$sql" 2>&1) || rc=$?
  printf '%s\n' "$out" | grep -v 'Using a password on the command line' || true
  return "$rc"
}

verify_services() {
  local s bad_list="" oneshot_list="" n_run=0
  if ! refresh_ps; then
    bad "서비스 상태: docker compose ps 실패"
    return 0
  fi
  for s in "${SERVICES_ALL[@]}"; do
    local state="${PS_STATE[$s]:-없음}" health="${PS_HEALTH[$s]:-}" code="${PS_EXIT[$s]:-}"
    if is_oneshot "$s"; then
      if [[ "$state" == "exited" && "$code" == "0" ]]; then
        oneshot_list+=" ${s}=Exited(0)"
      else
        bad_list+=" ${s}=${state}${code:+(${code})}"
      fi
      continue
    fi
    if [[ "$state" == "running" ]]; then
      if [[ "${SERVICE_HEALTH[$s]}" == "1" && "$health" != "healthy" ]]; then
        bad_list+=" ${s}=running/${health:-health없음}"
      else
        n_run=$((n_run + 1))
      fi
    else
      bad_list+=" ${s}=${state}"
    fi
  done
  if [[ -n "$bad_list" ]]; then
    bad "서비스 상태:${bad_list}"
    hint "docker compose ps -a --format 'table {{.Service}}\\t{{.Status}}'"
    hint "docker compose logs <서비스>"
  else
    ok "서비스 상태: running ${n_run}개${oneshot_list:+, 일회성${oneshot_list}}"
  fi
}

verify_api_health() {
  if ! has_service api; then
    skip "api /health: compose 에 api 서비스가 없다"
    return 0
  fi
  local port body
  port=$(env_get API_PORT); port="${port:-3000}"
  body=$(curl -s --max-time 10 "http://$(probe_host):${port}/health" 2>/dev/null) || body=""
  if [[ "$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    print((json.loads(sys.stdin.read() or "{}") or {}).get("status", ""))
except Exception:
    print("")
')" == "ok" ]]; then
    ok "api /health ($(probe_host):${port}) → {\"status\":\"ok\"}"
  else
    bad "api /health ($(probe_host):${port}) 응답이 {\"status\":\"ok\"} 가 아니다: ${body:-(빈 응답)}"
    hint "docker compose logs api  (health 는 DB 접속까지 확인한다)"
  fi
}

verify_ping_roundtrip() {
  if ! has_service api || ! has_service mq; then
    skip "ping 왕복: api 또는 mq 서비스가 compose 에 없다"
    return 0
  fi
  local port id body logs deadline
  port=$(env_get API_PORT); port="${port:-3000}"
  body=$(curl -s --max-time 10 -X POST "http://$(probe_host):${port}/ping" 2>/dev/null) || body=""
  id=$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    print((json.loads(sys.stdin.read() or "{}") or {}).get("id", ""))
except Exception:
    print("")
')
  if [[ -z "$id" ]]; then
    bad "ping 왕복: POST /ping 이 id 를 주지 않았다: ${body:-(빈 응답)}"
    hint "docker compose logs api"
    return 0
  fi
  deadline=$((SECONDS + PING_WAIT))
  while :; do
    logs=$(dc "${SERVICE_LAYER[mq]}" logs --tail=200 mq 2>&1) || logs=""
    if grep -qF "[mq] received ${id}" <<< "$logs"; then
      ok "ping 왕복: api → RabbitMQ → mq ([mq] received ${id})"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      bad "ping 왕복: ${PING_WAIT}초 안에 mq 로그에 '[mq] received ${id}' 가 없다"
      hint "docker compose logs mq"
      hint "api 와 mq 의 QUEUE_NAME 이 같은지 확인한다 (.env 의 QUEUE_NAME, 기본 ping)"
      return 0
    fi
    sleep 1
  done
}

verify_db_schema() {
  if ! has_service db; then
    skip "DB 스키마: compose 에 db 서비스가 없다 (앱 계층만 대상)"
    return 0
  fi
  local api_db mq_db out api_tables mq_tables api_exists mq_exists
  api_db=$(env_get API_DB_NAME); api_db="${api_db:-cloud_dr_manager}"
  mq_db=$(env_get MQ_DB_NAME);   mq_db="${mq_db:-mig_manager}"
  if ! out=$(db_sql "SELECT
      (SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${api_db}'),
      (SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${mq_db}'),
      (SELECT COUNT(*) FROM information_schema.tables  WHERE table_schema='${api_db}'),
      (SELECT COUNT(*) FROM information_schema.tables  WHERE table_schema='${mq_db}');"); then
    bad "DB 스키마: root 로 db 에 접속하지 못했다"
    hint "docker compose logs db / .env 의 DB_ROOT_PASSWORD 확인"
    printf '%s\n' "$out" | sed -n 's/^/         /p' | head -n 5
    return 0
  fi
  IFS=$'\t' read -r api_exists mq_exists api_tables mq_tables \
    <<< "$(printf '%s' "$out" | grep -E '^[0-9]' | head -n 1)" || true
  if [[ "${api_exists:-0}" != "1" || "${mq_exists:-0}" != "1" ]]; then
    bad "DB 스키마: ${api_db}=$([[ ${api_exists:-0} == 1 ]] && echo 있음 || echo 없음), ${mq_db}=$([[ ${mq_exists:-0} == 1 ]] && echo 있음 || echo 없음)"
    hint "db/init 은 볼륨 최초 생성 시에만 실행된다. 개발이면 scripts/stack.sh down --volumes 후 up"
    return 0
  fi
  # 개수를 고정값과 비교하지 않는다 — 표가 하나 늘 때마다 이 검사가 깨지고,
  # 정작 "있어야 할 것이 있나" 는 보지 못한다. 출처별 대표 표의 존재를 확인한다.
  #   10-api-server-schema.sql (운영 mysqldump)  → server_basic
  #   15-prov-schema.sql (프로비저닝)            → cloud_auth_openstack 등 4개
  #   db/migrations/*.sql (rest-api)             → migration 등 7개
  # migrations 쪽은 db/init 이 담지 않으므로 볼륨을 새로 만들면 없다
  # (scripts/first_run.sh 의 migrate 단계가 넣는다).
  local want=(server_basic
              cloud_auth_openstack cloud_inventory_openstack vm_prov_run vm_prov_resource
              migration migration_target api_token report_dedup
              vm_identity vm_identity_event vm_server)
  local in_list="" tbl found missing=""
  for tbl in "${want[@]}"; do in_list+="${in_list:+,}'${tbl}'"; done
  if ! out=$(db_sql "SELECT table_name FROM information_schema.tables
      WHERE table_schema='${api_db}' AND table_name IN (${in_list});"); then
    bad "DB: ${api_db} 표 목록을 읽지 못했다"
  else
    found=$(printf '%s\n' "$out" | grep -E '^[a-z_]+$' || true)
    for tbl in "${want[@]}"; do
      printf '%s\n' "$found" | grep -qx -- "$tbl" || missing+=" ${tbl}"
    done
    if [[ -z "$missing" ]]; then
      ok "DB: ${api_db} 표 ${api_tables:-?}개 — 필요한 ${#want[@]}개 전부 있다"
    else
      bad "DB: ${api_db} 에 없는 표:${missing}"
      case "$missing" in
        *server_basic*)
          hint "db/init/10-api-server-schema.sql 이 적용됐는지: docker compose logs db" ;;
      esac
      case "$missing" in
        *cloud_auth_openstack*|*vm_prov_*)
          hint "db/init/15-prov-schema.sql 이 적용됐는지 확인한다(볼륨 최초 생성 시에만 실행된다)" ;;
      esac
      case "$missing" in
        *migration*|*api_token*|*report_dedup*|*vm_identity*|*vm_server*)
          hint "rest-api 표는 db/init 에 없다 — scripts/first_run.sh --only migrate 로 넣는다" ;;
      esac
    fi
  fi
  if [[ "${mq_tables:-0}" != "0" ]]; then
    ok "DB: ${mq_db} 테이블 ${mq_tables}개 (v2 migrate 적용됨)"
  elif mig_in_compose; then
    bad "DB: ${mq_db} 테이블이 0개다 — mig-mq-migrate 가 적용되지 않았다"
    hint "docker compose logs mig-mq-migrate / docker compose run --rm mig-mq-migrate --status"
    hint "옛 테이블(job_info 등)이 남아 있는 볼륨에서는 마이그레이션이 거부된다"
  else
    ok "DB: ${mq_db} 테이블 0개 — migrate 전이라 정상 (python -m mig_mq_server.migrations.migrate 가 만든다)"
  fi
}

verify_db_account() {
  if ! has_service db; then
    skip "DB 계정: compose 에 db 서비스가 없다"
    return 0
  fi
  local user pass api_db grants rc=0
  user=$(env_get DB_USER); pass=$(env_get DB_PASSWORD)
  api_db=$(env_get API_DB_NAME); api_db="${api_db:-cloud_dr_manager}"
  if [[ -z "$user" ]]; then
    skip "DB 계정: DB_USER 가 env 파일에 없다"
    return 0
  fi
  grants=$(db_sql "SHOW GRANTS FOR '${user}'@'%';") || rc=$?
  if (( rc )) || [[ -z "$grants" ]]; then
    bad "DB 계정: '${user}'@'%' 의 권한을 읽지 못했다 (계정이 없을 수 있다)"
    hint "계정은 db 볼륨 최초 생성 시 db/init/90-users.sh 가 만든다"
    return 0
  fi
  local mq_db; mq_db=$(env_get MQ_DB_NAME); mq_db="${mq_db:-mig_manager}"
  if grep -q "${api_db}" <<< "$grants" && grep -q "${mq_db}" <<< "$grants"; then
    rc=0
    dc "${SERVICE_LAYER[db]}" exec -T db mariadb -u"$user" -p"$pass" "$api_db" -N -B -e "SELECT 1;" >/dev/null 2>&1 || rc=$?
    if (( rc )); then
      bad "DB 계정: '${user}' 로 ${api_db} 접속 실패 (.env 의 DB_PASSWORD 와 DB 안의 비밀번호가 다르다)"
      hint "DB 비밀번호 변경 — ALTER USER '${user}'@'%' IDENTIFIED BY ... 후 .env 도 같은 값으로"
    else
      ok "DB 계정: '${user}'@'%' 가 ${api_db}·${mq_db} 권한 보유, .env 값으로 접속됨"
    fi
  else
    bad "DB 계정: '${user}'@'%' 권한에 ${api_db} 또는 ${mq_db} 가 없다"
    hint "db/init/90-users.sh 는 볼륨 최초 생성 시에만 돈다"
  fi
}

verify_cdc_connector() {
  if ! has_service kafka-connect; then
    skip "CDC 커넥터: compose 에 kafka-connect 서비스가 없다"
    return 0
  fi
  local port body summary
  port=$(env_get CONNECT_PORT); port="${port:-48083}"
  body=$(curl -s --max-time 10 "http://localhost:${port}/connectors/${CDC_CONNECTOR}/status" 2>/dev/null) || body=""
  summary=$(printf '%s' "$body" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    print("EMPTY\t응답 없음"); raise SystemExit
try:
    st = json.loads(raw)
except ValueError:
    print("EMPTY\t" + raw[:200]); raise SystemExit
if not isinstance(st, dict) or "connector" not in st:
    print("EMPTY\t" + raw[:200]); raise SystemExit
c = (st.get("connector") or {}).get("state", "?")
tasks = [t.get("state", "?") for t in (st.get("tasks") or [])]
good = c == "RUNNING" and tasks and all(t == "RUNNING" for t in tasks)
print(("OK" if good else "BAD") + "\tconnector=%s tasks=%s" % (c, ",".join(tasks) or "없음"))
')
  local verdict detail
  IFS=$'\t' read -r verdict detail <<< "$summary" || true
  case "$verdict" in
    OK)  ok "CDC 커넥터 ${CDC_CONNECTOR}: ${detail}" ;;
    BAD) bad "CDC 커넥터 ${CDC_CONNECTOR}: ${detail}"
         hint "docker compose logs cdc-init / docker compose logs --tail 200 kafka-connect"
         hint "재등록: docker compose run --rm cdc-init (PUT 방식이라 반복 실행해도 안전)" ;;
    *)   bad "CDC 커넥터 ${CDC_CONNECTOR}: localhost:${port} 응답 없음 (${detail})"
         hint "kafka-connect 상태 확인 후 curl -s localhost:${port}/connectors" ;;
  esac
}

verify_connector_json_doc() {
  if ! has_service cdc-init; then
    skip "커넥터 JSON ↔ 설계 문서 대조: CDC 프로파일이 꺼져 있다 (--cdc 로 켠다)"
    return 0
  fi
  local script="${ROOT}/deploy/data/cdc/register_connector.py"
  local doc="${ROOT}/docs/mq/docs/new_agent/CDC_OUTBOX.md"
  # **둘의 부재를 다르게 다룬다.** 스크립트는 저장소에 있는 파일이라, 없으면 누가 지운
  # 것이므로 실패로 적는다. 전에는 `skip` 이었는데 그러면 사라지는 순간 **동기화 점검
  # 자체가 조용히 죽는다** — 점검이 없어진 것과 점검이 통과한 것이 화면에서 똑같이
  # 보인다(2026-10-06 에 이 저장소에서 같은 모양을 열 번 셌다).
  #
  # 설계 문서는 다르다. **저장소에 함께 담기지 않으므로** 받아서 쓰는 쪽에는 처음부터
  # 없다. 그 경우까지 실패로 적으면 「고칠 수 없는 실패」가 되어 나머지 점검을 가린다.
  # 그래서 문서가 없으면 **무엇이 빠져서 못 했는지 말하고 건너뛴다** — 조용히 통과한
  # 것처럼 보이지 않는 것이 요점이다.
  if [[ ! -f "$script" ]]; then
    bad "커넥터 JSON ↔ 설계 문서 대조: ${script##"${ROOT}/"} 가 없다"
    hint "CDC 프로파일이 켜져 있으면 이 파일이 있어야 한다 — 지웠으면 되살리고, CDC 를 쓰지 않으려면 profile 을 끈다"
    return 0
  fi
  if [[ ! -f "$doc" ]]; then
    skip "커넥터 JSON ↔ 설계 문서 대조: 설계 문서가 없어 대조를 못 했다 (${doc##"${ROOT}/"})"
    hint "이 문서는 저장소에 담기지 않는다 — 대조가 필요하면 그 문서를 같은 경로에 두고 다시 돌린다"
    return 0
  fi
  local out rc=0
  out=$(python3 "$script" --check-doc "$doc" 2>&1) || rc=$?
  if (( rc == 0 )); then
    ok "커넥터 JSON 이 CDC_OUTBOX.md §4.2 블록과 같다"
  else
    bad "커넥터 JSON 이 CDC_OUTBOX.md §4.2 블록과 다르다 (exit ${rc})"
    printf '%s\n' "$out" | sed -n 's/^/         /p' | head -n 5
    hint "'커넥터 JSON 동기화' 절차로 다시 복사한다"
  fi
}

# binlog 와 CDC 계정은 db 쪽 설정이라 CDC 프로파일이 꺼져 있어도 그대로 남는다(일부러 둔다).
# CDC 를 켜는 날 db 볼륨을 다시 만들지 않아도 되도록 여기서 계속 점검한다.
verify_binlog() {
  if ! has_service db; then
    skip "binlog 설정: compose 에 db 서비스가 없다"
    return 0
  fi
  local out rc=0
  out=$(db_sql "SHOW VARIABLES WHERE Variable_name IN
    ('log_bin','binlog_format','binlog_row_image','binlog_expire_logs_seconds','server_id');") || rc=$?
  if (( rc )) || [[ -z "$out" ]]; then
    bad "binlog 설정: db 에서 변수를 읽지 못했다"
    return 0
  fi
  local problems="" v
  check_var() {  # 이름 기대값
    local name="$1" want="$2" got
    got=$(awk -F'\t' -v n="$name" '$1==n {print $2}' <<< "$out" | head -n 1)
    if [[ "$got" != "$want" ]]; then problems+=" ${name}=${got:-없음}(기대 ${want})"; fi
  }
  check_var log_bin ON
  check_var binlog_format ROW
  check_var binlog_row_image FULL
  if [[ -n "$problems" ]]; then
    bad "binlog 설정:${problems}"
    hint "db/conf.d/50-binlog.cnf 가 적용됐는지 확인 (world-writable 이면 mariadb 가 무시한다. 644 로)"
  else
    v=$(awk -F'\t' '$1=="binlog_expire_logs_seconds" {print $2}' <<< "$out" | head -n 1)
    local sid; sid=$(awk -F'\t' '$1=="server_id" {print $2}' <<< "$out" | head -n 1)
    ok "binlog: log_bin=ON, binlog_format=ROW, binlog_row_image=FULL (expire=${v:-?}s, server_id=${sid:-?})"
    if [[ "${v:-}" != "864000" ]]; then
      hint "참고: binlog_expire_logs_seconds 기대값은 864000(10일)이다 (outbox 보존 7일 이상)"
    fi
    local csid; csid=$(env_get CDC_SERVER_ID); csid="${csid:-184055}"
    if [[ -n "${sid:-}" && "$sid" == "$csid" ]]; then
      hint "경고: db server_id(${sid}) 와 CDC_SERVER_ID(${csid}) 가 같다. binlog 연결이 서로 끊긴다"
    fi
  fi
}

verify_cdc_account() {
  if ! has_service db; then
    skip "CDC 계정 권한: compose 에 db 서비스가 없다"
    return 0
  fi
  local user grants rc=0 missing=""
  user=$(env_get CDC_DB_USER); user="${user:-mig_cdc}"
  grants=$(db_sql "SHOW GRANTS FOR '${user}'@'%';") || rc=$?
  if (( rc )) || [[ -z "$grants" ]]; then
    bad "CDC 계정 권한: '${user}'@'%' 를 찾지 못했다"
    hint "'기존 볼륨에 계정 추가' 의 root SQL 로 만든 뒤 docker compose run --rm cdc-init"
    return 0
  fi
  # MariaDB 10.5+ 는 권한 이름을 바꿔서 보여 준다: REPLICATION CLIENT → BINLOG MONITOR,
  # SHOW SLAVE STATUS 쪽은 REPLICA/SLAVE MONITOR. GRANT 문은 옛 이름도 받으므로
  # db/init/90-users.sh 는 그대로 두고, 여기서 같은 뜻의 이름을 함께 인정한다.
  local priv
  for priv in SELECT RELOAD "SHOW DATABASES" "REPLICATION SLAVE" "REPLICATION CLIENT"; do
    local alt=""
    case "$priv" in
      "REPLICATION CLIENT") alt="BINLOG MONITOR" ;;
      "REPLICATION SLAVE")  alt="REPLICA MONITOR|SLAVE MONITOR" ;;
    esac
    if [[ -n "$alt" ]]; then
      grep -qE "${priv}|${alt}" <<< "$grants" || missing+=" ${priv}"
    else
      grep -q "$priv" <<< "$grants" || missing+=" ${priv}"
    fi
  done
  if [[ -n "$missing" ]]; then
    bad "CDC 계정 권한 부족:${missing}"
    hint "기대값: SELECT, RELOAD, SHOW DATABASES, REPLICATION SLAVE, REPLICATION CLIENT ON *.* (db/init/90-users.sh)"
  else
    ok "CDC 계정 '${user}'@'%' 권한 (SELECT, RELOAD, SHOW DATABASES, REPLICATION SLAVE, REPLICATION CLIENT)"
  fi
}

verify_mq_db_log() {
  if ! has_service mq; then
    skip "mq DB 접속 로그: compose 에 mq 서비스가 없다"
    return 0
  fi
  local logs
  logs=$(dc "${SERVICE_LAYER[mq]}" logs --tail=200 mq 2>&1) || logs=""
  if grep -q 'db reachable' <<< "$logs"; then
    ok "mq DB 접속 ([mq] db reachable)"
  else
    skip "mq DB 접속 로그: 최근 200줄에 'db reachable' 이 없다 (기동 로그가 밀렸을 수 있다)"
    hint "docker compose logs mq | grep 'db reachable'"
  fi
}

# MQ 서버 서비스. compose 에 있는 것만 검사한다.
verify_mig_services() {
  local present=() s
  for s in "${MIG_SERVICES[@]}"; do
    if has_service "$s"; then present+=("$s"); fi
  done
  if [[ ${#present[@]} -eq 0 ]]; then
    skip "MQ 서버 서비스(${MIG_SERVICES[*]}): compose 에 없음 — 추가되면 이 스크립트가 자동으로 검사"
    return 0
  fi
  for s in "${present[@]}"; do
    local state="${PS_STATE[$s]:-없음}" code="${PS_EXIT[$s]:-}"
    if is_oneshot "$s"; then
      if [[ "$state" == "exited" && "$code" == "0" ]]; then
        ok "MQ ${s}: Exited (0)"
      else
        bad "MQ ${s}: ${state}${code:+ (${code})} — 기대값 Exited (0)"
        hint "docker compose logs ${s}"
      fi
      continue
    fi
    if [[ "$state" != "running" ]]; then
      bad "MQ ${s}: ${state}"
      hint "docker compose logs ${s}"
      continue
    fi
    if [[ "$s" == "mig-mq-api" ]]; then
      local port body summary verdict detail
      port=$(env_get MIG_API_PORT); port="${port:-8000}"
      body=$(curl -s --max-time 10 "http://$(probe_host):${port}/health" 2>/dev/null) || body=""
      # /health 는 {version, build, src_sha256} 을 돌려준다. src_sha256 은 배포된 컨테이너에서
      # 소스를 역추적하는 유일한 수단이라 unknown 이면 안 된다 (build_image.sh).
      summary=$(printf '%s' "$body" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    print("EMPTY\t응답 없음"); raise SystemExit
try:
    h = json.loads(raw)
except ValueError:
    print("EMPTY\t" + raw[:160]); raise SystemExit
if not isinstance(h, dict):
    print("EMPTY\t" + raw[:160]); raise SystemExit
miss = [k for k in ("version", "build", "src_sha256") if h.get(k) in (None, "")]
sha = str(h.get("src_sha256", ""))
detail = "version=%s build=%s src_sha256=%s" % (h.get("version"), h.get("build"), sha[:12])
if miss:
    print("BAD\t응답에 %s 가 없다: %s" % (",".join(miss), raw[:160]))
elif sha == "unknown" or h.get("version") == "unknown":
    print("BAD\t" + detail + " — 매니페스트 없이 빌드된 이미지다(build_image.sh --no-manifest)")
else:
    print("OK\t" + detail)
')
      IFS=$'\t' read -r verdict detail <<< "$summary" || true
      case "$verdict" in
        OK)  ok "MQ ${s}: running, /health ($(probe_host):${port}) ${detail}" ;;
        BAD) bad "MQ ${s}: /health ($(probe_host):${port}) ${detail}"
             hint "docker compose logs ${s}" ;;
        *)   bad "MQ ${s}: running 이지만 $(probe_host):${port}/health 응답이 없다 (${detail})"
             hint "docker compose logs ${s}"
             hint "BIND_ADDR 이 127.0.0.1 이 아니면 그 주소로 확인한다" ;;
      esac
      continue
    fi
    ok "MQ ${s}: running"
  done
}

# rest-api 전용 리스너(54000)가 호스트로 새지 않는지.
# 공개 포트(mig-mq-api)에는 /api/ 자체가 없으므로 404 여야 한다.
verify_mig_rest_api_isolation() {
  if ! has_service mig-mq-rest-api; then
    skip "rest-api 리스너 격리: compose 에 mig-mq-rest-api 서비스가 없다"
    return 0
  fi
  local port code problems=""
  if curl -s -m 3 -o /dev/null "http://127.0.0.1:${MIG_INTERNAL_PORT}/health" 2>/dev/null; then
    problems+=" 127.0.0.1:${MIG_INTERNAL_PORT}/health 에 연결됐다(게시되면 안 된다)"
  fi
  if has_service mig-mq-api; then
    port=$(env_get MIG_API_PORT); port="${port:-8000}"
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' \
      "http://$(probe_host):${port}/api/v1/commands" 2>/dev/null) || code=""
    if [[ -n "$code" && "$code" != "000" && "$code" != "404" ]]; then
      problems+=" 공개 포트의 /api/v1/... 이 ${code} 다(기대 404)"
    fi
  fi
  if [[ -n "$problems" ]]; then
    bad "rest-api 리스너 격리:${problems}"
    hint "mig-mq-rest-api 에 ports 를 두지 않는다. MIG_INTERNAL_API_HOST=0.0.0.0 은 compose 네트워크용이다"
  else
    ok "rest-api 리스너 격리: 호스트에서 ${MIG_INTERNAL_PORT} 연결 불가, 공개 포트의 /api/v1/... 은 404"
  fi
}

# (runner 두 개의 claim 루프 검증은 삭제했다 — 2026-09-18 설계 변경으로 runner 가 없다.)

verify_prod_env() {
  (( PROD )) || return 0
  local layer f problems=""
  for layer in "${LAYERS[@]}"; do
    f="${LAYER_ENV[$layer]}"
    if grep -q 'change-me' "$f" 2>/dev/null; then problems+=" ${f}(change-me 남음)"; fi
    # KAFKA_CLUSTER_ID 는 CDC profile 을 켤 때만 필요하다 (compose 의 :? 를 뺐다 — compose.yaml 주석)
    if (( CDC )) && grep -qE '^[[:space:]]*KAFKA_CLUSTER_ID[[:space:]]*=[[:space:]]*$' "$f" 2>/dev/null; then
      problems+=" ${f}(KAFKA_CLUSTER_ID 비어 있음)"
    fi
  done
  if [[ -n "$problems" ]]; then
    bad "운영 .env 점검:${problems}"
    hint "'배포 전 반드시 확인' 목록을 보라"
  elif (( CDC )); then
    ok "운영 .env 점검: change-me 없음, KAFKA_CLUSTER_ID 채워짐"
  else
    ok "운영 .env 점검: change-me 없음 (CDC 가 꺼져 있어 KAFKA_CLUSTER_ID 는 검사하지 않는다)"
  fi
}

do_verify() {
  say "== 검증 =="
  refresh_ps || true
  verify_services
  verify_api_health
  verify_ping_roundtrip
  verify_db_schema
  verify_db_account
  verify_cdc_connector
  verify_connector_json_doc
  verify_binlog
  verify_cdc_account
  verify_mq_db_log
  verify_mig_services
  verify_mig_rest_api_isolation
  verify_prod_env
  say ""
  say "요약: 성공 ${OK_N} / 실패 ${FAIL_N} / 건너뜀 ${SKIP_N}"
  if (( FAIL_N > 0 )); then return "$EXIT_VERIFY"; fi
  return 0
}

# --- 서브커맨드 ----------------------------------------------------------
cmd_up() {
  if (( PROD )); then
    say "--prod 에서는 이 스크립트가 운영 스택을 기동하지 않는다."
    say ""
    prod_procedure
    return "$EXIT_USAGE"
  fi
  local rc=0
  precheck || rc=$?
  if (( rc )); then return "$rc"; fi
  load_services || return "$EXIT_USAGE"

  say "== 기동 =="
  local up_args=(up -d --remove-orphans)
  (( NO_BUILD )) || up_args+=(--build)
  if ! dc dev "${up_args[@]}"; then
    err "docker compose ${up_args[*]} 실패"
    hint "docker compose logs 로 원인을 본다"
    return "$EXIT_VERIFY"
  fi
  say ""
  if ! wait_ready; then
    say ""
    say "요약: 성공 ${OK_N} / 실패 ${FAIL_N} / 건너뜀 ${SKIP_N}"
    return "$EXIT_VERIFY"
  fi
  do_verify
}

cmd_verify() {
  local rc=0
  light_precheck || rc=$?
  if (( rc )); then return "$rc"; fi
  load_services || return "$EXIT_USAGE"
  do_verify
}

cmd_status() {
  local rc=0 layer
  light_precheck || rc=$?
  if (( rc )); then return "$rc"; fi
  for layer in "${LAYERS[@]}"; do
    if [[ ${#LAYERS[@]} -gt 1 ]]; then say "--- ${layer} 계층 (${LAYER_FILE[$layer]}) ---"; fi
    dc "$layer" ps -a --format 'table {{.Service}}\t{{.Status}}' || true
  done
  say ""
  if (( ! CDC )); then
    say "CDC(kafka·kafka-connect·cdc-init)는 compose profile 'cdc' 라 기본 구성에서 빠져 있다."
    local prod_opt=""
    (( PROD )) && prod_opt="--prod "
    say "  켜서 보려면: ./scripts/stack.sh ${prod_opt}--cdc status"
    return 0
  fi
  local port body
  port=$(env_get CONNECT_PORT); port="${port:-48083}"
  body=$(curl -s --max-time 5 "http://localhost:${port}/connectors/${CDC_CONNECTOR}/status" 2>/dev/null) || body=""
  printf '%s' "$body" | CDC_CONNECTOR="$CDC_CONNECTOR" python3 -c '
import json, os, sys
name = os.environ.get("CDC_CONNECTOR", "?")
raw = sys.stdin.read().strip()
if not raw:
    print("커넥터 %s: 상태 응답 없음 (kafka-connect 미기동이거나 CONNECT_PORT 불일치)" % name)
    raise SystemExit
try:
    st = json.loads(raw)
    c = (st.get("connector") or {}).get("state", "?")
    tasks = [t.get("state", "?") for t in (st.get("tasks") or [])]
    print("커넥터 %s: connector=%s tasks=%s" % (name, c, ",".join(tasks) or "없음"))
except Exception:
    print("커넥터 %s: %s" % (name, raw[:160]))
'
}

cmd_logs() {
  local rc=0
  light_precheck || rc=$?
  if (( rc )); then return "$rc"; fi
  local layer="${LAYERS[0]}"
  if [[ ${#LAYERS[@]} -gt 1 ]]; then
    if [[ ${#ARGS[@]} -eq 0 ]]; then
      err "--prod 에서는 계층이 둘이라 서비스 이름이 필요하다 (예: stack.sh --prod logs api)"
      return "$EXIT_USAGE"
    fi
    load_services || return "$EXIT_USAGE"
    local s found=""
    for s in "${ARGS[@]}"; do
      if ! has_service "$s"; then
        err "compose 에 없는 서비스: ${s}"
        return "$EXIT_USAGE"
      fi
      if [[ -z "$found" ]]; then
        found="${SERVICE_LAYER[$s]}"
      elif [[ "$found" != "${SERVICE_LAYER[$s]}" ]]; then
        err "서로 다른 계층의 서비스를 한 번에 따라갈 수 없다 (${ARGS[*]})"
        return "$EXIT_USAGE"
      fi
    done
    layer="$found"
  fi
  if [[ ${#ARGS[@]} -gt 0 ]]; then
    dc "$layer" logs -f --tail=100 "${ARGS[@]}"
  else
    dc "$layer" logs -f --tail=100
  fi
}

cmd_down() {
  if (( PROD )); then
    say "--prod 에서는 이 스크립트가 운영 스택을 정지하지 않는다 (볼륨 = 운영 데이터)."
    say "정지가 필요하면 해당 계층 디렉토리에서 직접 실행한다:"
    say "  cd deploy/app  && docker compose down          # 앱 먼저"
    say "  cd deploy/data && docker compose down          # 그 다음 데이터 (볼륨은 남는다)"
    return "$EXIT_USAGE"
  fi
  local rc=0
  light_precheck || rc=$?
  if (( rc )); then return "$rc"; fi

  if (( WITH_VOLUMES )); then
    local proj vols vol
    proj=$(project_name dev)
    vols=$(dc dev config --volumes 2>/dev/null) || vols=""
    say "다음 볼륨이 삭제된다. 되돌릴 수 없다 (DB·RabbitMQ·Kafka 데이터가 모두 사라진다):"
    if [[ -n "$vols" ]]; then
      while IFS= read -r vol; do
        [[ -n "$vol" ]] || continue
        say "  - ${vol}${proj:+  (실제 이름: ${proj}_${vol})}"
      done <<< "$vols"
    else
      say "  - db-data, rabbitmq-data, kafka-data"
    fi
    say "kafka-data 는 CDC 프로파일이 꺼져 있어도 선언은 남아 있어 함께 지워진다."
    say "  지워지면 토픽·커넥터 설정·오프셋이 사라져 CDC 를 다시 켤 때 초기 스냅샷부터 시작한다."
    if (( ASSUME_YES )); then
      say "--yes 가 지정돼 확인 없이 진행한다."
    elif [[ ! -t 0 ]]; then
      err "비대화형 실행에서는 --yes 없이 볼륨을 삭제하지 않는다"
      return "$EXIT_USAGE"
    else
      local answer=""
      printf '계속하려면 yes 를 입력하세요: '
      IFS= read -r answer || answer=""
      if [[ "$answer" != "yes" ]]; then
        say "취소했다 (볼륨을 삭제하지 않았다)."
        return "$EXIT_USAGE"
      fi
    fi
    dc dev down -v --remove-orphans
    ok "정지 완료 (볼륨 삭제)"
  else
    dc dev down --remove-orphans
    ok "정지 완료 (볼륨 유지)"
  fi
  return 0
}

cmd_restart() {
  if (( PROD )); then
    say "--prod 에서는 이 스크립트가 운영 스택을 재기동하지 않는다."
    say ""
    prod_procedure
    return "$EXIT_USAGE"
  fi
  local rc=0
  light_precheck || rc=$?
  if (( rc )); then return "$rc"; fi
  say "== 정지 (볼륨 유지) =="
  dc dev down --remove-orphans || true
  say ""
  OK_N=0; FAIL_N=0; SKIP_N=0
  cmd_up
}

# --- main -----------------------------------------------------------------
main() {
  local rc=0
  parse_args "$@" || rc=$?
  if (( rc )); then return "$rc"; fi

  if [[ "$CMD" == "help" ]]; then
    usage
    return "$EXIT_OK"
  fi

  setup_layers || rc=$?
  if (( rc )); then return "$rc"; fi

  # 사용자가 직접 지정한 --env-file 이 없으면 docker 를 건드리기 전에 바로 알려준다
  if (( ENV_FILE_SET )) && (( ! PROD )) && [[ ! -f "$ENV_FILE" ]]; then
    err "--env-file 로 지정한 파일이 없다: ${ENV_FILE}"
    if [[ -f "${ROOT}/env/root.env.example" ]]; then
      hint "cp ${ROOT}/env/root.env.example ${ENV_FILE} 후 비밀번호를 직접 채운다 (자동 복사하지 않는다)"
      hint "KAFKA_CLUSTER_ID 는 --cdc 로 CDC 를 켤 때만 필요하다"
      hint "chmod 600 ${ENV_FILE}"
    fi
    return "$EXIT_USAGE"
  fi

  case "$CMD" in
    up)      cmd_up ;;
    verify)  cmd_verify ;;
    status)  cmd_status ;;
    logs)    cmd_logs ;;
    down)    cmd_down ;;
    restart) cmd_restart ;;
  esac
}

# 직접 실행할 때만 main 을 돈다. scripts/first_run.sh 가 이 파일을 source 해서 출력 함수
# (ok/bad/skip/hint), 사전 점검(check_docker 등), env 읽기(env_get), compose 래퍼(dc)를
# 그대로 쓴다 — 같은 것을 두 번 구현하지 않기 위해서다.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
