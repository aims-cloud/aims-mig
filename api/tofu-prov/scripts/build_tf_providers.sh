#!/usr/bin/env bash
# build_tf_providers.sh — provider 미러 아티팩트를 만든다
#
# provider 플러그인은 이미지에 굽지 않는다. 사이트마다 필요한 조합이 다르고, vSphere·AWS 는
# 수백 MB 라 이미지 변형이 생긴다. 대신 연결된 빌드 호스트에서 한 번 미러를 만들어
# tar.gz 로 내고, 현장에서 /opt/mig/tofu/plugins 에 풀어 :ro 로 마운트한다.
# 무결성은 이미지에 구운 .terraform.lock.hcl 이 지킨다(scripts/tofu_lock.sh, 기동 시 preflight).
#
# packed 레이아웃(zip 그대로)을 쓴다. unpacked 보다 작고, zip sha256 을 lock 의 zh: 와 바로
# 대조할 수 있어서 preflight 1단계가 성립한다.
#
# 사용법
#   scripts/build_tf_providers.sh                       # provider 가 있는 타깃 전부, dist/ 로
#   (이미 만들어 둔 미러가 api/tofu-prov/plugins/ 에 있다 — openstack 3.4.0, 2026-09-21)
#   scripts/build_tf_providers.sh --targets openstack --out dist
#   scripts/build_tf_providers.sh --platform linux_amd64
#
# 결과물 (dist/)
#   mig-tf-providers-<VERSION>-b<BUILD>-linux_amd64.tar.gz   풀면 registry.opentofu.org/... 트리
#   SHA256SUMS                                              tar.gz 해시
#   providers.json                                          어떤 provider·버전이 들었는지
#
# 인터넷이 필요하다(레지스트리에서 provider 를 받는다). 용량이 크니 한 번만 만들고
# 배포 후에는 지운다.
#
# 종료코드: 0 성공, 1 실패, 2 사용법·환경 오류

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

TOFU_DIR="$MIG_PROV_ROOT/tofu"
TOFU_BIN=${MIG_TOFU_BIN:-tofu}
PLATFORM=${MIG_TOFU_PLATFORM:-linux_amd64}
out_dir="$MIG_PROV_ROOT/dist"
targets=""

usage() { sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --targets)  [ $# -ge 2 ] || die "--targets 에 값이 없습니다"; targets=$2; shift ;;
    --out)      [ $# -ge 2 ] || die "--out 에 값이 없습니다"; out_dir=$2; shift ;;
    --platform) [ $# -ge 2 ] || die "--platform 에 값이 없습니다"; PLATFORM=$2; shift ;;
    --tofu)     [ $# -ge 2 ] || die "--tofu 에 값이 없습니다"; TOFU_BIN=$2; shift ;;
    -h|--help)  usage 0 ;;
    *)          die "알 수 없는 인자: $1" ;;
  esac
  shift
done

command -v "$TOFU_BIN" >/dev/null 2>&1 || [ -x "$TOFU_BIN" ] || die "tofu 를 찾을 수 없습니다 (--tofu 또는 MIG_TOFU_BIN)"
mig_require python3 tar sha256sum

version=$(mig_version)
build=$(mig_build)

if [ -z "$targets" ]; then
  for d in "$TOFU_DIR"/*/; do
    name=$(basename "$d")
    [ -f "$d/template.json" ] || continue
    python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))['providers'] else 1)" \
      "$d/template.json" && targets="${targets:+$targets,}$name"
  done
fi
[ -n "$targets" ] || die "provider 를 쓰는 타깃이 없습니다"

mirror=$(mktemp -d "${TMPDIR:-/tmp}/mig-tf-mirror.XXXXXX")
staging=$(mktemp -d "${TMPDIR:-/tmp}/mig-tf-stage.XXXXXX")
trap 'rm -rf -- "$mirror" "$staging"' EXIT

IFS=',' read -r -a target_list <<< "$targets"
for target in "${target_list[@]}"; do
  dir="$TOFU_DIR/$target"
  [ -f "$dir/template.json" ] || die "template.json 이 없습니다: $dir"
  [ -f "$dir/.terraform.lock.hcl" ] || fail "$target: .terraform.lock.hcl 이 없습니다 (scripts/tofu_lock.sh 먼저)"
  say "$target: tofu providers mirror ($PLATFORM)"
  ( cd "$dir" && "$TOFU_BIN" providers mirror -no-color -platform="$PLATFORM" "$mirror" ) \
    || fail "$target: providers mirror 실패"
  rm -rf "$dir/.terraform"
done

# 받아온 zip 이 정말 lock 에 적힌 것인지 확인한다. 여기서 걸러야 현장 preflight 가
# "내려받을 때부터 달랐다"는 경우를 만나지 않는다.
python3 - "$mirror" "$TOFU_DIR" "$PLATFORM" "$targets" > "$staging/providers.json" <<'PY' || fail "미러 검증 실패"
import hashlib, json, re, sys
from pathlib import Path

mirror, tofu_dir, platform, targets = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4].split(",")
zh = re.compile(r'"zh:([0-9a-f]{64})"')
entries, problems = [], []
for target in targets:
    d = tofu_dir / target
    tpl = json.loads((d / "template.json").read_text())
    lock = (d / ".terraform.lock.hcl").read_text()
    blocks = {m.group(1): set(zh.findall(m.group(2)))
              for m in re.finditer(r'provider\s+"([^"]+)"\s*\{(.*?)\n\}', lock, re.S)}
    for source, version in tpl["providers"].items():
        host, ns, ptype = source.split("/")
        path = mirror / host / ns / ptype / f"terraform-provider-{ptype}_{version}_{platform}.zip"
        if not path.is_file():
            problems.append(f"{source} {version}: {path.name} 이 미러에 없습니다")
            continue
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest not in blocks.get(source, set()):
            problems.append(f"{source} {version}: zip sha256 {digest} 이 lock 의 zh: 에 없습니다")
            continue
        entries.append({"target": target, "source": source, "version": version, "platform": platform,
                        "file": str(path.relative_to(mirror)), "sha256": digest, "size": path.stat().st_size})
if problems:
    print("build_tf_providers: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
json.dump({"platform": platform, "providers": entries}, sys.stdout, indent=2, ensure_ascii=False)
print()
PY

mkdir -p "$out_dir"
archive="mig-tf-providers-${version}-b${build}-${PLATFORM}.tar.gz"
tar -C "$mirror" -czf "$out_dir/$archive" .
mv "$staging/providers.json" "$out_dir/providers.json"
( cd "$out_dir" && sha256sum "$archive" > SHA256SUMS )

say "완료: $out_dir/$archive ($(du -h "$out_dir/$archive" | cut -f1))"
say "  현장: sha256sum -c SHA256SUMS && tar -C /opt/mig/tofu/plugins -xzf $archive"
python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
for p in d['providers']: print('  ', p['source'], p['version'], p['sha256'][:16]+'...')
" "$out_dir/providers.json"
