#!/usr/bin/env bash
#
# install.sh — `package.sh` 가 만든 꾸러미를 새 관리 VM 에 푼다. **새 VM 에서 돌린다.**
#
#   ./install.sh                      /project 에 푼다
#   ./install.sh --target /srv/mig    자리를 직접 준다
#   ./install.sh --check              아무것도 바꾸지 않고 사전 점검만
#   ./install.sh --no-run             푸는 것까지만 (기동·DB·exports 는 안 한다)
#
# ## 기본값은 **끝까지 한다**
#
# 인자 없이 돌리면 11단계를 모두 한다:
#   1~5  사전 점검 → 지문 대조 → 소스 풀기 → 이미지 적재 → `env/root.env` 만들기
#        (`site.env` 값 + 난수 비밀) → `.env` 링크 걸기
#   6~11 `/etc/exports` 내보내기 → `scripts/first_run.sh --yes`(**컨테이너 기동 + DB 생성**)
#        → operator 키 → rest-api admin 토큰 → OpenStack 자격증명·저장소·TUI → 검증
#
# 기동 자체는 `scripts/first_run.sh` 를 불러서 한다 — 그쪽이 9단계 멱등 절차를 이미 갖고
# 있고, 같은 것을 두 번 구현하지 않는다.
#
# ## `--no-run` 을 주면 5단계까지만 한다
#
# **그때는 안 한다:** 컨테이너를 띄우지 않고, DB 를 만들지 않고, `/etc/exports` 를 고치지
# 않는다. 푼 자리에서 사람이 `scripts/first_run.sh` 를 직접 돌리는 경로다.
#
# **어느 모드든 이미 있는 `env/root.env` 는 덮어쓰지 않는다.**
#
# ## 비밀은 여기서 처음 생긴다
#
# 꾸러미에는 비밀이 없다(`package.sh` 가 담지 않고, 담겼는지 검사까지 한다). 그래서
# `env/root.env` 를 **새로 만들 때만** 비밀번호 칸을 난수로 채운다. 이미 파일이 있으면
# 한 글자도 건드리지 않는다 — 두 번 돌려서 돌던 사이트의 비밀이 바뀌면 안 된다.
#
# `MIG_SECRET_KEY` 와 MQ 서버 비밀 파일은 여기서 만들지 않는다. `first_run.sh` 의
# 3단계(`secrets`)가 `setup_secrets.sh` 로 만든다. 두 곳에서 만들면 갈라진다.
set -euo pipefail

SELF=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
TARGET=/project
CHECK_ONLY=0
RUN_ALL=1

die() { echo "✗ $*" >&2; exit 1; }
ok()  { echo "  ✓ $*"; }
say() { echo "  $*"; }
warn(){ echo "  ⚠ $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --target) [ $# -ge 2 ] || die "--target 에 값이 없습니다"; TARGET=$2; shift ;;
    --check)  CHECK_ONLY=1 ;;
    --no-run) RUN_ALL=0 ;;
    -h|--help) awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "모르는 옵션: $1" ;;
  esac
  shift
done

# ── 운영 사용자 ───────────────────────────────────────────────────────────
#
# **`compose.yaml` 이 api 를 `user: "1000:1000"` 으로 돌린다.** 그 컨테이너가 `/project` 를
# bind mount 해서 쓰므로 **트리는 uid 1000 소유여야 한다.** root 소유로 만들면 컨테이너가
# 못 쓰고, 그 실패는 기동이 아니라 한참 뒤 쓰기 시점에 난다.
#
# 2026-10-18 에 실제로 걸렸다: root 로 풀면 tar 가 원래 소유(uid 1000)를 복원하는데 —
# 그건 컨테이너 기준으론 맞다 — `first_run.sh` 의 「내 소유인가」 검사가 root 와 달라
# 4단계에서 멈췄다. 답은 root 로 맞추는 것이 아니라 **uid 1000 으로 운영하는 것**이다.
# **root 로만 돌린다. 고를 수 있게 두지 않는다.**
#
# 두 길을 열어 두었더니 둘 다 반쯤만 됐다(2026-10-18). root 는 `/etc/exports`·`chown`·
# apt 가 되는 대신 `first_run.sh` 의 「내 소유인가」 검사에 걸리고, 일반 사용자는 그 반대다.
# 그래서 **입구는 root 하나**로 고정하고, 플랫폼 단계만 안에서 uid 1000 으로 넘긴다.
#
# uid 1000 이어야 하는 이유는 하나다 — `compose.yaml` 이 api 를 `user: "1000:1000"` 으로
# 띄우고 그 컨테이너가 `/project` 를 bind mount 한다.
OPER_UID=1000
ME=$(id -u)
if [ "$ME" -ne 0 ]; then
  die "root 로 돌려야 합니다:
     sudo ./install.sh --target ${TARGET}
   (내부에서 플랫폼 단계만 uid $OPER_UID 로 넘깁니다 — compose 가 api 를 그 uid 로 띄웁니다)"
fi
OPER_USER=$(id -nu "$OPER_UID" 2>/dev/null || true)
if [ -z "$OPER_USER" ]; then
  die "uid $OPER_UID 사용자가 이 기계에 없습니다. 만드십시오:
     adduser --uid $OPER_UID --gecos '' --disabled-password mig && usermod -aG docker mig"
fi
# 플랫폼 단계를 그 사용자로 돌린다. 보조 그룹은 프로세스 시작 때 읽히므로
# `usermod -aG docker` 뒤 재로그인 없이도 docker 가 통한다.
as_oper() {
  if command -v runuser >/dev/null; then runuser -u "$OPER_USER" -- "$@"
  else sudo -u "$OPER_USER" -H "$@"; fi
}
SUDO=""   # 이미 root 다

# **그 사용자가 docker 를 쓸 수 있는지 여기서 확인하고, 안 되면 고친다.**
# 2026-10-18 에 이것으로 막혔다 — 옛 prereq.sh 가 `usermod -aG docker` 를 **root** 에게
# 걸어서 uid 1000 사용자는 docker 그룹 밖이었고, `as_oper docker ...` 가 권한에서
# 막혀 first_run 의 2단계(image)가 실패했다. **실패가 나는 자리와 원인이 멀다** —
# 화면에는 「이미지 단계에서 멈췄다」만 나온다. 그래서 미리 본다.
if ! as_oper docker info >/dev/null 2>&1; then
  usermod -aG docker "$OPER_USER"
  if as_oper docker info >/dev/null 2>&1; then
    ok "$OPER_USER 를 docker 그룹에 넣었습니다"
  else
    die "$OPER_USER 가 docker 를 쓰지 못합니다 (그룹에 넣어도 안 됩니다).
   확인:  runuser -u $OPER_USER -- docker info"
  fi
fi

echo "── 1. 사전 점검 ──────────────────────────────────────────"
# 맨 VM 에는 아무것도 없다. 사람에게 문서를 찾아 읽으라고 하는 대신 **같은 꾸러미에
# 들어 있는 스크립트**를 가리킨다 — 그 셋을 세우는 절차가 거기 있다.
PREREQ_HINT="   이 꾸러미의 prereq.sh 가 그 셋을 세웁니다:
     sudo ./prereq.sh          (docker · compose 플러그인 · nfs-kernel-server · /project)
     ./prereq.sh --check       (바꾸지 않고 무엇이 없는지만 봅니다)"
command -v docker >/dev/null || die "docker 가 없습니다.
$PREREQ_HINT"
docker compose version >/dev/null 2>&1 || die "docker compose 플러그인이 없습니다 (docker-compose 가 아니라 플러그인입니다).
$PREREQ_HINT"
docker info >/dev/null 2>&1 || die "docker 를 sudo 없이 못 씁니다.
   prereq.sh 를 돌렸다면 **다시 로그인**하십시오 — docker 그룹은 새 로그인부터 적용됩니다."
ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null) + compose 플러그인"
for c in tar python3 sha256sum; do command -v "$c" >/dev/null || die "$c 가 없습니다"; done
ok "tar · python3 · sha256sum"
[ -f "$SELF/source.tar.gz" ] || die "source.tar.gz 가 없습니다 — 꾸러미 디렉토리 안에서 돌리십시오"

if [ -f "$SELF/SHA256SUMS" ]; then
  ( cd "$SELF" && sha256sum --quiet -c SHA256SUMS ) || die "지문이 맞지 않습니다 — 옮기는 중에 깨졌습니다. 다시 받으십시오."
  ok "지문 대조 통과 ($(grep -c . "$SELF/SHA256SUMS")개 파일)"
else
  warn "SHA256SUMS 가 없어 대조를 건너뜁니다"
fi

SITE="$SELF/site.env"
if [ ! -f "$SITE" ]; then
  die "site.env 가 없습니다.
   site.env.example 을 site.env 로 복사해 채우십시오:
     cp site.env.example site.env && \${EDITOR:-vi} site.env"
fi
# **`site.env` 는 주소 하나만 받고 나머지는 여기서 만든다.** 같은 주소를 다섯 칸에
# 적게 하면 한 군데만 틀려도 조용히 깨진다 — 그 중 `MIG_CMD_API_URL` 이 틀리면
# agent 가 명령을 못 가져가 작업이 imaging 에서 영원히 멈추고 오류도 안 뜬다.
#
# 만든 값은 **전부 화면에 찍는다.** 자동으로 정한 것을 사람이 보지 못하면 자동화가
# 아니라 숨김이다. `--check` 로 바꾸기 전에 미리 볼 수 있다.
RESOLVED=$(mktemp); trap 'rm -f "$RESOLVED"' EXIT
# 밖에서 주면 그것을 쓴다 — 다른 기계의 구성을 흉내 내 시험할 수 있어야 한다.
IPINFO=${IPINFO:-$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}')}
SITE_ENV="$SITE" BUNDLE_DIR="$SELF/bundle" IPINFO="$IPINFO" OUT="$RESOLVED" python3 - <<'PY' || exit 1
import ipaddress, os, re, sys

def read_env(p):
    out = {}
    if not os.path.exists(p):
        return out
    with open(p, encoding='utf-8') as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith('#') or '=' not in line:
                continue
            k, v = line.split('=', 1)
            out[k.strip()] = v.strip()
    return out

site = read_env(os.environ['SITE_ENV'])
rows = [l.split() for l in os.environ.get('IPINFO', '').splitlines() if l.split()]

def fail(msg):
    print('✗ ' + msg, file=sys.stderr)
    sys.exit(1)

# ── SITE_IP ───────────────────────────────────────────────────────────────
ip = site.get('SITE_IP', '').strip()
iface_cidr = None
if ip in ('', 'auto'):
    if not rows:
        fail('SITE_IP 가 auto 인데 이 기계에서 전역 IPv4 주소를 못 찾았습니다.\n'
             '   site.env 에 SITE_IP 를 직접 적으십시오.')
    if len(rows) > 1:
        lines = '\n'.join(f'     {d}  {c}' for d, c in rows)
        fail('주소가 여럿이라 자동으로 고르지 않았습니다 — 어느 것인지는 사람이 정합니다.\n'
             f'{lines}\n'
             '   client VM(원본·대상)이 닿을 수 있는 주소를 site.env 의 SITE_IP 에 적으십시오.')
    iface_cidr = rows[0][1]
    ip = iface_cidr.split('/')[0]
    src = f'자동 ({rows[0][0]})'
else:
    try:
        ipaddress.ip_address(ip)
    except ValueError:
        fail(f'SITE_IP 가 IP 주소가 아닙니다: {ip!r}')
    for dev, cidr in rows:
        if cidr.split('/')[0] == ip:
            iface_cidr = cidr
            break
    src = 'site.env'
    if iface_cidr is None:
        print(f'  ⚠ SITE_IP {ip} 가 이 기계의 주소가 아닙니다 — NAT·터널이면 정상입니다',
              file=sys.stderr)

# ── 대역 ──────────────────────────────────────────────────────────────────
cidr = site.get('REPO_EXPORT_CIDR', '').strip()
if cidr:
    cidr_src = 'site.env'
else:
    if iface_cidr is None:
        fail('REPO_EXPORT_CIDR 을 계산할 수 없습니다 (SITE_IP 가 이 기계의 주소가 아님).\n'
             '   site.env 에 직접 적으십시오.')
    cidr = str(ipaddress.ip_interface(iface_cidr).network)
    cidr_src = f'{iface_cidr} 에서 계산'

# ── 번들 ──────────────────────────────────────────────────────────────────
burl = site.get('MIG_AGENT_BUNDLE_URL', '').strip()
bsha = site.get('MIG_AGENT_BUNDLE_SHA256', '').strip()
bdir = os.environ['BUNDLE_DIR']
bsrc = 'site.env'
if not burl:
    cands = []
    if os.path.isdir(bdir):
        cands = sorted(f for f in os.listdir(bdir)
                       if f.endswith('.tar.gz') and 'latest' not in f)
    if not cands:
        fail('꾸러미의 bundle/ 에 에이전트 번들이 없습니다.\n'
             '   site.env 에 MIG_AGENT_BUNDLE_URL 과 _SHA256 을 직접 적으십시오.\n'
             '   **빈 값으로 두면 agent 없는 VM 이 조용히 뜹니다.**')
    if len(cands) > 1:
        fail('bundle/ 에 번들이 여럿입니다 — 어느 것인지는 사람이 정합니다:\n'
             + '\n'.join('     ' + c for c in cands))
    name = cands[0]
    burl = f'http://{ip}:8088/{name}'
    bsrc = f'bundle/{name}'
    if not bsha:
        shafile = os.path.join(bdir, name + '.sha256')
        if os.path.exists(shafile):
            bsha = open(shafile, encoding='utf-8').read().split()[0]
        else:
            fail(f'{name}.sha256 이 없어 해시를 못 읽었습니다 — site.env 에 적으십시오.')

# ── 세 URL ────────────────────────────────────────────────────────────────
# **`MIG_CMD_API_URL` 은 여기서 만들지 않는다 — 사이트 주소가 아니다.**
#
# 그것은 rest-api 가 **MQ 제어면에 거는 내부 호출**이고 기본값이
# `http://mig-mq-rest-api:54000`(컨테이너 이름)이다. 2026-10-18 에 이것을 `SITE_IP:8000`
# 으로 만들었다가 작업 등록이 **HTTP 500** 으로 죽었다 — 8000 은 agent 가 명령을
# 가져가는 쪽이라 `/api/v1/commands` 라는 길이 없어 404 가 돌아왔다
# (`CommandEnqueueError: 명령 조회 실패 — MQ 가 HTTP 404`).
#
# 사이트 주소로 만들어야 하는 것은 **client VM 이 보는 둘뿐이다.**
derived = {
    'BIND_ADDR': (ip, src),
    'MIG_PROVISION_MQ_URL': (f'http://{ip}:8000', 'SITE_IP'),
    'MIG_PROVISION_REPORT_URL': (f'http://{ip}:3000', 'SITE_IP'),
    'MIG_AGENT_BUNDLE_URL': (burl, bsrc),
    'MIG_AGENT_BUNDLE_SHA256': (bsha, bsrc),
    'REPO_EXPORT_CIDR': (cidr, cidr_src),
}
# `MIG_CMD_API_URL` 은 site.env 에 적었을 때만 넣는다(보통 적을 일이 없다).
for k in ('MIG_CMD_API_URL', 'MIG_PROVISION_MQ_URL', 'MIG_PROVISION_REPORT_URL'):
    v = site.get(k, '').strip()
    if v:
        derived[k] = (v, 'site.env')

bad = [f'{k}={v}' for k, (v, _) in derived.items() if 'CHANGE_ME' in v]
if bad:
    fail('site.env 에 CHANGE_ME 가 남아 있습니다:\n' + '\n'.join('     ' + b for b in bad))

print('  정해진 값:', file=sys.stderr)
for k, (v, how) in derived.items():
    print(f'     {k:<26} {v}   ({how})', file=sys.stderr)

with open(os.environ['OUT'], 'w', encoding='utf-8') as f:
    for k, (v, _) in derived.items():
        f.write(f'{k}={v}\n')
PY
ok "site.env 해석 완료"

if [ "$CHECK_ONLY" -eq 1 ]; then echo; echo "점검만 했습니다 — 아무것도 바꾸지 않았습니다."; exit 0; fi

echo
echo "── 2. 소스 풀기 ──────────────────────────────────────────"
PARENT=$(dirname "$TARGET"); BASE=$(basename "$TARGET")
mkdir -p "$PARENT"
if [ -e "$TARGET" ]; then
  warn "$TARGET 이 이미 있습니다 — 덮어쓰지 않고 그 위에 풉니다(같은 이름 파일은 바뀝니다)"
fi
# 아카이브 안의 최상위 이름이 TARGET 의 이름과 다를 수 있다. 그때는 --transform 으로 맞춘다.
# **`| head` 는 `set -o pipefail` 과 같이 쓰면 스크립트를 죽인다.** head 가 먼저 닫으면
# tar 가 SIGPIPE 로 죽고(종료 141), pipefail 이 그것을 파이프라인의 실패로 올리고,
# `set -e` 가 거기서 멈춘다. 2026-10-17 에 이 줄에서 실제로 그렇게 멈췄다.
set +o pipefail
inner=$(tar tzf "$SELF/source.tar.gz" | head -1 | cut -d/ -f1)
set -o pipefail
if [ "$inner" = "$BASE" ]; then
  tar xzf "$SELF/source.tar.gz" -C "$PARENT"
else
  tar xzf "$SELF/source.tar.gz" -C "$PARENT" --transform "s|^$inner|$BASE|"
fi
ok "$TARGET 에 풀었습니다"
# **소유를 uid 1000 으로 못박는다.** tar 가 복원한 값에 기대지 않는다.
chown -R "$OPER_UID":"$OPER_UID" "$TARGET"
ok "$TARGET 소유를 $OPER_USER($OPER_UID) 로 맞췄습니다"

echo
echo "── 3. 이미지 적재 ────────────────────────────────────────"
if [ -d "$SELF/images" ] && ls "$SELF/images"/*.tar >/dev/null 2>&1; then
  for f in "$SELF/images"/*.tar; do
    say "docker load < $(basename "$f")"
    docker load -i "$f" >/dev/null
  done
  ok "$(ls -1 "$SELF/images"/*.tar | wc -l)개 적재"
  # **적재된 프로비저닝 이미지 태그를 들고 간다.** 아래 env 생성기가
  # `MIG_PROVISION_IMAGE` 로 적는다 — compose 에 박힌 번호는 꾸러미의 빌드와
  # 다를 수밖에 없고, 어긋나면 첫 작업이 `No such image` 로 죽는다.
  LOADED_PROV_IMAGE=$(docker image ls --format '{{.Repository}}:{{.Tag}}' \
    | grep '^tofu-prov:' | head -1 || true)
  [ -n "$LOADED_PROV_IMAGE" ] && ok "프로비저닝 이미지: $LOADED_PROV_IMAGE"
else
  warn "images/ 가 없습니다 — 새 사이트에서 직접 빌드해야 합니다:"
  say "    cd $TARGET/mq/new_agent/mq_server && scripts/build_image.sh"
  say "    cd $TARGET/api/tofu-prov        && scripts/build_image.sh"
fi

# **provider 미러를 컨테이너가 읽을 수 있게 만든다.** tofu-prov 는 `mig` 사용자로 돌고
# 이 디렉토리를 bind mount 로 받는다. 꾸러미를 푼 권한이나 umask 에 따라 0700 이 되면
# 컨테이너가 들어가지 못해 preflight 가 거절한다 —
#   `cannot read the provider mirror … (PermissionError)` → 종료 2
# 기동 검증은 통과하고 **첫 마이그레이션에서** 죽으므로 설치할 때 맞춰 둔다(2026-12-02 실측).
PLUGDIR="$TARGET/api/tofu-prov/plugins"
if [ -d "$PLUGDIR" ]; then
  chmod -R a+rX "$PLUGDIR"
  ok "provider 미러 권한 $(stat -c %a "$PLUGDIR") ($PLUGDIR)"
fi

echo
echo "── 4. 에이전트 번들 ──────────────────────────────────────"
DIST="$TARGET/mq/new_agent/mig_agent/dist"
if [ -d "$SELF/bundle" ] && ls "$SELF/bundle"/*.tar.gz >/dev/null 2>&1; then
  mkdir -p "$DIST"; cp -- "$SELF/bundle"/* "$DIST/"
  ok "$(ls -1 "$SELF/bundle"/*.tar.gz | wc -l)개를 $DIST 에 두었습니다"
else
  warn "bundle/ 이 없습니다 — agent 번들을 직접 빌드해 $DIST 에 두십시오"
fi

echo
echo "── 5. env ────────────────────────────────────────────────"
mkdir -p "$TARGET/env"
if [ -f "$TARGET/env/root.env" ]; then
  warn "env/root.env 가 이미 있습니다 — 건드리지 않았습니다"
  warn "  site.env 값을 반영하려면 손으로 맞추십시오(이 스크립트는 덮어쓰지 않습니다)"
else
  [ -f "$TARGET/env/root.env.example" ] || die "env/root.env.example 이 없습니다"
  # 밖에서 주면 그것을 쓴다 — 다른 호스트의 GID 를 흉내 내 시험할 수 있어야 한다.
  HOST_DOCKER_GID=${HOST_DOCKER_GID:-$(getent group docker | cut -d: -f3)} \
  LOADED_PROV_IMAGE=${LOADED_PROV_IMAGE:-} \
  python3 - "$TARGET/env/root.env.example" "$RESOLVED" "$TARGET/env/root.env" <<'PY'
import os, re, secrets, string, sys
src, site_path, dst = sys.argv[1], sys.argv[2], sys.argv[3]

def read_env(p):
    out = {}
    with open(p, encoding='utf-8') as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith('#') or '=' not in line:
                continue
            k, v = line.split('=', 1)
            out[k.strip()] = v.strip()
    return out

site = read_env(site_path)
# **자유로운 난수를 넣어도 되는 칸은 이것뿐이다.** 나머지는 형식이나 짝이 있어서
# 난수를 넣으면 조용히 깨진다 — 2026-10-17 에 셋을 그렇게 틀리게 넣었다가 실측으로 잡았다.
SECRET_KEYS = {
    'DB_ROOT_PASSWORD', 'DB_PASSWORD', 'MIG_MIGRATE_DB_PASSWORD',
    'MIG_WORKER_DB_PASSWORD', 'MIG_READONLY_DB_PASSWORD',
    'RABBITMQ_PASSWORD', 'CDC_DB_PASSWORD',
}

# `OPENSTACK_SECRET_KEY` 는 **32바이트**를 base64 나 hex 로 적어야 한다
# (`api/src/openstack/secret.ts` 의 KEY_BYTES=32, AES-256). 32자 영숫자를 넣으면
# base64 로 읽혀 24바이트가 되어 거부된다. 문서가 권하는 `openssl rand -base64 32`
# 과 같은 것을 만든다.
#
# **키를 잃으면 저장된 OpenStack 자격증명을 되살릴 수 없다.** 새 사이트라 저장된 것이
# 없으니 지금 만드는 것이 맞다.
def openstack_key():
    import base64
    return base64.b64encode(secrets.token_bytes(32)).decode()

# **비워 두는 칸.** 난수를 넣으면 안 된다.
#   MIG_SECRET_KEY  — first_run.sh 3단계(secrets)가 setup_secrets.sh 로 만들어 채운다.
#   MIG_CMD_API_KEY — MQ 의 `api_key` 표에 **등록된 operator 키**여야 한다. first_run.sh
#                     8단계가 admin 키(mgt_...)를 낸 뒤, 그 키로 operator 키를 발급해
#                     여기에 적는다. 난수는 어느 행과도 안 맞아 명령 발행이 전부 막힌다.
LEAVE_EMPTY = {'MIG_SECRET_KEY', 'MIG_CMD_API_KEY'}

alphabet = string.ascii_letters + string.digits
def rnd(n=32):
    return ''.join(secrets.choice(alphabet) for _ in range(n))

# 견본에 없는데 실제로 필요한 것 — 2026-10-17 에 `env/root.env` 와 대조해 찾은 누락 셋.
# `MQ_REPORT_AUTH` 는 비밀이 아니라 **열거형**이다(`open` | `token`,
# `api/src/config.ts` 의 envEnum). 난수를 넣으면 기동이 깨진다.
EXTRA = {
    'MIG_PROVISION_MODE': 'docker',
    'MIG_TF_PLUGIN_DIR': './api/tofu-prov/plugins',
    'MQ_REPORT_AUTH': 'open',
}

# **`MIG_PROVISION_PLUGIN_DIR` 은 설치 자리에서 파생한다.** 견본에는 주석으로만 있어
# (`#MIG_PROVISION_PLUGIN_DIR=/project/...`) 위 루프가 지나가고, 그러면 compose 가 기본값
# `/project/...` 를 쓴다. `--target` 으로 다른 데 깔면 **없는 경로**가 되는데, 이 값은 도커
# 데몬이 호스트에서 해석하는 bind 원본이라 그 자리에 빈 디렉토리가 붙고 `tofu init` 이
# 조용히 실패한다(`MIG_PROVISION_STATE_ROOT` 에 적어 둔 함정과 같은 원리다).
#
# **바로 위 `MIG_TF_PLUGIN_DIR` 과 다른 변수다.** 그쪽은 first_run.sh 가 읽는 상대경로이고
# 규칙이 반대다. 한쪽 값을 다른 쪽에 복사하면 조용히 깨진다.
#
# 설치 자리는 새 변수를 넘기지 않고 argv[1](`$TARGET/env/root.env.example`)에서 뽑는다.
_target = os.path.dirname(os.path.dirname(os.path.abspath(src)))
EXTRA['MIG_PROVISION_PLUGIN_DIR'] = f'{_target}/api/tofu-prov/plugins'

# **프로비저닝 이미지 태그.** rest-api 가 요청 1건당 이 이미지로 컨테이너를 띄운다.
# 적지 않으면 compose 에 박힌 번호가 쓰이는데, 그 번호는 꾸러미의 빌드와 다를 수밖에 없다
# (compose 는 BUILD 를 읽지 못한다). 어긋나면 첫 작업이 `No such image` 로 죽고,
# 기동 검증은 통과한다(2026-12-02 실측).
#
# **3단계가 이미 이미지를 적재했으므로 추측하지 않고 적재된 태그를 읽는다.** 꾸러미에
# 무엇이 들어 있었는지가 근거다. 못 읽으면 적지 않는다 — 그때는 compose 기본값이
# 거부하며 멈추므로, 틀린 값을 적어 두는 것보다 낫다.
_img = os.environ.get('LOADED_PROV_IMAGE', '').strip()
if _img:
    EXTRA['MIG_PROVISION_IMAGE'] = _img

# **`DOCKER_GID` 는 호스트마다 다르다.** compose 의 기본값은 988 인데,
# 틀려도 `docker compose up` 은 그대로 성공하고 **컨테이너 안에서 docker 소켓에 닿을 때만**
# EACCES 로 막힌다 — 프로비저닝이 조용히 죽고 원인을 찾기 어렵다. 그래서 설치할 때 읽어
# 둔다. 988 이면 기본값과 같으니 적지 않는다.
_gid = os.environ.get('HOST_DOCKER_GID', '').strip()
if _gid and _gid != '988':
    EXTRA['DOCKER_GID'] = _gid

seen, out = set(), []
with open(src, encoding='utf-8') as f:
    for line in f:
        m = re.match(r'^([A-Z_][A-Z0-9_]*)=(.*)$', line.rstrip('\n'))
        if not m:
            out.append(line.rstrip('\n')); continue
        k, v = m.group(1), m.group(2)
        seen.add(k)
        if k in site:
            v = site[k]
        elif k in LEAVE_EMPTY:
            v = ''
        elif k == 'OPENSTACK_SECRET_KEY':
            v = openstack_key()
        elif k in SECRET_KEYS:
            v = rnd()
        out.append(f'{k}={v}')

add = [k for k in EXTRA if k not in seen]
if add:
    out.append('')
    out.append('# install.sh 가 더한 줄 — root.env.example 에 빠져 있던 것들(2026-10-17 실측)')
    for k in add:
        out.append(f'{k}={site.get(k, EXTRA[k])}')

with open(dst, 'w', encoding='utf-8') as f:
    f.write('\n'.join(out) + '\n')
os.chmod(dst, 0o600)
print(f'  ✓ env/root.env 생성 — site.env {len(site)}칸 반영, 난수 {len(SECRET_KEYS)}칸 '
      f'+ OPENSTACK_SECRET_KEY, 더한 줄 {len(add)}개, 비워 둔 칸 {sorted(LEAVE_EMPTY)}')
PY
fi

# ── TUI·시험 하네스 설정 ──────────────────────────────────────────────────
#
# `scripts/control.sh`(TUI)와 `test/migrate_full.sh` 가 **같은 파일** `test/config.env` 를
# 본다(control.sh 머리말: "새 설정 자리를 만들면 둘이 갈라지고, 갈라진 값은 반드시
# 한쪽이 낡는다"). 꾸러미에는 담지 않는다 — 그 안의 값이 전부 **만든 사이트의 것**이라
# 그대로 옮기면 새 사이트에서 없는 자원을 가리킨다.
#
# 여기서 만들 수 있는 것은 주소 둘뿐이다. 나머지(이미지·네트워크·원본 VM·저장소 번호)는
# **이 사이트에 아직 존재하지 않는다** — 자격증명을 등록하고 원본에 agent 를 깐 뒤에야
# 생긴다. 그래서 **비워 둔다.** 옛 사이트의 UUID 를 남겨 두는 것보다 비어서 막히는 편이
# 낫다.
if [ -f "$TARGET/test/config.env" ]; then
  warn "test/config.env 가 이미 있습니다 — 건드리지 않았습니다"
elif [ -f "$TARGET/test/config.env.example" ]; then
  SITE_IP_V=$(grep -m1 '^BIND_ADDR=' "$RESOLVED" | cut -d= -f2-)
  python3 - "$TARGET/test/config.env.example" "$TARGET/test/config.env" "$SITE_IP_V" <<'PYCFG'
import re, sys
src, dst, ip = sys.argv[1], sys.argv[2], sys.argv[3]
# 만들 수 있는 것
SET = {
    'API': f'http://{ip}:3000/api/v1',
    'REPO_PATH': f'{ip}:/srv/mig-repository',
}
# 이 사이트에 아직 없는 것 — 비우고 어떻게 채우는지 적는다
BLANK = {
    'PLATFORM':          'GET /api/v1/platforms',
    'IMAGE':             'GET /api/v1/policies/image?platform=<번호>',
    'NETWORK':           'GET /api/v1/policies/network?platform=<번호>',
    'SECURITY_GROUP':    'GET /api/v1/policies/security_group?platform=<번호>',
    'AVAILABILITY_ZONE': 'GET /api/v1/policies/availability_zone?platform=<번호>',
    'SOURCE':            '원본 VM 의 vm_id — GET /api/v1/servers',
    'REPO':              'GET /api/v1/repositories',
}
out = []
for line in open(src, encoding='utf-8'):
    m = re.match(r'^([A-Z_]+)=(.*)$', line.rstrip('\n'))
    if not m:
        out.append(line.rstrip('\n')); continue
    k = m.group(1)
    if k in SET:
        out.append(f'{k}={SET[k]}')
    elif k in BLANK:
        out.append(f'# 채우는 법: {BLANK[k]}')
        out.append(f'{k}=')
    else:
        out.append(line.rstrip('\n'))
open(dst, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
print(f'  ✓ test/config.env 생성 — 주소 2칸은 채우고, 이 사이트에 아직 없는 {len(BLANK)}칸은 비웠습니다')
PYCFG
else
  warn "test/config.env.example 이 없어 TUI 설정을 만들지 않았습니다"
fi

# `.env` 는 **링크여야 한다.** 일반 파일로 만들면 값이 갈라진다(CLAUDE.md §6).
if [ -L "$TARGET/.env" ]; then
  ok ".env 링크 있음 → $(readlink "$TARGET/.env")"
elif [ -e "$TARGET/.env" ]; then
  # **거부하지 않고 고친다.** 일반 파일이 됐다는 것은 누가 제자리 편집을 해서 링크가
  # 덮였다는 뜻이고(`first_run.sh` 의 옛 `os.replace` 가 그랬다), 그때 **양쪽에 서로
  # 다른 값이 하나씩 남는다** — `.env` 에 MIG_SECRET_KEY, `env/root.env` 에
  # MIG_CMD_API_KEY. 한쪽으로 복사하면 다른 쪽을 잃으므로 합친 뒤 링크를 되돌린다.
  warn ".env 가 링크가 아니라 일반 파일입니다 — 값이 갈라져 있습니다. 합칩니다."
  python3 - "$TARGET/env/root.env" "$TARGET/.env" <<'PYM'
import sys
root, flat = sys.argv[1], sys.argv[2]
def read(p):
    d = {}
    for ln in open(p, encoding='utf-8'):
        t = ln.strip()
        if t and not t.startswith('#') and '=' in t:
            k, v = t.split('=', 1); d[k.strip()] = v.strip()
    return d
over = read(flat); filled = []; conflict = []; out = []
for ln in open(root, encoding='utf-8'):
    t = ln.strip()
    if t and not t.startswith('#') and '=' in t:
        k, v = t.split('=', 1); k, v = k.strip(), v.strip()
        ov = over.get(k, '')
        if not v and ov:
            filled.append(k); out.append(f'{k}={ov}\n'); continue
        if v and ov and v != ov:
            conflict.append(k)
    out.append(ln)
open(root, 'w', encoding='utf-8').writelines(out)
print(f"  ✓ env/root.env 로 합쳤습니다: {len(filled)}칸 ({', '.join(filled) or '없음'})")
if conflict:
    print(f"  ⚠ 양쪽이 다른 칸 {len(conflict)}: {', '.join(conflict)} — 손대지 않았습니다")
PYM
  mv -f "$TARGET/.env" "$TARGET/.env.broken-backup"
  ( cd "$TARGET" && ln -s env/root.env .env )
  ok ".env 를 링크로 되돌렸습니다 (옛 파일은 .env.broken-backup)"
else
  ( cd "$TARGET" && ln -s env/root.env .env )
  ok ".env → env/root.env 링크를 걸었습니다"
fi
chown -h "$OPER_UID":"$OPER_UID" "$TARGET/.env"
chown "$OPER_UID":"$OPER_UID" "$TARGET/env/root.env"

# ══ 끝까지 돌린다 ════════════════════════════════════════════════════════
#
# 여기까지는 **파일만** 놓았다. 아래는 서비스를 띄우고 키를 발급한다 — 되돌리기 어려운
# 쪽이라 `--no-run` 으로 끌 수 있게 두되, **기본은 끝까지 간다**(사용자 지시 2026-10-18).
# 사람이 단계를 외워 이어 치는 동안 틀릴 자리가 너무 많았다.
#
# **발급되는 키는 한 번만 보인다.** 자동으로 돌리면 화면을 놓치기 쉬우므로
# `$TARGET/first-run-keys.txt`(0600)에 남긴다 — 잃어버리는 것보다 파일에 두는 편이 낫다.
if [ "$RUN_ALL" -eq 1 ]; then
  # 파일을 만드는 일은 **직접 한다** — root 든 운영 사용자든 쓸 수 있다. `as_oper` 는
  # 반드시 그 사용자로 돌아야 하는 것(스크립트·docker)에만 쓴다. 중첩 따옴표 안에서
  # 명령치환까지 하면 값에 따옴표가 하나만 들어와도 조용히 깨진다.
  KEYS="$TARGET/first-run-keys.txt"
  ( umask 077; : > "$KEYS" )
  keep() { printf '%s: %s\n' "$1" "$2" >> "$KEYS"; }

  echo
  echo "── 6. 저장소(NFS) ────────────────────────────────────────"
  CIDR=$(grep -m1 '^REPO_EXPORT_CIDR=' "$RESOLVED" | cut -d= -f2-)
  LINE="/srv/mig-repository $CIDR(rw,sync,no_subtree_check,no_root_squash)"
  $SUDO mkdir -p /srv/mig-repository
  if [ -f /etc/exports ] && grep -qF "/srv/mig-repository" /etc/exports; then
    warn "/etc/exports 에 이미 /srv/mig-repository 줄이 있어 그대로 둡니다"
    grep -n '/srv/mig-repository' /etc/exports | sed 's/^/     /'
  else
    printf '%s\n' "$LINE" | $SUDO tee -a /etc/exports >/dev/null
    ok "내보내기 추가: $LINE"
  fi
  $SUDO exportfs -ra && ok "exportfs -ra"

  echo
  echo "── 7. 첫 기동 (first_run.sh) ─────────────────────────────"
  if as_oper sh -c "cd '$TARGET' && scripts/first_run.sh --yes" 2>&1 | tee "$TARGET/first-run.log"; then
    ok "first_run.sh 9단계 완료"
  else
    echo >&2
    die "first_run.sh 가 멈췄습니다 — 위 출력과 $TARGET/first-run.log 를 보십시오.
   고친 뒤 이어서:  cd $TARGET && scripts/first_run.sh --from <단계> --yes"
  fi
  # 한 번만 보이는 MQ 관리자 키를 건져 둔다
  set +o pipefail
  MQKEY=$(grep -oE 'mgt_[A-Za-z0-9_-]{20,}' "$TARGET/first-run.log" | head -1)
  set -o pipefail
  if [ -n "$MQKEY" ]; then
    keep "MQ admin key (mgt_)" "$MQKEY"
    ok "MQ 관리자 키를 $KEYS 에 남겼습니다"
  else
    warn "first-run.log 에서 MQ 관리자 키를 못 찾았습니다 (이미 있어 발급을 건너뛴 경우 정상)"
  fi

  echo
  echo "── 8. operator 키 → MIG_CMD_API_KEY ──────────────────────"
  # **이미 들어 있으면 또 발급하지 않는다.** 다시 돌릴 때마다 키가 하나씩 쌓인다.
  CUR=$(grep -m1 '^MIG_CMD_API_KEY=' "$TARGET/env/root.env" | cut -d= -f2- || true)
  if [ -n "$CUR" ]; then
    ok "MIG_CMD_API_KEY 가 이미 있습니다 — 발급하지 않았습니다"
    OPKEY=""
  else
    OPKEY=$(as_oper sh -c "cd '$TARGET' && docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api" 2>/dev/null | tr -d '\r\n' || true)
  fi
  if printf '%s' "$OPKEY" | grep -qE '^mgt_[A-Za-z0-9_-]{20,}$'; then
    python3 - "$TARGET/env/root.env" "$OPKEY" <<'PYK'
import re, sys
path, key = sys.argv[1], sys.argv[2]
text = open(path, encoding='utf-8').read()
new, n = re.subn(r'(?m)^MIG_CMD_API_KEY=.*$', 'MIG_CMD_API_KEY=' + key, text)
if n == 0:
    new = text.rstrip('\n') + '\nMIG_CMD_API_KEY=' + key + '\n'
open(path, 'w', encoding='utf-8').write(new)
PYK
    keep "MQ operator key (MIG_CMD_API_KEY)" "$OPKEY"
    ok "operator 키를 발급해 env/root.env 에 넣었습니다"
    as_oper sh -c "cd '$TARGET' && docker compose up -d api" >/dev/null 2>&1 && ok "api 재기동"
  elif [ -n "$CUR" ]; then
    :
  else
    warn "operator 키 발급에 실패했습니다 — MIG_CMD_API_KEY 가 비어 있습니다"
    warn "  수동:  cd $TARGET && docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api"
  fi

  echo
  echo "── 9. rest-api admin 토큰 → test/token ───────────────────"
  if [ -f "$TARGET/test/token" ]; then
    warn "test/token 이 이미 있어 건드리지 않았습니다"
  else
    TOK=$(as_oper sh -c "cd '$TARGET' && scripts/bootstrap_admin_token.sh" 2>/dev/null | grep -oE 'mus_[A-Za-z0-9_-]{20,}' | head -1 || true)
    if [ -n "$TOK" ]; then
      ( umask 077; printf %s "$TOK" > "$TARGET/test/token" )
      chown "$OPER_UID":"$OPER_UID" "$TARGET/test/token"
      keep "rest-api admin token (test/token)" "$TOK"
      ok "test/token 생성 (TUI 가 이것을 씁니다)"
    else
      warn "admin 토큰 발급에 실패했습니다 — TUI 는 읽기 전용으로 뜹니다"
      warn "  수동:  cd $TARGET && scripts/bootstrap_admin_token.sh"
    fi
  fi

  echo
  echo "── 10. OpenStack 자격증명 · 저장소 · TUI 설정 ────────────"
  # 여기까지 와야 할 수 있는 일이다 — rest-api 가 떠 있어야 하고(8단계), admin 토큰이
  # 있어야 한다(9단계). 자격증명을 넣어야 플랫폼 번호가 생기고, 그래야 이미지·네트워크
  # 후보를 조회할 수 있다. 순서가 곧 의존 관계다.
  API_BASE="http://$(grep -m1 '^BIND_ADDR=' "$RESOLVED" | cut -d= -f2-):3000/api/v1" \
  TOKEN_FILE="$TARGET/test/token" SITE_ENV="$SITE" CONFIG_ENV="$TARGET/test/config.env" \
  BIND="$(grep -m1 '^BIND_ADDR=' "$RESOLVED" | cut -d= -f2-)" \
  python3 -I - <<'PYOS' || warn "자동 설정이 끝까지 가지 못했습니다 — 위 줄을 보십시오"
import json, os, sys, time, urllib.error, urllib.request

API   = os.environ['API_BASE']
BIND  = os.environ['BIND']
CFG   = os.environ['CONFIG_ENV']
try:
    TOKEN = open(os.environ['TOKEN_FILE'], encoding='utf-8').read().strip()
except OSError:
    print('  ⚠ test/token 이 없어 자동 설정을 건너뜁니다 (9단계가 실패했습니다)')
    sys.exit(0)

def read_env(p):
    d = {}
    try:
        f = open(p, encoding='utf-8')
    except OSError:
        return d
    for ln in f:
        t = ln.strip()
        if t and not t.startswith('#') and '=' in t:
            k, v = t.split('=', 1); d[k.strip()] = v.strip()
    return d

site = read_env(os.environ['SITE_ENV'])

def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method,
        headers={'Authorization': 'Bearer ' + TOKEN, 'Content-Type': 'application/json'},
        data=json.dumps(body).encode() if body is not None else None)
    with urllib.request.urlopen(req, timeout=20) as r:
        raw = r.read().decode()
    return json.loads(raw) if raw else {}

# rest-api 가 뜰 때까지 기다린다. `up -d` 는 기동을 기다려 주지 않는다.
for i in range(30):
    try:
        urllib.request.urlopen(API.rsplit('/api/v1', 1)[0] + '/health', timeout=3).read()
        break
    except Exception:
        time.sleep(2)
else:
    print('  ⚠ rest-api 가 60초 안에 응답하지 않아 자동 설정을 건너뜁니다')
    sys.exit(0)

# ── 자격증명 ──────────────────────────────────────────────────────────────
creds = call('GET', '/cloud-credentials').get('items', [])
if creds:
    print(f"  ✓ 자격증명이 이미 있습니다 (id {creds[0]['id']}) — 건드리지 않았습니다")
elif site.get('OS_AUTH_URL') and site.get('OS_USERNAME') and site.get('OS_PASSWORD'):
    body = {
        'display_name': 'openstack', 'auth_type': 'v3password',
        'auth_url': site['OS_AUTH_URL'], 'username': site['OS_USERNAME'],
        'password': site['OS_PASSWORD'],
    }
    for k, f in (('OS_PROJECT_ID', 'project_id'), ('OS_PROJECT_NAME', 'project_name'),
                 ('OS_USER_DOMAIN_NAME', 'user_domain_name'),
                 ('OS_PROJECT_DOMAIN_ID', 'project_domain_id'),
                 ('OS_REGION_NAME', 'region'), ('OS_INTERFACE', 'interface')):
        if site.get(k):
            body[f] = site[k]
    r = call('POST', '/cloud-credentials', body)
    print(f"  ✓ 자격증명 등록 (id {r.get('id')})")
    for w in r.get('warnings', []):
        print(f"    ⚠ {w}")
    creds = call('GET', '/cloud-credentials').get('items', [])
else:
    print('  · site.env 에 OS_AUTH_URL·OS_USERNAME·OS_PASSWORD 가 없어 등록을 건너뜁니다')
    print('    손으로:  POST /api/v1/cloud-credentials  (docs/deploy/site/README.md 6절)')

# ── 플랫폼·정책 ───────────────────────────────────────────────────────────
fill = {}
plats = call('GET', '/platforms').get('items', []) if creds else []
plat = None
if site.get('PLATFORM'):
    plat = site['PLATFORM']
elif len(plats) == 1:
    plat = str(plats[0]['id'])
elif len(plats) > 1:
    print('  ⚠ 플랫폼이 여럿이라 고르지 않았습니다:')
    for p_ in plats:
        print(f"       {p_['id']}  {p_.get('name')}")
if plat:
    fill['PLATFORM'] = plat
    print(f'  ✓ PLATFORM {plat}')
    for kind, field, key in (('image', 'uuid', 'IMAGE'), ('network', 'name', 'NETWORK'),
                             ('security_group', 'name', 'SECURITY_GROUP'),
                             ('availability_zone', 'name', 'AVAILABILITY_ZONE')):
        if site.get(key):
            fill[key] = site[key]; print(f'  ✓ {key} {site[key]}  (site.env)')
            continue
        items = call('GET', f'/policies/{kind}?platform={plat}').get('items', [])
        if len(items) == 1:
            fill[key] = str(items[0][field]); print(f'  ✓ {key} {fill[key]}  (후보 1개라 자동)')
        else:
            # **복사해 붙이면 되는 꼴로 찍는다.** 이름과 uuid 를 나란히 찍었더니
            # uuid 를 복사해 넣었고(2026-10-18), 대조는 `name` 으로 해서 거부됐다 —
            # 목록에 그 uuid 가 뻔히 보이니 더 혼란스럽다. 칸마다 쓰는 값이
            # 다르다는 것(image 만 uuid)을 목록이 스스로 말해야 한다.
            seen_v = {}
            for it in items:
                seen_v[str(it[field])] = seen_v.get(str(it[field]), 0) + 1
            print(f'  ⚠ {key} — 후보 {len(items)}개라 고르지 않았습니다.')
            print(f'    아래 한 줄을 그대로 site.env 에 넣으십시오 ({kind} 는 {field} 로 맞춥니다):')
            shown = set()
            for it in items:
                v = str(it[field])
                if v in shown:
                    continue
                shown.add(v)
                other = it.get('uuid') if field == 'name' else it.get('name')
                dup = f'  (같은 이름 {seen_v[v]}개)' if seen_v[v] > 1 else ''
                print(f'       {key}={v:<44} # {other}{dup}')

# ── 저장소 ────────────────────────────────────────────────────────────────
REMOTE = '/srv/mig-repository'
repos = call('GET', '/repositories').get('items', [])
hit = next((r for r in repos if r.get('type') == 'nfs'
            and r.get('remote_path') == REMOTE and r.get('ip') == BIND), None)
if hit:
    print(f"  ✓ 저장소가 이미 있습니다 (id {hit['id']})")
else:
    hit = call('POST', '/repositories', {
        'system_name': 'mig-nfs', 'type': 'nfs',
        'local_path': '/mnt/repository', 'remote_path': REMOTE, 'ip': BIND})
    print(f"  ✓ 저장소 등록 (id {hit['id']}) — {BIND}:{REMOTE}")
fill['REPO'] = str(hit['id'])

# ── FLAVOR ────────────────────────────────────────────────────────────────
# **자동으로 고르지 않는다.** 비우면 rest-api 가 원본 스펙을 담는 가장 작은 flavor 를
# 유도한다 — 보통 그것이 맞다. 다만 **동률일 때 무엇이 뽑힐지 정해져 있지 않다**:
# 2026-10-18 사내 OpenStack 에서 `gpu.rtx2000` · `gpu.rtx2000.q35` · `zdm` 셋이
# 전부 `4 vCPU / 8192MB` 로 같았고 GPU 짜리가 뽑혀, GPU 자리가 없어 인스턴스가
# ERROR 로 떨어졌다. 그런 사이트는 여기 적어 둔다 — **다시 깔아도 살아남는다.**
if site.get('FLAVOR'):
    fill['FLAVOR'] = site['FLAVOR']
    print(f"  ✓ FLAVOR {site['FLAVOR']}  (site.env)")

# ── SOURCE ────────────────────────────────────────────────────────────────
# **등록된 서버가 하나뿐일 때만 채운다.** 여럿이면 어느 것을 옮길지는 사람이 정한다.
# 대상 VM 도 agent 를 달고 등록되므로, 사이트가 조금만 돌아도 금방 여럿이 된다.
srv = call('GET', '/servers?limit=200').get('items', [])
if site.get('SOURCE'):
    fill['SOURCE'] = site['SOURCE']; print(f"  ✓ SOURCE {site['SOURCE']}  (site.env)")
elif len(srv) == 1:
    fill['SOURCE'] = srv[0]['vm_id']
    print(f"  ✓ SOURCE {fill['SOURCE']}  ({srv[0].get('display_name')} — 등록된 서버가 하나라 자동)")
elif srv:
    print(f'  ⚠ SOURCE — 등록된 서버 {len(srv)}개라 고르지 않았습니다:')
    for v in srv:
        print(f"       {v['vm_id']}  {v.get('display_name'):<32} {v.get('connection')}")
else:
    print('  · SOURCE — 등록된 서버가 없습니다. 원본 VM 에 agent 를 붙이십시오:')
    print('       agent/enroll_agent.sh <관리VM IP>   (꾸러미의 agent/ 안)')

# ── test/config.env 채우기 ────────────────────────────────────────────────
try:
    lines = open(CFG, encoding='utf-8').read().splitlines(True)
except OSError:
    print('  ⚠ test/config.env 가 없어 채우지 못했습니다'); sys.exit(0)
out, done = [], []
for ln in lines:
    t = ln.strip()
    if t and not t.startswith('#') and '=' in t:
        k = t.split('=', 1)[0].strip()
        if k in fill:
            out.append(f'{k}={fill[k]}\n'); done.append(k); continue
    out.append(ln)
open(CFG, 'w', encoding='utf-8').writelines(out)
print(f"  ✓ test/config.env 채움: {', '.join(done) or '없음'}")
left = [k for k in ('PLATFORM','IMAGE','NETWORK','SECURITY_GROUP','AVAILABILITY_ZONE','REPO','SOURCE','FLAVOR')
        if k not in done]
if left:
    print(f"  · 남은 칸: {', '.join(left)} — site.env 에 적고 install.sh 를 다시 돌리면 채워집니다")
PYOS
  chown "$OPER_UID":"$OPER_UID" "$TARGET/test/config.env" 2>/dev/null || true

  echo
  echo "── 11. 검증 ──────────────────────────────────────────────"
  as_oper sh -c "cd '$TARGET' && scripts/stack.sh verify" || warn "verify 가 통과하지 못했습니다 — 위 출력을 보십시오"

  echo
  echo "── 끝 ────────────────────────────────────────────────────"
  chown "$OPER_UID":"$OPER_UID" "$KEYS" "$TARGET/first-run.log" 2>/dev/null || true
  chmod 600 "$KEYS" 2>/dev/null || true
  echo "  발급된 키는 $KEYS 에 있습니다 (0600). 안전한 곳으로 옮기고 지우십시오."
  echo
  # **「하나」가 아니었다**(2026-12-03 정정). 자격증명 말고 에이전트 등록이 남는다 —
  # 그것 없이는 `test/config.env` 의 `SOURCE=` 를 채울 수 없어 작업을 걸 수 없다.
  # 자동화 경로에서도 원본 VM 은 **다른 기계**라 이 스크립트가 손댈 수 없다.
  echo "  **남은 수작업은 둘입니다.**"
  echo
  echo "  (1) OpenStack 자격증명 — 비밀번호가 필요해서 자동으로 못 합니다."
  echo "      env 가 아니라 DB 로 들어갑니다:"
  echo "       POST /api/v1/cloud-credentials   (admin 권한, 위 mus_ 토큰)"
  echo "      보내는 칸과 openrc 의 대응:  $TARGET/docs/deploy/site/README.md 6절"
  echo
  echo "  (2) 원본·대상이 될 VM 에 agent 붙이기 — **그 VM 에서** 돌립니다:"
  echo "       sudo ./enroll_agent.sh <이 관리 VM 의 IP>"
  echo "      찍히는 vm_id 가 test/config.env 의 SOURCE= 에 넣는 값입니다."
  echo "      관리 VM 을 다시 깐 경우에는 --reset-state 를 붙이십시오 — 빠뜨리면 등록이"
  echo "      성공으로 보이고 작업이 imaging 에서 멈춥니다(오류가 안 납니다)."
  echo
  echo "  TUI:  cd $TARGET && scripts/control.sh"
  echo "  되돌리기:  sudo ./uninstall.sh --check   (무엇이 지워지는지 먼저 봅니다)"
  echo "  test/config.env 의 빈 칸(이미지·네트워크·원본·저장소)은 자격증명 등록 뒤에 채웁니다."
  exit 0
fi

echo
echo "── 남은 할 일 ────────────────────────────────────────────"
cat <<NEXT
  ① 저장소(NFS) 를 엽니다 — /etc/exports 에 한 줄, 대역은 site.env 의 REPO_EXPORT_CIDR
       /srv/mig-repository  $(grep -m1 '^REPO_EXPORT_CIDR=' "$RESOLVED" | cut -d= -f2-)(rw,sync,no_subtree_check,no_root_squash)
       sudo mkdir -p /srv/mig-repository && sudo exportfs -ra

  ② 첫 기동 — 9단계 멱등 절차가 알아서 합니다
       cd $TARGET && scripts/first_run.sh

     8단계에서 **관리자 키(mgt_...)가 화면에 한 번만** 나옵니다. 지금 보관하십시오.
     다시 볼 수 없습니다(DB 에는 해시만 들어갑니다).

  ③ MIG_CMD_API_KEY 를 채웁니다 — **비워 둔 칸입니다**
     rest-api 가 MQ 에 명령을 넣을 때 쓰는 operator 키이고, MQ 의 api_key 표에
     등록된 값이어야 합니다. ③의 admin 키로 발급해 env/root.env 에 적습니다:

       cd $TARGET
       docker compose run --rm -T mig-mq-cli create-api-key --role operator --name rest-api
       \${EDITOR:-vi} env/root.env     # MIG_CMD_API_KEY= 에 그 값을 붙입니다
       docker compose up -d api

     (MIG_SECRET_KEY 는 ②의 3단계가 알아서 채웁니다 — 손대지 마십시오.)

  ④ OpenStack 자격증명을 등록합니다 — **env 파일이 아니라 DB 로 들어갑니다**
     env/openstack.cloud.yaml·openstackrc.sh 는 사람이 보는 참고본이고 코드가
     읽지 않습니다. 실제 값은 이 창구로 넣어야 암호화돼 저장됩니다:

       POST /api/v1/cloud-credentials   (admin 권한)

     보내는 칸과 openrc 의 대응은 docs/deploy/site/README.md 6절에 있습니다.

  ⑤ TUI 를 쓰려면 토큰이 하나 더 필요합니다
     rest-api 용 admin 토큰(mus_...)이고, ②의 MQ admin 키(mgt_...)와 **다른 것**입니다:

       cd $TARGET && scripts/bootstrap_admin_token.sh
       # 찍힌 mus_... 를 test/token 에 넣습니다 (한 번만 보입니다)

     그 뒤 TUI:  cd $TARGET && scripts/control.sh
     test/config.env 의 빈 칸(이미지·네트워크·원본·저장소)은 그 화면이나 API 로
     값을 확인해 채웁니다 — 주소 두 칸은 이미 채워져 있습니다.

  ⑥ 원본·대상이 될 VM 에 agent 를 붙입니다 — **관리 VM 의 IP 하나만 주면 됩니다**
     그 VM 에서(이 호스트가 아닙니다). enroll_agent.sh 와 install_agent.sh 를 가져가
     돌립니다:

       sudo ./enroll_agent.sh <이 관리 VM 의 IP>

     찍히는 vm_id 가 test/config.env 의 SOURCE= 에 넣는 값입니다.

     **관리 VM 을 다시 깐 경우에는 --reset-state 를 붙이십시오.** 주소가 그대로면
     agent 가 옛 vm id 와 명령 커서를 계속 들고 있는데, 새 DB 는 그 id 를 모릅니다 —
     빠뜨리면 등록은 성공으로 보이고 작업이 imaging 에서 멈춥니다(오류가 안 납니다).

  ⑦ 검증
       cd $TARGET && scripts/stack.sh verify

  절차 전체와 막혔을 때 볼 곳:  $TARGET/docs/deploy/site/README.md
NEXT
