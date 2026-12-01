#!/usr/bin/env bash
#
# setup.sh — **clone 한 저장소에서 관리 VM 한 벌을 끝까지 세운다.**
#
#   scripts/setup.sh                   0~5 단계 전부
#   scripts/setup.sh --check           아무것도 바꾸지 않고 사전 점검만
#   scripts/setup.sh --no-run          빌드까지만. first_run.sh 는 돌리지 않는다
#   scripts/setup.sh --ip 10.0.0.5     client VM 이 보는 주소를 직접 준다 (기본 자동 탐지)
#   scripts/setup.sh --rebuild         이미 있는 산출물도 다시 만든다
#   scripts/setup.sh --from provider   그 단계부터 끝까지
#
# ## 단계
#
#   0. 사전 점검   docker · docker compose · tar · python3 · docker 데몬 접근
#   1. env         env/root.env.example → env/root.env (비밀 난수 + 주소 파생), .env 링크
#   2. images      mig-mq-server · tofu-prov   (api·mq 는 5단계의 compose --build 가 만든다)
#   3. bundle      mig_agent/scripts/build.sh --bundle  →  mig_agent/dist/
#   4. provider    build_tf_providers.sh 로 미러를 받아 api/tofu-prov/plugins 에 푼다
#   5. run         scripts/first_run.sh  (9단계 기동)
#
# ## 이 스크립트가 **하지 않는 일**
#
# **아무것도 다시 구현하지 않는다.** 각 단계는 이미 있는 스크립트를 부르고, 이 파일은
# 순서와 「이미 됐는지」 판정만 맡는다. 그래서 두 번 돌려도 같은 상태가 된다 —
# 끝난 단계는 건너뛴다(`--rebuild` 로만 다시 만든다).
#
# 기동 절차도 여기서 만들지 않는다. `first_run.sh` 가 멱등 9단계를 이미 갖고 있다.
#
# ## 인터넷이 필요하다
#
# 4단계가 `tofu providers mirror` 로 OpenStack provider 를 레지스트리에서 받고, 2·5단계의
# docker build 가 기반 이미지와 npm·pip 패키지를 받는다. 폐쇄망이면 이 스크립트가 아니라
# 연결된 곳에서 `deploy/site/package.sh` 로 꾸러미를 만들어 옮기는 길을 쓴다.
#
# ## env/root.env 생성 규칙은 install.sh 와 **쌍**이다
#
# 1단계가 채우는 칸(난수 비밀·파생 주소·비워 둘 칸)은 `deploy/site/install.sh` 의
# 같은 블록과 규칙이 같아야 한다. 그쪽은 꾸러미를 받은 새 사이트용이고 이쪽은 clone 용인데,
# 같은 `root.env.example` 을 읽어 같은 `env/root.env` 를 만든다. **한쪽만 고치면 갈라진다.**
#
# 종료코드: 0 성공, 1 단계 실패, 2 사용법·사전 점검 실패
set -euo pipefail

SELF=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$SELF/.." && pwd -P)

STEPS=(env images bundle provider run)

die()  { echo "✗ $*" >&2; exit 2; }
fail() { echo "✗ $*" >&2; exit 1; }
say()  { echo "  $*"; }
ok()   { echo "  ✓ $*"; }
skip() { echo "  · $*"; }
head2(){ echo; echo "── $* ──────────────────────────────────────────"; }

site_ip=""; check_only=0; run_all=1; rebuild=0; from=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ip)      [ $# -ge 2 ] || die "--ip 에 값이 없습니다"; site_ip=$2; shift ;;
    --check)   check_only=1 ;;
    --no-run)  run_all=0 ;;
    --rebuild) rebuild=1 ;;
    --from)    [ $# -ge 2 ] || die "--from 에 값이 없습니다"; from=$2; shift ;;
    -h|--help) awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)         die "모르는 옵션: $1  (--help 로 사용법)" ;;
  esac
  shift
done

if [ -n "$from" ]; then
  found=0
  for s in "${STEPS[@]}"; do [ "$s" = "$from" ] && found=1; done
  [ "$found" -eq 1 ] || die "모르는 단계: $from  (${STEPS[*]})"
fi

want() {  # 이 단계를 돌려야 하나 (--from 이후인가)
  [ -z "$from" ] && return 0
  local hit=0
  for s in "${STEPS[@]}"; do
    [ "$s" = "$from" ] && hit=1
    [ "$s" = "$1" ] && { [ "$hit" -eq 1 ] && return 0 || return 1; }
  done
  return 1
}

# ── 0. 사전 점검 ──────────────────────────────────────────────────────────
head2 "0. 사전 점검"
for c in docker tar python3 sha256sum; do
  command -v "$c" >/dev/null 2>&1 || die "$c 가 없습니다"
done
docker compose version >/dev/null 2>&1 || die "docker compose (v2 플러그인) 가 없습니다"
docker info >/dev/null 2>&1 || die "docker 데몬에 닿지 못합니다 — 데몬이 떠 있고 이 계정이 docker 그룹인지 보십시오"
ok "docker · docker compose · tar · python3 · sha256sum"

# client VM 이 보는 주소. 자동 탐지는 install.sh 와 같은 기준(전역 IPv4)이다.
if [ -z "$site_ip" ]; then
  site_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)
  [ -n "$site_ip" ] || die "전역 IPv4 주소를 못 찾았습니다 — --ip 로 직접 주십시오"
  ok "주소 자동 탐지: ${site_ip}  (틀리면 --ip 로 주십시오)"
else
  ok "주소: ${site_ip}"
fi
case "$site_ip" in
  127.*|localhost) die "127.x 는 쓸 수 없습니다 — client VM 이 닿을 수 있는 주소여야 합니다" ;;
esac

if [ "$check_only" -eq 1 ]; then
  echo
  say "사전 점검만 했습니다 (--check). 바꾼 것은 없습니다."
  exit 0
fi

# ── 1. env ────────────────────────────────────────────────────────────────
if want env; then
head2 "1. env — env/root.env 와 .env"
if [ -f "$ROOT/env/root.env" ] && [ "$rebuild" -eq 0 ]; then
  skip "env/root.env 가 이미 있습니다 — 한 글자도 건드리지 않습니다"
else
  [ -f "$ROOT/env/root.env.example" ] || fail "env/root.env.example 이 없습니다"
  [ -f "$ROOT/env/root.env" ] && cp -- "$ROOT/env/root.env" "$ROOT/env/root.env.bak.$(date +%s)"
  SITE_IP="$site_ip" python3 - "$ROOT/env/root.env.example" "$ROOT/env/root.env" <<'PY'
import os, re, secrets, string, sys, base64

src, dst = sys.argv[1], sys.argv[2]
ip = os.environ['SITE_IP']

# ── install.sh 와 같은 규칙 ───────────────────────────────────────────────
# 난수로 채울 칸.
SECRET_KEYS = {
    'DB_ROOT_PASSWORD', 'DB_PASSWORD', 'MIG_MIGRATE_DB_PASSWORD',
    'MIG_WORKER_DB_PASSWORD', 'MIG_READONLY_DB_PASSWORD',
    'RABBITMQ_PASSWORD', 'CDC_DB_PASSWORD',
}
# **비워 두는 칸.** 난수를 넣으면 안 된다.
#   MIG_SECRET_KEY  — first_run.sh 3단계(secrets)가 setup_secrets.sh 로 만든다.
#   MIG_CMD_API_KEY — MQ 의 api_key 표에 등록된 operator 키여야 한다. first_run.sh
#                     8단계(bootstrap)가 발급해 넣는다.
LEAVE_EMPTY = {'MIG_SECRET_KEY', 'MIG_CMD_API_KEY'}

# **client VM 이 보는 주소 둘만** 사이트 주소로 만든다.
# `MIG_CMD_API_URL` 은 건드리지 않는다 — 그것은 rest-api 가 MQ 제어면에 거는 내부
# 호출이고 기본값이 컨테이너 이름(`http://mig-mq-rest-api:54000`)이다. 2026-10-18 에
# 이것을 사이트 주소:8000 으로 만들었다가 작업 등록이 HTTP 500 으로 죽었다 — 8000 은
# agent 가 명령을 가져가는 쪽이라 `/api/v1/commands` 라는 길이 없다.
DERIVED = {
    'BIND_ADDR': ip,
    'MIG_PROVISION_MQ_URL': f'http://{ip}:8000',
    'MIG_PROVISION_REPORT_URL': f'http://{ip}:3000',
}

alphabet = string.ascii_letters + string.digits
rnd = lambda n=32: ''.join(secrets.choice(alphabet) for _ in range(n))

n_rnd = n_drv = 0
out = []
with open(src, encoding='utf-8') as f:
    for line in f:
        m = re.match(r'^([A-Z_][A-Z0-9_]*)=(.*)$', line.rstrip('\n'))
        if not m:
            out.append(line.rstrip('\n')); continue
        k, v = m.group(1), m.group(2)
        if k in DERIVED:
            v = DERIVED[k]; n_drv += 1
        elif k in LEAVE_EMPTY:
            v = ''
        elif k == 'OPENSTACK_SECRET_KEY':
            v = base64.b64encode(secrets.token_bytes(32)).decode(); n_rnd += 1
        elif k in SECRET_KEYS:
            v = rnd(); n_rnd += 1
        out.append(f'{k}={v}')

with open(dst, 'w', encoding='utf-8') as f:
    f.write('\n'.join(out) + '\n')
os.chmod(dst, 0o600)
print(f'  ✓ env/root.env 생성 — 난수 {n_rnd}칸, 파생 주소 {n_drv}칸, '
      f'비워 둔 칸 {sorted(LEAVE_EMPTY)}')
PY
fi

# `.env` 는 링크다. sed -i 를 걸면 링크가 일반 파일로 바뀌어 값이 갈라진다.
if [ -L "$ROOT/.env" ]; then
  ok ".env → $(readlink "$ROOT/.env")"
elif [ -e "$ROOT/.env" ]; then
  say "⚠ .env 가 링크가 아닙니다 — env/root.env 와 값이 갈라질 수 있습니다"
else
  ( cd "$ROOT" && ln -s env/root.env .env )
  ok ".env → env/root.env 링크 생성"
fi
fi

# ── 2. images ─────────────────────────────────────────────────────────────
if want images; then
head2 "2. images — mig-mq-server · tofu-prov"
have_image() { docker image inspect "$1" >/dev/null 2>&1; }

mq_tag=$(printf 'mig-mq-server:%s-b%s' \
  "$(tr -d ' \n' < "$ROOT/mq/new_agent/VERSION")" \
  "$(tr -d ' \n' < "$ROOT/mq/new_agent/BUILD")")
if have_image "$mq_tag" && [ "$rebuild" -eq 0 ]; then
  skip "$mq_tag 이미 있습니다"
else
  say "빌드: $mq_tag"
  "$ROOT/mq/new_agent/mq_server/scripts/build_image.sh" \
    || fail "mig-mq-server 빌드 실패 — mq/new_agent/mq_server/scripts/build_image.sh"
  ok "$mq_tag"
fi

# tofu-prov 태그는 추측하지 않는다 — 빌드 스크립트가 정하는 값을 그대로 믿고,
# 「tofu-prov: 로 시작하는 이미지가 있나」로만 판정한다.
if docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -q '^tofu-prov:' && [ "$rebuild" -eq 0 ]; then
  skip "tofu-prov 이미지가 이미 있습니다 ($(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tofu-prov:' | head -1))"
else
  say "빌드: tofu-prov"
  "$ROOT/api/tofu-prov/scripts/build_image.sh" \
    || fail "tofu-prov 빌드 실패 — api/tofu-prov/scripts/build_image.sh"
  ok "tofu-prov"
fi
fi

# ── 3. bundle ─────────────────────────────────────────────────────────────
if want bundle; then
head2 "3. bundle — agent 번들"
AG="$ROOT/mq/new_agent/mig_agent"
existing=$(ls -1t "$AG/dist"/mig-agent-*-linux-amd64.tar.gz 2>/dev/null | grep -v latest | head -1 || true)
if [ -n "$existing" ] && [ "$rebuild" -eq 0 ]; then
  skip "번들이 이미 있습니다 — $(basename "$existing")"
else
  # 벤더 포터블 프로그램이 번들 **안에** 들어가야 한다. 없으면 backup.start ·
  # recovery.start 를 받고도 실행하지 못하는 agent 가 깔린다.
  [ -f "$ROOT/mq/new_agent/ZConLinuxCloudAgent" ] \
    || fail "mq/new_agent/ZConLinuxCloudAgent 가 없습니다 — 그것 없이 만든 번들은 백업·복구를 실행하지 못합니다"
  say "빌드: agent 번들 (Go 1.20 컨테이너)"
  ( cd "$AG" && scripts/build.sh --bundle ) || fail "agent 번들 빌드 실패 — $AG/scripts/build.sh --bundle"
  existing=$(ls -1t "$AG/dist"/mig-agent-*-linux-amd64.tar.gz 2>/dev/null | grep -v latest | head -1 || true)
  [ -n "$existing" ] || fail "번들을 만들었는데 dist/ 에서 찾지 못했습니다"
  ok "$(basename "$existing")"
fi

# 번들 URL 과 해시를 .env 에 넣는다. **비워 두면 agent 없는 VM 이 조용히 뜬다.**
[ -f "$ROOT/env/root.env" ] \
  || fail "env/root.env 가 없습니다 — 1단계를 먼저 돌리십시오 (scripts/setup.sh --from env)"
name=$(basename "$existing")
sha=""
[ -f "$existing.sha256" ] && sha=$(cut -d' ' -f1 < "$existing.sha256")
[ -n "$sha" ] || sha=$(sha256sum "$existing" | cut -d' ' -f1)
# **이미 값이 있으면 덮어쓰지 않는다.** 돌아가는 사이트가 일부러 고정해 둔 핀을
# 지우면 안 된다 — install.sh 가 env/root.env 를 안 덮어쓰는 것과 같은 이유다.
# 다시 박아야 하면 --rebuild 를 준다.
FORCE_PIN=$rebuild python3 - "$ROOT/env/root.env" "http://${site_ip}:8088/${name}" "$sha" <<'PY'
import os, re, sys
path, url, sha = sys.argv[1], sys.argv[2], sys.argv[3]
force = os.environ.get('FORCE_PIN') == '1'
want = {'MIG_AGENT_BUNDLE_URL': url, 'MIG_AGENT_BUNDLE_SHA256': sha}

lines = open(path, encoding='utf-8').read().splitlines()
seen, out, wrote, kept = set(), [], [], []
for line in lines:
    m = re.match(r'^([A-Z_][A-Z0-9_]*)=(.*)$', line)
    if m and m.group(1) in want:
        k, cur = m.group(1), m.group(2).strip()
        seen.add(k)
        if cur and not force:
            kept.append(k); out.append(line)
        else:
            wrote.append(k); out.append(f'{k}={want[k]}')
    else:
        out.append(line)
for k, v in want.items():
    if k not in seen:
        wrote.append(k); out.append(f'{k}={v}')

if wrote:
    open(path, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
    print(f'  ✓ .env 에 번들 핀 반영 — {url}')
if kept:
    print(f'  · .env 의 번들 핀은 이미 채워져 있어 그대로 둡니다 ({", ".join(kept)})')
PY
fi

# ── 4. provider ───────────────────────────────────────────────────────────
if want provider; then
head2 "4. provider — OpenTofu provider 미러"
PLUG="$ROOT/api/tofu-prov/plugins"
zips=$(find "$PLUG" -name '*.zip' -type f 2>/dev/null | wc -l)
if [ "$zips" -gt 0 ] && [ "$rebuild" -eq 0 ]; then
  skip "미러에 provider zip ${zips}개가 이미 있습니다"
else
  # 호스트에 tofu 가 없어도 된다 — 방금 만든 tofu-prov 이미지에서 꺼내 쓴다.
  # 그러면 lock 파일을 만든 버전과 정확히 같은 tofu 로 미러를 받는다.
  tofu_bin=""
  if command -v tofu >/dev/null 2>&1; then
    tofu_bin=$(command -v tofu)
    say "호스트의 tofu 를 씁니다: $tofu_bin"
  else
    img=$(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tofu-prov:' | head -1 || true)
    [ -n "$img" ] || fail "tofu 도 tofu-prov 이미지도 없습니다 — 2단계(images)를 먼저 돌리십시오"
    # **컨테이너 id 를 먼저 trap 에 걸어 둔다.** docker cp 가 실패하면 set -e 로
    # 빠져나가므로, 지우는 줄까지 못 가고 멈춘 컨테이너가 남는다.
    tmpd=$(mktemp -d); cid=""
    trap 'rm -rf -- "$tmpd"; [ -n "${cid:-}" ] && docker rm -f "$cid" >/dev/null 2>&1 || true' EXIT
    cid=$(docker create "$img")
    docker cp "$cid:/usr/local/bin/tofu" "$tmpd/tofu" >/dev/null
    docker rm -f "$cid" >/dev/null; cid=""
    chmod 755 "$tmpd/tofu"
    tofu_bin="$tmpd/tofu"
    ok "tofu 를 $img 에서 꺼냈습니다 ($("$tofu_bin" version | head -1))"
  fi

  say "미러 받기: tofu providers mirror (인터넷 필요)"
  MIG_TOFU_BIN="$tofu_bin" "$ROOT/api/tofu-prov/scripts/build_tf_providers.sh" \
    || fail "provider 미러 실패 — api/tofu-prov/scripts/build_tf_providers.sh"

  archive=$(ls -1t "$ROOT/api/tofu-prov/dist"/mig-tf-providers-*.tar.gz 2>/dev/null | head -1 || true)
  [ -n "$archive" ] || fail "미러 아카이브를 찾지 못했습니다 (api/tofu-prov/dist)"
  mkdir -p "$PLUG"
  tar -C "$PLUG" -xzf "$archive"
  zips=$(find "$PLUG" -name '*.zip' -type f | wc -l)
  [ "$zips" -gt 0 ] || fail "미러를 풀었는데 zip 이 없습니다 — $archive"
  ok "미러 설치: provider zip ${zips}개  ($(basename "$archive"))"
fi
fi

# ── 5. run ────────────────────────────────────────────────────────────────
if want run && [ "$run_all" -eq 1 ]; then
head2 "5. run — scripts/first_run.sh"
"$ROOT/scripts/first_run.sh" || fail "first_run.sh 실패 — 고친 뒤 scripts/first_run.sh --from <단계> 로 이어서 돌리십시오"
fi

echo
if [ "$run_all" -eq 1 ] && want run; then
  ok "끝났습니다. 상태는 scripts/stack.sh status · 점검은 scripts/stack.sh verify"
  say "화면: scripts/control.sh      마이그레이션 한 건: cd test && ./migrate_full.sh"
else
  ok "빌드까지 끝났습니다 (--no-run). 기동은 scripts/first_run.sh"
fi
