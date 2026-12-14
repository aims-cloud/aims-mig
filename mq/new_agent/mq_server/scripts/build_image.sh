#!/usr/bin/env bash
# build_image.sh — mig-mq-server 이미지 빌드 (v1 rebuild.sh 대체, 작업계획서 A-3)
#
# 하는 일
#   1) scripts/make_src_manifest.sh (mq/new_agent/scripts/) 로 소스 해시 src_sha256 계산
#   2) VERSION / BUILD 를 읽어 태그 결정
#   3) docker build 로 mig-mq-server
#   4) --save DIR 이면 docker save + SHA256SUMS + manifest.json
#
# tofu-prov 이미지는 여기서 만들지 않는다. 프로비저닝 컨테이너는 rest-api 가 띄우고
# 트리도 api/tofu-prov/ 로 옮겼다 — 빌드는 api/tofu-prov/scripts/build_image.sh.
#
# v1 rebuild.sh 와 다른 점
#   - `latest` 태그를 붙이지 않는다(§6.2: 새 빌드면 반드시 새 이미지). --latest 로 명시할 때만.
#   - 이미지가 4개가 아니라 1개다.
#   - 빌드 인자로 MIG_VERSION/MIG_BUILD/MIG_SRC_SHA256 을 넣어 /health 가 보고하게 한다.
#
# 이미지 태그는 `<version>-b<build>` 다. 계획서의 `<version>+b<build>` 는 Docker 태그 문자
# 규칙([A-Za-z0-9_][A-Za-z0-9._-]*)에 `+` 가 없어 쓸 수 없다. 버전 문자열 자체(`2.0.0+b0`)는
# OCI 라벨 org.opencontainers.image.version 과 MIG_VERSION/MIG_BUILD 로 남는다.
#
# 사용법
#   scripts/build_image.sh                       # mig-mq-server 빌드
#   scripts/build_image.sh --bump-build          # BUILD 를 +1 하고 빌드
#   scripts/build_image.sh --save dist           # tar 로 내보내기(오프라인 배포)
#   scripts/build_image.sh --tag 2.0.0-rc1 --repo-prefix registry.local/mig
#   scripts/build_image.sh --no-prune            # 빌드 캐시 정리를 건너뛴다
#
# 빌드 캐시는 빌드할 때마다 쌓인다(며칠 만에 수 GB). 그래서 빌드가 끝나면 상한을 넘는 만큼
# 정리한다. 상한은 BUILD_CACHE_MAX(기본 2GB), 끄려면 --no-prune.
#
# 종료코드: 0 성공, 1 빌드 실패, 2 사용법·환경 오류

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SERVER_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)          # mq_server/
TREE_ROOT=$(cd -- "$SERVER_ROOT/.." && pwd -P)           # mq/new_agent/
MANIFEST_TOOL="$TREE_ROOT/scripts/make_src_manifest.sh"

TMPDIRS=()
cleanup() { [ ${#TMPDIRS[@]} -eq 0 ] || rm -rf -- "${TMPDIRS[@]}"; }
trap cleanup EXIT

die() { echo "build_image: $*" >&2; exit 2; }
fail() { echo "build_image: $*" >&2; exit 1; }
say() { echo "[build_image] $*"; }

usage() {
# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# 2026-10-06 에 저장소 전체를 재니 `sed -n '2,Np'` 를 쓰는 13곳 중 **9곳이 어긋나** 있었다.
# 넘친 쪽은 `set -euo pipefail` 같은 코드 줄을 도움말의 일부로 내보내고, 잘린 쪽은 마지막
# 절을 조용히 버린다. **그때는 맞던 숫자가 머리말이 자라거나 줄며 거짓이 된다** —
# 어느 쪽도 아무 말을 하지 않으므로 알아차리기 어렵다.
# 숫자가 더 짧아 보여도 되돌리지 마라.
  awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
  exit "${1:-2}"
}

tag=""
repo_prefix=""
save_dir=""
bump_build=0
want_latest=0
want_prune=1
BUILD_CACHE_MAX=${BUILD_CACHE_MAX:-2GB}
no_manifest=0

while [ $# -gt 0 ]; do
  case "$1" in
    --bump-build)       bump_build=1 ;;
    --latest)           want_latest=1 ;;
    --no-prune)         want_prune=0 ;;
    --no-manifest)      no_manifest=1 ;;
    --tag)              [ $# -ge 2 ] || die "--tag 에 값이 없습니다"; tag=$2; shift ;;
    --repo-prefix)      [ $# -ge 2 ] || die "--repo-prefix 에 값이 없습니다"; repo_prefix=${2%/}; shift ;;
    --save)             [ $# -ge 2 ] || die "--save 에 값이 없습니다"; save_dir=$2; shift ;;
    -h|--help)          usage 0 ;;
    *)                  die "알 수 없는 인자: $1 (--help)" ;;
  esac
  shift
done

command -v docker >/dev/null || die "docker 가 없습니다"
docker info >/dev/null 2>&1 || die "docker 데몬에 접근할 수 없습니다 (docker 그룹 확인)"

# --- 버전 ---------------------------------------------------------------
[ -f "$TREE_ROOT/VERSION" ] || die "VERSION 파일이 없습니다: $TREE_ROOT/VERSION"
version=$(tr -d ' \t\r\n' < "$TREE_ROOT/VERSION")
build_no=0
if [ -f "$TREE_ROOT/BUILD" ]; then build_no=$(tr -d ' \t\r\n' < "$TREE_ROOT/BUILD"); fi
[ -n "$version" ] || die "VERSION 이 비어 있습니다"
case "$build_no" in (*[!0-9]*|"") die "BUILD 가 숫자가 아닙니다: $build_no" ;; esac

if [ "$bump_build" -eq 1 ]; then
  build_no=$((build_no + 1))
  printf '%s\n' "$build_no" > "$TREE_ROOT/BUILD"
  say "BUILD → $build_no ($TREE_ROOT/BUILD)"
fi

[ -n "$tag" ] || tag="${version}-b${build_no}"
case "$tag" in
  [A-Za-z0-9_]*) : ;;
  *) die "태그 첫 글자는 영숫자나 _ 여야 합니다: $tag" ;;
esac
case "$tag" in
  *[!A-Za-z0-9._-]*) die "Docker 태그에 쓸 수 없는 문자가 있습니다: $tag (+ 는 불가)" ;;
esac

server_image="mig-mq-server:${tag}"
if [ -n "$repo_prefix" ]; then
  server_image="${repo_prefix}/${server_image}"
fi

# --- 소스 해시 ----------------------------------------------------------
src_sha256=unknown
manifest_file=""
if [ "$no_manifest" -eq 1 ]; then
  say "매니페스트 생략 (--no-manifest): src_sha256=unknown"
elif [ -x "$MANIFEST_TOOL" ]; then
  manifest_dir=$(mktemp -d "${TMPDIR:-/tmp}/mig-build.XXXXXX")
  TMPDIRS+=("$manifest_dir")
  manifest_file="$manifest_dir/SRC_MANIFEST.sha256"
  out=$("$MANIFEST_TOOL" "$TREE_ROOT" "$manifest_file") || fail "소스 매니페스트 생성 실패"
  src_sha256=$(printf '%s\n' "$out" | sed -n 's/^src_sha256=//p')
  files=$(printf '%s\n' "$out" | sed -n 's/^files=//p')
  say "소스 매니페스트: files=$files src_sha256=$src_sha256"
else
  say "경고: $MANIFEST_TOOL 이 없어 src_sha256=unknown 으로 빌드합니다" >&2
fi

say "version=$version build=$build_no tag=$tag"

# --- mig-mq-server ----------------------------------------------------------
say "빌드 $server_image (컨텍스트 $SERVER_ROOT)"
docker build \
  -f "$SERVER_ROOT/Dockerfile" \
  -t "$server_image" \
  --build-arg "MIG_VERSION=$version" \
  --build-arg "MIG_BUILD=$build_no" \
  --build-arg "MIG_SRC_SHA256=$src_sha256" \
  "$SERVER_ROOT" || fail "mig-mq-server 빌드 실패"
[ "$want_latest" -eq 0 ] || docker tag "$server_image" "${server_image%:*}:latest"

# --- 저장 ---------------------------------------------------------------
if [ -n "$save_dir" ]; then
  mkdir -p "$save_dir"
  save_dir=$(cd -- "$save_dir" && pwd -P)
  artifacts=()
  for img in "$server_image"; do
    base=${img##*/}; base=${base%%:*}
    out="$save_dir/${base}-${tag}.tar"
    say "docker save → $out"
    docker save "$img" -o "$out" || fail "docker save 실패: $img"
    artifacts+=("$out")
  done
  ( cd "$save_dir" && sha256sum "${artifacts[@]##*/}" > SHA256SUMS )
  {
    printf '{\n'
    printf '  "version": "%s",\n' "$version"
    printf '  "build": "%s",\n' "$build_no"
    printf '  "tag": "%s",\n' "$tag"
    printf '  "src_sha256": "%s",\n' "$src_sha256"
    printf '  "built_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '  "artifacts": ['
    sep=""
    for a in "${artifacts[@]}"; do
      printf '%s\n    {"name": "%s", "sha256": "%s", "size": %s}' \
        "$sep" "${a##*/}" "$(sha256sum "$a" | cut -d' ' -f1)" "$(stat -c %s "$a")"
      sep=","
    done
    printf '\n  ]\n}\n'
  } > "$save_dir/manifest.json"
  [ -z "$manifest_file" ] || cp -- "$manifest_file" "$save_dir/SRC_MANIFEST.sha256"
  say "저장 완료: $save_dir (SHA256SUMS, manifest.json)"
fi

# --- 빌드 캐시 정리 -------------------------------------------------------
# 빌드마다 중간 레이어가 쌓여 디스크를 채운다(2026-09-21 실측: 나흘 만에 3.7GB).
# 상한을 넘는 만큼만 지우므로 다음 빌드의 캐시 적중은 대체로 유지된다.
if [ "$want_prune" -eq 1 ]; then
  if before=$(docker system df --format '{{.Type}} {{.Size}}' 2>/dev/null | sed -n 's/^Build Cache //p'); then
    docker builder prune -f --max-used-space "$BUILD_CACHE_MAX" >/dev/null 2>&1 \
      || docker builder prune -f --keep-storage "$BUILD_CACHE_MAX" >/dev/null 2>&1 \
      || say "경고: 빌드 캐시 정리를 건너뜁니다(권한 또는 옵션 미지원)" >&2
    after=$(docker system df --format '{{.Type}} {{.Size}}' 2>/dev/null | sed -n 's/^Build Cache //p')
    say "빌드 캐시 ${before:-?} → ${after:-?} (상한 $BUILD_CACHE_MAX, 끄려면 --no-prune)"
  fi
fi

say "완료"
say "  $server_image"
