#!/usr/bin/env bash
# migrate.sh — 스키마 마이그레이션 (v1 migrate_db.sh / setup_db.sh 의 스키마 import 대체)
#
# v1 과 다른 점: unix socket·root 기본값이 없다. 접속은 TCP 이고 계정은 MIG_MIGRATE_DB_*
# (없으면 MIG_DB_*)가 정한다. 적용 대상은 mig_mq_server/migrations/NNNN_*.sql 이고 이력·체크섬·
# GET_LOCK 은 migrate.py 가 관리한다.
#
# 사용법
#   scripts/migrate.sh                 # 남은 마이그레이션 적용
#   scripts/migrate.sh --status        # 적용/미적용 목록
#   scripts/migrate.sh --dry-run       # 무엇이 실행될지만
#   scripts/migrate.sh --env-file .env.prod
#   scripts/migrate.sh --compose [--compose-file f] [--service mig-mq-migrate] -- --status
#                                      # 호스트에 파이썬이 없을 때 compose 의 1회성 서비스로 실행
#
# 종료코드: migrate.py 그대로 (0 성공, 2 설정 오류, 그 외 실패). 사용법 오류 2.

set -euo pipefail
MIG_PROG=migrate.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

env_file=$(mig_default_env_file)
use_compose=0
compose_file=""
service=mig-mq-migrate
args=()

while [ $# -gt 0 ]; do
  case "$1" in
    --env-file)     [ $# -ge 2 ] || die "--env-file 에 값이 없습니다"; env_file=$2; shift ;;
    --compose)      use_compose=1 ;;
    --compose-file) [ $# -ge 2 ] || die "--compose-file 에 값이 없습니다"; compose_file=$2; use_compose=1; shift ;;
    --service)      [ $# -ge 2 ] || die "--service 에 값이 없습니다"; service=$2; shift ;;
    --)             shift; args+=("$@"); break ;;
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
    -h|--help)      awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)              args+=("$1") ;;
  esac
  shift
done

hint_on_failure() {
  cat >&2 <<'EOF'

migrate.sh: 마이그레이션이 실패했습니다. 자주 나오는 원인:

  * "v1 tables" / 기존 테이블 충돌
      대상 DB 에 v1 스키마(job_detail, job_info, module_info, server_basic,
      server_module_info)가 남아 있으면 0001 이 한 statement 도 실행하지 않고 거부한다
      (mig_mq_server/migrations/migrate.py 의 V1_TABLES). DDL 은 statement 마다 커밋되므로
      반쯤 만들어진 스키마를 남기지 않으려는 의도적 거부다.
      → db/init/20-mq-schema.sql 에서 v1 테이블 생성을 걷어내고 DB 볼륨을
        다시 만들거나, 남은 v1 테이블을 직접 정리해야 한다(요구 R3).

  * dirty 상태 (schema_migration 에 applying/failed 행)
      앞선 실행이 중간에 죽었다는 뜻이다. 스키마를 사람이 확인해 복구한 뒤 그 행을 지운다.

  * 설정 오류(종료코드 2)
      누락된 변수 이름이 모두 출력된다. MIG_MIGRATE_DB_* 가 없으면 MIG_DB_* 를 쓴다.
EOF
}

if [ "$use_compose" -eq 1 ]; then
  mig_require docker
  compose=(docker compose)
  [ -z "$compose_file" ] || compose+=(-f "$compose_file")
  say "docker compose run --rm $service ${args[*]:-}"
  set +e
  "${compose[@]}" run --rm "$service" "${args[@]}"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || hint_on_failure
  exit "$rc"
fi

mig_load_env "$env_file"
[ -z "$env_file" ] || say "env: $env_file"
py=$(mig_python)
cd -- "$MIG_SERVER_ROOT"
say "$py -m mig_mq_server.migrations.migrate ${args[*]:-}"
set +e
"$py" -m mig_mq_server.migrations.migrate "${args[@]}"
rc=$?
set -e
[ "$rc" -eq 0 ] || hint_on_failure
exit "$rc"
