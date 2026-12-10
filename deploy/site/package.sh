#!/usr/bin/env bash
#
# package.sh — 다른 사이트에 세울 관리 VM 한 벌을 묶는다. **기존 관리 VM 에서 돌린다.**
#
#   deploy/site/package.sh                     dist/site-<날짜> 에 묶는다
#   deploy/site/package.sh --out /mnt/usb/pkg  자리를 직접 준다
#   deploy/site/package.sh --public            공개 이미지(mariadb·rabbitmq·nginx)도 담는다
#   deploy/site/package.sh --no-images         소스와 설정만 (새 사이트에서 직접 빌드할 때)
#
# ## 무엇을 담고 무엇을 안 담나
#
# **비밀은 한 바이트도 안 담는다.** `env/root.env`(실값) · `env/openstack*` ·
# `env/admin-api-key.env` · `mq/new_agent/mq_server/docker/env`(MQ 서버 비밀) 전부
# 제외한다. 새 사이트의 비밀은 그 사이트에서 새로 만든다 — 복사하면 한 사이트가 뚫렸을 때
# 둘 다 뚫린다. 담는 것은 `*.example` 견본뿐이다.
#
# **`api/tofu-prov/OPENSTACK/` 도 제외한다.** 참고 원본이고 평문 비밀번호·사이트별 실값이
# 들어 있다(`CLAUDE.md` §8). 컨테이너 이미지에 안 들어가는 것과 같은 이유로 꾸러미에도
# 안 들어간다.
#
# **`mq/kafka` 와 `mq/*_source.tar.gz` (3.2GB) 는 제외한다.** 백업 안내가 이것을
# 「대용량 자산」으로 백업 대상에 올려 두었는데, **compose 어느 파일도 참조하지 않는다**
# (2026-10-17 실측: `compose.yaml` · `deploy/*/compose.yaml` 전부 참조 0건). CDC 를 쓰던
# 때의 잔재다. 새 사이트에 필요 없다.
#
# **에이전트 번들은 핀 하나만 담는다.** `dist/` 에 29개 273MB 가 쌓여 있지만 새 사이트가
# 필요로 하는 것은 `MIG_AGENT_BUNDLE_URL` 이 가리키는 그 하나와 `latest` 별칭이다.
# `latest` 는 수동 설치 절차(`AGENT_INSTALL.md`)가 쓰므로 같이 담는다.
#
# ## 묶은 뒤 검사한다
#
# 제외 목록은 **쓰는 순간에만 맞다.** 파일이 하나 생기면 조용히 새는 길이 된다. 그래서
# 묶고 나서 **결과물 안을 다시 훑어** 금지 경로가 들어갔는지 본다. 하나라도 걸리면
# 꾸러미를 지우고 종료 1 이다. 「제외했으니 없을 것이다」로 끝내지 않는다.
set -euo pipefail

SELF=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$SELF/../.." && pwd -P)

die()  { echo "✗ $*" >&2; exit 1; }
say()  { echo "  $*"; }
ok()   { echo "  ✓ $*"; }

out=""; want_public=0; want_images=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out)        [ $# -ge 2 ] || die "--out 에 값이 없습니다"; out=$2; shift ;;
    --public)     want_public=1 ;;
    --no-images)  want_images=0 ;;
    -h|--help)    awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)            die "모르는 옵션: $1" ;;
  esac
  shift
done

[ -n "$out" ] || out="$ROOT/dist/site-$(date +%Y%m%d-%H%M%S)"
command -v tar >/dev/null || die "tar 가 없습니다"
[ "$want_images" -eq 1 ] && { command -v docker >/dev/null || die "docker 가 없습니다"; }

# 이미지 태그는 추측하지 않고 **지금 쓰는 값**에서 읽는다. compose 의 기본값이 곧 그 값이다.
env_or() { # 이름, 기본값
  local v=""
  [ -r "$ROOT/.env" ] && v=$(grep -m1 "^$1=" "$ROOT/.env" 2>/dev/null | cut -d= -f2- || true)
  [ -n "$v" ] || v=$(grep -m1 -oE "\\\$\{$1:-[^}]+\}" "$ROOT/compose.yaml" 2>/dev/null | sed "s/.*:-//;s/}//" || true)
  printf '%s' "${v:-$2}"
}
MIG_SERVER_IMAGE=$(env_or MIG_SERVER_IMAGE 'mig-mq-server:2.0.0-b1')
MIG_PROVISION_IMAGE=$(env_or MIG_PROVISION_IMAGE 'tofu-prov:2.0.0-b16')

echo "꾸러미를 만듭니다 → $out"
mkdir -p "$out"/{images,bundle,env}

# ── 1. 소스 ───────────────────────────────────────────────────────────────
# **자기 출력물을 삼키지 않게 막는다.** 기본 출력 자리가 `ROOT/dist` 라서, 두 번째로
# 돌리면 tar 가 첫 번째 꾸러미를 통째로 담는다 — 2026-10-17 에 실제로 났다(107MB 중
# 77MB 가 이전 꾸러미였다). `dist` 를 고정 제외하고, `--out` 을 저장소 안 다른 곳으로
# 준 경우까지 막으려고 그 경로도 동적으로 뺀다.
rel_out=""
case "$out" in "$ROOT"/*) rel_out="$(basename "$ROOT")/${out#"$ROOT"/}" ;; esac

# **개발용 `CLAUDE.md` 를 운영용으로 바꿔 담는다**(사용자 지시 2026-10-18).
# 저장소의 `CLAUDE.md` 는 네 세션이 코드를 나눠 고치는 규칙서다 — 세션 분담, worklog,
# changelog 에이전트, git 방침. **배포된 VM 에서 Claude 를 여는 사람에게는 쓸모가 없고
# 오히려 「여기서 코드를 고쳐도 된다」로 읽힌다.** 그 자리에 `CLAUDE.deploy.md` 를
# `CLAUDE.md` 라는 이름으로 넣는다(tar 의 `--transform`).
#
# 같은 이유로 **개발 과정 기록**(`docs/WORKLOG.md` · `docs/HANDOFF.md` ·
# `docs/NEXT_STEPS_*` · `docs/issues/`)과 **문서 작성 에이전트**(`.claude/agents/`)도
# 빼고, 운영에 쓰이는 문서(`init.md` · `deploy/` · 시나리오 · api·mq 레퍼런스 ·
# `CHANGELOG`)는 남긴다. hookify 규칙은 남긴다 — 그쪽은 안전장치다.

# **`.env` 와 `secrets` 는 경로를 고정하지 않는다.** tar 의 `--exclude` 는 기본이
# 비고정이라 **이름이 같은 구성요소를 어디서든** 걸러 낸다. 경로를 박았다가
# 2026-10-17 에 실제로 샜다 — `project/.env` 만 막아서 `deploy/app/.env` ·
# `deploy/data/.env` 와, 있는 줄도 몰랐던 `mq/new_agent/mq_server/secrets/`(토큰 4개 ·
# `db_password` · `mig_secret_key`)가 그대로 들어갔다. 아래 검사가 잡아서 알았다.
say "소스를 묶는 중…"
tar czf "$out/source.tar.gz" -C "$(dirname "$ROOT")" \
  --exclude="$(basename "$ROOT")/.git" \
  --exclude="$(basename "$ROOT")/env/root.env" \
  --exclude="$(basename "$ROOT")/env/root.env.bak*" \
  --exclude="$(basename "$ROOT")/env/deploy-app.env" \
  --exclude="$(basename "$ROOT")/env/deploy-data.env" \
  --exclude="$(basename "$ROOT")/env/deploy-*.env.bak*" \
  --exclude="$(basename "$ROOT")/env/admin-api-key.env" \
  --exclude="$(basename "$ROOT")/env/openstack.cloud.yaml" \
  --exclude="$(basename "$ROOT")/env/openstackrc.sh" \
  --exclude="$(basename "$ROOT")/mq/new_agent/mq_server/docker/env" \
  --exclude='.env' \
  --exclude='secrets' \
  --exclude='token' \
  --exclude='*.token' \
  --exclude="$(basename "$ROOT")/api/tofu-prov/OPENSTACK" \
  --exclude="$(basename "$ROOT")/mq/kafka" \
  --exclude="$(basename "$ROOT")/mq/kafka_source.tar.gz" \
  --exclude="$(basename "$ROOT")/mq/origin_source.tar.gz" \
  --exclude="$(basename "$ROOT")/mq/new_agent/mig_agent/dist" \
  --exclude="$(basename "$ROOT")/test/out" \
  --exclude="$(basename "$ROOT")/test/config.env" \
  --exclude="$(basename "$ROOT")/CLAUDE.md" \
  --exclude="$(basename "$ROOT")/.claude/agents" \
  --exclude="$(basename "$ROOT")/docs/WORKLOG.md" \
  --exclude="$(basename "$ROOT")/docs/HANDOFF.md" \
  --exclude="$(basename "$ROOT")/docs/NEXT_STEPS_2026-09-22.md" \
  --exclude="$(basename "$ROOT")/docs/issues" \
  --transform="s|^$(basename "$ROOT")/deploy/site/CLAUDE\.deploy\.md\$|$(basename "$ROOT")/CLAUDE.md|" \
  --exclude="$(basename "$ROOT")/dist" \
  ${rel_out:+--exclude=$rel_out} \
  --exclude='*/node_modules' \
  --exclude='*/__pycache__' \
  --exclude='*.pyc' \
  "$(basename "$ROOT")"
ok "source.tar.gz  $(du -h "$out/source.tar.gz" | cut -f1)"

# ── 2. 묶은 것을 다시 훑는다 ──────────────────────────────────────────────
say "금지 경로가 들어갔는지 검사 중…"
# **`.example` 는 걸리면 안 된다 — 견본은 담아야 하는 파일이다.** 그래서 접미사를
# 끝에 고정한다(`$` 또는 `.bak*`). 처음에 고정하지 않아 `root.env.example` 셋이 걸렸다.
FORBIDDEN='(^|/)(\.env$|secrets/|env/root\.env(\.bak[0-9]*)?$|env/deploy-(app|data)\.env(\.bak[0-9]*)?$|env/admin-api-key\.env$|env/openstack[^/]*$|tofu-prov/OPENSTACK/|docker/env/|token$|[^/]*\.(pem|p12|token)$|id_rsa$)'
# **한 번에 변수로 받는다.** 전에는 `| head -20 | grep -q .` 였는데, `grep -q` 가 첫 줄에
# 바로 끝나면서 위쪽에 SIGPIPE 를 날리고 `pipefail` 이 그 141 을 집어 **검사가 통째로
# 건너뛰어질 수 있었다.** 검사가 조용히 안 도는 것이 제일 나쁘다.
leak=$(tar tzf "$out/source.tar.gz" | grep -E "$FORBIDDEN" || true)
if [ -n "$leak" ]; then
  echo "── 걸린 것 ($(printf '%s\n' "$leak" | wc -l)건) ──" >&2
  printf '%s\n' "$leak" | head -20 >&2
  rm -rf "$out"
  die "비밀이 들어갔습니다. 꾸러미를 지웠습니다 — 제외 목록을 고치고 다시 돌리십시오."
fi
ok "비밀 없음 (금지 경로 0건)"

# ── 2-2. 이름이 아니라 **모양**으로 한 번 더 본다 ────────────────────────
#
# 경로 목록은 아는 이름만 막는다. 2026-10-17 에 `.env` 를 막고도 `deploy/*/.env` 가
# 샜고, 2026-10-18 에는 `test/token`(살아 있는 47바이트 `mus_` 토큰)이 샜다 — 둘 다
# 「그 이름을 몰라서」였다. 그래서 **내용을 본다.** 토큰은 접두어가 정해져 있어
# (`api/src/tokens.ts` 의 PREFIX) 모양으로 찾을 수 있다.
#
# 실측 2026-10-18: 저장소 전체에서 이 모양으로 걸린 것은 `test/token` 하나뿐이었다.
# 오탐이 없으므로 치명으로 둔다 — 경고로 두면 아무도 안 본다.
say "토큰 모양 문자열이 들어갔는지 검사 중…"
scan=$(mktemp -d)
tar xzf "$out/source.tar.gz" -C "$scan"
# **자리표시자와 진짜 토큰을 가른다.** 문서에 `mus_xxxxxxxx…x` 같은 예시가 있어서
# 단순 정규식은 그것까지 잡는다(2026-10-18 실측: `docs/시나리오-…md` 가 걸렸다).
# 진짜 토큰은 base64url 이라 글자 종류가 많고, 자리표시자는 한두 글자의 반복이다.
# 그래서 **접두어 뒤의 서로 다른 글자 수**로 가린다 — 8종 미만이면 예시로 본다.
shaped=$(SCAN="$scan" python3 -I - <<'PYSCAN' || true
import os, re, sys
root = os.environ['SCAN']
tok = re.compile(r'(?:mus|mgt)_([A-Za-z0-9_-]{20,})')
pem = re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----')
hits = []
for dirpath, _, files in os.walk(root):
    for name in files:
        f = os.path.join(dirpath, name)
        try:
            if os.path.getsize(f) > 4 * 1024 * 1024:
                continue
            text = open(f, encoding='utf-8', errors='strict').read()
        except (OSError, UnicodeDecodeError):
            continue
        if pem.search(text) or any(len(set(m)) >= 8 for m in tok.findall(text)):
            hits.append(os.path.relpath(f, root))
print('\n'.join(sorted(hits)))
PYSCAN
)
rm -rf "$scan"
if [ -n "$shaped" ]; then
  echo "-- 걸린 것 --" >&2
  printf '%s\n' "$shaped" | head -20 >&2
  rm -rf "$out"
  die "토큰·개인키로 보이는 내용이 들어갔습니다. 꾸러미를 지웠습니다 — 제외 목록을 고치십시오."
fi
ok "토큰 모양 0건"

# ── 3. 이미지 ─────────────────────────────────────────────────────────────
if [ "$want_images" -eq 1 ]; then
  imgs=("$MIG_SERVER_IMAGE" "$MIG_PROVISION_IMAGE")
  [ "$want_public" -eq 1 ] && imgs+=(mariadb:11 rabbitmq:4-management-alpine nginx:alpine)
  for img in "${imgs[@]}"; do
    docker image inspect "$img" >/dev/null 2>&1 || die "이미지가 없습니다: $img
   먼저 빌드하십시오 — mq/new_agent/mq_server/scripts/build_image.sh · api/tofu-prov/scripts/build_image.sh"
    f="$out/images/$(printf '%s' "$img" | tr '/:' '__').tar"
    say "docker save $img"
    docker save "$img" -o "$f"
  done
  ok "이미지 ${#imgs[@]}개  $(du -sh "$out/images" | cut -f1)"
else
  rmdir "$out/images" 2>/dev/null || true
  ok "이미지 건너뜀 (--no-images)"
fi

# ── 4. 에이전트 번들 — 핀 하나와 latest ───────────────────────────────────
DIST="$ROOT/mq/new_agent/mig_agent/dist"
pin_url=$(grep -m1 '^MIG_AGENT_BUNDLE_URL=' "$ROOT/.env" 2>/dev/null | cut -d= -f2- || true)
pin=$(basename "${pin_url:-}")
if [ -n "$pin" ] && [ -f "$DIST/$pin" ]; then
  cp -- "$DIST/$pin" "$out/bundle/"
  [ -f "$DIST/$pin.sha256" ] && cp -- "$DIST/$pin.sha256" "$out/bundle/"
  # `latest` 는 심볼릭 링크다. 링크가 아니라 **내용**을 담아야 새 사이트에서 끊기지 않는다.
  for l in mig-agent-latest-linux-amd64.tar.gz mig-agent-latest-linux-amd64.tar.gz.sha256; do
    [ -e "$DIST/$l" ] && cp -L -- "$DIST/$l" "$out/bundle/"
  done
  ok "에이전트 번들  $pin (+latest)  $(du -sh "$out/bundle" | cut -f1)"
else
  say "⚠ 에이전트 번들을 못 찾았습니다 (.env 의 MIG_AGENT_BUNDLE_URL = ${pin_url:-미설정})"
  say "  새 사이트에서 직접 빌드하거나 dist/ 에서 손으로 넣으십시오."
fi

# ── 5. 설정 견본과 설치 스크립트 ──────────────────────────────────────────
for f in "$ROOT"/env/*.example; do [ -e "$f" ] && cp -- "$f" "$out/env/"; done
cp -- "$SELF/install.sh" "$SELF/prereq.sh" "$SELF/uninstall.sh" "$SELF/site.env.example" "$out/"
chmod +x "$out/install.sh" "$out/prereq.sh" "$out/uninstall.sh"

# **client VM 으로 가져갈 두 파일은 따로 둔다.** 꾸러미 전체(161MB)를 원본 VM 마다
# 옮길 이유가 없다 — 이 둘만 scp 하면 agent 가 붙는다.
mkdir -p "$out/agent"
cp -- "$SELF/enroll_agent.sh" "$ROOT/scripts/install_agent.sh" "$out/agent/"
chmod +x "$out/agent/enroll_agent.sh" "$out/agent/install_agent.sh"
ok "설정 견본 $(ls -1 "$out/env" | wc -l)개 + prereq·install·uninstall + agent/ 2개 + site.env.example"

# ── 6. 지문 ───────────────────────────────────────────────────────────────
( cd "$out" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
cat > "$out/manifest.json" <<JSON
{
  "made_at":        "$(date -Is)",
  "made_on":        "$(hostname)",
  "server_image":   "$MIG_SERVER_IMAGE",
  "prov_image":     "$MIG_PROVISION_IMAGE",
  "agent_bundle":   "${pin:-}",
  "images_included": $([ "$want_images" -eq 1 ] && echo true || echo false),
  "public_images_included": $([ "$want_public" -eq 1 ] && echo true || echo false),
  "note": "비밀은 들어 있지 않다. 새 사이트에서 새로 만든다 — docs/deploy/site/README.md"
}
JSON

echo
echo "완료  $(du -sh "$out" | cut -f1)  →  $out"
echo
echo "다음 — 전부 새 VM 에서:"
echo "  1) 옮깁니다            rsync -a $out/ <새VM>:~/site-pkg/"
echo "  2) 준비 (맨 VM 이면)   sudo ./prereq.sh      docker · nfs · /project"
echo "  3) 설치                ./install.sh --check  → ./install.sh --target /project"
echo "  4) 절차 전체는         docs/deploy/site/README.md"
