#!/usr/bin/env bash
# make_src_manifest.sh — 소스 트리 해시 매니페스트 생성 (REDESIGN_PLAN_v2 §6.2)
#
# 사용법:
#   scripts/make_src_manifest.sh [root] [output]
#     root    소스 트리 루트 (기본: 이 스크립트의 상위 디렉토리 = mq/new_agent)
#     output  매니페스트 파일 경로 (기본: <root>/SRC_MANIFEST.sha256)
#
# 매니페스트 형식:
#   <sha256 64hex><공백 2개><root 기준 상대경로>      ← 파일마다 한 줄, LC_ALL=C 바이트 순 정렬
#   ...
#   src_sha256=<sha256 64hex>                        ← 마지막 줄
#
#   src_sha256 = 마지막 줄을 제외한 목록(위 파일 줄들, 각 줄 LF 종료)의 바이트 sha256.
#   재확인:  grep -v '^src_sha256=' SRC_MANIFEST.sha256 | sha256sum
#   파일 검증(root 에서): grep -v '^src_sha256=' SRC_MANIFEST.sha256 | sha256sum -c
#
# stdout 출력 (key=value):
#   manifest=<매니페스트 절대경로>
#   files=<추적 파일 수>
#   src_sha256=<hex>
#
# 결과는 파일 내용과 상대경로에만 의존한다. mtime·권한·소유자·cwd·find 순회 순서는 반영되지 않는다.
# 정규 파일만 추적한다. 심볼릭 링크는 따라가지 않고 건너뛰며 stderr 로 경고한다.

set -euo pipefail
export LC_ALL=C

# ============================================================================
# 제외 규칙 — 여기 한 곳에서만 관리한다 (§6.1 산출물·비밀·대용량 자산)
# ============================================================================
MANIFEST_NAME="SRC_MANIFEST.sha256"

# 디렉토리 이름(깊이 무관)과 일치하면 그 아래 전체를 제외
EXCLUDE_DIR_NAMES=(
  'build*'          # build/, build-linux/ 등 빌드 디렉토리
  'dist'            # 릴리스 산출물
  'releases'        # 소스 스냅샷 보관소
  '__pycache__'
  '.pytest_cache'
  '.venv'
  'secrets'         # 비밀 (setup_secrets.sh 가 만든 키·토큰)
)

# root 기준 경로와 일치하는 디렉토리 전체를 제외 (앞에 ./ 없이 적는다)
EXCLUDE_DIR_PATHS=(
  'mq_server/module_repository'   # 런타임 데이터(업로드된 모듈·백업)
  'mq_server/resources'           # 런타임 데이터
  'mq_server/docker/image'        # docker save 이미지 tar (대용량)
)

# 파일 이름(깊이 무관, glob)과 일치하면 제외
EXCLUDE_FILE_NAMES=(
  '*.tar' '*.tar.gz' '*.tgz'      # 아카이브
  '*.pyc'
  'agent_consumer'                # agent 실행 바이너리
  '*.so' '*.so.*'                 # 공유 라이브러리
  '.env'                          # 비밀
  '.env.*'                        # 비밀 (.env.dev, .env.prod 등). env.example 은 추적 대상이다
  'credentials.json'              # 비밀
  "$MANIFEST_NAME"                # 매니페스트 출력물 자신
)

# root 기준 경로와 정확히 일치하는 파일만 제외 (앞에 ./ 없이, 다른 깊이의 같은 이름은 영향 없음)
EXCLUDE_FILE_PATHS=(
  'BUILD'                         # 빌드 번호: src_sha256 은 소스 내용만 식별해야 함 (BUILD 는 dist/manifest.json 에 별도 기록)
)

# 경로 glob 과 일치하는 파일을 제외 (find -path 문법, '*' 는 '/' 도 매치)
EXCLUDE_FILE_PATH_GLOBS=(
  '*/docker/env/*.env'            # 비밀 (어느 깊이의 docker/env/ 든)
)
# ============================================================================

die() { echo "make_src_manifest: $*" >&2; exit 2; }

command -v sha256sum >/dev/null || die "sha256sum 이 없습니다"
command -v find      >/dev/null || die "find 가 없습니다"
command -v sort      >/dev/null || die "sort 가 없습니다"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root_arg=${1:-"$script_dir/.."}
[ -d "$root_arg" ] || die "root 디렉토리가 아닙니다: $root_arg"
ROOT=$(cd -- "$root_arg" && pwd -P)

out_arg=${2:-"$ROOT/$MANIFEST_NAME"}
out_dir=$(dirname -- "$out_arg")
[ -d "$out_dir" ] || die "출력 디렉토리가 없습니다: $out_dir"
OUT="$(cd -- "$out_dir" && pwd -P)/$(basename -- "$out_arg")"

# 출력 파일이 root 안의 다른 이름이면 그 경로도 제외한다
extra_out_path=()
case "$OUT" in
  "$ROOT"/*) extra_out_path=(-o -path "./${OUT#"$ROOT"/}") ;;
esac

# find 식 조립: ( 제외 디렉토리 -prune ) -o ( 링크 경고 ) -o ( 정규 파일 && !제외 -print0 )
dir_expr=()
for n in "${EXCLUDE_DIR_NAMES[@]}"; do dir_expr+=(-o -name "$n"); done
for p in "${EXCLUDE_DIR_PATHS[@]}"; do dir_expr+=(-o -path "./$p"); done
file_expr=()
for n in "${EXCLUDE_FILE_NAMES[@]}"; do file_expr+=(-o -name "$n"); done
for p in "${EXCLUDE_FILE_PATHS[@]}"; do file_expr+=(-o -path "./$p"); done
for g in "${EXCLUDE_FILE_PATH_GLOBS[@]}"; do file_expr+=(-o -path "$g"); done
file_expr+=("${extra_out_path[@]}")

work=$(mktemp -d "${TMPDIR:-/tmp}/make_src_manifest.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
paths_file="$work/paths"
list_file="$work/list"
: > "$list_file"

cd -- "$ROOT"

# 1) 대상 경로 수집 — NUL 구분, 바이트 순 정렬 (pipefail 로 find/sort 실패 시 중단)
find . \( -type d \( -false "${dir_expr[@]}" \) -prune \) \
    -o \( \( -type f -o -type l \) ! \( -false "${file_expr[@]}" \) -print0 \) \
  | sort -z > "$paths_file"

# 2) 파일별 내용 해시 (stdin 으로 읽어 sha256sum 의 파일명 escape 영향을 받지 않게 함)
count=0
while IFS= read -r -d '' p; do
  rel=${p#./}
  case "$rel" in
    *$'\n'*|*$'\r'*) die "경로에 개행 문자가 있어 매니페스트에 기록할 수 없습니다: $(printf '%q' "$rel")" ;;
  esac
  if [ -L "$p" ]; then
    echo "make_src_manifest: 경고: 심볼릭 링크는 추적하지 않습니다: $rel" >&2
    continue
  fi
  sum=$(sha256sum < "$p") || die "해시 실패: $rel"
  printf '%s  %s\n' "${sum%% *}" "$rel" >> "$list_file"
  count=$((count + 1))
done < "$paths_file"

# 3) 목록 자체의 해시 = src_sha256, 마지막 줄로 덧붙여 원자적으로 교체
src_sum=$(sha256sum < "$list_file")
src_sha256=${src_sum%% *}
printf 'src_sha256=%s\n' "$src_sha256" >> "$list_file"

tmp_out="${OUT}.tmp.$$"
cp -- "$list_file" "$tmp_out"
chmod 0644 "$tmp_out"
mv -f -- "$tmp_out" "$OUT"

printf 'manifest=%s\n' "$OUT"
printf 'files=%s\n' "$count"
printf 'src_sha256=%s\n' "$src_sha256"
