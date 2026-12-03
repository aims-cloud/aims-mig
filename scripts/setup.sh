#!/usr/bin/env bash
#
# setup.sh — **clone 한 저장소에서 관리 VM 한 벌을 끝까지 세운다.**
#
#   scripts/setup.sh                   0~5 단계 전부
#   scripts/setup.sh --check           아무것도 바꾸지 않고 사전 점검만
#   scripts/setup.sh --yes             없는 것을 묻지 않고 설치한다 (비대화형)
#   scripts/setup.sh --no-run          빌드까지만. first_run.sh 는 돌리지 않는다
#   scripts/setup.sh --ip 10.0.0.5     client VM 이 보는 주소를 직접 준다 (기본 자동 탐지)
#   scripts/setup.sh --rebuild         이미 있는 산출물도 다시 만든다
#   scripts/setup.sh --from provider   그 단계부터 끝까지
#
# ## 단계
#
#   0. 사전 점검   docker · docker compose · tar · python3 · docker 데몬 접근
#                  없으면 prereq.sh 로 설치할지 묻는다 (맨 VM 이면 여기서 걸린다)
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
# docker 설치도 여기서 만들지 않는다. `deploy/site/prereq.sh` 가 이미 한다 —
# 0단계는 **부를지만 정한다.**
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

# **원래 인자를 따로 들고 있는다.** 0단계가 docker 그룹을 얻어 자기를 다시 띄울 때
# 같은 인자로 띄워야 하는데, 아래 while 이 shift 로 전부 먹어 버린다.
ORIG_ARGS=("$@")

site_ip=""; check_only=0; run_all=1; rebuild=0; from=""; assume_yes=0
while [ $# -gt 0 ]; do
  case "$1" in
    --ip)      [ $# -ge 2 ] || die "--ip 에 값이 없습니다"; site_ip=$2; shift ;;
    --check)   check_only=1 ;;
    --yes|-y)  assume_yes=1 ;;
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
#
# **없는 것을 모아서 한 번에 말한다.** 하나씩 die 하면 맨 VM 에서 `--check` 를 돌려도
# 첫 줄만 보고 끝나서, 무엇이 더 없는지는 설치하고 다시 돌려야 알게 된다(2026-12-01 실측:
# 새 Ubuntu 24.04 에서 "docker 가 없습니다" 한 줄만 나왔다).
PREREQ="$ROOT/deploy/site/prereq.sh"

probe_missing() {  # 없는 것만 줄 단위로 찍는다. 다 있으면 아무것도 찍지 않는다
  local c
  for c in docker tar python3 sha256sum; do
    command -v "$c" >/dev/null 2>&1 || echo "$c 없음"
  done
  if command -v docker >/dev/null 2>&1; then
    docker compose version >/dev/null 2>&1 || echo "docker compose (v2 플러그인) 없음"
  fi
  # 프로비저닝 컨테이너가 state 를 쓰는 곳. 없으면 한참 뒤 실제 요청에서
  # `EACCES: mkdir '/var/lib/mig/prov/...'` 로 죽는다 — prereq.sh 가 setgid 로 만든다.
  [ -d /var/lib/mig/prov ] || echo "/var/lib/mig/prov 없음"
  return 0
}

head2 "0. 사전 점검"

missing=$(probe_missing)
if [ -n "$missing" ]; then
  while IFS= read -r line; do echo "  ✗ $line"; done <<<"$missing"
  echo
  if [ "$check_only" -eq 1 ]; then
    say "deploy/site/prereq.sh 가 이것들을 만듭니다:  sudo $PREREQ"
    say "점검만 했습니다 (--check). 바꾼 것은 없습니다."
    exit 1
  fi
  [ -f "$PREREQ" ] || die "$PREREQ 가 없습니다 — 저장소가 온전한지 보십시오"

  # **설치는 묻고 한다.** apt 로 패키지를 넣고 /etc/docker 를 만드는 일이라,
  # 남의 기계에서 말없이 할 일이 아니다. `--yes` 로 묻지 않게 한다.
  if [ "$assume_yes" -eq 0 ]; then
    say "deploy/site/prereq.sh 가 설치합니다 — docker · compose 플러그인 · nfs-kernel-server,"
    say "그리고 /project · /srv/mig-repository · /var/lib/mig/prov. 이미 있는 것은 건너뜁니다."
    printf '  sudo 로 설치하고 이어서 진행하겠습니까? [y/N] '
    ans=""; read -r ans || true
    case "$ans" in
      y|Y|yes|YES|Yes) ;;
      *) die "설치하지 않았습니다 — 직접 돌리고 다시 오십시오:  sudo $PREREQ" ;;
    esac
  fi
  say "→ sudo bash $PREREQ"
  sudo -- bash "$PREREQ" || fail "prereq.sh 가 실패했습니다 — 위 출력을 보십시오"
  ok "prereq.sh 완료"
fi

# **설치 직후에는 docker 그룹이 이 셸의 자격에 없다.** prereq.sh 가 `usermod -aG docker` 를
# 해도 적용은 새 로그인부터이고(그래서 그쪽이 「다시 로그인하십시오」를 찍는다), 여기서 바로
# `docker info` 를 하면 거부된다. `sg` 로 자기를 다시 띄우면 재로그인 없이 그룹을 얻는다.
# `SETUP_REEXEC` 는 무한 재실행을 막는다 — 다시 띄워도 안 되면 그때는 진짜 문제다.
if ! docker info >/dev/null 2>&1; then
  if [ "${SETUP_REEXEC:-0}" = "1" ]; then
    fail "docker 데몬에 닿지 못합니다 — 데몬이 떠 있는지 보십시오 (그룹은 이미 얻었습니다)"
  fi
  dmem=$(getent group docker 2>/dev/null | cut -d: -f4 || true)
  if command -v sg >/dev/null 2>&1 && case ",$dmem," in *,"$(id -un)",*) true ;; *) false ;; esac; then
    ok "docker 그룹을 얻어 다시 시작합니다 (sg docker — 재로그인 없이)"
    cmd=$(printf '%q' "$SELF/setup.sh")
    for a in ${ORIG_ARGS+"${ORIG_ARGS[@]}"}; do cmd+=" $(printf '%q' "$a")"; done
    export SETUP_REEXEC=1
    exec sg docker -c "$cmd"
  fi
  fail "docker 데몬에 닿지 못합니다 — 데몬이 떠 있고 이 계정이 docker 그룹인지 보십시오"
fi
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

# **견본에 주석으로만 있는 칸.** `#MIG_PROVISION_PLUGIN_DIR=/project/...` 로 꺼져 있어서
# 아래 루프가 건드리지 않고 지나간다. 그대로 두면 compose 가 기본값 `/project/...` 를 쓰는데,
# 저장소가 `/project` 가 아니면 **없는 경로**다. 이 값은 도커 데몬이 호스트에서 해석하는
# bind 원본이라, 틀리면 그 자리에 빈 디렉토리가 붙고 `tofu init` 이 조용히 실패한다
# (`compose.yaml` 이 MIG_PROVISION_STATE_ROOT 에 대해 적어 둔 함정과 같은 원리다).
# 그래서 **설치 루트에서 파생해 뒤에 덧붙인다** — install.sh 의 EXTRA 와 같은 방식이다.
#
# `MIG_TF_PLUGIN_DIR` 과 **다른 변수다.** 그쪽은 first_run.sh 가 읽는 상대경로이고 규칙이
# 반대다. 한쪽 값을 다른 쪽에 복사하면 조용히 깨진다(견본 주석도 같은 것을 경고한다).
repo_root = os.path.dirname(os.path.dirname(os.path.abspath(src)))
EXTRA = {
    'MIG_PROVISION_PLUGIN_DIR': f'{repo_root}/api/tofu-prov/plugins',
    # 아래 셋은 **install.sh 의 EXTRA 와 같은 값이다.** 두 생성기는 쌍이므로 같은 칸을
    # 내보내야 한다. 2026-12-01 실측으로 여기 빠져 있던 것을 찾았다 — 넷 다 견본에서
    # 주석 처리돼 있어 위 루프가 지나가고, compose 기본값이 쓰이고 있었다.
    #
    # `MIG_PROVISION_MODE` — compose 기본값은 `disabled` 다. 그대로 두면 **스택은 뜨지만
    # VM 을 못 만든다.** 3.170 에서 `first_run.sh` 30/0 과 `stack.sh verify` 14/0 이
    # 나왔는데도 `MIG_PROVISION_MODE=disabled` 로 돌고 있었다 — 그 둘은 기동과 health 만
    # 본다. compose.yaml 이 기본값을 `disabled` 로 둔 이유("못 하는데 할 수 있는 척하면
    # migration 이 '시작됨' 으로 남고 VM 은 영원히 생기지 않는다")가 그대로 일어난다.
    #
    # `docker` 로 쓸 수 있는 근거는 compose.yaml 이 적어 둔 전제 셋이 이 순서에서 충족되기
    # 때문이다 — 4단계가 미러를 풀고 위 PLUGIN_DIR 이 그 실재하는 경로를 가리키며,
    # state 뿌리는 prereq.sh 가 `1000:10001 2770` setgid 로 만들고, `group_add` 에는
    # `10001` 이 compose 에 박혀 있다. **4단계보다 앞에서 docker 로 바꾸면 안 된다.**
    'MIG_PROVISION_MODE': 'docker',
    # first_run.sh:210 이 읽는 **상대경로**다. 위 PLUGIN_DIR 과 규칙이 반대다.
    'MIG_TF_PLUGIN_DIR': './api/tofu-prov/plugins',
    # 비밀이 아니라 열거형이다(`open` | `token`, api/src/config.ts 의 envEnum).
    # compose 기본값은 빈 값이고, 난수를 넣으면 기동이 깨진다.
    'MQ_REPORT_AUTH': 'open',
}

# **프로비저닝 이미지 태그.** rest-api 가 요청 1건당 이 이미지로 컨테이너를 띄운다.
# 적지 않으면 compose 에 박힌 번호가 쓰이는데, 그 번호는 `BUILD` 가 올라갈 때마다 낡는다
# (2026-12-02 실측: 빌드는 b17, compose 기본값은 b16 → 첫 작업이
# `No such image: tofu-prov:2.0.0-b16` 으로 죽었다. 기동 검증은 통과했다).
#
# 계산은 `api/tofu-prov/scripts/lib.sh` 의 `mig_version`·`mig_build` 와 같다 —
# 파일이 없을 때의 기본값(2.0.0 / 0)까지 같게 둔다. 그 두 함수가 태그의 근거이고
# 여기서 추측하지 않는다. 2단계가 빌드 뒤 실제 태그와 이 값을 대조한다.
def _read(path, default):
    try:
        with open(path, encoding='utf-8') as f:
            v = f.read().strip()
            return v if v else default
    except OSError:
        return default

_pv = _read(os.path.join(repo_root, 'api/tofu-prov/VERSION'), '2.0.0')
_pb = _read(os.path.join(repo_root, 'api/tofu-prov/BUILD'), '0')
EXTRA['MIG_PROVISION_IMAGE'] = f'tofu-prov:{_pv}-b{_pb}'

alphabet = string.ascii_letters + string.digits
rnd = lambda n=32: ''.join(secrets.choice(alphabet) for _ in range(n))

n_rnd = n_drv = 0
seen, out = set(), []
with open(src, encoding='utf-8') as f:
    for line in f:
        m = re.match(r'^([A-Z_][A-Z0-9_]*)=(.*)$', line.rstrip('\n'))
        if not m:
            out.append(line.rstrip('\n')); continue
        k, v = m.group(1), m.group(2)
        seen.add(k)
        if k in DERIVED:
            v = DERIVED[k]; n_drv += 1
        elif k in LEAVE_EMPTY:
            v = ''
        elif k == 'OPENSTACK_SECRET_KEY':
            v = base64.b64encode(secrets.token_bytes(32)).decode(); n_rnd += 1
        elif k in SECRET_KEYS:
            v = rnd(); n_rnd += 1
        out.append(f'{k}={v}')

add = [k for k in EXTRA if k not in seen]
if add:
    out.append('')
    out.append('# setup.sh 가 더한 줄 — 견본에 주석으로만 있어 위 루프가 지나간 것들')
    for k in add:
        out.append(f'{k}={EXTRA[k]}')

with open(dst, 'w', encoding='utf-8') as f:
    f.write('\n'.join(out) + '\n')
os.chmod(dst, 0o600)
print(f'  ✓ env/root.env 생성 — 난수 {n_rnd}칸, 파생 주소 {n_drv}칸, '
      f'더한 줄 {len(add)}개, 비워 둔 칸 {sorted(LEAVE_EMPTY)}')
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

# **빌드한 태그와 .env 의 값을 대조한다.** 1단계가 VERSION·BUILD 로 계산해 적어 두는데,
# 빌드 스크립트가 다른 태그를 붙였으면(`--tag` 를 직접 주는 등) 둘이 갈린다. 갈린 채로
# 두면 rest-api 가 없는 이미지를 찾아 **첫 작업에서** 404 로 죽는다 — 기동 검증은 통과한다.
# 그래서 여기서 멈춘다. 고치는 자리는 `.env` 의 MIG_PROVISION_IMAGE 한 줄이다.
built_img=$(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tofu-prov:' | head -1 || true)
env_img=$(grep -m1 '^MIG_PROVISION_IMAGE=' "$ROOT/env/root.env" 2>/dev/null | cut -d= -f2- || true)
if [ -n "$built_img" ] && [ -n "$env_img" ] && [ "$built_img" != "$env_img" ]; then
  fail "프로비저닝 이미지 태그가 갈렸습니다
     빌드된 것 : $built_img
     .env 의 값: $env_img
   env/root.env 의 MIG_PROVISION_IMAGE 를 빌드된 값으로 맞추고 다시 돌리십시오"
fi
[ -n "$built_img" ] && ok "프로비저닝 이미지 태그 일치: $built_img"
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

  # **컨테이너가 읽을 수 있게 만든다.** tofu-prov 는 `mig` 사용자로 돌고 이 디렉토리를
  # bind mount 로 받는다. `mkdir -p` 는 umask 를 따르므로 umask 077 에서는 0700 이 되고,
  # 그러면 컨테이너가 들어가지 못해 preflight 가 이렇게 거절한다 —
  #   `cannot read the provider mirror … (PermissionError)` → 종료 2
  # 2026-12-02 실측: 첫 마이그레이션이 여기서 죽었다. 기동 검증은 전부 통과했다.
  # `a+rX` 는 디렉토리에 r+x, 파일에 r 만 준다(실행 비트는 있던 것만 유지).
  chmod -R a+rX "$PLUG"
  ok "미러 설치: provider zip ${zips}개  ($(basename "$archive"))  권한 $(stat -c %a "$PLUG")"
fi
fi

# ── 5. run ────────────────────────────────────────────────────────────────
if want run && [ "$run_all" -eq 1 ]; then
head2 "5. run — scripts/first_run.sh"
# **`--yes` 를 넘긴다.** first_run.sh 의 `secrets` 단계는 비워 둔 `MIG_SECRET_KEY` 를
# 생성된 비밀 파일 값으로 채우려고 `.env` 를 고치는데, 그건 확인을 받는 동작이라
# 비대화형에서는 `--yes` 없이 거부한다(2026-12-01 실측: 그 자리에서 멈췄다).
# 넘기지 않으면 `--yes` 가 「묻지 말고 진행」이라는 약속을 5단계에서 깨뜨린다.
run_args=()
[ "$assume_yes" -eq 1 ] && run_args+=(--yes)
"$ROOT/scripts/first_run.sh" ${run_args+"${run_args[@]}"} \
  || fail "first_run.sh 실패 — 고친 뒤 scripts/first_run.sh --from <단계> 로 이어서 돌리십시오"

# ── MIG_CMD_API_KEY — 비워 둔 칸을 여기서 채운다 ──────────────────────────
#
# rest-api 가 MQ 에 명령을 넣을 때 쓰는 operator 키다. **비어 있으면 기동은 된다.**
# `api/src/config.ts` 의 `requireCmdApiKey()` 가 발행 시점에 막으므로, `first_run.sh` 와
# `stack.sh verify` 를 다 통과한 뒤 **첫 작업 등록에서** 죽는다(2026-12-02 실측:
# first_run 30/0 · verify 14/0 인 스택이 이 칸만 비어 있었다). `MIG_PROVISION_MODE` 가
# `disabled` 로 남던 것과 같은 모양의 구멍이라 같은 자리에서 닫는다.
#
# **`install.sh` 는 이것을 자동화하지 않는다 — 일부러다.** 그쪽은 운영 사이트에 깔는
# 경로라 자격증명 발급은 사람이 검토하는 편이 맞다. 여기는 clone·시연 경로다.
#
# cli 는 키 원문을 **stdout 으로 한 번만** 찍고 id·hint 는 stderr 로 보낸다. 그래서
# stdout 만 받으면 파싱할 것이 없다. `--bootstrap` 은 주지 않는다 — 그것은 「표에 키가
# 하나도 없을 때만」이라 이미 admin 키가 있는 이 시점에는 종료코드 3 으로 거부된다.
CMD_KEY_NAME=rest-api
cur_key=$(grep -m1 '^MIG_CMD_API_KEY=' "$ROOT/env/root.env" 2>/dev/null | cut -d= -f2- || true)
if [ -n "$cur_key" ] && [ "$rebuild" -eq 0 ]; then
  skip "MIG_CMD_API_KEY 는 이미 채워져 있어 그대로 둡니다 (${cur_key:0:10}…)"
else
  say "MIG_CMD_API_KEY 발급 — operator 키, name=${CMD_KEY_NAME}"
  if ! new_key=$( cd "$ROOT" && docker compose run --rm -T mig-mq-cli \
                    create-api-key --role operator --name "$CMD_KEY_NAME" 2>/dev/null ); then
    rc=$?
    [ "$rc" -eq 3 ] \
      && fail "create-api-key 가 거부했습니다 (종료 3 — 보통 이름 중복). 이미 '${CMD_KEY_NAME}' 키가
     있으면 그 값을 env/root.env 의 MIG_CMD_API_KEY= 에 붙이거나, 다른 이름으로 받으십시오:
       cd $ROOT && docker compose run --rm -T mig-mq-cli create-api-key --role operator --name <다른이름>"
    fail "create-api-key 실패 (종료코드 ${rc}) — docker compose logs mig-mq-api 를 보십시오"
  fi
  new_key=$(printf '%s' "$new_key" | tr -d ' \r\n')
  # `mgt_` + 43자. 형식이 어긋나면 쓰지 않는다 — 틀린 값을 넣으면 인증 오류로 바뀔 뿐이다.
  case "$new_key" in mgt_??????????????????????????????????????????? ) ;;
    *) fail "발급된 키 형식이 예상과 다릅니다 (mgt_ + 43자가 아님) — 쓰지 않았습니다" ;;
  esac

  # **`env/root.env` 를 직접 고친다.** `.env` 는 그 파일로 가는 링크이므로 `.env` 에
  # `sed -i` 를 걸면 링크가 일반 파일로 바뀌어 값이 갈라진다(CLAUDE.md 6절).
  # 키는 **stdin 으로** 넘긴다 — argv 나 환경변수에 두면 `ps` · `/proc` 에 비친다.
  # 그래서 heredoc 대신 `python3 -c` 를 쓴다(heredoc 이 stdin 을 차지한다).
  printf '%s' "$new_key" | python3 -c '
import re, sys
key = sys.stdin.read().strip()
path = sys.argv[1]
src = open(path, encoding="utf-8").read()
out, n = re.subn(r"(?m)^MIG_CMD_API_KEY=.*$", lambda _m: "MIG_CMD_API_KEY=" + key, src)
if n == 0:
    out, n = src.rstrip("\n") + "\nMIG_CMD_API_KEY=" + key + "\n", 1
if n != 1:
    sys.exit("MIG_CMD_API_KEY 줄이 %d개입니다 — 손으로 정리하십시오" % n)
open(path, "w", encoding="utf-8").write(out)
' "$ROOT/env/root.env" || fail "env/root.env 에 MIG_CMD_API_KEY 를 쓰지 못했습니다"

  # api 는 이 값을 환경에서 읽으므로 다시 만들어야 한다.
  ( cd "$ROOT" && docker compose up -d api ) >/dev/null 2>&1 \
    || fail "api 재기동 실패 — cd $ROOT && docker compose up -d api"

  # **들어갔는지 확인한다.** 쓰고 재기동했는데 컨테이너가 못 보는 경우가 있다
  # (`.env` 가 링크가 아니게 되어 값이 갈라진 경우 등). 값은 찍지 않고 대조만 한다.
  api_cid=$( cd "$ROOT" && docker compose ps -q api 2>/dev/null || true )
  if [ -n "$api_cid" ]; then
    seen=$(docker inspect "$api_cid" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
      | grep -m1 '^MIG_CMD_API_KEY=' | cut -d= -f2- || true)
    [ "$seen" = "$new_key" ] \
      || fail "api 컨테이너가 새 MIG_CMD_API_KEY 를 못 봅니다 — .env 가 env/root.env 링크인지 보십시오"
  fi
  ok "MIG_CMD_API_KEY 발급·반영 (${new_key:0:10}…) · api 재기동"
  unset new_key cur_key seen
fi
fi

echo
if [ "$run_all" -eq 1 ] && want run; then
  ok "끝났습니다. 상태는 scripts/stack.sh status · 점검은 scripts/stack.sh verify"
  say "화면: scripts/control.sh      마이그레이션 한 건: cd test && ./migrate_full.sh"

  # **스택이 떠도 아직 작업을 받지 못한다.** 아래 셋은 사람이 채워야 하고, 둘은
  # 기동 검증을 통과한 뒤 **첫 작업에서** 막힌다 — 그래서 여기서 찍는다.
  #   · /etc/exports  : prereq.sh 가 열어 줄 대역을 모르므로 건드리지 않는다
  #   · MIG_CMD_API_KEY : config.ts 의 requireCmdApiKey() 가 쓰는 시점에 검사한다
  #   · 자격증명      : env 가 아니라 DB 로 들어간다
  # `install.sh` 의 「남은 할 일」과 같은 내용이다. 그쪽은 꾸러미 설치 경로이고
  # 이쪽은 clone 경로인데, **받는 사람이 알아야 하는 것은 같다.**
  # **대역 계산은 install.sh 와 같은 규칙이다** — 그쪽은 `ipaddress.ip_interface(…).network`
  # 로 넷마스크를 적용해 `10.0.0.0/24` 꼴을 만든다. 인터페이스 주소를 그대로(`10.0.0.5/24`)
  # 찍으면 exportfs 가 받기는 해도 읽는 사람이 호스트 하나로 오해한다.
  repo_cidr=$(ip -4 -o addr show scope global 2>/dev/null \
    | awk -v ip="$site_ip" '$4 ~ "^"ip"/" {print $4; exit}' \
    | python3 -c 'import ipaddress,sys
v=sys.stdin.read().strip()
print(ipaddress.ip_interface(v).network if v else "")' 2>/dev/null || true)
  [ -n "$repo_cidr" ] || repo_cidr="<client 대역>"
  echo
  echo "── 남은 할 일 ─────────────────────────────────────────────"
  cat <<NEXT
  ① 저장소(NFS) 를 엽니다 — prereq.sh 는 /etc/exports 를 건드리지 않습니다
       grep -q /srv/mig-repository /etc/exports 2>/dev/null \\
         || echo '/srv/mig-repository  ${repo_cidr}(rw,sync,no_subtree_check,no_root_squash)' \\
            | sudo tee -a /etc/exports
       sudo exportfs -ra && sudo exportfs -v

     위 대역은 이 호스트의 넷마스크에서 뽑은 것입니다. client VM 이 다른 대역이면 고치십시오.
     no_root_squash 는 agent 가 root 로 돌기 때문에 필요합니다 — 대역을 좁게 두십시오.

     넣은 뒤 **원본 VM 에서 실제로 마운트해 보십시오.** exports 가 들어간 것과 쓰기가
     되는 것은 다른 문제입니다:
       showmount -e ${site_ip}
       mount -t nfs ${site_ip}:/srv/mig-repository /mnt/t && touch /mnt/t/.probe

  ①-2 그 저장소를 등록합니다 — 돌려받는 id 가 test/config.env 의 REPO= 입니다
       POST /api/v1/repositories    type=nfs, path=${site_ip}:/srv/mig-repository

  ② 대상 클라우드 자격증명을 등록합니다 — **env 가 아니라 DB 로 들어갑니다**
       POST /api/v1/cloud-credentials   (admin 권한)

     env/ 의 openstack.cloud.yaml · openstackrc.sh 는 사람이 보는 참고본이고 코드가
     읽지 않습니다. 이 창구로 넣어야 OPENSTACK_SECRET_KEY 로 암호화돼 저장됩니다.

     화면(scripts/control.sh)을 쓰려면 rest-api 용 admin 토큰이 하나 더 필요합니다:
       scripts/bootstrap_admin_token.sh     # 찍힌 mus_... 를 test/token 에 (한 번만 보입니다)

  ③ 원본·대상이 될 VM 에 agent 를 붙입니다 — **관리 VM 의 IP 하나만 주면 됩니다**
     그 VM 에서(이 호스트가 아닙니다):
       scp ${site_ip}:/project/deploy/site/enroll_agent.sh .
       scp ${site_ip}:/project/scripts/install_agent.sh .
       sudo ./enroll_agent.sh ${site_ip}

     찍히는 vm_id 가 test/config.env 의 SOURCE= 에 넣는 값입니다.

     **관리 VM 을 다시 깐 경우에는 --reset-state 를 붙이십시오.** 주소가 그대로면
     agent 가 옛 vm id 와 명령 커서를 계속 들고 있는데, 새 DB 는 그 id 를 모릅니다 —
     빠뜨리면 등록은 성공으로 보이고 작업이 imaging 에서 멈춥니다(오류가 안 납니다).

  ④ 확인
       scripts/stack.sh verify

  (MIG_CMD_API_KEY · MIG_SECRET_KEY 는 위에서 이미 채웠습니다 — 손대지 마십시오.)

  각 단계의 명령과 본문, 막혔을 때 볼 곳은 OPERATIONS.md 에 절별로 있습니다.
  포트와 망 요건은 README.md 의 「네트워크 요건」입니다.
NEXT
else
  ok "빌드까지 끝났습니다 (--no-run). 기동은 scripts/first_run.sh"
fi
