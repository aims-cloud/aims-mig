#!/usr/bin/env bash
# dev_up.sh — 개발용 일괄 기동 (v1 bootstrap_infra.sh / run_app.sh 대체)
#
# compose.dev.yaml 로 db + mig-mq-migrate + mig-mq-api + mig-mq-rest-api + mig-mq-sweeper 를 순서대로 띄운다.
# 2026-09-18 설계 변경으로 runner 2개는 없어졌다(계획서 §1.4).
#
#   up:   .env.dev·secrets 준비 → 이미지 확인/빌드 → db·migrate·api·rest-api·sweeper
#         → 초기 관리자 키 → 헬스체크
#   down: 컨테이너 제거. --volumes 를 주면 볼륨(DB 포함)까지 지운다.
#
# 사용법
#   scripts/dev_up.sh up [--no-build] [--project NAME] [--api-port N]
#   scripts/dev_up.sh down [--volumes]
#   scripts/dev_up.sh ps | logs [서비스] | health | compose <원하는 compose 인자...>
#
# 운영 compose 는 이 스크립트가 아니라 /project/compose.yaml 쪽이다.
#
# 종료코드: 0 성공, 1 실패, 2 사용법 오류.

set -euo pipefail
MIG_PROG=dev_up.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

COMPOSE_FILE="$MIG_SERVER_ROOT/compose.dev.yaml"
ENV_FILE=${MIG_DEV_ENV_FILE:-$MIG_SERVER_ROOT/.env.dev}
PROJECT=${MIG_DEV_PROJECT:-mig-mq-dev}
SECRETS_DIR=$(mig_secrets_dir)
API_PORT=${MIG_DEV_API_PORT:-18000}
TAG=${MIG_DEV_TAG:-dev}
no_build=0
with_volumes=0

cmd=${1:-up}
[ $# -eq 0 ] || shift
extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    --project)  [ $# -ge 2 ] || die "--project 에 값이 없습니다"; PROJECT=$2; shift ;;
    --api-port) [ $# -ge 2 ] || die "--api-port 에 값이 없습니다"; API_PORT=$2; shift ;;
    --tag)      [ $# -ge 2 ] || die "--tag 에 값이 없습니다"; TAG=$2; shift ;;
    --no-build) no_build=1 ;;
    --volumes|-v) with_volumes=1 ;;
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
    -h|--help)  awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)          extra+=("$1") ;;
  esac
  shift
done

mig_require docker
[ -f "$COMPOSE_FILE" ] || die "compose 파일이 없습니다: $COMPOSE_FILE"

SERVER_IMAGE="mig-mq-server:${TAG}"

dc() {
  MIG_SERVER_IMAGE="$SERVER_IMAGE" \
  MIG_DEV_API_PORT="$API_PORT" MIG_SECRETS_DIR="$SECRETS_DIR" \
    docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" -p "$PROJECT" "$@"
}

prepare_env() {
  "$MIG_SCRIPT_DIR/setup_secrets.sh" --dir "$SECRETS_DIR" >/dev/null
  if [ ! -f "$ENV_FILE" ]; then
    ( umask 077
      {
        echo "# dev_up.sh 가 만든 개발용 env. 운영에 쓰지 않는다."
        echo "MIG_DB_NAME=mig_manager"
        echo "MIG_DB_USER=mig_api"
        echo "MIG_DB_PASSWORD=$(cat "$SECRETS_DIR/db_password")"
        echo "MIG_SECRET_KEY=$(cat "$SECRETS_DIR/mig_secret_key")"
        echo "DB_ROOT_PASSWORD=$(cat "$SECRETS_DIR/db_password")-root"
        echo "MIG_ENV=development"
        echo "MIG_LOG_LEVEL=INFO"
      } > "$ENV_FILE" )
    say "생성 $ENV_FILE (0600)"
  fi
}

ensure_images() {
  [ "$no_build" -eq 0 ] || return 0
  if ! docker image inspect "$SERVER_IMAGE" >/dev/null 2>&1; then
    say "이미지 빌드 (--tag $TAG)"
    "$MIG_SCRIPT_DIR/build_image.sh" --tag "$TAG" || fail "이미지 빌드 실패"
  else
    say "이미지 있음: $SERVER_IMAGE"
  fi
}

bootstrap() {
  say "초기 관리자 API 키"
  set +e
  dc --profile tools run --rm -T mig-mq-cli create-api-key --role admin --name dev-admin --bootstrap
  local rc=$?
  set -e
  case "$rc" in
    0) say "  위의 mgt_... 키를 저장하세요 (다시 볼 수 없습니다)" ;;
    3) say "  이미 활성 키가 있어 발급하지 않았습니다 (정상)" ;;
    *) fail "create-api-key 실패 (종료코드 $rc)" ;;
  esac
}

case "$cmd" in
  up)
    prepare_env
    ensure_images
    say "db · mig-mq-migrate · mig-mq-api · mig-mq-rest-api · mig-mq-sweeper 기동"
    dc up -d --wait db mig-mq-api mig-mq-rest-api mig-mq-sweeper || fail "기동 실패 (dev_up.sh logs 로 확인)"
    bootstrap
    say "헬스체크"
    "$MIG_SCRIPT_DIR/healthcheck.py" --retries 10 --interval 2 "http://127.0.0.1:${API_PORT}" \
      || fail "mig-mq-api 가 응답하지 않습니다"
    dc ps
    cat <<EOF

mig-mq-api        http://127.0.0.1:${API_PORT}   (/health, /agent/v1)
mig-mq-rest-api   게시하지 않음 — 컨테이너 안에서만 http://mig-mq-rest-api:54000  (/health, /api/v1)
비밀          $SECRETS_DIR
정리          scripts/dev_up.sh down --volumes
EOF
    ;;
  down)
    if [ "$with_volumes" -eq 1 ]; then dc down --volumes --remove-orphans
    else dc down --remove-orphans; fi
    ;;
  ps)     dc ps ;;
  logs)   dc logs --tail 200 "${extra[@]}" ;;
  health) "$MIG_SCRIPT_DIR/healthcheck.py" "http://127.0.0.1:${API_PORT}" ;;
  compose) dc "${extra[@]}" ;;
  *)      die "알 수 없는 명령: $cmd (up|down|ps|logs|health|compose)" ;;
esac
