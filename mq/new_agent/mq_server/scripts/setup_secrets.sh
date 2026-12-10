#!/usr/bin/env bash
# setup_secrets.sh — 비밀 파일 생성 (RESTRUCTURE_PLAN_2026-09-21 §1.4)
#
# mq_server/secrets/ (0700) 아래에 0600 파일로 만든다:
#   mig_secret_key          base64(32바이트 난수). MIG_SECRET_KEY_FILE 이 가리킨다.
#   db_password            DB 비밀번호(난수). --db-password 로 기존 값을 넣을 수도 있다.
#   restapi.token          MQ → rest-api 보고에 쓰는 bearer 토큰. rest-api 가 발급하므로
#                          자리만 만들고 비워 둔다. MIG_RESTAPI_TOKEN_FILE 이 가리킨다.
#
# 2026-09-18 설계 변경으로 runner_module.token · runner_provisioner.token 은 없어졌다.
# runner 가 없다. 이미 만들어 둔 파일이 있으면 지우지 않되 쓰이지 않는다.
#
# 멱등하다: 이미 있는 파일은 절대 덮어쓰지 않는다. 값도 화면에 찍지 않는다.
# 이 디렉토리는 백업 대상이다.
#
# 사용법
#   scripts/setup_secrets.sh
#   scripts/setup_secrets.sh --dir /etc/mig/secrets
#   scripts/setup_secrets.sh --db-password -        # stdin 에서 읽어 저장
#   scripts/setup_secrets.sh --check                # 무엇이 있고 없는지만 보고
#
# 종료코드: 0 정상(새로 만들었거나 이미 있음), 2 오류.

set -euo pipefail
MIG_PROG=setup_secrets.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

dir=$(mig_secrets_dir)
check_only=0
db_password_src=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)         [ $# -ge 2 ] || die "--dir 에 값이 없습니다"; dir=$2; shift ;;
    --db-password) [ $# -ge 2 ] || die "--db-password 에 값이 없습니다"; db_password_src=$2; shift ;;
    --check)       check_only=1 ;;
    -h|--help)     sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)             die "알 수 없는 인자: $1" ;;
  esac
  shift
done

FILES=(mig_secret_key db_password restapi.token)

if [ "$check_only" -eq 1 ]; then
  [ -d "$dir" ] || { say "없음: $dir"; exit 0; }
  for f in "${FILES[@]}"; do
    if [ -s "$dir/$f" ]; then say "있음  $f ($(stat -c %a "$dir/$f"))"
    elif [ -e "$dir/$f" ]; then say "빈값  $f"
    else say "없음  $f"; fi
  done
  exit 0
fi

py=$(mig_python)

mkdir -p -- "$dir"
chmod 0700 -- "$dir"
say "디렉토리: $dir (0700)"

file_mode() { echo 0600; }

new_file() {  # new_file <이름> <값을 stdout 으로 내는 명령...>
  local name=$1; shift
  local path="$dir/$name"
  local mode; mode=$(file_mode "$name")
  if [ -e "$path" ]; then
    say "유지  $name (이미 있음 — 덮어쓰지 않습니다)"
    return 0
  fi
  local tmp="$path.tmp.$$"
  ( umask 077; "$@" > "$tmp" )
  chmod "$mode" -- "$tmp"
  mv -n -- "$tmp" "$path" 2>/dev/null || true
  if [ -e "$tmp" ]; then
    rm -f -- "$tmp"
    say "유지  $name (동시 생성 감지 — 덮어쓰지 않았습니다)"
    return 0
  fi
  say "생성  $name ($mode)"
}

# base64(32바이트) — config.decode_secret_key 가 그대로 받는 형식
gen_secret_key() { "$py" -c "import base64,os,sys; sys.stdout.write(base64.b64encode(os.urandom(32)).decode())"; }
gen_password()   { "$py" -c "import secrets,sys; sys.stdout.write(secrets.token_urlsafe(24))"; }
empty()          { : ; }

new_file mig_secret_key gen_secret_key

if [ "$db_password_src" = "-" ]; then
  read_stdin() { cat; }
  new_file db_password read_stdin
elif [ -n "$db_password_src" ]; then
  print_arg() { printf '%s' "$db_password_src"; }
  new_file db_password print_arg
else
  new_file db_password gen_password
fi

# rest-api 보고 토큰은 rest-api 쪽이 발급한다. 자리만 만들어 둔다.
# 비어 있으면 MIG_RESTAPI_URL 을 주지 않으면 된다 — sweeper 의 report_retry 가
# 아무 일도 하지 않고 보고 행은 pending 으로 쌓인다(계획서 §8).
new_file restapi.token empty

cat <<EOF

다음 단계
  1) .env 에 값을 연결한다 (파일 경로로 주는 쪽을 권장):
       MIG_SECRET_KEY_FILE=$dir/mig_secret_key
       MIG_DB_PASSWORD_FILE=$dir/db_password
       MIG_RESTAPI_TOKEN_FILE=$dir/restapi.token   # MIG_RESTAPI_URL 과 함께 줄 때만
  2) scripts/bootstrap_admin.sh 로 마이그레이션 + 초기 관리자 키 발급
  3) $dir 를 백업한다.
EOF
