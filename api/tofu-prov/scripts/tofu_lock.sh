#!/usr/bin/env bash
# tofu_lock.sh — .terraform.lock.hcl 을 만든다
#
# 왜 저장소에 두는가
#   lock 파일이 provider 별 sha256 을 담고 있어서, 마운트된 /opt/mig/tofu/plugins 의
#   provider 가 바뀌거나 변조되면 `tofu init` 이 체크섬 불일치로 실패한다. lock 은 이미지에
#   굽고(api/tofu-prov/Dockerfile) provider 는 현장 디렉토리라, 현장에서 둘을 함께 바꿀 수 없다.
#
# 인터넷이 필요하다. `tofu providers lock` 이 레지스트리에서 해시를 받아오기 때문이다.
# 폐쇄망 빌드 호스트에서는 이 스크립트를 돌리지 말고, 연결된 곳에서 만든 lock 을 그대로 쓴다.
#
# 사용법
#   scripts/tofu_lock.sh                               # provider 가 있는 타깃 전부
#   scripts/tofu_lock.sh --targets openstack
#   scripts/tofu_lock.sh --platform linux_amd64,linux_arm64
#   scripts/tofu_lock.sh --check                       # 만들지 않고 template.json 과 대조만
#
# 종료코드: 0 성공, 1 생성·검증 실패, 2 사용법·환경 오류

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

TOFU_DIR="$MIG_PROV_ROOT/tofu"
TOFU_BIN=${MIG_TOFU_BIN:-tofu}
PLATFORMS=${MIG_TOFU_PLATFORMS:-linux_amd64}
targets=""
check_only=0

# 도움말은 머리말 전체를 그대로 쓴다. **줄 번호를 박지 않는다** — 박아 두면 머리말이 자라거나
# 줄어들 때 조용히 틀린다(2026-10-06 전수 점검: 이 저장소 13곳 중 9곳이 어긋나 있었고, 넘친
# 쪽은 `set -eu` 같은 코드가 도움말처럼 보여 읽는 사람이 자기를 의심하게 된다). 주석이
# 끝나는 곳까지 읽으면 머리말이 바뀌어도 따라온다.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --targets)  [ $# -ge 2 ] || die "--targets 에 값이 없습니다"; targets=$2; shift ;;
    --platform) [ $# -ge 2 ] || die "--platform 에 값이 없습니다"; PLATFORMS=$2; shift ;;
    --tofu)     [ $# -ge 2 ] || die "--tofu 에 값이 없습니다"; TOFU_BIN=$2; shift ;;
    --check)    check_only=1 ;;
    -h|--help)  usage 0 ;;
    *)          die "알 수 없는 인자: $1" ;;
  esac
  shift
done

command -v "$TOFU_BIN" >/dev/null 2>&1 || [ -x "$TOFU_BIN" ] || die "tofu 를 찾을 수 없습니다 (--tofu 또는 MIG_TOFU_BIN)"
mig_require python3

if [ -z "$targets" ]; then
  targets=""
  for d in "$TOFU_DIR"/*/; do
    name=$(basename "$d")
    [ -f "$d/template.json" ] || continue
    # provider 가 없는 타깃(local)은 lock 파일 자체가 없다
    if python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))['providers'] else 1)" \
        "$d/template.json"; then
      targets="${targets:+$targets,}$name"
    fi
  done
fi
[ -n "$targets" ] || die "provider 를 쓰는 타깃이 없습니다"

status=0
IFS=',' read -r -a target_list <<< "$targets"
for target in "${target_list[@]}"; do
  dir="$TOFU_DIR/$target"
  [ -d "$dir" ] || die "타깃 디렉토리가 없습니다: $dir"
  [ -f "$dir/template.json" ] || die "template.json 이 없습니다: $dir"

  if [ "$check_only" -eq 0 ]; then
    say "$target: tofu providers lock (${PLATFORMS})"
    args=()
    IFS=',' read -r -a plats <<< "$PLATFORMS"
    for p in "${plats[@]}"; do args+=("-platform=$p"); done
    # 작업 디렉토리를 더럽히지 않도록 .terraform 은 끝나고 지운다
    ( cd "$dir" && "$TOFU_BIN" providers lock -no-color "${args[@]}" ) || fail "$target: providers lock 실패"
    rm -rf "$dir/.terraform"
  fi

  [ -f "$dir/.terraform.lock.hcl" ] || fail "$target: .terraform.lock.hcl 이 없습니다"
  python3 - "$dir" <<'PY' || status=1
import json, re, sys
from pathlib import Path

d = Path(sys.argv[1])
tpl = json.loads((d / "template.json").read_text())
lock = (d / ".terraform.lock.hcl").read_text()
locked = {m.group(1): m.group(2)
          for m in re.finditer(r'provider\s+"([^"]+)"\s*{\s*version\s*=\s*"([^"]+)"', lock)}
problems = []
for source, version in tpl["providers"].items():
    have = locked.get(source)
    if have is None:
        problems.append(f"lock 에 {source} 가 없습니다")
    elif have != version:
        problems.append(f"{source}: template.json {version} != lock {have}")
for source in set(locked) - set(tpl["providers"]):
    problems.append(f"lock 에만 있는 provider: {source}")
block = re.search(r'provider\s+"[^"]+"\s*{(.*?)\n}', lock, re.S)
if block and "zh:" not in block.group(1):
    problems.append("lock 에 zh: 해시가 없습니다 (-platform 없이 만들어졌습니다)")
if problems:
    print(f"tofu_lock: {d.name}: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
print(f"[tofu_lock] {d.name}: " + ", ".join(f"{s.rsplit('/', 1)[-1]}={v}" for s, v in locked.items()))
PY
done

[ "$status" -eq 0 ] || fail "lock 검증 실패"
say "완료"
