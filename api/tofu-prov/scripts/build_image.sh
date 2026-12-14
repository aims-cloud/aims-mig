#!/usr/bin/env bash
# build_image.sh — tofu-prov 이미지를 빌드한다 (TOFU_PROV.md "이미지 빌드")
#
# 하는 일
#   1) OpenTofu zip 을 준비하고 sha256 을 확인한다 (인터넷이 없으면 --tofu-zip)
#   2) template.json 에서 provider 조합을 뽑아 라벨 com.mig.tf_providers 로 굽는다
#   3) docker build (빌드 컨텍스트 = api/tofu-prov, provider 미러는 .dockerignore 가 뺀다)
#
# 사용법
#   scripts/build_image.sh                                  # tofu-prov:<VERSION>-b<BUILD>
#   scripts/build_image.sh --tag dev
#   scripts/build_image.sh --tofu-zip /path/tofu_1.12.6_linux_amd64.zip    # 폐쇄망
#   scripts/build_image.sh --latest                         # :latest 도 함께 붙인다
#
# 종료코드: 0 성공, 1 빌드 실패, 2 사용법·환경 오류

set -euo pipefail
MIG_PROG=build_image.sh
# shellcheck source=lib.sh
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

TOFU_VERSION=${TOFU_VERSION:-1.12.6}
TOFU_SHA256=${TOFU_SHA256:-5dc43da4f750f33873dc25e94587128709e819e544b7be9016b255316153c3a8}
TOFU_URL_BASE=${TOFU_URL_BASE:-https://github.com/opentofu/opentofu/releases/download}
IMAGE=${MIG_PROV_IMAGE:-tofu-prov}

tag=""
tofu_zip=""
want_latest=0

# 도움말은 머리말 전체를 그대로 쓴다. **줄 번호를 박지 않는다** — 박아 두면 머리말이 자라거나
# 줄어들 때 조용히 틀린다(2026-10-06 전수 점검: 이 저장소 13곳 중 9곳이 어긋나 있었고, 넘친
# 쪽은 `set -eu` 같은 코드가 도움말처럼 보여 읽는 사람이 자기를 의심하게 된다). 주석이
# 끝나는 곳까지 읽으면 머리말이 바뀌어도 따라온다.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --tag)           [ $# -ge 2 ] || die "--tag 에 값이 없습니다"; tag=$2; shift ;;
    --image)         [ $# -ge 2 ] || die "--image 에 값이 없습니다"; IMAGE=$2; shift ;;
    --tofu-zip)      [ $# -ge 2 ] || die "--tofu-zip 에 값이 없습니다"; tofu_zip=$2; shift ;;
    --tofu-version)  [ $# -ge 2 ] || die "--tofu-version 에 값이 없습니다"; TOFU_VERSION=$2; shift ;;
    --tofu-sha256)   [ $# -ge 2 ] || die "--tofu-sha256 에 값이 없습니다"; TOFU_SHA256=$2; shift ;;
    --latest)        want_latest=1 ;;
    -h|--help)       usage 0 ;;
    *)               die "알 수 없는 인자: $1" ;;
  esac
  shift
done

mig_require docker python3 sha256sum
version=$(mig_version); build=$(mig_build)
[ -n "$tag" ] || tag="${version}-b${build}"
image="${IMAGE}:${tag}"

tofu_dir=$(mktemp -d "${TMPDIR:-/tmp}/mig-tofu.XXXXXX")
trap 'rm -rf -- "$tofu_dir"' EXIT
zip_name="tofu_${TOFU_VERSION}_linux_amd64.zip"
if [ -n "$tofu_zip" ]; then
  [ -f "$tofu_zip" ] || die "--tofu-zip 파일이 없습니다: $tofu_zip"
  cp -- "$tofu_zip" "$tofu_dir/$zip_name"
else
  url="${TOFU_URL_BASE}/v${TOFU_VERSION}/${zip_name}"
  say "OpenTofu 내려받기: $url"
  command -v curl >/dev/null || die "curl 이 없습니다 (--tofu-zip 으로 미리 받은 파일을 주세요)"
  curl -fsSL --retry 3 -o "$tofu_dir/$zip_name" "$url" \
    || fail "OpenTofu 내려받기 실패. 폐쇄망이면 --tofu-zip 을 쓰세요"
fi
got=$(sha256sum "$tofu_dir/$zip_name" | cut -d' ' -f1)
[ "$got" = "$TOFU_SHA256" ] || fail "OpenTofu zip sha256 불일치: 기대 $TOFU_SHA256, 실제 $got"
say "OpenTofu ${TOFU_VERSION} sha256 확인"

tf_providers=$(python3 - "$MIG_PROV_ROOT/tofu" <<'PY'
import json, sys
from pathlib import Path
out = []
for d in sorted(Path(sys.argv[1]).iterdir()):
    tpl = d / "template.json"
    if not tpl.is_file():
        continue
    for source, version in sorted(json.loads(tpl.read_text()).get("providers", {}).items()):
        out.append(f"{source.rsplit('/', 1)[-1]}={version}")
print(",".join(sorted(set(out))))
PY
) || fail "template.json 에서 provider 목록을 읽지 못했습니다"
say "provider: ${tf_providers:-(없음)}"

say "빌드 $image"
docker build \
  -f "$MIG_PROV_ROOT/Dockerfile" \
  -t "$image" \
  --build-arg "TOFU_VERSION=$TOFU_VERSION" \
  --build-arg "TOFU_SHA256=$TOFU_SHA256" \
  --build-arg "TF_PROVIDERS=$tf_providers" \
  --build-arg "MIG_VERSION=$version" \
  --build-arg "MIG_BUILD=$build" \
  --build-context "tofu-dist=$tofu_dir" \
  "$MIG_PROV_ROOT" || fail "tofu-prov 빌드 실패"

[ "$want_latest" -eq 0 ] || docker tag "$image" "${IMAGE}:latest"
say "완료: $image$([ "$want_latest" -eq 1 ] && echo " (+ ${IMAGE}:latest)")"
docker image inspect "$image" --format '  크기: {{.Size}} bytes / provider: {{index .Config.Labels "com.mig.tf_providers"}}'
