#!/usr/bin/env bash
# run_tests.sh — mig_mq_server 테스트 실행 래퍼
#
# DB 테스트는 일회용 mariadb:11 컨테이너를 스스로 띄웠다가 지운다(mig_mq_server/tests/test_schema_db.py).
# 그래서 docker 데몬이 필요하다.
#
#   MIG_TEST_REQUIRE_DOCKER=1   docker 가 없으면 skip 이 아니라 실패 (기본값)
#
# CDC 스위치는 없앴다: job 이벤트 outbox 가 폐기되어 Debezium 테스트 자체가 사라졌다
#
# OpenTofu 테스트는 여기에 없다. 프로비저닝이 api/tofu-prov/ 로 옮겨졌다 —
#   cd api/tofu-prov && MIG_TEST_REQUIRE_TOFU=1 MIG_TEST_TOFU_BIN=<경로> python -m pytest -q tests
#
# 사용법
#   scripts/run_tests.sh                       # docker 필수
#   scripts/run_tests.sh --no-docker           # docker 가 없으면 skip 허용
#   scripts/run_tests.sh -k test_config        # 나머지 인자는 pytest 로 그대로
#
# 종료코드: pytest 그대로.

set -euo pipefail
MIG_PROG=run_tests.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

: "${MIG_TEST_REQUIRE_DOCKER:=1}"

pytest_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --no-docker) MIG_TEST_REQUIRE_DOCKER=0 ;;
    -h|--help)  sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)          pytest_args+=("$1") ;;
  esac
  shift
done

export MIG_TEST_REQUIRE_DOCKER
export PYTHONDONTWRITEBYTECODE=1

py=$(mig_python)
cd -- "$MIG_SERVER_ROOT"
say "$py -m pytest ${pytest_args[*]:--q} mig_mq_server/tests"
exec "$py" -m pytest -p no:cacheprovider "${pytest_args[@]:--q}" -rs mig_mq_server/tests
