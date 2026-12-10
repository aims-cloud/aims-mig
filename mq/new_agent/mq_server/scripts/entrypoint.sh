#!/usr/bin/env bash
# entrypoint.sh — mig-mq-server 이미지의 ENTRYPOINT (`/usr/local/bin/mig-entrypoint`).
#
# 첫 인자가 아래 역할 이름이면 그 역할의 실제 명령으로 바꿔 exec 한다.
# 역할 이름이 아니면 인자를 그대로 exec 하므로 `docker run mig-mq-server python -m mig_mq_server.cli --help`
# 같은 임의 명령도 그대로 동작한다.
#
#   api            uvicorn mig_mq_server.api.main:create_app --factory --host 0.0.0.0 --port 8000
#   rest-api       python -m mig_mq_server.api.internal_main      (bind: MIG_INTERNAL_API_HOST/PORT)
#   sweeper        python -m mig_mq_server.workers sweeper
#   migrate        python -m mig_mq_server.migrations.migrate
#   cli            python -m mig_mq_server.cli
#   health         mig-healthcheck (컨테이너 안에서 /health 확인)
#
# 2026-09-18 설계 변경으로 module-runner·provisioner 역할은 없어졌다. 프로비저닝은
# rest-api 가 띄우는 tofu-prov 컨테이너가 맡는다 — 트리는 api/tofu-prov/ 다.
# 옛 internal-api 역할은 rest-api 로 이름과 용도가 바뀌었다(/internal/v1 → /api/v1).
# 옛 이름은 없앴다 — `internal-api` 로 부르면 그런 명령이 없다는 오류가 난다.
#
# 역할 뒤에 붙인 인자는 그대로 전달된다: `api --host 127.0.0.1 --proxy-headers`.
#
# 호스트에서도 같은 매핑을 쓰려고 scripts/run_local.sh 가 이 파일을 재사용한다.
# 그때는 PYTHON_BIN 으로 venv 의 python 을 지정한다.
#
# 종료코드: 실행한 명령의 종료코드. 사용법 오류 2.

set -euo pipefail

PY=${PYTHON_BIN:-python3}

usage() {
  cat >&2 <<'EOF'
usage: <role> [extra args...]   |   <any command>

roles:
  api            공개 API (VM /agent/v1 + /health), 기본 0.0.0.0:8000
  rest-api       rest-api 전용 API (/api/v1 + /health),
                 bind 는 MIG_INTERNAL_API_HOST:MIG_INTERNAL_API_PORT (기본 127.0.0.1:54000)
  sweeper        redeliver · expire · report_retry · cleanup 워커
  migrate        스키마 마이그레이션 (1회성, MIG_MIGRATE_DB_* → MIG_DB_*)
  cli            관리 CLI (create-api-key)
  health         /health 확인 (컨테이너 헬스체크용)
EOF
  exit 2
}

[ $# -gt 0 ] || usage

role=$1
shift

case "$role" in
  api)
    # TLS 는 프록시가 끝낸다(api/main.py). 컨테이너는 평문 HTTP 로 듣고,
    # 외부 노출 범위는 compose 의 ports 바인드 주소로 제한한다(결정 D5).
    #
    # 설정 검사를 먼저 한다. uvicorn --factory 는 팩토리 안의 ConfigError 를 그대로
    # 역추적과 함께 던지고 종료코드 1 로 죽는다. 다른 역할(rest-api/sweeper)은
    # "error: ..." 한 줄 + 종료코드 2 이므로 여기서 맞춰 준다.
    "$PY" -c 'import sys
from mig_mq_server.core.config import ConfigError, load_api_config, load_config
try:
    load_api_config(); load_config()
except ConfigError as exc:
    print("error: %s" % exc, file=sys.stderr); sys.exit(2)' || exit $?
    has_host=0
    for a in "$@"; do [ "$a" = "--host" ] && has_host=1; done
    if [ "$has_host" -eq 0 ]; then
      set -- --host 0.0.0.0 --port 8000 "$@"
    fi
    exec "$PY" -m uvicorn mig_mq_server.api.main:create_app --factory "$@"
    ;;
  rest-api)
    # bind 주소는 MIG_INTERNAL_API_HOST/PORT 가 정한다. compose 에서는 rest-api 컨테이너가
    # 닿아야 하므로 0.0.0.0 으로 두고, 호스트 포트로는 절대 게시하지 않는다.
    exec "$PY" -m mig_mq_server.api.internal_main "$@"
    ;;
  sweeper)
    exec "$PY" -m mig_mq_server.workers sweeper "$@"
    ;;
  migrate)
    exec "$PY" -m mig_mq_server.migrations.migrate "$@"
    ;;
  cli)
    exec "$PY" -m mig_mq_server.cli "$@"
    ;;
  health)
    exec mig-healthcheck "$@"
    ;;
  -h|--help|help)
    usage
    ;;
  -*)
    # 옵션으로 시작하면 역할을 빠뜨린 것이다. 1회성 서비스에 인자를 덧붙이고 싶으면
    # compose 에서 command 가 아니라 entrypoint 로 역할을 고정한다:
    #   entrypoint: ["/usr/local/bin/mig-entrypoint", "migrate"]
    #   docker compose run --rm mig-mq-migrate --status
    echo "역할 이름이 필요합니다 (받은 값: $role)" >&2
    usage
    ;;
  *)
    exec "$role" "$@"
    ;;
esac
