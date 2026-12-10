#!/usr/bin/env bash
# lib.sh — mq_server/scripts/* 가 공유하는 함수. 직접 실행하지 않고 source 한다.
#
# 제공:
#   MIG_SCRIPT_DIR / MIG_SERVER_ROOT(mq_server) / MIG_TREE_ROOT(mq/new_agent)
#   say / warn / die(2) / fail(1)
#   mig_load_env <파일>       env 파일을 export 하며 읽는다 (없으면 조용히 통과)
#   mig_default_env_file      기본 env 파일 경로 (mq_server/.env, 없으면 빈 문자열)
#   mig_python                쓸 파이썬 경로 (PYTHON_BIN → .venv → venv → python3)
#   mig_secrets_dir           mq_server/secrets
#   mig_require <명령>...     필요한 명령이 있는지 확인

# shellcheck shell=bash

MIG_SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
MIG_SERVER_ROOT=$(cd -- "$MIG_SCRIPT_DIR/.." && pwd -P)
MIG_TREE_ROOT=$(cd -- "$MIG_SERVER_ROOT/.." && pwd -P)
MIG_PROG=${MIG_PROG:-$(basename -- "${BASH_SOURCE[1]:-mig}")}

say()  { echo "[${MIG_PROG%.sh}] $*"; }
warn() { echo "${MIG_PROG%.sh}: $*" >&2; }
die()  { echo "${MIG_PROG%.sh}: $*" >&2; exit 2; }   # 사용법·환경 오류
fail() { echo "${MIG_PROG%.sh}: $*" >&2; exit 1; }   # 실행 실패

mig_require() {
  local missing=()
  local c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [ ${#missing[@]} -eq 0 ] || die "필요한 명령이 없습니다: ${missing[*]}"
}

mig_default_env_file() {
  if [ -n "${MIG_ENV_FILE:-}" ]; then printf '%s\n' "$MIG_ENV_FILE"
  elif [ -f "$MIG_SERVER_ROOT/.env" ]; then printf '%s\n' "$MIG_SERVER_ROOT/.env"
  else printf '\n'; fi
}

# env 파일을 export 하며 읽는다. 이미 환경에 있는 값이 우선하도록 하지 않는다
# (compose 와 같은 규칙: 파일이 기준, 필요하면 명령줄 앞에 VAR=... 를 붙인다).
mig_load_env() {
  local file=$1
  [ -n "$file" ] || return 0
  [ -f "$file" ] || die "env 파일이 없습니다: $file"
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
}

mig_python() {
  if [ -n "${PYTHON_BIN:-}" ]; then printf '%s\n' "$PYTHON_BIN"; return 0; fi
  local c
  for c in "$MIG_SERVER_ROOT/.venv/bin/python" "$MIG_SERVER_ROOT/venv/bin/python" \
           "$MIG_TREE_ROOT/.venv/bin/python" "$MIG_TREE_ROOT/venv/bin/python"; do
    [ -x "$c" ] && { printf '%s\n' "$c"; return 0; }
  done
  command -v python3 >/dev/null || die "python3 이 없습니다 (PYTHON_BIN 으로 지정하세요)"
  command -v python3
}

mig_secrets_dir() { printf '%s\n' "${MIG_SECRETS_DIR:-$MIG_SERVER_ROOT/secrets}"; }
