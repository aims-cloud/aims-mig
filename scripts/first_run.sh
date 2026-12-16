#!/usr/bin/env bash
#
# first_run.sh — 첫 기동 자동화 (MQ 서버 v2 첫 기동 준비 + 마무리 검증)
#
# 근거 (옵션·경로·태그를 추측하지 않고 아래에서 직접 확인해 옮겼다)
#   - compose.yaml (서비스 구성·볼륨·secrets·이미지 기본 태그), env/root.env.example
#   - mq/new_agent/mq_server/scripts/ : lib.sh, build_image.sh, setup_secrets.sh,
#     bootstrap_admin.sh, migrate.sh, entrypoint.sh
#
# 출력 형식([OK]/[실패]/[건너뜀])·종료 코드·사전 점검·env 읽기·docker compose 래퍼는
# scripts/stack.sh 를 source 해서 그대로 쓴다. 같은 것을 두 번 구현하지 않는다.
#
# 원칙
#   - 멱등하다. 두 번 실행해도 안전하고, 이미 끝난 단계는 [건너뜀] 이다.
#   - 파괴적인 일은 자동으로 하지 않는다. 볼륨 삭제·기존 비밀 파일 덮어쓰기는 아예 하지
#     않고, .env 수정은 yes 확인 + .env.bak 백업 뒤에만 한다. 비대화형이면 --yes 없이 거부한다.
#
set -euo pipefail

FR_SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# stack.sh 는 직접 실행할 때만 main 을 돈다(파일 끝 가드). 여기서는 함수만 가져다 쓴다.
# shellcheck source=stack.sh
. "${FR_SELF_DIR}/stack.sh"

# stack.sh 가 주는 것: ok/bad/skip/hint/say/err, EXIT_OK/EXIT_VERIFY/EXIT_USAGE,
#   ROOT, ENV_FILE, PROD/TIMEOUT/NO_BUILD/ASSUME_YES, setup_layers/dc/env_get/env_defined,
#   check_docker/check_env_file/check_required_vars/check_config_quiet, load_services,
#   refresh_ps/PS_*, has_service/is_oneshot, db_sql, project_name

# --- 기본값 ---------------------------------------------------------------
DRY_RUN=0
REBUILD=0
ONLY=""
FROM=""
ADMIN_NAME=ops-admin
TIMEOUT=300            # --cdc 로 kafka-connect 를 켜면 healthcheck start_period 가 60초라 넉넉히 둔다

# 단계 이름(=--only/--from 에 쓰는 값)과 한 줄 설명.
FR_STEPS=(env image secrets tfdir dbcheck up migrate bootstrap finish)
fr_step_desc() {
  case "$1" in
    env)       printf '%s' "1. .env 점검" ;;
    image)     printf '%s' "2. mig-mq-server 이미지 빌드 (5-2 ②)" ;;
    secrets)   printf '%s' "3. 비밀 파일 생성 + .env 의 MIG_SECRET_KEY 채우기 (5-2 ③)" ;;
    tfdir)     printf '%s' "4. OpenTofu provider 미러 디렉토리 확인 (5-2 ④)" ;;
    dbcheck)   printf '%s' "5. 기존 db 볼륨의 옛 테이블 점검 (5-2 ⑤)" ;;
    up)        printf '%s' "6. 첫 기동 docker compose up -d (5-2 ⑥ 앞부분)" ;;
    migrate)   printf '%s' "7. db/migrations/*.sql 적용 (init 이 담지 않는 표)" ;;
    bootstrap) printf '%s' "8. 관리자 API 키 발급 (5-2 ⑥ 뒷부분)" ;;
    finish)    printf '%s' "9. scripts/stack.sh verify (5-3)" ;;
  esac
}

# 옛(v1) 테이블 5개 (migrate.py 의 사전 검사 목록)
V1_TABLES=(job_detail job_info module_info server_basic server_module_info)

# 첫 기동에서 기다릴 서비스.
# kafka·kafka-connect·cdc-init 은 compose profile "cdc" 라 --cdc 없이는 compose 에 없고,
# 아래 대기 루프가 has_service 로 걸러 자동으로 건너뛴다 (목록에서 지우지 않는다).
FR_WAIT_HEALTHY=(db rabbitmq kafka kafka-connect mig-mq-api mig-mq-rest-api)
FR_WAIT_RUNNING=(api mq mig-mq-sweeper)
FR_WAIT_DONE=(mig-mq-migrate cdc-init)

fr_usage() {
  cat <<'USAGE'
사용법: scripts/first_run.sh [옵션]

새 VM 에서 한 번 하는 첫 기동 절차를 순서대로 실행한다.
그 다음부터는 scripts/stack.sh up / verify 를 쓴다.

단계 (--only / --from 에 쓰는 이름)
  env        1. .env 점검. 없으면 env/root.env.example 복사 여부를 묻는다(자동 복사하지 않는다)
  image      2. mq/new_agent/mq_server/scripts/build_image.sh 로 mig-mq-server 빌드
  secrets    3. scripts/setup_secrets.sh (덮어쓰지 않음) + .env 의 MIG_SECRET_KEY 채우기(확인·백업)
  tfdir      4. ${MIG_TF_PLUGIN_DIR} 디렉토리 확인·생성 (root 소유면 sudo 명령만 안내하고 실패)
  dbcheck    5. 기존 db 볼륨에 옛 테이블이 남아 있는지 확인 (자동 삭제하지 않는다)
  up         6. docker compose up -d --build → mig-mq-migrate Exited(0)·핵심 서비스 health 대기
  migrate    7. db/migrations/*.sql 적용 (db/init 이 담지 않는 rest-api 표). 이미 있으면 건너뜀
  bootstrap  8. 관리자 API 키 1개 발급 (mgt_...) — 원문은 한 번만 출력된다
  finish     9. scripts/stack.sh verify

옵션
  --only STEP       그 단계만 실행
  --from STEP       그 단계부터 끝까지 실행
  --dry-run         무엇을 할지만 출력한다 (아무것도 바꾸지 않고 docker 도 부르지 않는다)
  --yes, -y         확인 프롬프트 없이 진행 (.env 수정 같은 확인이 필요한 동작에 필요)
  --rebuild         2단계에서 이미지가 이미 있어도 다시 빌드한다
  --no-build        6단계 up 에서 --build 없이 기동한다 (api/mq 이미지가 이미 있을 때)
  --cdc             CDC(kafka·kafka-connect·cdc-init)도 함께 기동·점검한다.
                    이 셋은 compose profile "cdc" 라 기본으로는 뜨지 않는다 (stack.sh --cdc 와 같다).
                    --cdc 를 줄 때만 KAFKA_CLUSTER_ID·CDC_SERVER_ID 를 1단계에서 필수로 본다.
  --timeout SEC     6단계 준비 대기 상한 (기본 300)
  --env-file PATH   env 파일 (기본: <프로젝트 루트>/.env)
  --admin-name NAME 8단계 관리자 키 이름 (기본 ops-admin)
  -h, --help        이 도움말

종료 코드 (stack.sh 와 같다)
  0  정상
  1  실행·검증 실패, 또는 docker 데몬에 접근할 수 없음
  2  사용법 오류·사전 점검 실패, 확인(yes)을 받지 못함

하지 않는 일
  - 볼륨을 삭제하지 않는다 (필요하면 안내만 하고 멈춘다. 삭제는 stack.sh down --volumes)
  - 이미 있는 비밀 파일을 덮어쓰지 않는다 (setup_secrets.sh 가 멱등하다)
  - .env 값을 말없이 바꾸지 않는다 (MIG_SECRET_KEY 채우기만, 확인 + .env.bak 백업 뒤에)
  - root 소유 디렉토리를 chown 하지 않는다 (필요한 sudo 명령을 출력하고 실패로 끝낸다)
USAGE
}

# --- 인자 파싱 ------------------------------------------------------------
fr_valid_step() {
  local s
  for s in "${FR_STEPS[@]}"; do [[ "$s" == "$1" ]] && return 0; done
  return 1
}

fr_parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --only)
        [[ $# -ge 2 ]] || { err "--only 에 단계 이름이 필요하다"; return "$EXIT_USAGE"; }
        ONLY="$2"; shift 2 ;;
      --only=*)  ONLY="${1#*=}"; shift ;;
      --from)
        [[ $# -ge 2 ]] || { err "--from 에 단계 이름이 필요하다"; return "$EXIT_USAGE"; }
        FROM="$2"; shift 2 ;;
      --from=*)  FROM="${1#*=}"; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --yes|-y)  ASSUME_YES=1; shift ;;
      --rebuild) REBUILD=1; shift ;;
      --no-build) NO_BUILD=1; shift ;;
      --cdc) CDC=1; shift ;;
      --timeout)
        [[ $# -ge 2 ]] || { err "--timeout 에 초 단위 값이 필요하다"; return "$EXIT_USAGE"; }
        TIMEOUT="$2"; shift 2 ;;
      --timeout=*) TIMEOUT="${1#*=}"; shift ;;
      --env-file)
        [[ $# -ge 2 ]] || { err "--env-file 에 경로가 필요하다"; return "$EXIT_USAGE"; }
        ENV_FILE="$2"; shift 2 ;;
      --env-file=*) ENV_FILE="${1#*=}"; shift ;;
      --admin-name)
        [[ $# -ge 2 ]] || { err "--admin-name 에 값이 필요하다"; return "$EXIT_USAGE"; }
        ADMIN_NAME="$2"; shift 2 ;;
      --admin-name=*) ADMIN_NAME="${1#*=}"; shift ;;
      -h|--help) fr_usage; exit "$EXIT_OK" ;;
      -*) err "알 수 없는 옵션: $1"; say ""; fr_usage; return "$EXIT_USAGE" ;;
      *)  err "이 스크립트는 서브커맨드를 받지 않는다: $1"; say ""; fr_usage; return "$EXIT_USAGE" ;;
    esac
  done

  if [[ -n "$ONLY" && -n "$FROM" ]]; then
    err "--only 와 --from 은 함께 쓸 수 없다"; return "$EXIT_USAGE"
  fi
  if [[ -n "$ONLY" ]] && ! fr_valid_step "$ONLY"; then
    err "알 수 없는 단계: ${ONLY} (가능: ${FR_STEPS[*]})"; return "$EXIT_USAGE"
  fi
  if [[ -n "$FROM" ]] && ! fr_valid_step "$FROM"; then
    err "알 수 없는 단계: ${FROM} (가능: ${FR_STEPS[*]})"; return "$EXIT_USAGE"
  fi
  if [[ ! "$TIMEOUT" =~ ^[0-9]+$ ]] || (( TIMEOUT <= 0 )); then
    err "--timeout 은 양의 정수여야 한다 (받은 값: ${TIMEOUT})"; return "$EXIT_USAGE"
  fi
  return 0
}

# --- 공용 도우미 ----------------------------------------------------------
fr_next() { printf '         → 다음: %s\n' "$*"; }
fr_plan() { printf '         (dry-run) %s\n' "$*"; }

# fr_keybox "제목" "값" ["안내"] — 필수 값(토큰·키)을 =테두리+여백으로 띄워 찍는다.
# 색(ANSI)은 쓰지 않는다: 터미널·로케일마다 깨져 오히려 더 지저분해진다(사용자 지정 2026-12-15).
FR_RULE='========================================================================'
fr_keybox() {
  printf '\n%s\n  %s\n\n      %s\n' "$FR_RULE" "$1" "$2"
  [[ -n "${3:-}" ]] && printf '\n  %s\n' "$3"
  printf '%s\n\n' "$FR_RULE"
}

fr_confirm() {  # fr_confirm "질문" → 0 승인 / EXIT_USAGE 거부·비대화형
  local q="$1" answer=""
  if (( ASSUME_YES )); then
    say "  --yes 가 지정돼 확인 없이 진행한다: ${q}"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    err "비대화형 실행에서는 --yes 없이 진행하지 않는다: ${q}"
    return "$EXIT_USAGE"
  fi
  say "  ${q}"
  printf '  계속하려면 yes 를 입력하세요: '
  IFS= read -r answer || answer=""
  if [[ "$answer" == "yes" ]]; then return 0; fi
  say "  취소했다 (아무것도 바꾸지 않았다)."
  return "$EXIT_USAGE"
}

FR_DOCKER_CHECKED=0
FR_DOCKER_RC=0
fr_need_docker() {  # 한 번만 검사하고 결과를 재사용한다 (stack.sh check_docker)
  if (( FR_DOCKER_CHECKED )); then return "$FR_DOCKER_RC"; fi
  FR_DOCKER_CHECKED=1
  FR_DOCKER_RC=0
  check_docker || FR_DOCKER_RC=$?
  return "$FR_DOCKER_RC"
}

fr_abs() {  # 상대 경로를 프로젝트 루트 기준 절대 경로로
  local p="$1"
  [[ -n "$p" ]] || { printf '%s' ""; return 0; }
  if [[ "$p" == /* ]]; then printf '%s' "$p"; else printf '%s' "${ROOT}/${p#./}"; fi
}

fr_secrets_dir() {  # setup_secrets.sh 가 쓰는 디렉토리 (루트 compose 는 더 이상 compose secret 을 쓰지 않는다)
  local d; d=$(env_get MIG_SECRETS_DIR)
  fr_abs "${d:-./mq/new_agent/mq_server/secrets}"
}

fr_tf_plugin_dir() {  # tofu-prov 컨테이너가 :ro 로 마운트할 provider 미러 (rest-api 가 띄운다)
  local d; d=$(env_get MIG_TF_PLUGIN_DIR)
  fr_abs "${d:-./api/tofu-prov/plugins}"
}

fr_env_line_count() {  # .env 안에 그 키를 정의한 줄이 몇 개인지 (0 이면 없음)
  [[ -f "$ENV_FILE" ]] || { printf '0'; return 0; }
  grep -cE "^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=" "$ENV_FILE" 2>/dev/null || true
}

fr_is_b64_32() {  # base64 32바이트인지 (mig_mq_server/core/config.py decode_secret_key)
  printf '%s' "$1" | python3 -c '
import base64, sys
raw = sys.stdin.read().strip()
try:
    if len(base64.b64decode(raw, validate=True)) != 32:
        raise ValueError
except Exception:
    raise SystemExit(1)
' 2>/dev/null
}

fr_backup_env() {
  local dst="${ENV_FILE}.bak"
  if [[ -e "$dst" ]]; then dst="${ENV_FILE}.bak.$(date +%Y%m%d%H%M%S)"; fi
  cp -p -- "$ENV_FILE" "$dst"
  say "  백업: ${dst}"
}

fr_set_env_var() {  # KEY VALUE — 마지막 정의 줄을 바꾸고, 앞선 중복 줄은 주석 처리한다
  local key="$1" value="$2"
  python3 - "$ENV_FILE" "$key" "$value" <<'PY'
import os, re, stat, sys

path, key, value = sys.argv[1], sys.argv[2], sys.argv[3]
# **링크를 따라가 실제 파일을 고친다.** `.env` 는 `env/root.env` 로 가는 심볼릭 링크다
# (CLAUDE.md §6). 아래 `os.replace(tmp, path)` 를 링크 경로에 걸면 **링크가 일반 파일로
# 덮여** 값이 둘로 갈라진다 — `.env` 에는 채워지고 `env/root.env` 에는 안 채워진다.
# 2026-10-18 에 새 사이트에서 실제로 그렇게 됐고, compose 가 한쪽만 읽어
# `required variable MIG_SECRET_KEY` 로 멈췄다. `sed -i` 만 조심하면 되는 줄 알았는데
# 같은 사고가 `os.replace` 로도 난다.
path = os.path.realpath(path)
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.read().splitlines(True)
pat = re.compile(r"^\s*(export\s+)?" + re.escape(key) + r"\s*=")
hits = [i for i, ln in enumerate(lines) if pat.match(ln)]
new = "%s=%s\n" % (key, value)
if hits:
    lines[hits[-1]] = new
    for i in hits[:-1]:
        lines[i] = "# (first_run.sh: 중복 줄을 주석 처리했다) " + lines[i]
else:
    if lines and not lines[-1].endswith("\n"):
        lines[-1] = lines[-1] + "\n"
    lines.append(new)
tmp = "%s.tmp.%d" % (path, os.getpid())
mode = stat.S_IMODE(os.stat(path).st_mode)
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write("".join(lines))
os.chmod(tmp, mode)
os.replace(tmp, path)
PY
}

# --- 1. .env 점검 ---------------------------------------------------------
fr_step_env() {
  local example="${ROOT}/env/root.env.example"
  # **여기서 .env 를 만들지 않는다.** .env 는 env/root.env 로 가는 링크다(CLAUDE.md §6).
  # example 을 .env 자리에 복사하면 링크가 아닌 일반 파일이 생겨 compose 는 example
  # 기본값을, 다른 스크립트들(setup.sh · install.sh · next_target_seq.sh ·
  # migrate_watch.sh)은 env/root.env 를 읽어 **값이 둘로 갈라진다.** 증상은 비밀번호를
  # 채웠는데도 컨테이너가 기본값으로 뜨는 것이고, 원인에서 멀다.
  # env 생성 규칙은 scripts/setup.sh 와 deploy/site/install.sh 의 **쌍**이다
  # (setup.sh 머리 주석: 「한쪽만 고치면 갈라진다」). 여기에 세 번째 생성기를 두지 않고
  # 만드는 쪽으로 보낸다.
  if [[ ! -f "$ENV_FILE" ]]; then
    if (( DRY_RUN )); then
      fr_plan "여기서 멈춘다 — .env 는 scripts/setup.sh --from env 가 만든다"
      skip ".env 없음 (--dry-run)"
      fr_next "scripts/setup.sh --from env 로 env/root.env 와 .env 링크를 만든 뒤 다시 돌린다"
      return 0
    fi
    bad ".env 가 없다 — 이 스크립트는 .env 를 만들지 않는다"
    hint "scripts/setup.sh --from env 가 env/root.env 를 만들고(비밀 난수·주소 파생) .env 링크까지 건다 (README.md 의 「환경 설정」)"
    hint "맨 VM 에 꾸러미를 푸는 경로라면 deploy/site/install.sh 가 같은 일을 한다"
    [[ -f "$example" ]] || hint "${example} 도 없다 — 저장소가 온전한지 먼저 본다"
    return "$EXIT_USAGE"
  fi
  ok ".env 있음: ${ENV_FILE}"

  local mode
  mode=$(stat -Lc '%a' "$ENV_FILE" 2>/dev/null || printf '%s' "")
  if [[ -n "$mode" && "$mode" != "600" ]]; then
    say "  참고: 권한이 ${mode} 다. 체크리스트는 600 을 권한다 (chmod 600 ${ENV_FILE})"
  fi

  # 중복 정의 줄 — compose 는 마지막 줄을 쓴다. 앞줄에 값이 있어도 무시되므로 알려 준다.
  local key n dup=""
  for key in KAFKA_CLUSTER_ID MIG_SECRET_KEY DB_PASSWORD CDC_DB_PASSWORD; do
    n=$(fr_env_line_count "$key")
    (( n > 1 )) && dup+=" ${key}(${n}줄)"
  done
  [[ -z "$dup" ]] || say "  참고: 같은 변수를 여러 줄에서 정의했다 —${dup}. compose 는 마지막 줄을 쓴다"

  local failed=0
  # CDC(kafka·kafka-connect·cdc-init)는 compose profile "cdc" 라 기본 기동에 없다
  # 관련 변수는 --cdc 일 때만 필수다. 판단 기준은 stack.sh 와 같다.
  if (( CDC )); then
    # KAFKA_CLUSTER_ID: 비어 있으면 kafka 가 볼륨을 포맷하지 못하고 재시작을 반복한다
    if [[ -z "$(env_get KAFKA_CLUSTER_ID)" ]]; then
      bad "KAFKA_CLUSTER_ID 가 없거나 비어 있다 — --cdc 로 kafka 를 켜려면 필요하다"
      hint "이 줄을 .env 에 넣는다 (값은 직접 정한다. 이 스크립트는 값을 만들어 넣지 않는다):"
      hint "  KAFKA_CLUSTER_ID=<생성한 값>"
      hint "생성: python3 -c \"import base64,uuid; print(base64.urlsafe_b64encode(uuid.uuid4().bytes).decode().rstrip('='))\""
      hint "kafka-data 볼륨에 기록되므로 볼륨을 만든 뒤에는 바꾸지 않는다"
      failed=1
    fi
  fi
  # CDC_DB_USER / CDC_DB_PASSWORD 는 예외다 — db 서비스가 profile 과 무관하게 받아 가고
  # db/init/90-users.sh 가 : "${CDC_DB_USER:?}" 로 검사한다. 첫 기동은 db 볼륨을 새로 만드는
  # 작업이라 CDC 를 끄더라도 값이 있어야 한다. 그래서 여기서는 --cdc 와 무관하게 필수로 본다.
  for key in CDC_DB_USER CDC_DB_PASSWORD; do
    if [[ -z "$(env_get "$key")" ]]; then
      bad "${key} 가 없거나 비어 있다"
      hint "이 줄을 .env 에 넣는다: ${key}=<값>  (env/root.env.example 의 CDC 절 참고)"
      hint "CDC 가 꺼져 있어도 필요하다 — db 볼륨 최초 초기화에서 db/init/90-users.sh 가 'missing ${key}' 로 실패한다"
      failed=1
    fi
  done
  local v
  if (( CDC )); then
    v=$(env_get CDC_SERVER_ID)
    if [[ -n "$v" ]]; then
      if [[ ! "$v" =~ ^[0-9]+$ ]] || (( v <= 0 )); then
        bad "CDC_SERVER_ID 는 양의 정수여야 한다 (받은 값: ${v}) — cdc-init 이 exit 2 로 멈춘다"
        failed=1
      elif [[ "$v" == "1" ]]; then
        bad "CDC_SERVER_ID 가 db 의 server_id(1, db/conf.d/50-binlog.cnf)와 같다 — 달라야 한다 (기본 184055)"
        failed=1
      fi
    else
      say "  참고: CDC_SERVER_ID 가 없다. compose 기본값 184055 가 쓰인다"
    fi
    env_defined CDC_SUFFIX && say "  참고: CDC_SUFFIX 는 폐기된 변수다 (커넥터 이름·토픽은 고정값). 지워도 된다"
  else
    say "  참고: CDC(kafka·kafka-connect·cdc-init)는 profile 'cdc' 라 기본 기동에 없다."
    say "        켜려면 scripts/first_run.sh --cdc (또는 이후 scripts/stack.sh --cdc up)."
  fi

  # MIG_SECRET_KEY 는 3단계에서 채운다. 여기서는 상태만 알린다.
  v=$(env_get MIG_SECRET_KEY)
  if [[ -z "$v" ]]; then
    if env_defined MIG_SECRET_KEY; then
      say "  참고: MIG_SECRET_KEY 줄은 있으나 값이 비어 있다 → 3단계(secrets)에서 채운다"
    else
      say "  참고: MIG_SECRET_KEY 줄이 없다 → 3단계(secrets)에서 'MIG_SECRET_KEY=<값>' 을 추가한다"
    fi
  elif ! fr_is_b64_32 "$v"; then
    bad "MIG_SECRET_KEY 가 base64 32바이트가 아니다 — mig-mq 서비스가 종료코드 2 로 멈춘다"
    hint "값을 지우고 3단계(secrets)에서 secrets/mig_secret_key 값으로 다시 채우거나, 직접 넣는다"
    failed=1
  else
    ok "MIG_SECRET_KEY 값 있음 (base64 32바이트)"
  fi

  # 기본값이 있어 없어도 기동하는 값들
  local optional="" k
  for k in BIND_ADDR MIG_API_PORT MIG_ENV MIG_LOG_LEVEL; do
    env_defined "$k" || optional+=" ${k}"
  done
  if [[ -n "$optional" ]]; then
    say "  참고: 권장 변수가 없다 —${optional}. compose 기본값(127.0.0.1 / 8000 / development / INFO)이 쓰인다"
    say "        명시하려면 .env 에 다음 줄을 넣는다 (값은 직접 정한다):"
    for k in $optional; do
      case "$k" in
        BIND_ADDR)    say "          BIND_ADDR=127.0.0.1      # 0.0.0.0·공인 IP 금지" ;;
        MIG_API_PORT)  say "          MIG_API_PORT=8000" ;;
        MIG_ENV)       say "          MIG_ENV=development" ;;
        MIG_LOG_LEVEL) say "          MIG_LOG_LEVEL=INFO" ;;
      esac
    done
  fi

  if (( failed )); then
    bad ".env 에 채워야 할 값이 남았다 — 값을 정하는 것은 사용자 몫이라 여기서 멈춘다"
    return "$EXIT_USAGE"
  fi
  if (( CDC )); then
    ok ".env 필수 값 점검 (KAFKA_CLUSTER_ID, CDC_DB_USER, CDC_DB_PASSWORD, CDC_SERVER_ID)"
  else
    ok ".env 필수 값 점검 (CDC_DB_USER, CDC_DB_PASSWORD — CDC 프로파일이 꺼져 있어 KAFKA_CLUSTER_ID·CDC_SERVER_ID 는 제외)"
  fi
  fr_next "2단계 이미지 빌드 — scripts/first_run.sh --from image"
  return 0
}

# --- 2. 이미지 빌드 -------------------------------------------------------
fr_step_image() {
  local builder="${ROOT}/mq/new_agent/mq_server/scripts/build_image.sh"
  if [[ ! -x "$builder" ]]; then
    bad "빌드 스크립트가 없거나 실행 권한이 없다: ${builder}"
    hint "chmod +x ${builder}"
    return "$EXIT_USAGE"
  fi

  # 기대 태그: .env 에 지정했으면 그 값, 아니면 VERSION/BUILD 로 build_image.sh 와 같게 계산한다
  local tree="${ROOT}/mq/new_agent" version build_no tag
  version=$(tr -d ' \t\r\n' < "${tree}/VERSION" 2>/dev/null || printf '%s' "")
  build_no=$(tr -d ' \t\r\n' < "${tree}/BUILD" 2>/dev/null || printf '%s' "0")
  [[ -n "$build_no" ]] || build_no=0
  if [[ -z "$version" ]]; then
    bad "${tree}/VERSION 을 읽지 못했다 (build_image.sh 가 이 파일로 태그를 정한다)"
    return "$EXIT_USAGE"
  fi
  tag="${version}-b${build_no}"
  local server_image
  server_image=$(env_get MIG_SERVER_IMAGE); server_image="${server_image:-mig-mq-server:${tag}}"
  say "기대 이미지: ${server_image} (VERSION=${version}, BUILD=${build_no})"
  say "  (tofu-prov 이미지는 여기서 만들지 않는다 — rest-api 가 띄우는 컨테이너로 api/tofu-prov 가 만든다)"
  if ! env_defined MIG_SERVER_IMAGE && [[ "$tag" != "2.0.0-b0" ]]; then
    say "  참고: compose.yaml 의 기본 태그는 mig-mq-server:2.0.0-b0 이다. 빌드 태그가 ${tag} 이므로"
    say "        .env 에 MIG_SERVER_IMAGE=mig-mq-server:${tag} 를 넣어야 한다"
  fi

  if (( DRY_RUN )); then
    fr_plan "docker image inspect ${server_image} 로 존재를 확인한다"
    fr_plan "없으면(또는 --rebuild 면) cd ${ROOT}/mq/new_agent/mq_server && scripts/build_image.sh"
    skip "이미지 빌드 (--dry-run)"
    fr_next "3단계 비밀 파일 — scripts/first_run.sh --from secrets"
    return 0
  fi

  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi

  if docker image inspect "$server_image" >/dev/null 2>&1 && (( ! REBUILD )); then
    skip "${server_image} 가 이미 있다 (다시 빌드하려면 --rebuild)"
    fr_next "3단계 비밀 파일 — scripts/first_run.sh --from secrets"
    return 0
  fi

  # build_image.sh 는 mig-mq-server 하나만 만든다 (tofu-prov 는 api/tofu-prov/scripts/build_image.sh).
  say "실행: ${builder}"
  rc=0
  ( cd -- "${ROOT}/mq/new_agent/mq_server" && "$builder" ) || rc=$?
  if (( rc )); then
    bad "build_image.sh 실패 (종료코드 ${rc})"
    hint "2 = 사용법·환경 오류(docker 없음·VERSION 문제), 1 = 빌드 실패"
    return "$EXIT_VERIFY"
  fi
  ok "이미지 빌드 완료: ${server_image}"
  fr_next "3단계 비밀 파일 — scripts/first_run.sh --from secrets"
  return 0
}

# --- 3. 비밀 파일 + MIG_SECRET_KEY ----------------------------------------
fr_step_secrets() {
  local setup="${ROOT}/mq/new_agent/mq_server/scripts/setup_secrets.sh"
  local dir; dir=$(fr_secrets_dir)
  if [[ ! -x "$setup" ]]; then
    bad "비밀 파일 스크립트가 없거나 실행 권한이 없다: ${setup}"
    return "$EXIT_USAGE"
  fi

  if (( DRY_RUN )); then
    fr_plan "${setup} --dir ${dir}   # 멱등. 이미 있는 파일은 덮어쓰지 않는다"
    fr_plan "secrets/mig_secret_key 값과 .env 의 MIG_SECRET_KEY 를 비교하고, .env 가 비어 있으면 확인 후 채운다(.env.bak 백업)"
    skip "비밀 파일 (--dry-run)"
    fr_next "4단계 OpenTofu 디렉토리 — scripts/first_run.sh --from tfdir"
    return 0
  fi

  local rc=0
  "$setup" --dir "$dir" || rc=$?
  if (( rc )); then
    bad "setup_secrets.sh 실패 (종료코드 ${rc})"
    return "$EXIT_VERIFY"
  fi
  ok "비밀 파일 준비: ${dir} (기존 파일은 덮어쓰지 않았다)"
  say "  참고: 위 setup_secrets.sh 의 MIG_SECRET_KEY_FILE·MIG_DB_PASSWORD_FILE 안내는 참조 구현"
  say "        (mq_server/compose.dev.yaml) 기준이다. 루트 compose 는 MIG_SECRET_KEY 를 값으로 받고"
  say "        db_password 를 쓰지 않는다 (DB 비밀번호는 .env 의 DB_PASSWORD)"

  local keyfile="${dir}/mig_secret_key"
  if [[ ! -s "$keyfile" ]]; then
    bad "${keyfile} 이 없거나 비어 있다"
    return "$EXIT_VERIFY"
  fi
  local filekey envkey
  filekey=$(tr -d ' \t\r\n' < "$keyfile")
  envkey=$(env_get MIG_SECRET_KEY)

  if [[ -n "$envkey" && "$envkey" == "$filekey" ]]; then
    ok ".env 의 MIG_SECRET_KEY 가 secrets/mig_secret_key 와 같다"
    local n; n=$(fr_env_line_count MIG_SECRET_KEY)
    (( n > 1 )) && say "  참고: MIG_SECRET_KEY 줄이 ${n}개다. compose 는 마지막 줄을 쓴다 — 나머지는 지우는 편이 안전하다"
    fr_next "4단계 OpenTofu 디렉토리 — scripts/first_run.sh --from tfdir"
    return 0
  fi

  if [[ -n "$envkey" && "$envkey" != "$filekey" ]]; then
    bad ".env 의 MIG_SECRET_KEY 와 ${keyfile} 값이 다르다 — 자동으로 바꾸지 않는다"
    hint "지금 스키마에는 이 키로 암호화하는 컬럼이 없지만 배포 계약의 일부다 (env.example [공통])"
    hint "어느 쪽이 실제로 쓰이던 값인지 확인한 뒤 둘을 같게 맞춘다"
    hint "compose 가 쓰는 값은 .env 쪽이다. 파일을 .env 값으로 맞추려면 그 값을 ${keyfile} 에 넣는다"
    return "$EXIT_VERIFY"
  fi

  # 여기부터는 .env 값이 비었거나 줄 자체가 없는 경우 — 확인을 받고 채운다
  if ! fr_is_b64_32 "$filekey"; then
    bad "${keyfile} 값이 base64 32바이트가 아니다"
    return "$EXIT_VERIFY"
  fi
  say ".env 의 MIG_SECRET_KEY 가 비어 있다. ${keyfile} 의 값으로 채운다 (화면에 찍지 않는다)."
  rc=0
  fr_confirm "${ENV_FILE} 를 수정할까? (수정 전 ${ENV_FILE}.bak 로 백업한다. 중복 MIG_SECRET_KEY 줄이 있으면 마지막 줄만 남기고 주석 처리한다)" || rc=$?
  if (( rc )); then
    bad "MIG_SECRET_KEY 를 채우지 못했다 — compose 명령이 멈춘다"
    hint "직접 넣으려면 env/root.env 의 MIG_SECRET_KEY= 에 위 파일의 값을 붙인다"
    return "$rc"
  fi
  fr_backup_env
  fr_set_env_var MIG_SECRET_KEY "$filekey"
  envkey=$(env_get MIG_SECRET_KEY)
  if [[ "$envkey" != "$filekey" ]]; then
    bad ".env 수정 뒤에도 값이 맞지 않는다 (셸 환경 변수 MIG_SECRET_KEY 가 먼저 읽히는 중일 수 있다)"
    return "$EXIT_VERIFY"
  fi
  ok ".env 의 MIG_SECRET_KEY 를 채웠다 (값은 출력하지 않는다)"
  say "  ${dir} 를 백업한다 (백업 대상 목록 참고)"
  fr_next "4단계 OpenTofu 디렉토리 — scripts/first_run.sh --from tfdir"
  return 0
}

# --- 4. OpenTofu provider 미러 디렉토리 -----------------------------------
# 루트 compose 는 더 이상 이 디렉토리를 마운트하지 않는다(provisioner 서비스 삭제).
# tofu-prov 컨테이너를 띄우는 rest-api 가 /opt/mig/tofu/plugins 로 :ro 마운트한다.
fr_step_tfdir() {
  local dir; dir=$(fr_tf_plugin_dir)
  if [[ -d "$dir" ]]; then
    local owner me
    owner=$(stat -c '%u' "$dir" 2>/dev/null || printf '%s' "")
    me=$(id -u)
    if [[ "$owner" == "$me" ]]; then
      ok "OpenTofu provider 디렉토리: ${dir} (내 계정 소유)"
      fr_next "5단계 db 볼륨 점검 — scripts/first_run.sh --from dbcheck"
      return 0
    fi
    bad "OpenTofu provider 디렉토리가 다른 사용자 소유다: ${dir} (uid ${owner:-?}, 내 uid ${me})"
    hint "디렉토리 없이 기동해 docker 가 bind mount 대상을 root 소유로 만든 것이다"
    hint "이 스크립트는 chown 하지 않는다. 직접 실행한다:"
    hint "  sudo chown -R \$USER:\$USER ${dir}"
    hint "마운트가 :ro 라 비어 있어도 tofu-prov 컨테이너는 뜬다 — tofu init 만 실패한다"
    return "$EXIT_VERIFY"
  fi

  if (( DRY_RUN )); then
    fr_plan "mkdir -p ${dir}"
    skip "OpenTofu provider 디렉토리 (--dry-run)"
    fr_next "5단계 db 볼륨 점검 — scripts/first_run.sh --from dbcheck"
    return 0
  fi
  if ! mkdir -p -- "$dir" 2>/dev/null; then
    bad "디렉토리를 만들지 못했다: ${dir}"
    hint "상위 디렉토리 권한을 확인한다 (sudo 가 필요하면 먼저 소유권을 고친다)"
    return "$EXIT_VERIFY"
  fi
  ok "OpenTofu provider 디렉토리 생성: ${dir} (비어 있어도 된다)"
  fr_next "5단계 db 볼륨 점검 — scripts/first_run.sh --from dbcheck"
  return 0
}

# --- 5. 기존 db 볼륨의 옛 테이블 점검 -------------------------------------
fr_step_dbcheck() {
  local mq_db; mq_db=$(env_get MQ_DB_NAME); mq_db="${mq_db:-mig_manager}"
  if (( DRY_RUN )); then
    fr_plan "docker volume inspect <프로젝트>_db-data 로 기존 볼륨이 있는지 본다"
    fr_plan "있으면 docker compose up -d db 후 ${mq_db} 에 옛 테이블(${V1_TABLES[*]})이 있는지 조회한다"
    fr_plan "발견돼도 이 스크립트는 지우지 않는다. 조치 방법만 출력하고 멈춘다"
    skip "db 볼륨 옛 테이블 점검 (--dry-run)"
    fr_next "6단계 첫 기동 — scripts/first_run.sh --from up"
    return 0
  fi

  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  load_services || return "$EXIT_USAGE"

  local proj vol
  proj=$(project_name dev)
  if [[ -z "$proj" ]]; then
    bad "compose 프로젝트 이름을 읽지 못했다"
    hint "docker compose --env-file ${ENV_FILE} -f ${ROOT}/compose.yaml config 로 원인을 본다"
    return "$EXIT_VERIFY"
  fi
  vol="${proj}_db-data"
  if ! docker volume inspect "$vol" >/dev/null 2>&1; then
    skip "db 볼륨 ${vol} 이 아직 없다 — 새로 만들어지므로 옛 테이블 점검이 필요 없다"
    fr_next "6단계 첫 기동 — scripts/first_run.sh --from up"
    return 0
  fi
  say "기존 db 볼륨이 있다: ${vol}"

  # 이미 떠 있으면 건드리지 않는다 (컨테이너를 다시 만들 이유가 없다).
  refresh_ps || true
  if [[ "${PS_STATE[db]:-}" != "running" ]]; then
    say "실행: docker compose up -d db   # 확인용으로 db 만 띄운다"
    if ! dc dev up -d db; then
      bad "db 서비스를 띄우지 못했다"
      hint "docker compose logs db"
      return "$EXIT_VERIFY"
    fi
  else
    say "db 가 이미 떠 있다 — 그대로 쓴다"
  fi
  # db healthcheck 가 healthy 가 될 때까지 (최대 TIMEOUT)
  local deadline=$((SECONDS + TIMEOUT))
  while :; do
    refresh_ps || true
    [[ "${PS_HEALTH[db]:-}" == "healthy" ]] && break
    if (( SECONDS >= deadline )); then
      bad "db 가 ${TIMEOUT}초 안에 healthy 가 되지 않았다 (${PS_STATUS[db]:-상태 없음})"
      hint "docker compose logs db"
      return "$EXIT_VERIFY"
    fi
    sleep 2
  done

  # migrate.py 의 판정과 같게 본다: 옛 테이블 거부는 "적용된 마이그레이션이 하나도 없을 때"
  # 만 일어난다(apply_migrations 의 if not any(sStatus == 'applied')).
  local out applied=0 dirty=0 has_hist=""
  if ! out=$(db_sql "SELECT COUNT(*) FROM information_schema.tables
      WHERE table_schema='${mq_db}' AND table_name='schema_migration';"); then
    bad "db 에 root 로 접속하지 못해 점검하지 못했다"
    hint ".env 의 DB_ROOT_PASSWORD 확인 / docker compose logs db"
    printf '%s\n' "$out" | sed -n 's/^/         /p' | head -n 5
    return "$EXIT_VERIFY"
  fi
  has_hist=$(printf '%s\n' "$out" | grep -E '^[0-9]+$' | head -n 1) || true
  if [[ "${has_hist:-0}" == "1" ]]; then
    out=$(db_sql "SELECT COALESCE(SUM(sStatus='applied'),0), COALESCE(SUM(sStatus<>'applied'),0)
        FROM \`${mq_db}\`.schema_migration;") || out=""
    IFS=$'\t' read -r applied dirty <<< "$(printf '%s\n' "$out" | grep -E '^[0-9]' | head -n 1)" || true
    [[ "${applied:-}" =~ ^[0-9]+$ ]] || applied=0
    [[ "${dirty:-}" =~ ^[0-9]+$ ]] || dirty=0
  fi
  if (( applied > 0 )); then
    if (( dirty > 0 )); then
      bad "${mq_db}.schema_migration 에 끝나지 않은 행이 ${dirty}개 있다 (applying/failed) — 다음 마이그레이션이 거부된다"
      hint "스키마를 사람이 확인해 복구한 뒤 그 행을 지운다"
      hint "상태 보기: docker compose run --rm mig-mq-migrate --status"
      return "$EXIT_VERIFY"
    fi
    ok "${mq_db} 에 마이그레이션 이력이 있다 (applied ${applied}개) — 옛 테이블 점검 대상이 아니다"
    fr_next "6단계 첫 기동 — scripts/first_run.sh --from up"
    return 0
  fi

  local list
  list=$(printf "'%s'," "${V1_TABLES[@]}"); list="${list%,}"
  if ! out=$(db_sql "SELECT table_name FROM information_schema.tables
      WHERE table_schema='${mq_db}' AND table_name IN (${list});"); then
    bad "db 에 root 로 접속하지 못해 v1 테이블을 확인하지 못했다"
    hint ".env 의 DB_ROOT_PASSWORD 확인 / docker compose logs db"
    printf '%s\n' "$out" | sed -n 's/^/         /p' | head -n 5
    return "$EXIT_VERIFY"
  fi
  local found
  found=$(printf '%s\n' "$out" | grep -E '^[a-z_]+$' | tr '\n' ' ' | sed 's/ $//') || true
  if [[ -n "$found" ]]; then
    bad "${mq_db} 에 옛 테이블이 남아 있다: ${found}"
    hint "mig-mq-migrate 가 0001 을 한 statement 도 실행하지 않고 거부하고, 그 뒤 mig-mq 서비스도 전부 못 뜬다"
    hint "이 스크립트는 볼륨도 테이블도 지우지 않는다. 둘 중 하나를 직접 고른다:"
    hint "  개발(데이터 버려도 됨): scripts/stack.sh down --volumes"
    hint "    ⚠ db-data, rabbitmq-data, kafka-data 3개가 모두 삭제된다 (cloud_dr_manager 개발 데이터 포함)"
    hint "  운영(데이터 유지): root 로 위 테이블만 정리한다 (MQ 서버 DB 의 테이블은 마이그레이션이 만든다)"
    hint "정리 뒤 이어서: scripts/first_run.sh --from dbcheck"
    return "$EXIT_VERIFY"
  fi
  ok "${mq_db} 에 옛 테이블이 없고 마이그레이션 이력도 없다 (mig-mq-migrate 가 처음부터 적용한다)"
  fr_next "6단계 첫 기동 — scripts/first_run.sh --from up"
  return 0
}

# --- 6. 첫 기동 -----------------------------------------------------------
fr_wait_first_up() {
  local deadline=$((SECONDS + TIMEOUT)) last=0 s pending state health code
  say "== 준비 대기 (최대 ${TIMEOUT}초) =="
  while :; do
    if ! refresh_ps; then
      bad "docker compose ps 를 읽을 수 없다"
      return 1
    fi
    pending=""
    for s in "${FR_WAIT_DONE[@]}"; do
      has_service "$s" || continue
      state="${PS_STATE[$s]:-}"; code="${PS_EXIT[$s]:-}"
      if [[ "$state" == "exited" ]]; then
        if [[ "$code" != "0" ]]; then
          bad "${s} 가 Exited (${code}) 로 끝났다 (정상은 Exited (0))"
          say "--- docker compose logs ${s} (마지막 20줄) ---"
          dc dev logs --tail=20 "$s" 2>&1 | sed -n 's/^/    /p' || true
          say "---"
          if [[ "$s" == "mig-mq-migrate" ]]; then
            hint "'already holds v1 tables' 면 5단계(dbcheck) 안내대로 정리한다"
            hint "상태 확인: docker compose run --rm mig-mq-migrate --status"
          else
            hint "재실행: docker compose run --rm ${s}  (PUT 방식이라 반복 실행해도 안전)"
          fi
          return 1
        fi
        continue
      fi
      pending+=" ${s}(${state:-없음})"
    done
    for s in "${FR_WAIT_HEALTHY[@]}"; do
      has_service "$s" || continue
      state="${PS_STATE[$s]:-}"; health="${PS_HEALTH[$s]:-}"
      if [[ "$state" == "running" ]]; then
        if [[ "${SERVICE_HEALTH[$s]}" != "1" || "$health" == "healthy" ]]; then continue; fi
      elif [[ "$state" == "exited" ]]; then
        bad "${s} 가 종료됐다 (${PS_STATUS[$s]:-})"
        hint "docker compose logs ${s}"
        return 1
      fi
      pending+=" ${s}(${state:-없음}${health:+/$health})"
    done
    for s in "${FR_WAIT_RUNNING[@]}"; do
      has_service "$s" || continue
      state="${PS_STATE[$s]:-}"
      [[ "$state" == "running" ]] && continue
      if [[ "$state" == "exited" ]]; then
        bad "${s} 가 종료됐다 (${PS_STATUS[$s]:-})"
        hint "docker compose logs ${s}"
        return 1
      fi
      pending+=" ${s}(${state:-없음})"
    done

    if [[ -z "$pending" ]]; then
      ok "mig-mq-migrate 완료, 핵심 서비스 준비됨"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      bad "${TIMEOUT}초 안에 준비되지 않았다:${pending}"
      hint "docker compose ps -a / docker compose logs <서비스>"
      hint "--cdc 로 켠 kafka-connect 는 healthcheck start_period 가 60초다 (--timeout 으로 늘린다)"
      return 1
    fi
    if (( SECONDS - last >= 10 )); then
      say "  대기 중:${pending}"
      last=$SECONDS
    fi
    sleep 2
  done
}

fr_step_up() {
  local up_args=(up -d --remove-orphans)
  (( NO_BUILD )) || up_args+=(--build)

  if (( DRY_RUN )); then
    fr_plan "사전 점검: stack.sh 의 필수 변수 점검 + docker compose config --quiet"
    fr_plan "docker compose ${up_args[*]}"
    fr_plan "compose 에 있는 서비스만 대기: mig-mq-migrate(·cdc-init) Exited(0), ${FR_WAIT_HEALTHY[*]} healthy, ${FR_WAIT_RUNNING[*]} running — 최대 ${TIMEOUT}초"
    skip "첫 기동 (--dry-run)"
    fr_next "7단계 키 발급 — scripts/first_run.sh --from bootstrap"
    return 0
  fi

  # 루트 compose 는 더 이상 compose secrets 를 쓰지 않는다(runner 토큰 폐기).
  # 남은 비밀은 .env 의 MIG_SECRET_KEY 하나이고 아래 check_required_vars 가 검사한다.
  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  rc=0; check_required_vars || rc=$?
  if (( rc )); then return "$rc"; fi
  ok "필수 변수 점검 (stack.sh 사전 점검과 같은 항목)"
  rc=0; check_config_quiet || rc=$?
  if (( rc )); then return "$rc"; fi
  ok "docker compose config"
  load_services || return "$EXIT_USAGE"

  say "== 기동 =="
  say "실행: docker compose ${up_args[*]}"
  if ! dc dev "${up_args[@]}"; then
    bad "docker compose ${up_args[*]} 실패"
    hint "'manifest unknown'·'pull access denied' 면 2단계 이미지 빌드를 먼저 한다"
    hint "docker compose logs 로 원인을 본다"
    return "$EXIT_VERIFY"
  fi
  say ""
  if ! fr_wait_first_up; then
    return "$EXIT_VERIFY"
  fi
  fr_next "7단계 키 발급 — scripts/first_run.sh --from bootstrap"
  return 0
}

# --- 7. 관리자 API 키 ------------------------------------------------------
# 기본은 compose 의 mig-mq-cli. 호스트에 mig_mq_server 를 import 할 수
# 있는 파이썬 환경이 있으면 mq_server/scripts/bootstrap_admin.sh 를 쓴다 — 같은 일을 한다
# (--skip-migrate: 마이그레이션은 6단계의 mig-mq-migrate 가 했다).
# runner 자격증명 발급은 없어졌다 — 2026-09-18 설계 변경으로 runner 가 없다.
fr_host_python() {
  local c
  for c in "${PYTHON_BIN:-}" "${ROOT}/mq/new_agent/mq_server/.venv/bin/python" \
           "${ROOT}/mq/new_agent/mq_server/venv/bin/python" \
           "${ROOT}/mq/new_agent/.venv/bin/python" "${ROOT}/mq/new_agent/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    if ( cd -- "${ROOT}/mq/new_agent/mq_server" && "$c" -c 'import mig_mq_server' ) >/dev/null 2>&1; then
      printf '%s' "$c"; return 0
    fi
  done
  printf '%s' ""
  return 1
}

# --- 7. db/migrations 적용 ---------------------------------------------------
#
# 왜 이 단계가 있나
#   `db/init/` 은 **볼륨이 비어 있을 때 한 번만** 돌아간다(compose 의 마운트 주석 참고).
#   rest-api 가 쓰는 표(migration · migration_target · api_token · report_dedup ·
#   vm_identity · vm_identity_event · vm_server)는 거기 없고 `db/migrations/` 에 있으며,
#   파일 주석대로 "사용자가 직접" 적용하는 물건이었다. 그래서 볼륨을 지우고 다시 올리면
#   그 표들이 조용히 사라지고 rest-api 와 실연결 시험이 함께 깨졌다. 이 단계가 그것을 메운다.
#
# 왜 db/init/ 으로 복사하지 않나
#   두 벌이 되어 갈라진다. 게다가 `./db/init` 은 컨테이너에 읽기 전용으로 마운트돼
#   `../migrations` 를 가리키는 심볼릭 링크가 컨테이너 안에서 풀리지 않는다.
#
# 몇 번 돌려도 안전한가
#   그렇다. 파일마다 **첫 CREATE TABLE 의 표 이름**을 보고, 그 표가 이미 있으면 건너뛴다.
#   0001 에는 `IF NOT EXISTS` 가 없어("Fresh install only") 다시 돌리면 에러가 나므로
#   이 판정이 필요하다. 표 이름을 스크립트에 박아 두지 않기 때문에 파일을
#   더 넣어도 그대로 잡힌다.
fr_migration_files() {
  local d="${ROOT}/db/migrations"
  [[ -d "$d" ]] || return 0
  # 파일 이름 순서가 적용 순서다(0001 → 0002 → ...).
  find "$d" -maxdepth 1 -name '*.sql' -type f | sort
}

# 파일이 만드는 첫 표 이름. 이것이 있으면 그 파일은 이미 적용된 것으로 본다.
fr_migration_sentinel() {
  grep -m1 -oE 'CREATE TABLE( IF NOT EXISTS)? `[A-Za-z0-9_]+`' "$1" 2>/dev/null \
    | sed 's/.*`\(.*\)`/\1/'
}

# 표를 만들지 않는 마이그레이션(ALTER 전용 등)이 스스로 판정식을 적어 둘 수 있다.
#
#   -- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns
#   --   WHERE table_schema=DATABASE() AND table_name='x' AND column_name='y'
#
# 0 이 아니면 이미 적용된 것으로 보고 건너뛴다. 여러 줄로 이어 쓸 수 있고 `-- ` 접두어는
# 벗겨 낸다. 이것이 없고 CREATE TABLE 도 없으면 판정할 근거가 없으니 사람에게 넘긴다 —
# 표 이름을 스크립트에 박아 두는 것보다 파일이 자기 판정을 들고 있는 편이 낫다.
fr_migration_applied_if() {
  awk '
    /^--[[:space:]]*migrate-applied-if:/ { sub(/^--[[:space:]]*migrate-applied-if:[[:space:]]*/, ""); print; found=1; next }
    found && /^--/ { sub(/^--[[:space:]]*/, ""); if ($0 == "") { exit } print; next }
    found { exit }
  ' "$1" 2>/dev/null | tr '\n' ' '
}

fr_step_migrate() {
  local api_db; api_db=$(env_get API_DB_NAME); api_db="${api_db:-cloud_dr_manager}"
  local files=() f
  while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done < <(fr_migration_files)

  if (( ${#files[@]} == 0 )); then
    skip "db/migrations/*.sql 이 없다 — 적용할 것이 없다"
    fr_next "8단계 관리자 API 키 — scripts/first_run.sh --from bootstrap"
    return 0
  fi

  if (( DRY_RUN )); then
    for f in "${files[@]}"; do
      fr_plan "$(basename "$f") → ${api_db} (첫 표 '$(fr_migration_sentinel "$f")' 이 이미 있으면 건너뛴다)"
    done
    skip "db/migrations 적용 (--dry-run)"
    fr_next "8단계 관리자 API 키 — scripts/first_run.sh --from bootstrap"
    return 0
  fi

  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  load_services || return "$EXIT_USAGE"

  # db 가 healthy 여야 한다. up 단계가 이미 기다렸지만 --only migrate 로 바로 올 수도 있다.
  refresh_ps || true
  if [[ "${PS_STATE[db]:-}" != "running" ]]; then
    bad "db 가 떠 있지 않다 — 이 단계는 db 에 SQL 을 넣는다"
    hint "scripts/first_run.sh --from up   (또는 docker compose up -d db)"
    return "$EXIT_VERIFY"
  fi
  local deadline=$((SECONDS + TIMEOUT))
  while [[ "${PS_HEALTH[db]:-}" != "healthy" ]]; do
    if (( SECONDS >= deadline )); then
      bad "db 가 ${TIMEOUT}초 안에 healthy 가 되지 않았다 (${PS_STATUS[db]:-상태 없음})"
      hint "docker compose logs db"
      return "$EXIT_VERIFY"
    fi
    sleep 2
    refresh_ps || true
  done

  local pw; pw=$(env_get DB_ROOT_PASSWORD)
  if [[ -z "$pw" ]]; then
    bad "${ENV_FILE} 에 DB_ROOT_PASSWORD 가 없다"
    return "$EXIT_USAGE"
  fi

  local applied=0 skipped=0 name table out
  for f in "${files[@]}"; do
    name=$(basename "$f")

    # 파일이 스스로 판정식을 들고 있으면 그것을 먼저 쓴다.
    local applied_if; applied_if=$(fr_migration_applied_if "$f")
    if [[ -n "$applied_if" ]]; then
      out=$(db_sql "USE \`${api_db}\`; ${applied_if};") || {
        bad "${name} 의 migrate-applied-if 질의를 실행하지 못했다"
        printf '%s\n' "$out" | sed -n 's/^/         /p' | head -n 5
        return "$EXIT_VERIFY"
      }
      if [[ "$(printf '%s\n' "$out" | grep -E '^[0-9]+$' | head -n 1)" != "0" ]]; then
        skip "${name} — 이미 적용됨 (파일의 migrate-applied-if 판정)"
        skipped=$((skipped + 1))
        continue
      fi
      say "적용: ${name} → ${api_db}"
      rc=0
      out=$(dc "${SERVICE_LAYER[db]}" exec -T db \
              sh -c "exec mariadb -uroot -p'${pw}' '${api_db}'" < "$f" 2>&1) || rc=$?
      if (( rc )); then
        bad "${name} 적용 실패 (종료코드 ${rc})"
        printf '%s\n' "$out" | grep -v 'Using a password on the command line' \
          | sed -n 's/^/         /p' | head -n 8
        return "$EXIT_VERIFY"
      fi
      ok "${name} 적용 완료"
      applied=$((applied + 1))
      continue
    fi

    table=$(fr_migration_sentinel "$f")
    if [[ -z "$table" ]]; then
      # CREATE TABLE 이 없는 파일(ALTER 만 있는 등)은 적용 여부를 판정할 근거가 없다.
      # 임의로 다시 돌리면 무엇이 깨질지 알 수 없으므로 사람에게 넘긴다.
      bad "${name} 에서 첫 CREATE TABLE 도 migrate-applied-if 주석도 찾지 못했다 — 적용 여부를 판정할 수 없다"
      hint "파일 맨 위에 판정식을 적는다: -- migrate-applied-if: SELECT COUNT(*) FROM information_schema.columns WHERE ..."
      hint "또는 손으로 적용한 뒤 다시 실행한다: docker compose exec -T db sh -c 'mariadb -uroot -p\"\$DB_ROOT_PASSWORD\" ${api_db}' < db/migrations/${name}"
      return "$EXIT_VERIFY"
    fi

    out=$(db_sql "SELECT COUNT(*) FROM information_schema.tables
        WHERE table_schema='${api_db}' AND table_name='${table}';") || {
      bad "db 에 root 로 접속하지 못했다"
      hint "${ENV_FILE} 의 DB_ROOT_PASSWORD 확인 / docker compose logs db"
      return "$EXIT_VERIFY"
    }
    if [[ "$(printf '%s\n' "$out" | grep -E '^[0-9]+$' | head -n 1)" != "0" ]]; then
      skip "${name} — ${table} 이 이미 있다"
      skipped=$((skipped + 1))
      continue
    fi

    say "적용: ${name} → ${api_db}"
    rc=0
    out=$(dc "${SERVICE_LAYER[db]}" exec -T db \
            sh -c "exec mariadb -uroot -p'${pw}' '${api_db}'" < "$f" 2>&1) || rc=$?
    if (( rc )); then
      bad "${name} 적용 실패 (종료코드 ${rc})"
      printf '%s\n' "$out" | grep -v 'Using a password on the command line' \
        | sed -n 's/^/         /p' | head -n 8
      hint "파일 맨 아래 주석의 되돌리기(DROP) 문을 보고 상태를 정리한 뒤 다시 실행한다"
      return "$EXIT_VERIFY"
    fi
    ok "${name} 적용 완료 (${table} …)"
    applied=$((applied + 1))
  done

  say "  적용 ${applied}건, 건너뜀 ${skipped}건 — 파일은 db/migrations/ 한 벌만 유지한다"
  fr_next "8단계 관리자 API 키 — scripts/first_run.sh --from bootstrap"
  return 0
}

fr_step_bootstrap() {
  local dir; dir=$(fr_secrets_dir)
  if (( DRY_RUN )); then
    fr_plan "호스트에 mig_mq_server 파이썬 환경이 있으면: mq_server/scripts/bootstrap_admin.sh --skip-migrate --admin-name ${ADMIN_NAME}"
    fr_plan "없으면(기본): docker compose run --rm -T mig-mq-cli create-api-key --role admin --name ${ADMIN_NAME} --bootstrap"
    fr_plan "발급된 mgt_... 원문은 한 번만 출력된다. 이 스크립트는 저장하지 않는다"
    skip "관리자 API 키 발급 (--dry-run)"
    fr_next "8단계 마무리 — scripts/first_run.sh --from finish"
    return 0
  fi

  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  # mig-mq-cli 는 profiles: ["tools"] 라 docker compose config 에 나오지 않는다(has_service 로는
  # 못 찾는다). run 은 프로필을 자동으로 켜 주므로 compose 파일에 정의만 있으면 된다.
  if ! grep -qE '^[[:space:]]{2}mig-mq-cli:' "${LAYER_FILE[dev]}"; then
    bad "compose 에 mig-mq-cli 서비스가 없다 (${LAYER_FILE[dev]})"
    return "$EXIT_USAGE"
  fi

  # 발급 출력을 받아서(var 캡처) 원문을 찍은 뒤, 키만 뽑아 =테두리로 다시 띄운다 —
  # 사진처럼 한 줄에 흘러가 놓치지 않게. 키는 변수에만 있고 디스크에 남기지 않는다.
  local keynote="→ 복사해 비밀 보관소에 넣어라. 이 스크립트는 저장하지 않는다 · 다시 볼 수 없다."
  local keytitle="관리자 API 키 (mgt_) — 지금 한 번만 보인다. 반드시 보관하라."
  local py; py=$(fr_host_python) || true
  if [[ -n "$py" ]]; then
    local bootstrap="${ROOT}/mq/new_agent/mq_server/scripts/bootstrap_admin.sh"
    say "호스트 파이썬 환경을 찾았다(${py}) → ${bootstrap} 를 쓴다"
    rc=0
    local out
    out=$(PYTHON_BIN="$py" "$bootstrap" --skip-migrate --admin-name "$ADMIN_NAME" 2>&1) || rc=$?
    printf '%s\n' "$out"
    if (( rc )); then
      bad "bootstrap_admin.sh 실패 (종료코드 ${rc})"
      hint "1 = 실행 실패, 2 = 사용법·설정 오류"
      return "$EXIT_VERIFY"
    fi
    local key; key=$(printf '%s\n' "$out" | grep -oE 'mgt_[A-Za-z0-9_-]{20,}' | head -1 || true)
    [[ -n "$key" ]] && fr_keybox "$keytitle" "$key" "$keynote"
    ok "bootstrap_admin.sh 완료 (관리자 API 키)"
  else
    say "호스트에 mig_mq_server 파이썬 환경이 없다 → compose 의 mig-mq-cli 로 발급한다 (기본 경로)"
    set +e
    local out
    out=$(dc dev run --rm -T mig-mq-cli create-api-key --role admin --name "$ADMIN_NAME" --bootstrap 2>&1)
    rc=$?
    set -e
    printf '%s\n' "$out"
    case "$rc" in
      0) local key; key=$(printf '%s\n' "$out" | grep -oE 'mgt_[A-Za-z0-9_-]{20,}' | head -1 || true)
         [[ -n "$key" ]] && fr_keybox "$keytitle" "$key" "$keynote"
         ok "관리자 API 키 발급 (${ADMIN_NAME})" ;;
      3) skip "관리자 API 키: 활성 키가 이미 있어 발급하지 않았다 (--bootstrap 의 정상 동작)" ;;
      *) bad "create-api-key 실패 (종료코드 ${rc})"
         hint "docker compose logs mig-mq-api / docker compose run --rm mig-mq-cli create-api-key --help"
         return "$EXIT_VERIFY" ;;
    esac
  fi

  if [[ -d "$dir" ]]; then
    chmod 0700 -- "$dir" 2>/dev/null || true
    say "  비밀 디렉토리: ${dir} (0700). 백업 대상이다"
  fi
  fr_next "8단계 마무리 — scripts/first_run.sh --from finish"
  return 0
}

# --- 8. verify -------------------------------------------------------------
# (runner 재생성 단계는 삭제했다 — runner 가 없다.)
fr_step_finish() {
  if (( DRY_RUN )); then
    fr_plan "scripts/stack.sh --env-file ${ENV_FILE} --timeout ${TIMEOUT} verify"
    skip "마무리 (--dry-run)"
    fr_next "실제 실행: scripts/first_run.sh (전체) 또는 --from finish"
    return 0
  fi

  local rc=0
  fr_need_docker || rc=$?
  if (( rc )); then return "$rc"; fi
  load_services || return "$EXIT_USAGE"

  say ""
  local cdc_args=()
  (( CDC )) && cdc_args=(--cdc)   # 여기서 켠 CDC 는 마무리 검증에서도 같이 본다
  say "== 마무리 검증 — scripts/stack.sh ${cdc_args[*]:+${cdc_args[*]} }verify =="
  rc=0
  "${FR_SELF_DIR}/stack.sh" --env-file "$ENV_FILE" --timeout "$TIMEOUT" "${cdc_args[@]}" verify || rc=$?
  if (( rc )); then
    bad "stack.sh verify 가 종료코드 ${rc} 로 끝났다"
    hint "1 = 검증 실패(위 [실패] 줄과 → 안내를 본다) 또는 docker 데몬 접근 불가, 2 = 사전 점검 실패"
    return "$rc"
  fi
  ok "stack.sh verify 통과"
  fr_next "이제부터는 scripts/stack.sh up / verify 를 쓴다. 남은 준비는 README.md 의 「세팅 후 할 일」"
  return 0
}

# --- main -----------------------------------------------------------------
fr_run_step() {
  local name="$1" rc=0
  say "== $(fr_step_desc "$name") =="
  case "$name" in
    env)       fr_step_env || rc=$? ;;
    image)     fr_step_image || rc=$? ;;
    secrets)   fr_step_secrets || rc=$? ;;
    tfdir)     fr_step_tfdir || rc=$? ;;
    dbcheck)   fr_step_dbcheck || rc=$? ;;
    up)        fr_step_up || rc=$? ;;
    migrate)   fr_step_migrate || rc=$? ;;
    bootstrap) fr_step_bootstrap || rc=$? ;;
    finish)    fr_step_finish || rc=$? ;;
  esac
  say ""
  return "$rc"
}

fr_main() {
  local rc=0
  fr_parse_args "$@" || rc=$?
  if (( rc )); then return "$rc"; fi

  PROD=0
  setup_layers || rc=$?
  if (( rc )); then return "$rc"; fi

  say "ZConverter 첫 기동. 프로젝트 루트: ${ROOT}"
  say "env 파일: ${ENV_FILE}"
  (( DRY_RUN )) && say "--dry-run: 아무것도 바꾸지 않고 무엇을 할지만 출력한다"
  say ""

  local steps=() s started=0
  if [[ -n "$ONLY" ]]; then
    steps=("$ONLY")
  else
    for s in "${FR_STEPS[@]}"; do
      if [[ -n "$FROM" && $started -eq 0 ]]; then
        [[ "$s" == "$FROM" ]] || continue
        started=1
      fi
      steps+=("$s")
    done
  fi

  local failed_step="" failed_rc=0
  for s in "${steps[@]}"; do
    rc=0
    fr_run_step "$s" || rc=$?
    if (( rc )); then
      [[ -n "$failed_step" ]] || { failed_step="$s"; failed_rc="$rc"; }
      # dry-run 은 아무것도 바꾸지 않으므로 남은 단계도 계속 보여 준다.
      if (( DRY_RUN )); then
        say "  (--dry-run: 실제 실행이면 여기서 멈춘다. 남은 단계도 계속 출력한다)"
        say ""
        continue
      fi
      break
    fi
  done
  rc="$failed_rc"

  say "요약: 성공 ${OK_N} / 실패 ${FAIL_N} / 건너뜀 ${SKIP_N}"
  if [[ -n "$failed_step" ]]; then
    say "'${failed_step}' 단계에서 멈췄다. 위 안내대로 고친 뒤 이어서 실행한다:"
    say "  scripts/first_run.sh --from ${failed_step}"
    return "$rc"
  fi
  if [[ -z "$ONLY" && -z "$FROM" ]] && (( ! DRY_RUN )); then
    say "첫 기동 절차를 마쳤다. 다음부터는 scripts/stack.sh up (또는 verify) 을 쓴다."
  fi
  return "$EXIT_OK"
}

fr_main "$@"
