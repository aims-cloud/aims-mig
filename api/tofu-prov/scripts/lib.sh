#!/usr/bin/env bash
# lib.sh — api/tofu-prov/scripts/* 가 공유하는 함수. 직접 실행하지 않고 source 한다.
#
# 제공:
#   MIG_SCRIPT_DIR / MIG_PROV_ROOT(api/tofu-prov)
#   say / warn / die(2) / fail(1)
#   mig_require <명령>...     필요한 명령이 있는지 확인
#   mig_version / mig_build   버전·빌드 번호 (MIG_VERSION/MIG_BUILD → VERSION/BUILD 파일 → 기본값)
#
# mq_server/scripts/lib.sh 와 같은 함수 이름을 쓰되 루트 변수만 다르다. 두 트리는 서로를
# 참조하지 않는다 — tofu-prov 는 MQ 서버 트리와 아무 파일도 공유하지 않는다.

# shellcheck shell=bash

MIG_SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
MIG_PROV_ROOT=$(cd -- "$MIG_SCRIPT_DIR/.." && pwd -P)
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

# 버전은 이미지 태그와 아티팩트 이름에만 쓴다. 파일이 없으면 기본값으로 계속 진행한다.
mig_version() { printf '%s\n' "${MIG_VERSION:-$(cat "$MIG_PROV_ROOT/VERSION" 2>/dev/null || echo 2.0.0)}"; }
mig_build()   { printf '%s\n' "${MIG_BUILD:-$(cat "$MIG_PROV_ROOT/BUILD" 2>/dev/null || echo 0)}"; }
