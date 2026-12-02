#!/bin/sh
# enroll_agent.sh — 원본·대상 VM 에 agent 를 붙인다. **관리 VM 의 IP 하나만 주면 된다.**
#
#   sudo ./enroll_agent.sh 192.168.3.110
#   sudo ./enroll_agent.sh 192.168.3.110 --check     무엇을 할지만 본다
#   sudo ./enroll_agent.sh 192.168.3.110 --force     이미 깔려 있어도 다시
#
# ## 왜 IP 하나인가
#
# 나머지는 전부 그 IP 에서 받아올 수 있다. 사람이 번들 주소와 **64자 해시**를 손으로
# 옮기다 틀리는 것이 이 작업에서 제일 흔한 실패였다(2026-10-18 에 한 글자 빠져 63자로
# 거부당했다). 받아오면 틀릴 자리가 없다.
#
#   MQ        http://<IP>:8000      명령 수신
#   보고      http://<IP>:3000      rest-api
#   번들      http://<IP>:8088/mig-agent-latest-linux-amd64.tar.gz
#   해시      같은 주소 + .sha256   ← 번들 서버가 같이 내보낸다 (실측)
#
# **등록 토큰도 필요 없다.** rest-api 의 `registration` 기본값이 `open` 이라 토큰 없는
# 첫 등록을 받는다(`api/src/config.ts`). agent 는 토큰이 없으면 Authorization 을 아예
# 붙이지 않고, 등록에 성공하면 받은 vm 토큰을 제 자리에 저장한다.
#
# ## 이미 깔려 있을 때 — **여기가 함정이다**
#
# 번들의 `install.sh` 는 **기존 `agent.conf` 를 덮어쓰지 않는다**(새 기본값을
# `agent.conf.new` 로 둘 뿐이다). 그래서 옛 사이트를 보던 VM 에 다시 깔면 바이너리만
# 바뀌고 **주소는 옛 관리 VM 을 계속 가리킨다.** 설치는 성공으로 보이고 등록은 안 된다.
# 이 스크립트는 설치 뒤 `command_url`·`report_url` 을 **직접 확인하고 맞춘다.**
set -eu

die() { echo "✗ $*" >&2; exit 1; }
ok()  { echo "  ✓ $*"; }
say() { echo "  $*"; }

IP=""; CHECK=0; FORCE=""
for a in "$@"; do
  case "$a" in
    --check|--dry-run) CHECK=1 ;;
    --force)           FORCE=--force ;;
    -h|--help) awk 'NR>1 { if (!/^#/) exit; sub(/^# ?/,""); print }' "$0"; exit 0 ;;
    -*) die "모르는 옵션: $a" ;;
    *)  IP="$a" ;;
  esac
done
[ -n "$IP" ] || die "관리 VM 의 IP 를 주십시오:  sudo ./enroll_agent.sh 192.168.3.110"
[ "$(id -u)" -eq 0 ] || [ "$CHECK" -eq 1 ] || die "root 로 돌려야 합니다:  sudo ./enroll_agent.sh $IP"

MQ="http://$IP:8000"; REPORT="http://$IP:3000"; BUNDLE="http://$IP:8088"
LATEST="$BUNDLE/mig-agent-latest-linux-amd64.tar.gz"
ROOT=/opt/mig/agent
CONF="$ROOT/agent.conf"

# 내려받기 도구 하나는 있어야 한다. 번들 install.sh 도 같은 둘 중 하나를 쓴다.
if command -v curl >/dev/null 2>&1; then
  GET() { curl -fsS --max-time 20 "$1"; }
  CODE() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || echo 000; }
elif command -v wget >/dev/null 2>&1; then
  GET() { wget -qO- --timeout=20 "$1"; }
  CODE() { wget -q -S -O /dev/null --timeout=5 "$1" 2>&1 | awk '/HTTP\//{c=$2} END{print (c==""?"000":c)}'; }
else
  die "curl 도 wget 도 없습니다 — 하나는 설치해야 합니다"
fi

echo "── 1. 관리 VM 에 닿는지 ──────────────────────────────────"
bad=0
for pair in "MQ:$MQ/health" "보고:$REPORT/health" "번들:$LATEST"; do
  name=${pair%%:*}; url=${pair#*:}
  c=$(CODE "$url")
  # 번들은 파일이라 200, health 는 200. 000 만 "못 닿았다" 이다.
  if [ "$c" = "000" ]; then echo "  ✗ $name  $url  → 응답 없음"; bad=1
  else ok "$name  $c"; fi
done
[ "$bad" -eq 0 ] || die "관리 VM 에 닿지 않습니다. 같은 망인지, 그쪽 서비스가 떠 있는지 보십시오.
   관리 VM 에서:  cd /project && scripts/stack.sh status"

echo
echo "── 2. 번들 주소와 해시 받아오기 ──────────────────────────"
SHALINE=$(GET "$LATEST.sha256") || die "$LATEST.sha256 을 못 읽었습니다"
SHA=$(printf '%s' "$SHALINE" | awk '{print $1}')
NAME=$(printf '%s' "$SHALINE" | awk '{print $2}')
[ ${#SHA} -eq 64 ] || die "받은 해시가 64자가 아닙니다 (${#SHA}자): $SHA"
[ -n "$NAME" ] && URL="$BUNDLE/$NAME" || URL="$LATEST"
ok "번들  $URL"
ok "해시  $SHA"

echo
echo "── 3. 설치 ───────────────────────────────────────────────"
if [ "$CHECK" -eq 1 ]; then
  say "(--check) install_agent.sh --bundle-url $URL --bundle-sha256 $SHA \\"
  say "            --server $MQ --report-url $REPORT $FORCE"
  say "(--check) 그 뒤 $CONF 의 command_url·report_url 을 $IP 로 맞춥니다"
  echo; echo "점검만 했습니다 — 아무것도 바꾸지 않았습니다."
  exit 0
fi

# install_agent.sh 는 같은 디렉토리에 있거나 /project/scripts 에서 복사해 온다.
SELF_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
INST="$SELF_DIR/install_agent.sh"
[ -f "$INST" ] || INST=/tmp/install_agent.sh
[ -f "$INST" ] || die "install_agent.sh 를 못 찾았습니다.
   관리 VM 에서 가져오십시오:  scp <관리VM>:/project/scripts/install_agent.sh $SELF_DIR/"

sh "$INST" --bundle-url "$URL" --bundle-sha256 "$SHA" \
           --server "$MQ" --report-url "$REPORT" ${FORCE:+$FORCE}

echo
echo "── 4. agent.conf 가 이 관리 VM 을 보는지 ─────────────────"
# **설치가 성공해도 여기를 봐야 한다.** 기존 conf 는 덮어쓰지 않으므로 옛 주소가 남는다.
[ -f "$CONF" ] || die "$CONF 이 없습니다 — 설치가 끝나지 않았습니다"
changed=0
for kv in "command_url=$MQ" "report_url=$REPORT"; do
  key=${kv%%=*}; want=${kv#*=}
  cur=$(awk -F= -v k="$key" '$1 ~ "^[ \t]*"k"[ \t]*$" {sub(/^[ \t]+/,"",$2); sub(/[ \t]+$/,"",$2); print $2}' "$CONF" | tail -1)
  if [ "$cur" = "$want" ]; then
    ok "$key = $want"
  else
    say "$key 이 '$cur' 입니다 → '$want' 로 고칩니다"
    if grep -qE "^[ \t]*$key[ \t]*=" "$CONF"; then
      sed -i "s|^[ \t]*$key[ \t]*=.*|$key = $want|" "$CONF"
    else
      printf '%s = %s\n' "$key" "$want" >> "$CONF"
    fi
    changed=1
  fi
done
if [ "$changed" -eq 1 ]; then
  ok "$CONF 을 고쳤습니다"
  # **주소가 바뀌면 `state/` 를 통째로 비킨다.** 토큰만 치우면 모자란다 —
  # 2026-10-18 실측으로 둘이 더 나왔다:
  #
  #   state/vm.json   옛 사이트의 vm id. 재등록 전에 날아간 보고가 그 id 를 달고 가
  #                   `422 vm_id_mismatch` 로 거부됐다.
  #   state/inbox.json  **옛 사이트의 명령 커서**(로그의 `after=3`). 새 사이트는 seq 1
  #                   부터 발행하므로, 커서가 3 이면 그 명령들이 **배달 없이 implicit
  #                   ack** 되어 작업이 imaging 에서 영원히 멈춘다. 오류가 한 줄도 안 난다.
  #
  # 다른 관리 VM 으로 옮기는 것은 **다른 기계가 되는 것**에 가깝다. 반쯤 남은 상태가
  # 제일 나쁘다. 지우지 않고 비켜 두므로 필요하면 들여다볼 수 있다.
  if [ -d "$ROOT/state" ]; then
    OLD="$ROOT/state.old-site.$(date +%Y%m%d%H%M%S)"
    mv -f "$ROOT/state" "$OLD"
    mkdir -p "$ROOT/state"; chmod 700 "$ROOT/state"
    say "옛 사이트의 state/ 를 비켰습니다 ($OLD) — 토큰·vm id·명령 커서가 전부 거기 있습니다"
    say "  새 관리 VM 에 새 vm id 로 등록됩니다"
  fi
fi

echo
echo "── 5. 기동 ───────────────────────────────────────────────"
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart mig-agent.service && ok "mig-agent 재시작"
  sleep 3; systemctl is-active mig-agent.service
elif [ -x /etc/init.d/mig-agent ]; then
  /etc/init.d/mig-agent restart && ok "mig-agent 재시작"
else
  say "init 스크립트를 찾지 못했습니다 — 수동으로 띄우십시오"
fi

echo
echo "── 끝 ────────────────────────────────────────────────────"

# **등록됐는지 여기서 확인한다.** 전에는 「관리 VM 의 서버 목록에 뜨는지 보십시오」로
# 넘기면서 `cd /project && scripts/control.sh` 를 찍었는데, 그것은 **관리 VM 의 명령**이다.
# 이 스크립트는 원본·대상 VM 에서 도니 그 자리에 `/project` 가 없다 — 칠 수 없는 명령을
# 안내하고 있었다(2026-12-02 실측). 등록 결과는 agent 가 `state/vm.json` 에 적으므로
# **이 호스트에서 읽힌다.** 운영자가 다음에 필요한 것이 바로 그 vm id 다.
vm_id=""
tries=0
while [ "$tries" -lt 10 ]; do
  if [ -s "$ROOT/state/vm.json" ]; then
    vm_id=$(sed -n 's/.*"vm_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
              "$ROOT/state/vm.json" 2>/dev/null | head -1)
    if [ -n "$vm_id" ]; then break; fi
  fi
  tries=$((tries + 1))
  sleep 2
done

if [ -n "$vm_id" ]; then
  ok "등록 완료 — vm_id = $vm_id"
  say "관리 VM 의 서버 목록에 이 id 로 뜹니다."
  say "마이그레이션을 걸 때 test/config.env 의 SOURCE= 에 넣는 값이 이것입니다."
else
  say "20초 안에 등록이 확인되지 않았습니다. 로그부터 보십시오:"
  say "     tail -30 $ROOT/logs/agent.log"
  say "관리 VM 에 닿는 것은 1절에서 확인했으므로, 보통 agent 쪽입니다."
fi

# **없을 때만 말한다.** 깔려 있어도 찍어서 두 번 설치하게 만들고 있었다(2026-12-02 실측).
# 판정은 번들의 install.sh 와 같은 방식이다 — 패키지 이름이 아니라 mount 헬퍼로 본다.
if ! command -v mount.nfs >/dev/null 2>&1 && ! command -v mount.nfs4 >/dev/null 2>&1; then
  echo
  say "저장소가 NFS 면 nfs-common 이 필요합니다 — 지금 이 호스트에는 없습니다:"
  say "     apt-get install -y nfs-common     # 또: yum install -y nfs-utils"
fi
