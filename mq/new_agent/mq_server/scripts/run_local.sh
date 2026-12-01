#!/usr/bin/env bash
# run_local.sh — Docker 없이 호스트에서 서비스 하나를 띄운다 (v1 run_api_server.sh / run_worker.sh 대체)
#
# 개발·디버그 전용이다. 운영은 compose 가 mig-mq-server 이미지를 띄운다
#
# 역할 이름과 실제 명령의 대응은 이미지 엔트리포인트(scripts/entrypoint.sh)와 같은 것을 쓴다
# — 한쪽만 바뀌어 어긋나는 일이 없도록 이 스크립트가 그 파일을 그대로 exec 한다.
#
# 사용법
#   scripts/run_local.sh api                       # 0.0.0.0:8000
#   scripts/run_local.sh api --host 127.0.0.1 --port 8000 --reload
#   scripts/run_local.sh rest-api                  # MIG_INTERNAL_API_HOST:PORT
#   scripts/run_local.sh sweeper
#   scripts/run_local.sh cli create-api-key --role admin --name ops-admin --bootstrap
#   scripts/run_local.sh --env-file .env.dev api
#
# v1 과 다른 점: docker/env/api.env 를 기본으로 읽지 않는다(그 파일에는 실제 비밀이 들어 있다).
# 기본 env 파일은 mq_server/.env 이며 없으면 현재 환경변수만 쓴다.
#
# 종료코드: 실행한 프로세스 그대로. 사용법 오류 2.

set -euo pipefail
MIG_PROG=run_local.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

env_file=$(mig_default_env_file)
while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) [ $# -ge 2 ] || die "--env-file 에 값이 없습니다"; env_file=$2; shift 2 ;;
    --no-env)   env_file=""; shift ;;
    --python)   [ $# -ge 2 ] || die "--python 에 값이 없습니다"; PYTHON_BIN=$2; shift 2 ;;
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
    -h|--help)  awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)          break ;;
  esac
done

[ $# -gt 0 ] || die "역할을 지정하세요: api | rest-api | sweeper | migrate | cli"

mig_load_env "$env_file"
[ -z "$env_file" ] || say "env: $env_file"

PYTHON_BIN=$(mig_python)
export PYTHON_BIN
say "python: $PYTHON_BIN"

cd -- "$MIG_SERVER_ROOT"
export PYTHONPATH="$MIG_SERVER_ROOT${PYTHONPATH:+:$PYTHONPATH}"
exec "$MIG_SCRIPT_DIR/entrypoint.sh" "$@"
