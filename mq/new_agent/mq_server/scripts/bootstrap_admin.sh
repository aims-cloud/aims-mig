#!/usr/bin/env bash
# bootstrap_admin.sh — 설치 1회 절차 (v1 bootstrap_infra.sh 의 "최초 1회" 부분만 대체)
#
# v1 과 달리 인프라를 설치하지 않는다. DB·컨테이너 기동은 전부 compose 몫이다.
# 여기서 하는 것은 서버가 처음 쓸 수 있게 만드는 두 가지뿐이다:
#   1) 마이그레이션 적용        (scripts/migrate.sh)
#   2) 초기 관리자 API 키 발급   (create-api-key --bootstrap)
#
# 2026-09-18 설계 변경으로 3단계였던 runner 자격증명 발급은 없어졌다. runner 가 없다
# (RESTRUCTURE_PLAN_2026-09-21 §1.3).
#
# 재실행해도 안전하다:
#   - 마이그레이션은 이미 적용된 버전을 건너뛴다.
#   - --bootstrap 은 활성 키가 하나라도 있으면 종료코드 3 으로 거부한다 → 정상으로 처리한다.
#
# 관리자 키는 화면에 한 번만 나온다. 저장하지 않는다(운영자가 직접 보관).
#
# 사용법
#   scripts/bootstrap_admin.sh
#   scripts/bootstrap_admin.sh --env-file .env.prod
#   scripts/bootstrap_admin.sh --skip-migrate
#   scripts/bootstrap_admin.sh --admin-name ops-admin
#
# 종료코드: 0 성공(또는 이미 되어 있음), 1 실패, 2 사용법·설정 오류.

set -euo pipefail
MIG_PROG=bootstrap_admin.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

env_file=$(mig_default_env_file)
admin_name=ops-admin
skip_migrate=0

while [ $# -gt 0 ]; do
  case "$1" in
    --env-file)     [ $# -ge 2 ] || die "--env-file 에 값이 없습니다"; env_file=$2; shift ;;
    --admin-name)   [ $# -ge 2 ] || die "--admin-name 에 값이 없습니다"; admin_name=$2; shift ;;
    --skip-migrate) skip_migrate=1 ;;
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
    -h|--help)      awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)              die "알 수 없는 인자: $1" ;;
  esac
  shift
done

mig_load_env "$env_file"
[ -z "$env_file" ] || say "env: $env_file"
py=$(mig_python)
cd -- "$MIG_SERVER_ROOT"

# --- 1) 마이그레이션 ----------------------------------------------------
if [ "$skip_migrate" -eq 1 ]; then
  say "1/2 마이그레이션 생략 (--skip-migrate)"
else
  say "1/2 마이그레이션"
  args=()
  [ -z "$env_file" ] || args+=(--env-file "$env_file")
  "$MIG_SCRIPT_DIR/migrate.sh" "${args[@]}" || fail "마이그레이션 실패 — 위 안내를 보세요"
fi

# --- 2) 초기 관리자 키 --------------------------------------------------
say "2/2 초기 관리자 API 키 ($admin_name)"
set +e
"$py" -m mig_mq_server.cli create-api-key --role admin --name "$admin_name" --bootstrap
rc=$?
set -e
case "$rc" in
  0) say "    발급했습니다. 위의 mgt_... 키를 지금 저장하세요 (다시 볼 수 없습니다)." ;;
  3) say "    이미 활성 API 키가 있어 발급하지 않았습니다 (정상)." ;;
  *) fail "create-api-key 실패 (종료코드 $rc)" ;;
esac

cat <<EOF

완료.

확인 (공개 API 는 /agent/v1 만, /api/v1 은 rest-api 전용 리스너 54000 에 있다):
  scripts/healthcheck.py http://127.0.0.1:8000
  curl -H "X-API-Key: <위의 mgt_...>" http://127.0.0.1:54000/api/v1/commands
EOF
