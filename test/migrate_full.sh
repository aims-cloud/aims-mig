#!/usr/bin/env bash
# migrate_full.sh — 마이그레이션 요청부터 모니터링까지 한 번에
#
# 지금까지는 요청을 손으로 `curl` 하고, 거기서 받은 번호를 다시
# `scripts/migrate_watch.sh` 에 넘겨야 했다. 이 스크립트가 그 둘을 붙인다.
#
# 사용법 (이 디렉토리 안에서 실행한다)
#   ./migrate_full.sh                     요청하고 바로 따라간다
#   ./migrate_full.sh --job test31        작업 이름을 직접 정한다
#   ./migrate_full.sh --dry-run           보낼 본문만 만들어 보여 주고 끝낸다
#                                         (out/ 에 아무것도 남기지 않는다)
#   ./migrate_full.sh --no-watch          요청만 하고 끝낸다 (번호를 찍어 준다)
#   ./migrate_full.sh --body 내것.json    만들어 둔 본문을 그대로 보낸다
#   ./migrate_full.sh --watch 53          이미 돌고 있는 것을 따라간다
#   ./migrate_full.sh --watch last        방금 낸 요청을 다시 따라간다
#   ./migrate_full.sh --cleanup 53        끝난 것의 대상 VM 을 지운다
#   ./migrate_full.sh --list              최근 마이그레이션 목록
#   ./migrate_full.sh --watch-api 55      API 만으로 따라간다 (DB·docker 불필요)
#   ./migrate_full.sh --logs 55           기록을 파일로 모은다 (collect_logs.sh)
#   ./migrate_full.sh --no-logs           모니터링 뒤 자동 수집을 하지 않는다
#   ./migrate_full.sh --no-exit           작업이 끝나도 감시를 끊지 않는다 (옛 동작)
#   ./migrate_full.sh --grace 60          끝난 뒤 늦게 오는 사건을 몇 초 더 기다릴지 (기본 25)
#
# 값은 `config.env` 에서 읽는다. 없으면 `config.env.example` 을 복사하라고 알려 준다.
#
# **보내는 본문은 손으로 적지 않는다.** 원본 VM 의 파티션 구성을 API 에서 읽어
# `backup[]` 과 `recovery[]` 를 만든다 — `recovery_device` 를 잘못 적는 것이 이
# 요청에서 가장 흔하고 가장 늦게 드러나는 실수다.
#
# **실제로 물렸다 (2026-09-29).** `recovery_device` 를 `/dev/vda1`(대상 VM 의 **돌고
# 있는** 루트)로 줬더니 벤더 프로그램이 `recovery target overlaps mounted filesystem: /`
# 로 336ms 만에 거부했다. 값 하나가 틀린 것인데, 그 값이 맞으려면 **복구 대상이 마운트
# 되어 있지 않아야** 한다는 것을 그때 알았고, 그래서 `recoveryready` → `setupbootdisk`
# → 재부팅 → `recovery` 순서(원래 디스크가 마운트에서 풀린 뒤에 복구한다)를 세워야
# 했다. **절차 전체가 이 값 하나에서 나왔다.** 손으로 적어 보려는 마음이 들면 이 줄을
# 읽어라.
#
# **그래서 본문을 만드는 곳은 여기 하나다.** `scripts/control.sh` 가 이 스크립트를
# 부르면서 **본문을 직접 만들지 않는 쪽**을 고른 이유도 그것이다 —
# 두 곳에서 만들면 스키마가 바뀔 때 한쪽이 조용히 틀린다.
#
# 보낸 본문과 받은 응답은 `out/<작업이름>/` 에 남는다. 나중에 "무엇을 보냈더라" 를
# 답할 수 있어야 한다.
#
# **이 옵션 넷은 다른 도구와의 계약이다 — 이름을 바꾸거나 지우기 전에 알려라.**
#
#   --source   --job   --dry-run   --no-watch
#
# `scripts/control.sh`(`잡부` 세션, 2026-10-13)가 서버 화면에서 이 넷으로 요청을
# 낸다 — 작업 이름을 받아 `--dry-run` 으로 **미리보기를 먼저 보여 주고**, 사용자가
# 확인하면 `--no-watch` 로 보내 출력에서 `✓ migration N` 을 읽는다. 미리보기를 보기
# 전에는 보낼 수 없게 되어 있다.
#
# **이 의존은 어디에도 적혀 있지 않았다.** 그래서 여기 적는다 —
# 적어 두지 않으면 옵션을 정리하는 다음 사람이 **남의 화면을 조용히 깬다.**
#
# 종료 코드: 0 정상 · 2 사용법·설정 오류 · 3 사전 점검 실패 · 4 요청 거부

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)
cd "$HERE"

# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# `sed -n '2,30p'` 로 두었다가 2026-10-06 에 옵션 두 줄을 더하면서 머리말이 30행을 넘겨
# **「종료 코드」 줄이 조용히 사라졌다.** 그때는 맞던 숫자가 구조가 바뀌며 거짓이 된 것이고,
# 잘린 쪽이 아무 말을 하지 않으므로 알아차리기 어렵다. 같은 날
# `scripts/migrate_watch.sh` 의 `usage()` 에서 똑같은 것을 찾았다.
usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }
die()   { echo "✗ $1" >&2; exit "${2:-2}"; }
ok()    { echo "  ✓ $*"; }
warn()  { echo "  ⚠ $*"; }

# ── 인자 ───────────────────────────────────────────────────────────
job=""; target_name=""; body_file=""; dry=0; watch=1; watch_id=""
cleanup_id=""; list=0; extra_watch=(); logs_id=""; autologs=1; api_watch=0
autoexit=1; grace=""; grace_env="${WATCH_GRACE:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --job)      job="${2:-}";         shift 2 ;;
    --name)     target_name="${2:-}"; shift 2 ;;
    --body)     body_file="${2:-}";   shift 2 ;;
    --watch)    watch_id="${2:-}";    shift 2 ;;
    --watch-api) watch_id="${2:-}"; api_watch=1; shift 2 ;;
    --api-watch) watch_id="${2:-}"; api_watch=1; shift 2 ;;
    --cleanup)  cleanup_id="${2:-}";  shift 2 ;;
    --source)   OVERRIDE_SOURCE="${2:-}";  shift 2 ;;
    --image)    OVERRIDE_IMAGE="${2:-}";   shift 2 ;;
    --network)  OVERRIDE_NETWORK="${2:-}"; shift 2 ;;
    --logs)     logs_id="${2:-}";   shift 2 ;;
    --no-logs)  autologs=0; shift ;;
    --no-exit)  autoexit=0; shift ;;
    --grace)    grace="${2:-}"; shift 2 ;;
    --list)     list=1; shift ;;
    --dry-run)  dry=1; shift ;;
    --no-watch) watch=0; shift ;;
    --interval) extra_watch+=(--interval "${2:-}"); shift 2 ;;
    --append)   extra_watch+=(--append); shift ;;
    -h|--help)  usage 0 ;;
    *)          die "모르는 옵션입니다: $1 (--help)" ;;
  esac
done

# ── 설정 ───────────────────────────────────────────────────────────
# **root 로 돌려도 막지 않는다 — 문제만 없앤다.**
#
# 처음에는 여기서 멈추게 해 뒀는데 그것이 틀렸다. root 로 돌리면 `out/` 아래가 root
# 소유로 남아 그 뒤 보통 사용자가 기록을 못 쓰는 것은 사실이다(2026-10-06 실측:
# `collect_logs.sh` 가 `Permission denied` 로 막혔다). 그런데 **root 로 로그인해 쓰는
# 환경에서는 "sudo 없이 다시 하라" 는 안내가 성립하지 않는다** — 내릴 sudo 가 없다.
# 한 번의 사고를 보고 경고를 중단으로 바꾼 것이 과했다.
#
# 그래서 막지 않고, 만든 것을 **저장소 소유자에게 돌려준다.** 그러면 root 로 돌려도
# 다음 사람이 그 기록을 쓸 수 있다.
OWNER=$(stat -c '%U:%G' "$HERE" 2>/dev/null || echo "")
[[ "$EUID" -eq 0 && -n "$OWNER" && "$OWNER" != "root:root" ]] && HANDBACK=1 || HANDBACK=0
(( HANDBACK )) && echo "ℹ root 로 돌고 있습니다 — 만드는 파일은 $OWNER 소유로 돌려 둡니다."

# **EXIT 트랩 하나로 두 가지를 치운다.**
#  · 만든 파일의 소유권을 저장소 소유자에게 돌려준다(root 로 돌렸을 때만).
#  · 감시견(`watchdog`)을 반드시 거둔다 — `Ctrl-C` 로 끊든 오류로 죽든, 남겨 두면
#    끝난 뒤에도 몇 초마다 API 를 두드리는 프로세스가 떠 있게 된다.
WATCHDOG_PID=""
WATCH_PID=""
# `--dry-run` 이 만든 `out/<작업이름>` 이다. **비어 있으면 아무것도 지우지 않는다.**
DRY_CLEAN=""
WATCH_FLAG=""

# **프로세스 하나만 끊으면 모자랄 수 있다 — 자식부터 끊는다.**
#
# 2026-10-06 에 실제로 당했다. `scripts/migrate_watch.sh` 가 `python3 - <<'PY'` 로 돌았고,
# 그래서 `$!` 는 그것을 감싼 bash 였고 화면을 그리며 API 를 두드리는 python 은 그 자식이었다.
# 감싼 쪽만 끊으니 **python 이 고아(ppid 1)로 남아 끝없이 돌았다** — 시험 다섯 번에
# `python3 -` 다섯 개가 남았고, 그것이 출력에 파이프(`| tail`)를 붙였을 때 명령이 영원히
# 끝나지 않은 이유였다(쓰는 쪽이 안 닫혀 `tail` 이 EOF 를 못 본다).
#
# **그 파일은 그날 `exec python3` 로 고쳤다**(`migrate_watch.sh:142`). 이제
# pid 가 곧 python 이라 자식이 없다. 그래도 이 코드를 지우지 않는다 — 옛 스크립트나 옛
# 번들이 섞인 환경에서도 안전한 쪽이고, 자식이 없으면 `pgrep -P` 가 빈 값을 주므로
# 비용도 없다.
#
# 자식부터 끊는 순서가 중요하다. 그래야 python 이 SIGTERM 을 받아 스크롤 영역을
# 되돌리고(`finally` → `restore_terminal`) 나간다.
kill_tree() {
  local p="$1" k
  for k in $(pgrep -P "$p" 2>/dev/null || true); do kill_tree "$k"; done
  kill -TERM "$p" 2>/dev/null || true
}

on_exit() {
  [[ -n "$WATCHDOG_PID" ]] && kill_tree "$WATCHDOG_PID"
  [[ -n "$WATCH_PID" ]] && kill_tree "$WATCH_PID"
  [[ -n "$WATCH_FLAG" ]] && rm -f "$WATCH_FLAG"
  (( HANDBACK )) && chown -R "$OWNER" "$HERE/out" 2>/dev/null
  # **`--dry-run` 은 흔적을 남기지 않는다.** 남기면 자동 작업 이름이 분 단위라
  # dry-run 직후 같은 분에 실제로 돌릴 때 중복 가드(`out/<이름>` 이 이미 있습니다)에
  # 걸려 종료 3 으로 막힌다 — **아무것도 바꾸지 않는 모드가 다음 실행을 막았다**(실측
  # 2026-10-12). 지우는 것은 `DRY_CLEAN` 이 가리키는 그 하나뿐이고, 그
  # 값은 중복 가드를 통과한 뒤에만 들어가므로 **우리가 만든 디렉토리다.**
  if [[ -n "$DRY_CLEAN" && -d "$DRY_CLEAN" ]]; then
    rm -rf -- "$DRY_CLEAN"
    rmdir "$HERE/out" 2>/dev/null || true   # 우리 것뿐이었으면 같이 치운다
  fi
  return 0
}
trap on_exit EXIT

[[ -r config.env ]] || die "config.env 가 없습니다.
   먼저 이렇게 만드십시오:
     cp config.env.example config.env
   그리고 그 파일의 값을 채우십시오."
# **환경이 config.env 를 이긴다.** `set -a; . config.env` 는 이미 설정된 환경변수를
# 덮어쓴다 — 그래서 `FETCH_AGENT_LOGS=1 ./collect_logs.sh` 가 조용히 무시됐다(실측).
# 한 번만 쓰는 값을 명령줄에서 주는 것이 가장 자연스러운 쓰임이라 그쪽을 살린다.
_keep=""
for v in API TOKEN TOKEN_FILE FETCH_AGENT_LOGS AGENT_SSH_USER AGENT_SSH_HOST \
         AGENT_SSH_BATCH AGENT_SSH_ASKPASS; do
  if [[ -n "${!v:-}" ]]; then _keep+="$v=$(printf %q "${!v}") "; fi
done
set -a; . ./config.env; set +a
[[ -n "$_keep" ]] && eval "export $_keep"

: "${API:?config.env 에 API 가 없습니다}"

# **`--grace` > 환경변수 > config.env > 25.** config.env 를 읽은 뒤에 정하는 이유가
# 그것이다 — 앞에서 정해 버리면 `config.env` 의 `WATCH_GRACE` 가 영원히 안 먹는다.
grace="${grace:-${grace_env:-${WATCH_GRACE:-25}}}"
[[ "$grace" =~ ^[0-9]+$ ]] || die "--grace 는 0 이상의 정수입니다 (받은 값: $grace)"

# 키는 파일 쪽을 권한다 — 셸 기록에 남지 않는다.
if [[ -z "${TOKEN:-}" && -n "${TOKEN_FILE:-}" && -r "$TOKEN_FILE" ]]; then
  TOKEN=$(tr -d ' \t\r\n' < "$TOKEN_FILE")
fi
[[ -n "${TOKEN:-}" ]] || die "키가 없습니다.
   이렇게 넣으십시오 (셸 기록에 남지 않습니다):
     printf %s '<mus_로 시작하는 키>' > ${TOKEN_FILE:-token} && chmod 600 ${TOKEN_FILE:-token}
   키를 아직 발급하지 않았으면:  scripts/bootstrap_admin_token.sh
   (README.md 의 「세팅 후 할 일」 ③)"

SOURCE="${OVERRIDE_SOURCE:-${SOURCE:-}}"
IMAGE="${OVERRIDE_IMAGE:-${IMAGE:-}}"
NETWORK="${OVERRIDE_NETWORK:-${NETWORK:-}}"

api() {  # api <METHOD> <경로> [본문파일]
  local m="$1" p="$2" f="${3:-}"
  if [[ -n "$f" ]]; then
    curl -sS -X "$m" "$API$p" -H "Authorization: Bearer $TOKEN" \
         -H 'Content-Type: application/json' --data @"$f" \
         -H "Idempotency-Key: ${IDEM:-}" -w '\n%{http_code}'
  else
    curl -sS -X "$m" "$API$p" -H "Authorization: Bearer $TOKEN" -w '\n%{http_code}'
  fi
}

get() { curl -fsS "$API$1" -H "Authorization: Bearer $TOKEN"; }

# ── 곁가지 모드 ────────────────────────────────────────────────────
if (( list )); then
  get "/migrations?limit=15" | python3 -c '
import json,sys
d=json.load(sys.stdin)
rows=d.get("items") if isinstance(d,dict) else d
print("%-5s %-11s %-7s %s" % ("id","상태","단계","요청"))
for m in rows:
    print("%-5s %-11s %-7s %s" % (m.get("id"), m.get("status") or "-", m.get("phase") or "-", m.get("request_id") or "-"))
'
  exit 0
fi

if [[ -n "$cleanup_id" ]]; then
  if [[ "$cleanup_id" == "last" ]]; then
    [[ -r out/.last ]] || die "아직 이 스크립트로 요청한 적이 없습니다"
    cleanup_id=$(cat out/.last)
  fi
  [[ "$cleanup_id" =~ ^[0-9]+$ ]] || die "--cleanup 에는 마이그레이션 번호나 last 를 주십시오"
  echo "migration $cleanup_id 의 대상 VM 을 지웁니다."
  # **POST 직전 시각이다.** 아래에서 destroy 로그가 **이번 실행에 써진 것인지**를
  # 가리는 데 쓴다 — 그것을 안 보면 이전 실행의 로그를 이번 결과로 읽는다(§아래).
  t0=$(date +%s)
  out=$(curl -sS -X POST "$API/migrations/$cleanup_id/stop?cleanup=true" \
        -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}')
  echo "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("  cleaned=%s  status=%s" % (d.get("cleaned"), d.get("status")))
if not d.get("cleaned"):
    print("  (cleaned=0 이면 지울 것이 없었다는 뜻입니다 — 이미 정리됐거나 대상이 없습니다)")
'
  echo
  # **`cleaned=1` 은 "지웠다" 가 아니다 — 2026-10-12 에 이것으로 당했다.**
  # 그날 `cleaned=1` 과 `/orphans count=0` 을 받고 정리됐다고 믿었는데, VM 2대와
  # 붙지 않은 20GB 볼륨 2개가 그대로 떠 있었다. 받는 쪽이 `destroy` 의 종료 코드만
  # 보고 **무엇을 지웠는지는 보지 않기** 때문이다. 실제 삭제와 "지울 것이 없었다" 가
  # **둘 다 종료 0** 이라 종료 코드로는 갈라지지 않는다.
  #
  # 가르는 증거는 `tofu-destroy.log` 다:
  #   실제 삭제      Destroy complete! Resources: 3 destroyed.
  #   빈 삭제        no resources in this state directory
  # 그 파일은 관리 VM 에만 있다. 읽을 수 있으면 읽고, 못 읽으면 못 읽는다고 말한다.
  #
  # **그런데 그 로그만 보면 안 된다 — 2026-10-13 에 이것으로 또 당했다.**
  # 빈 삭제 경로(`run.py` 가 상태 파일이 없을 때 타는 길)는 **tofu 를 돌리지도
  # 않으므로 로그를 갱신하지 않는다.** 그러면 파일에는 **이전 실행의 성공 기록이
  # 그대로 남아 있고**, 이 검사가 그것을 읽어 "삭제가 로그로 확인됐습니다" 를 찍는다.
  # 실측: 같은 state dir 에서 run 76(10-12 07:49, 2개 삭제)이 로그를 썼고,
  # run 81(10-13 01:20, 0.8초, destroyed=[])은 **로그를 건드리지 않았다** —
  # 그래서 `--cleanup 62` 가 어제 로그를 보고 ✓ 를 찍었다. VM 은 이미 없었으니
  # **결과는 맞았고 증거는 틀렸다.** 위험한 쪽에서는 결과도 틀린다: `stop(cleanup)`
  # 이 진행 중인 `create` 를 SIGKILL 해 **상태 파일이 비고 VM 은 살아 있는** 경우
  # (2026-10-12 의 59·60)가 바로 이 경로이고, 그때 이 검사가 **숨긴다.**
  #
  # 그래서 **로그 `mtime` 이 `t0` 이후인지 먼저 본다.** destroy 는 동기라 응답이
  # 돌아온 시점엔 이미 써져 있다(실측: 실제 삭제 24~86초, 빈 삭제 0.9~1.2초이고
  # 빈 삭제는 로그를 아예 안 만진다). 그래서 `mtime < t0` 은 **"이번엔 tofu 가 돌지
  # 않았다"** 와 같은 말이다.
  #
  # **판정은 셋이다.** 전에는 "지웠다"와 "확인 못 했다" 둘뿐이어서 **"안 지웠다"가
  # ✓ 로 흘러들었다. 그것이 이 결함의 절반이다.**
  #   A  로그가 이번 것 + Destroy complete   → 이번 실행이 지웠다
  #   B  로그가 옛것, 또는 no resources      → 이번 실행은 아무것도 지우지 않았다
  #   C  로그를 못 읽음                      → 확인하지 못했다
  # **B 는 "VM 이 없다"를 증명하지 않는다** — 그래서 C 와 같은 경고를 띄운다.
  #
  # 근본 해결은 이 파일을 안 읽는 것이다. `api/src/migrate/service.ts:940` 이
  # `destroyResult`(`destroyed` 배열과 `note`)를 손에 들고 있으므로, 그것을
  # `stop?cleanup=true` 응답에 담아 주면 **`sudo`·로그·mtime 비교가 모두 필요 없다.**
  # `note` 는 그 실행의 응답에 담겨 오므로 섞일 수 없다. rest-api 쪽에 요청해 둔
  # 상태이고, 들어오면 **아래 mtime 비교는 지운다** — 두 경로를 영구히 두면 갈라진다.
  echo "실제로 지워졌는지 확인:"
  sdir=$(get "/migrations/$cleanup_id" 2>/dev/null | python3 -c '
import json, sys
try:
    m = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
m = m.get("migration", m)
for t in (m.get("targets") or []):
    if t.get("state_dir"):
        print(t["state_dir"]); break
' || true)
  verified=0
  nothing_done=0
  if [[ -n "$sdir" ]]; then
    log="$sdir/logs/tofu-destroy.log"
    lm=$( (stat -c %Y "$log" 2>/dev/null || sudo -n stat -c %Y "$log" 2>/dev/null) || echo 0 )
    [[ "$lm" =~ ^[0-9]+$ ]] || lm=0
    # **`sudo -n` 이다** — 비밀번호를 물으면 스크립트가 거기서 멈춘다(실측: `sudo cat`
    # 으로 두었다가 `--cleanup` 이 응답 없이 서 버렸다). 못 읽으면 못 읽는다고 말한다.
    line=$( (cat "$log" 2>/dev/null || sudo -n cat "$log" 2>/dev/null) \
            | grep -aoE "Destroy complete! Resources: [0-9]+ destroyed|no resources in this state directory" \
            | tail -1 || true )
    # **`|| true` 가 없으면 안 된다.** `set -e` 아래에서 `grep` 이 못 찾으면 종료 1 을
    # 내고 스크립트가 **거기서 조용히 끝난다** — 멈춘 것처럼 보였다(실측). 아무것도
    # 못 찾은 것은 정상 경로다.
    if (( lm > 0 && lm < t0 )); then
      # B — 로그가 이번 실행 것이 아니다. **그 내용을 읽지 않는다.**
      echo "  $log"
      echo "  → 이 로그는 이번 실행의 것이 아닙니다 (마지막 기록 $(date -d "@$lm" '+%m-%d %H:%M:%S'))"
      warn "이번 실행은 tofu 를 돌리지 않았습니다 — 아무것도 지우지 않았습니다"
      echo "     이미 지워져 있었거나, **상태 파일이 비었는데 VM 은 살아 있을 수** 있습니다."
      nothing_done=1
    elif [[ -n "$line" ]]; then
      echo "  $log"
      echo "  → $line"
      if [[ "$line" == *"no resources"* ]]; then
        warn "아무것도 지우지 않았습니다 — 자원이 남아 있을 수 있습니다(아래 참고)"
        nothing_done=1
      else
        ok "이번 실행이 삭제한 것이 로그로 확인됐습니다"; verified=1
      fi
    else
      echo "  (destroy 로그를 읽을 수 없습니다: $log)"
    fi
  fi
  if (( ! verified )); then
    echo
    (( nothing_done )) \
      && echo "  **지워졌다는 증거가 없습니다.** 이름으로 지우지 마십시오 — 같은 작업 이름을 쓴 VM 이" \
      || echo "  확인하지 못했습니다. **이름으로 지우지 마십시오** — 같은 작업 이름을 쓴 VM 이"
    echo "  여럿일 수 있습니다(2026-10-12 에 셋이 같은 이름이었습니다). 구분자는 생성 시각입니다."
    echo "  그리고 **붙지 않은 데이터 볼륨은 서버를 지워도 남습니다** — 따로 확인하십시오."
  fi
  echo
  echo "남은 고아 자원 확인:"
  get "/orphans" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("  count=%s" % d.get("count"))
if not d.get("count"):
    print("  (0 이어도 안심하지 마십시오 — apply 가 상태를 쓰기 전에 죽은 자원은")
    print("   여기 안 잡힙니다. 2026-10-12 에 그 경로로 VM 2대가 숨었습니다.)")
'
  exit 0
fi

if [[ -n "$logs_id" ]]; then
  exec "$HERE/collect_logs.sh" "$logs_id"
fi

# 감시 — 두 길이 있고 요구하는 것이 다르다.
#
#   scripts/migrate_watch.sh   화면이 더 좋다. env/root.env 의 DB 자격증명 + docker exec
#                              가 필요하므로 **관리 VM 안에서만** 돈다. 컨테이너 로그까지
#                              섞어 보여 주지만 그 로그는 컨테이너를 다시 만들면 사라진다.
#   watch_api.py               API 하나만 쓴다. 토큰만 있으면 어디서든 돌고, **기록과 같은
#                              소스**(DB)를 본다 — 화면에서 본 것이 collect_logs.sh 가
#                              떠 두는 파일에도 있다.
#
# 기본은 앞쪽을 쓰고, **쓸 수 없으면 조용히 실패하지 않고 뒤쪽으로 떨어진다.**

# **작업이 끝나면 감시를 자동으로 끊는다.**
#
# `scripts/migrate_watch.sh` 는 일부러 끝나지 않는다 — 그 머리말이 이유를 적어 뒀다.
# 완료 뒤에 도착하는 사건이 있어서(migration 40 에서 `dtReadyAt` 이 복구 완료보다 1시간
# 30분 뒤에 찍혔다) 종료 상태를 보고 스스로 멈추면 그것을 놓친다는 것이다. 그 판단은
# 그 화면의 것이고 그 파일은 이 스크립트 밖이라 **건드리지 않는다.** 끊는 것은 여기서 한다.
#
# **그 걱정이 여기서는 성립하지 않는다 — 확인했다.** `migration.sStatus` 가 `completed` 가
# 되는 조건이 그것을 막는다:
#   · target 은 `dtReadyAt` 이 들어갈 때 비로소 `completed` 가 된다
#     (`api/src/migrate/service.ts:609` — 복구 완료 + 복원본의 `restored` 등록 둘 다 도착).
#   · 마이그레이션은 **모든 target 이 끝났을 때만** 종료 상태가 된다
#     (`service.ts:713` — `done < total` 이면 그대로 둔다).
# 즉 `dtReadyAt` 이 늦으면 마이그레이션은 아직 `running` 이고, 감시견은 계속 본다.
# migration 40 같은 경우에도 1시간 30분 동안 끊기지 않는다.
#
# 그래도 `--grace` 초를 더 기다린다. 막는 것은 다른 것이다 — **종료 상태가 찍힌 뒤에도
# 마지막 줄들이 조금 더 흘러든다**(보고 간격 1초 + 받는 쪽 일괄 처리). 바로 끊으면
# 화면에서 그 꼬리가 잘린다.
#
# 끊을 때 `SIGTERM` 을 쓴다. 그 스크립트가 받아서 스크롤 영역을 되돌리고 정상 종료한다
# (`signal.signal(SIGTERM, _bye)` → `KeyboardInterrupt` → `finally` → `restore_terminal`).
# **`SIGKILL` 을 쓰면 안 된다** — 되돌릴 틈이 없어 터미널이 그 영역에 갇힌다.
FINAL_STATUS='completed|failed|stopped|canceled|cancelled'

mig_status() {
  get "/migrations/$1" 2>/dev/null | python3 -c '
import json, sys
try:
    m = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
m = m.get("migration", m)
print((m.get("status") or "").lower())
' 2>/dev/null || true
}

# 감시견. 끊은 사실은 `$flag` 파일로 부모에게 알린다 — 전면 화면 위에 글씨를 겹쳐
# 쓰면 깨지므로 **말은 부모가 화면을 되돌린 뒤에** 한다.
watchdog() {
  local id="$1" wpid="$2" g="$3" flag="$4" st=""
  while kill -0 "$wpid" 2>/dev/null; do
    st=$(mig_status "$id")
    if [[ "$st" =~ ^($FINAL_STATUS)$ ]]; then
      printf %s "$st" > "$flag"
      sleep "$g"
      kill_tree "$wpid"
      return 0
    fi
    sleep 3
  done
}

run_watch() {
  local id="$1" rc=0
  if (( ! api_watch )) \
     && [[ -r "$ROOT/env/root.env" ]] && command -v docker >/dev/null 2>&1; then
    local flag; flag=$(mktemp); WATCH_FLAG=$flag
    # **`</dev/null` 은 오늘 바뀌는 것이 없다 — 그때를 위한 것이다. 지우지 마라.**
    #
    # 지금 `scripts/migrate_watch.sh` 는 fd 0 을 읽지 않고(실측 2026-10-13: `stdin`·
    # `curses`·`getch`·`read` 0건), 그 안의 `exec python3 - <<'PY'`(:145)가 **heredoc 으로
    # fd 0 을 이미 차지하고 있다.** 그래서 지금 이 리다이렉트를 떼도 동작이 같다.
    #
    # 뚫리는 것은 **둘이 겹칠 때**다: ① heredoc 을 `python3 /dev/fd/3 3<<'PY'` 로 옮겨
    # fd 0 을 해방하고(`control.sh` 가 실제로 그렇게 한다) ② 거기에
    # 키 입력을 붙인다. 그러면 자식이 **사용자의 키를 가져간다.**
    #
    # **`SIGTTIN` 으로 멈추는 것이 아니다 — 내가 그렇게 단언했다가 틀렸다**(2026-10-13).
    # `SIGTTIN` 은 작업 제어가 켜져 있어야 오는데 이 스크립트는 `set -m` 을 쓰지 않으므로
    # (`^set` 은 `:35`·`:158` 둘뿐), `&` 로 띄운 자식이 **부모와 같은 프로세스 그룹**에
    # 남는다 — 즉 전경 그룹이라 신호가 올 조건이 아니다(실측: pgid 가 부모와 동일,
    # `set -m` 을 켜면 갈라진다). 그래서 증상은 **멈춤이 아니라 조용한 입력 유실**이고,
    # 멈추면 `wait` 에서 서니 보이는데 유실은 아무것도 서지 않는다. **덜 위험한 쪽으로
    # 틀린 짐작이었다.**
    #
    # `</dev/null` 은 작업 제어와 무관하게 fd 0 을 터미널에서 뗀다. 그러면 그때가 와도
    # **경합이 아니라 즉시 EOF** 가 되어 조용히 사라지는 대신 드러난다.
    "$ROOT/scripts/migrate_watch.sh" "$id" ${extra_watch[@]+"${extra_watch[@]}"} </dev/null &
    local wpid=$!
    WATCH_PID=$wpid
    if (( autoexit )); then
      # 같은 이유로 fd 0 을 뗀다 — `watchdog` 은 `curl` 과 `sleep` 만 돌리지만, 여기만
      # 빼 두면 다음에 손대는 사람이 두 줄 중 하나에서 다른 규칙을 읽는다.
      watchdog "$id" "$wpid" "$grace" "$flag" </dev/null &
      WATCHDOG_PID=$!
    fi
    wait "$wpid"; rc=$?
    [[ -n "$WATCHDOG_PID" ]] && { kill_tree "$WATCHDOG_PID"; wait "$WATCHDOG_PID" 2>/dev/null; }
    WATCHDOG_PID=""
    WATCH_PID=""
    local reached; reached=$(cat "$flag" 2>/dev/null || true); rm -f "$flag"; WATCH_FLAG=""
    # **플래그가 있어도 종료코드를 같이 본다.**
    # 전에는 `reached` 가 있으면 바로 `return 0` 이라, **watchdog 이 플래그를 쓴 뒤라면
    # 자식이 어떤 이유로 죽었든 성공으로 보고**됐다. 이미 끝난 마이그레이션을 다시 볼
    # 때가 그 자리다 — watchdog 이 즉시 종료 상태를 보고 플래그를 쓰므로, 감시기가
    # `ImportError` 로 죽어도 "작업이 completed 로 끝나…" 가 찍히고 종료 0 이 된다.
    # 바로 아래 "그래서 종료코드를 본다" 주석이 **닿지 않는 자리에 있었다.**
    #
    # 받는 코드가 둘인 이유(실측 2026-10-13):
    #   SIGTERM 으로 끊었을 때   rc=0    ← migrate_watch.sh 가 트랩에서 정상 종료한다
    #   없는 번호로 자체 실패     rc=2
    # 지금은 0 이지만 **그것은 남의 파일(`scripts/migrate_watch.sh`)의 트랩 성질**이다.
    # 그 파일이 트랩에서 143 으로 끝내도록 바뀌어도 여기가 깨지지 않게 **둘 다 받는다.**
    if [[ -n "$reached" ]] && (( rc == 0 || rc == 143 )); then
      echo "작업이 '$reached' 로 끝나 감시를 자동으로 끊었습니다 (늦은 줄을 ${grace}초 더 받았습니다)."
      return 0
    fi
    if [[ -n "$reached" ]]; then
      echo "  (작업은 '$reached' 로 끝났지만 감시기가 rc=$rc 로 죽었습니다 — 위 stderr 를 보십시오)" >&2
    fi
    # **끊은 것이 우리가 아니면 그대로 넘어간다.** 자격증명이 틀려 바로 죽은 경우를
    # 성공으로 보면 감시 없이 조용히 진행된다 — 그래서 종료코드를 본다.
    (( rc == 0 )) && return 0
    echo "  (migrate_watch.sh 가 멈췄습니다 — API 전용 감시로 넘어갑니다)" >&2
  elif (( ! api_watch )); then
    echo "  (DB 자격증명 또는 docker 가 없어 API 전용 감시를 씁니다)" >&2
  fi
  # watch_api.py 는 스스로 종료 상태에서 멈춘다. 같은 grace·같은 끄기 스위치를 넘긴다.
  API="$API" TOKEN="$TOKEN" WATCH_INTERVAL="${WATCH_INTERVAL:-3}" \
    WATCH_GRACE="$grace" WATCH_AUTOEXIT="$autoexit" \
    python3 "$HERE/watch_api.py" "$id"
}

if [[ -n "$watch_id" ]]; then
  # `last` 는 이 스크립트가 마지막으로 낸 요청을 뜻한다.
  if [[ "$watch_id" == "last" ]]; then
    [[ -r out/.last ]] || die "아직 이 스크립트로 요청한 적이 없습니다"
    watch_id=$(cat out/.last)
  fi
  [[ "$watch_id" =~ ^[0-9]+$ ]] || die "--watch 에는 마이그레이션 번호나 last 를 주십시오"
  # 화면이 끝나면 기록을 모은다. **화면은 뷰이고 정본은 DB** 이므로 긁지 않고 다시 읽는다.
  # Ctrl-C 로 끊어도 여기까지 온다 — 그때가 기록이 가장 필요한 순간이다.
  run_watch "$watch_id" || true
  (( autologs )) && "$HERE/collect_logs.sh" "$watch_id" || true
  exit 0
fi

# ── 작업 이름 ──────────────────────────────────────────────────────
# 기본은 시각을 붙인다. **작업 이름을 재사용하면 저장소의 옛 이미지가 덮인다** —
# 벤더는 그 이름으로 저장소에 디렉토리를 만들고 같은 이름이면 그 안에 쓴다.
# 이름을 직접 정하려면 `--job test31` 을 쓴다.
#
# 2026-10-12 에 실제로 그 일이 났다 — 이 스크립트를 거치지 않고 API 로 직접 건
# 요청이 migration 58 과 같은 이름을 써서 **그 백업 이미지의 `root*` 네 파일이
# 사라졌다**(`efi`·`boot` 는 남았다).
#
# **그래서 겹을 셋 둔다.** 각자 보는 것이 다르고, 뒤의 둘이 못 보는 자리를 첫째가 받는다.
#
#   ① 저장소에 `*.ZLA` 가 있는가   (바로 아래. 이 기계에서 저장소가 보일 때만)
#   ② `GET /migrations` 에 같은 이름으로 `completed` 된 것이 있는가  (사전 점검 안)
#   ③ rest-api 의 `409 job_name_in_use`                              (요청을 받는 쪽)
#
# ②·③ 은 **작업을 지우면 같이 눈이 먼다** — DB 행이 사라지기 때문이다. 그런데 이미지는
# 그대로 남는다. 그 구멍을 ① 이 막는다. 거꾸로 ① 은 저장소가 전용 스토리지로 나가면
# 안 보이고, 그때는 ②·③ 이 받는다.
#
# 기본 이름의 분 단위 시각은 같은 분 안에서만 겹침을 막는다 — 그것은 편의이지 방어가 아니다.
if [[ -z "$job" ]]; then
  job="${JOB_PREFIX:-test}$(date +%m%d%H%M)"
fi
[[ "$job" =~ ^[A-Za-z0-9_-]+$ ]] || die "작업 이름은 영문·숫자·_- 만 됩니다 (받은 값: $job)"
# **대상 VM 이름은 여기서 짓지 않는다 — 원본을 조회한 뒤에 짓는다**.
# 규칙이 `mig-<원본 VM 이름>` 으로 바뀌었는데 그 이름은 `/servers` 조회에서 오고, 그 조회는
# 사전 점검 안에 있다. `--name` 으로 직접 준 값은 그대로 쓴다.

# **저장소에 그 이름의 이미지가 실제로 있을 때만 막는다**(사용자 지시 2026-10-17).
#
# 전에는 `out/$job` 이 있기만 하면 막았다. 그 디렉토리는 이 스크립트가 남기는 요청·응답
# 사본일 뿐이고 **작업을 지워도 남는다.** 그래서 TUI 로 작업을 지운 뒤 같은 이름을 쓰면
# 덮일 것이 없는데도 거부당했다. 2026-10-17 실측이 그 거짓을 그대로 보여 준다 —
# `out/local-openstack` 은 있는데 `/srv/mig-repository/source/local-openstack` 은
# **빈 디렉토리였다**(벤더가 폴더만 만들고 이미지는 한 파일도 안 썼다).
#
# 그래서 보는 것을 바꿨다. 막아야 하는 것은 *"덮일 이미지가 있는가"* 이고, 그 답은
# 저장소에 있다. `*.ZLA` 가 이미지 본체이므로 그것이 하나라도 있으면 거부한다. 빈
# 디렉토리와 로그만 남은 디렉토리는 통과시킨다 — 덮을 것이 없다.
#
# **저장소가 안 보이면 건너뛴다.** 설계상 저장소는 전용 스토리지로 나가고(`service.ts` 의
# 「왜 DB 이고 저장소가 아닌가」), 그때는 이 기계에서 안 보인다. 거부가 저장소에 닿는
# 것에 매달리면 안 되므로, 못 보면 조용히 통과하고 **뒤의 두 겹**이 받는다 — 아래
# `GET /migrations` 의 `completed` 대조와 rest-api 의 `409 job_name_in_use`.
# 그 둘이 못 보는 경우가 이 검사의 자리다: **작업은 지웠는데 이미지가 남은 때.**
REPO_DIR="${REPO_DIR:-/srv/mig-repository}"
if [[ -d "$REPO_DIR" ]]; then
  # 저장소는 `<system_name>/<작업이름>/` 이다. system_name 이 무엇이든 걸리게 깊이로 찾는다.
  while IFS= read -r hit; do
    [[ -n "$hit" ]] || continue
    if compgen -G "$hit/*.ZLA" >/dev/null 2>&1; then
      die "저장소에 '$job' 이름의 이미지가 이미 있습니다 — 다시 쓰면 그것을 덮습니다.
   $hit
   $(ls -1 "$hit"/*.ZLA 2>/dev/null | sed 's|.*/|     |')
   다른 이름을 주십시오:  ./migrate_full.sh --job <새이름>"
    fi
  done < <(find "$REPO_DIR" -mindepth 2 -maxdepth 2 -type d -name "$job" 2>/dev/null)
fi

# **`out/$job` 은 막지 않는다 — 비켜 둔다.** 위에서 본 대로 그 존재는 위험의 증거가
# 아니다. 그래도 지우지는 않는다: 옛 요청·응답 사본이 사고를 쫓을 때 쓰인다.
OUTDIR="out/$job"
if [[ -e "$OUTDIR" ]]; then
  moved="$OUTDIR.$(date +%Y%m%d%H%M%S)"
  mv -- "$OUTDIR" "$moved" || die "out/$job 을 비켜 두지 못했습니다: $moved"
  warn "out/$job 이 이미 있어 $moved 로 비켜 뒀습니다"
fi

# **여기를 지났다는 것은 `out/$job` 이 없다는 뜻이다.** 그래서 이 뒤에 만들어지는
# 것은 전부 이 실행이 만든 것이고, dry-run 이면 나갈 때 지워도 안전하다.
(( dry )) && DRY_CLEAN="$OUTDIR"

# ── 사전 점검 ──────────────────────────────────────────────────────
echo "사전 점검"

health=$(curl -fsS "${API%/api/v1}/health" 2>/dev/null || true)
[[ "$health" == *'"status":"ok"'* ]] || die "rest-api 가 정상이 아닙니다: ${health:-응답 없음}
   확인:  cd $ROOT && docker compose ps" 3
ok "rest-api 정상"

get "/platforms" >/dev/null 2>&1 || die "키가 거부됐습니다(401/403). config.env 의 키를 확인하십시오." 3
ok "키 확인"

# **그 이름으로 완료된 백업이 이미 있는가 — 진짜 불변식을 본다.**
#
# 위 `out/` 검사는 이 기계의 흔적만 보는 대리물이다. 이것은 **서버에 물어본다**:
# 같은 `job_name` 으로 `completed` 된 마이그레이션이 있으면 그 이름을 다시 쓰는 것은
# 저장소의 그 이미지를 덮는 것이다(벤더가 같은 이름이면 같은 디렉토리에 쓴다).
#
# 2026-10-12 에 실제로 그 손실이 났다 — migration 58 의 `root*` 네 파일이 사라졌다.
# 그때는 `GET /migrations` 가 `job_name` 을 내보내지 않아 여기서 볼 수 없었고,
# rest-api 가 같은 날 그 필드를 추가해서 이 검사가 가능해졌다.
#
# **`completed` 만 센다.** `failed`·`stopped` 를 포함하면 **실패한 뒤 같은 이름으로
# 다시 돌리는 정상 경로가 막힌다.** 막아야 하는 것은 *"덮일 완료본이 있는가"* 이고
# *"전에 실패했는가"* 가 아니다.
#
# 받는 쪽도 같은 것을 본다(rest-api 가 `409 job_name_in_use` 로 거절한다). **두 겹인
# 것이 맞다** — 이쪽은 보내기 전에 멈춰서 요청·VM 생성을 아예 시작하지 않고, 저쪽은
# 이 스크립트를 거치지 않는 요청까지 막는다.
if [[ -z "$body_file" ]]; then
  dup=$(get "/migrations?limit=200" 2>/dev/null | python3 -c '
import json, sys
try:
    items = json.load(sys.stdin).get("items") or []
except Exception:
    raise SystemExit(0)          # 조회가 안 되면 이 검사는 건너뛴다 — 막지는 않는다
want = sys.argv[1]
hit = [m for m in items
       if (m.get("job_name") or "") == want and (m.get("status") or "").lower() == "completed"]
if hit:
    print(" ".join(str(m.get("id")) for m in hit))
' "$job" || true)
  if [[ -n "$dup" ]]; then
    die "작업 이름 '$job' 으로 **완료된** 마이그레이션이 이미 있습니다 (#$dup).
   그 이름을 다시 쓰면 저장소의 그 백업 이미지를 덮습니다.
   다른 이름을 주십시오:  ./migrate_full.sh --job <새이름>" 3
  fi
  ok "작업 이름 '$job' — 완료된 동명 백업 없음"
fi

if [[ -n "$body_file" ]]; then
  [[ -r "$body_file" ]] || die "본문 파일을 읽을 수 없습니다: $body_file"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$body_file" \
    || die "본문 파일이 올바른 JSON 이 아닙니다: $body_file"
  ok "본문 파일 사용: $body_file (자리 채우기를 하지 않습니다)"
  mkdir -p "$OUTDIR"
  python3 - "$body_file" "$OUTDIR/request.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
if isinstance(doc, dict):
    doc = {k: v for k, v in doc.items() if not k.startswith("_")}
json.dump(doc, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
PY
else
  : "${PLATFORM:?config.env 에 PLATFORM 이 없습니다}"
  : "${REPO:?config.env 에 REPO 가 없습니다}"
  : "${SOURCE:?config.env 에 SOURCE 가 없습니다 (옮길 원본 VM 의 vm_id)}"
  : "${IMAGE:?config.env 에 IMAGE 가 없습니다}"
  : "${NETWORK:?config.env 에 NETWORK 가 없습니다}"

  get "/platforms" | python3 -c '
import json,sys
want=sys.argv[1]
ids=[str(i["id"]) for i in json.load(sys.stdin).get("items",[])]
sys.exit(0 if want in ids else 1)
' "$PLATFORM" || die "PLATFORM=$PLATFORM 이 /platforms 에 없습니다. 쓸 수 있는 값:
$(get "/platforms" | python3 -c 'import json,sys; [print("     %s  %s"%(i["id"],i.get("name"))) for i in json.load(sys.stdin).get("items",[])]')" 3
  ok "platform $PLATFORM"

  get "/repositories" | python3 -c '
import json,sys
print(*[("%s" % r["id"]) for r in json.load(sys.stdin).get("items",[])], sep="\n")
' | grep -qx "$REPO" || die "REPO=$REPO 가 /repositories 에 없습니다. 쓸 수 있는 값:
$(get "/repositories" | python3 -c 'import json,sys; [print("     %s  %s (%s)"%(r["id"],r.get("system_name"),r.get("type"))) for r in json.load(sys.stdin).get("items",[])]')" 3
  ok "repository $REPO"

  # **uuid 든 이름이든 받는다 — rest-api 와 같은 규칙이다.**
  #
  # 전에는 종류마다 한 칸으로만 대조했다(image 는 uuid, 나머지는 name). 그런데
  # rest-api 의 `findOne` 은 `sUUID = ? OR sName = ?` 로 **둘 다** 받고, 이름이 여럿에
  # 걸리면 *"N개에 걸린다 — UUID 로 지정하라"* 로 거절한다
  # (`api/src/openstack/inventory.ts`).
  #
  # 그래서 2026-10-18 에 모순이 났다 — 사내 OpenStack 에 `default` 라는 보안그룹이
  # **8개** 있어 rest-api 가 uuid 를 달라고 했는데, 그 uuid 를 넣으니 **이 사전 점검이**
  # 막았다. 목록에는 그 uuid 가 뻔히 보이니 더 혼란스럽다.
  #
  # 받는 쪽보다 엄한 사전 점검은 검사가 아니라 고장이다.
  for pair in "image:$IMAGE" "network:$NETWORK" \
              "security_group:${SECURITY_GROUP:-default}" \
              "availability_zone:${AVAILABILITY_ZONE:-nova}"; do
    kind="${pair%%:*}"; val="${pair#*:}"; field=both
    get "/policies/$kind?platform=$PLATFORM" | python3 -c '
import json,sys
val = sys.argv[1]
items = json.load(sys.stdin).get("items", [])
hit = [i for i in items if str(i.get("uuid")) == val or str(i.get("name")) == val]
if not hit:
    sys.exit(1)
# 이름이 여럿에 걸리면 rest-api 가 거절한다 — 여기서 미리 막는다.
if not any(str(i.get("uuid")) == val for i in hit) and len(hit) > 1:
    print("     그 이름이 %d개에 걸립니다 — rest-api 가 거절합니다. 아래에서 uuid 를 고르십시오." % len(hit),
          file=sys.stderr)
    sys.exit(1)
' "$val" || die "$kind 값 '$val' 을 쓸 수 없습니다.
   **uuid 와 이름 둘 다 받습니다.** 다만 **같은 이름이 여럿이면 이름으로는 안 되고
   uuid 를 넣어야 합니다** — rest-api 가 그때 거절하기 때문입니다.
   쓸 수 있는 값(왼쪽을 그대로 넣으십시오):
$(get "/policies/$kind?platform=$PLATFORM" | python3 -c '
import json,sys
# 넣을 값은 **이름**을 먼저 보여 준다 — 사람이 읽을 수 있어서다. 다만 그 이름이
# 여럿에 걸리면 rest-api 가 거절하므로 그때는 uuid 쪽을 보여 준다.
items = json.load(sys.stdin).get("items", [])
seen = {}
for i in items:
    seen[str(i.get("name"))] = seen.get(str(i.get("name")), 0) + 1
shown = set()
for i in items:
    v = str(i.get("name"))
    if v in shown: continue
    shown.add(v)
    if seen[v] > 1:
        for j in items:
            if str(j.get("name")) == v:
                print("     %-44s # %s  (같은 이름 %d개 — 이름으로는 안 됩니다)" % (j.get("uuid"), v, seen[v]))
    else:
        print("     %-44s # %s" % (v, i.get("uuid")))
')" 3
    ok "$kind $val"
  done

  # 원본 VM — 등록돼 있나, 살아 있나, agent 가 진행 로그를 보낼 수 있는 판인가
  srv=$(get "/servers?limit=200" | python3 -c '
import json,sys
want=sys.argv[1]
for s in json.load(sys.stdin).get("items",[]):
    if s.get("vm_id")==want:
        print("%s\t%s\t%s\t%s\t%s" % (s.get("id"), s.get("connection") or "", s.get("agent_version") or "", s.get("os") or "", s.get("display_name") or ""))
        break
' "$SOURCE")
  [[ -n "$srv" ]] || die "원본 VM '$SOURCE' 이 등록돼 있지 않습니다.
   그 VM 에 agent 를 먼저 설치하십시오." 3
  IFS=$'\t' read -r src_id src_conn src_ver src_os src_disp <<<"$srv"
  ok "원본 $SOURCE (서버 id $src_id, $src_os)"

  # **대상 VM 이름 = `mig-<원본 VM 이름>`**. 전에는
  # `mig-<작업이름><TARGET_SUFFIX>` 였다 — `mig-aims-migration-1-ubuntu` 처럼 길고, 작업
  # 이름과 OS 접미어가 섞여 **어느 원본에서 온 것인지 이름만 보고는 몰랐다.**
  #
  # 쓰는 값은 `display_name` 이다 — 화면의 서버 목록이 보여 주는 그 이름이고 agent 가
  # 올린다(실측: `source` · `ai-service-ubuntu`). 비어 있으면 `vm_id` 로 물러선다.
  #
  # **같은 원본으로 두 번 돌리면 대상 이름이 겹친다.** OpenStack 은 같은 이름을 허용하므로
  # 생성은 되고, 정리도 깨지지 않는다 — 이 스크립트는 **일부러 이름으로 지우지 않는다**
  # (위 `--cleanup` 의 경고가 그 이유다). 겹치는 것이 싫으면 `--name` 으로 직접 준다.
  if [[ -z "$target_name" ]]; then
    base="${src_disp:-$SOURCE}"
    [[ "$base" =~ ^[A-Za-z0-9._-]+$ ]] || die "원본 VM 이름 '$base' 에 대상 VM 이름으로 쓸 수 없는
   글자가 있습니다. --name 으로 직접 주십시오." 3
    target_name="mig-${base}"

    # **이름이 이미 쓰이고 있을 때만 뒤에 번호를 붙인다**.
    #
    #     비어 있으면            mig-source
    #     살아 있으면            mig-source-2 · mig-source-3 · …
    #     그 VM 을 지우면 다시    mig-source
    #
    # **처음에는 「지금까지 쓴 가장 큰 번호 + 1」로 넣었고 같은 날 바꿨다.** 번호를
    # 되돌리지 않으니 대상 VM 을 지우고 같은 원본을 다시 돌려도 `-2` · `-3` 으로 계속
    # 올라갔다 — 남는 이름이 실제 상태와 어긋났다.
    #
    # 세는 방법은 **「개수 + 1」이 아니라 「가장 작은 빈자리」다.** 개수로 만들면 중간이
    # 비는 순간 겹친다 — `mig-source` 와 `mig-source-2` 가 있다가 앞의 것을 지우면 개수는
    # 1 이고 1+1 은 **이미 있는** `mig-source-2` 다. 빈자리를 찾으면 `mig-source` 가 나온다.
    #
    # **출처는 `vm_prov_run` 이다** — 거기에 우리가 만든 모든 VM 의 사양이 남고, 그 표는
    # **작업을 지워도 보존된다**(삭제 라우트가 일부러 남긴다. 응답의 `kept.vm_prov_run`).
    # `create` 행은 같은 `(sRequestID, nSeq)` 에 **성공한 `destroy` 가 있을 때만** 이름을
    # 비운다. 판정 규칙과 그 한계(바깥에서 지운 VM 은 모른다)는 그 스크립트 머리말에 있다.
    #
    # **DB 를 못 읽으면 번호 없이 간다.** 이름 짓기가 작업을 막아서는 안 된다 —
    # 겹친 이름으로 생성은 되고(OpenStack 이 허용한다) 정리도 이름으로 하지 않는다.
    next_n=$("$ROOT/scripts/next_target_seq.sh" "$target_name" 2>/dev/null || echo "")
    if [[ -n "$next_n" && "$next_n" != "1" ]]; then
      target_name="${target_name}-${next_n}"
    fi
  fi
  [[ "$src_conn" == "online" ]] || warn "원본의 연결 상태가 '$src_conn' 입니다 — agent 가 멈춰 있으면 명령을 못 받습니다"

  # 진행 로그는 그 일을 **실행하는 기계**의 agent 가 보낸다. 백업은 원본에서 돈다.
  # b12 미만이면 벤더가 뱉은 줄이 화면에 안 나온다(기능은 돈다).
  build=$(printf %s "$src_ver" | sed -n 's/.*+b\([0-9]\+\).*/\1/p')
  if [[ -n "$build" ]] && (( build < 12 )); then
    warn "원본 agent 가 $src_ver 입니다 — 백업 구간의 상세 로그가 화면에 안 나옵니다.
       올리려면 관리 VM 에서 번들을 다시 만들어 원본에 재설치합니다
       (scripts/setup.sh --rebuild --from bundle)"
  else
    ok "원본 agent $src_ver"
  fi

  # ── 파티션 구성에서 본문을 만든다 ────────────────────────────────
  mkdir -p "$OUTDIR"
  get "/servers/$src_id" > "$OUTDIR/source-inventory.json"
  python3 - "$OUTDIR/source-inventory.json" "$OUTDIR/items.json" <<'PY'
import json, sys

doc = json.load(open(sys.argv[1]))
parts = doc.get("partitions") or []

# 붙어 있는 자리(`sLetter`)와 파일시스템이 **둘 다** 있는 파티션만 쓴다.
# 그 둘이 없는 파티션은 백업할 내용이 없다(BIOS boot 영역 같은 것).
usable = [p for p in parts if (p.get("sLetter") or "").strip() and (p.get("sFileSystem") or "").strip()]
if not usable:
    sys.exit("원본의 파티션 정보가 없습니다 — agent 가 인벤토리를 아직 안 보냈습니다.\n"
             "   잠시 뒤 다시 하거나, 그 VM 에서 agent 를 재시작하십시오.")

# 별명. 벤더가 이것으로 이미지 파일 이름을 만들고, recovery 가 같은 이름으로 찾는다.
WELL_KNOWN = {"/": "root", "/boot": "boot", "/boot/efi": "efi"}


def nickname(mount):
    if mount in WELL_KNOWN:
        return WELL_KNOWN[mount]
    s = "".join(ch if ch.isalnum() else "_" for ch in mount.strip("/")) or "root"
    return s.lower()


EXCLUDE = ["/proc", "/sys", "/dev", "/run", "/tmp", "/mnt", "/backup"]

backup, recovery, table = [], [], []
seen = set()
for p in sorted(usable, key=lambda p: (p.get("nDiskNum") or 0, p.get("nPartitionNum") or 0)):
    mount = p["sLetter"].strip()
    dev = "/dev/" + p["sDevice"].strip().lstrip("/").replace("dev/", "")
    fs = p["sFileSystem"].strip()
    name = nickname(mount)
    if name in seen:                      # 별명이 겹치면 장치 이름을 붙여 가른다
        name = "%s_%s" % (name, p["sDevice"].strip())
    seen.add(name)

    # **29바이트 제한.** 벤더 프로그램이 29바이트에서 잘라 읽는다. 잘린 경로가
    # 우연히 존재하면 요청과 다른 것을 백업한 뒤 "성공" 이라고 말한다. 그래서
    # 보내기 전에 멈춘다 — 서버도 같은 이름으로 막지만 여기서 먼저 알려 준다.
    if len(mount.encode()) > 29:
        sys.exit("mount_point 가 29바이트를 넘습니다: %s (%d바이트)\n"
                 "   벤더 프로그램이 거기서 잘라 읽어 **다른 것을 백업하고 성공이라고 말합니다**.\n"
                 "   그 파티션은 이 흐름으로 옮길 수 없습니다." % (mount, len(mount.encode())))

    backup.append({
        "backup_name": name,
        "backup_type": "full",
        "compression": True,
        "mount_point": mount,
        "rotation_count": 1,
        # 루트에만 제외 목록을 건다. 다른 파티션에 /proc 같은 것은 없다.
        "exclude_dir": EXCLUDE if mount == "/" else [],
    })
    recovery.append({
        "backup_name": name,
        "mount_point": mount,
        # **대상 VM 자신의 장치 이름이다.** 대상은 원본과 같은 사양으로 만들어지므로
        # 같은 이름이 된다. 다르게 잡히는 환경이면 이 값을 손으로 고쳐야 한다
        # (--body 로 직접 만든 본문을 보내면 된다).
        "recovery_device": dev,
        "filesystem_type": fs,
        "recovery_mode": "full",
        # **이 흐름에서는 전부 false 다.** true 로 두면 복구가 269초쯤 돌다가
        # "merge_partition requires the same device as ..." 로 실패한다(실측).
        "merge_partition": False,
        "incremental_sync_mode": False,
        "auto_last_backup_file": True,
    })
    table.append("     %-12s %-12s %-6s %s" % (mount, dev, fs, name))

json.dump({"backup": backup, "recovery": recovery}, open(sys.argv[2], "w"),
          ensure_ascii=False, indent=2)
print("\n".join(table))
PY
  ok "원본 파티션에서 백업·복구 항목 $(python3 -c 'import json;print(len(json.load(open("'"$OUTDIR"'/items.json"))["backup"]))')개를 만들었습니다"

  # ── 틀에 값을 채운다 ─────────────────────────────────────────────
  # config.env 는 `set -a` 로 이미 export 됐지만 아래 둘은 이 스크립트가 만든 값이다.
  export JOB="$job" TARGET_NAME="$target_name"
  export SOURCE IMAGE NETWORK
  python3 - "template/migration.json" "$OUTDIR/items.json" "$OUTDIR/request.json" <<'PY'
import json, os, sys

tmpl = open(sys.argv[1], encoding="utf-8").read()
items = json.load(open(sys.argv[2]))

env = os.environ
repl = {
    "@@SOURCE@@": env["SOURCE"],
    "@@PLATFORM@@": env["PLATFORM"],
    "@@REPO@@": env["REPO"],
    "@@TARGET_NAME@@": env["TARGET_NAME"],
    "@@FLAVOR@@": env.get("FLAVOR") or "",
    "@@IMAGE@@": env["IMAGE"],
    "@@NETWORK@@": env["NETWORK"],
    "@@SECURITY_GROUP@@": env.get("SECURITY_GROUP") or "default",
    "@@AVAILABILITY_ZONE@@": env.get("AVAILABILITY_ZONE") or "nova",
    "@@JOB@@": env["JOB"],
    "@@REPO_TYPE@@": env.get("REPO_TYPE") or "nfs",
    "@@REPO_PATH@@": env["REPO_PATH"],
    "@@REPO_MOUNT_PATH@@": env.get("REPO_MOUNT_PATH") or "/mnt/repository",
    "@@BACKUP_ITEMS@@": json.dumps(items["backup"], ensure_ascii=False, indent=6),
    "@@RECOVERY_ITEMS@@": json.dumps(items["recovery"], ensure_ascii=False, indent=10),
}
for k, v in repl.items():
    tmpl = tmpl.replace(k, str(v))

doc = json.loads(tmpl)                       # 보내기 전에 JSON 으로 성립하는지 본다
# `_` 로 시작하는 키는 틀의 설명이다. 그 글 안에 자리표시자 이야기가 들어 있으므로
# **먼저 지우고** 남은 자리를 검사한다 — 순서를 바꾸면 설명문이 검사에 걸린다.
doc = {k: v for k, v in doc.items() if not k.startswith("_")}
# **빈 flavor 는 아예 보내지 않는다.** 비워 두면 rest-api 가 원본 스펙에서 유도한다
# (`sourcespec.deriveSizing`). `""` 를 보내면 「명시했다」로 읽힐 여지를 남기므로 지운다.
for _t in doc.get("targets", []):
    if not _t.get("flavor"):
        _t.pop("flavor", None)
body = json.dumps(doc, ensure_ascii=False)
if "@@" in body:
    sys.exit("틀에 채우지 못한 자리가 남았습니다 — template/migration.json 을 확인하십시오.\n"
             "   남은 자리: " + " ".join(sorted({w for w in body.split('"') if w.startswith("@@")})))
json.dump(doc, open(sys.argv[3], "w"), ensure_ascii=False, indent=2)
PY
fi

echo

# ── 보낼 내용 보여 주기 ────────────────────────────────────────────
python3 - "$OUTDIR/request.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
t = d["targets"][0]
print("보낼 요청")
print("  원본 VM      : %s" % d["source_vm_id"])
print("  대상 VM 이름 : %s" % t["name"])
print("  작업 이름    : %s" % d["backup"]["info"][0]["job_name"])
print("  이미지       : %s" % t["image"])
print("  네트워크     : %s" % t.get("network"))
print("  저장소       : id %s · %s" % (d.get("repository_id"),
                                       d["backup"]["repository"][0]["repository_path"]))
print("  파티션       :")
for b, r in zip(d["backup"]["backup"], t["recovery"]["recovery"]):
    print("     %-12s → %-12s %-6s (%s)" % (b["mount_point"], r["recovery_device"],
                                            r["filesystem_type"], b["backup_name"]))
PY
if (( dry )); then
  # **`$OUTDIR` 은 나갈 때 지워진다**(on_exit 의 DRY_CLEAN). 그러니 여기서 그 경로를
  # 안내하면 없는 파일을 가리킨다 — 본문을 보려는 것이 dry-run 의 목적이므로 저장소
  # 밖으로 사본을 하나 빼고 그 경로를 알려 준다.
  keep="$(mktemp -t "migrate-request-${job}-XXXXXX.json")"
  cp "$OUTDIR/request.json" "$keep"
  echo "  (본문 전체: $keep)"
  echo
  echo "--dry-run 이므로 보내지 않았습니다. out/$job 은 남기지 않습니다."
  exit 0
fi

echo "  (본문 전체: $OUTDIR/request.json)"
echo

# ── 보낸다 ─────────────────────────────────────────────────────────
# Idempotency-Key 는 필수다. 네트워크가 끊겨 같은 요청이 두 번 가도 VM 이 두 대
# 만들어지지 않게 막는 장치다 — 요청마다 달라야 하므로 작업 이름 + 시각으로 만든다.
IDEM="${job}-$(date +%s)"

# **`POST /migrations` 는 대상 VM 생성이 끝날 때까지 돌아오지 않는다.**
# rest-api 의 `service.start()` 가 `await provisionTargets(...)` 로 프로비저닝
# 컨테이너를 기다린다(결과 `result.json`·`resources.json` 을 읽어야 해서 그렇게
# 짜여 있다). 실측 **1분 안팎**이다.
#
# 그런데 **백업 명령은 프로비저닝보다 먼저 큐에 들어간다**(`startBackup` 이
# `provisionTargets` 앞이다). 그래서 그 1분 동안 백업이 이미 돌면서 DB 에 줄을
# 쌓는다. 응답을 기다린 뒤 감시를 시작하면 **그 1분이 화면에서 빠지고, 감시가 뜨는
# 순간 쌓인 것을 한꺼번에 쏟아낸다**(사용자 관측, 2026-10-06).
#
# 그래서 요청을 배경으로 보내고 **migration 행이 생기는 순간 감시를 붙인다.**
# 번호를 모른 채 시작할 수 없으므로 보내기 전에 지금 최대 id 를 기억해 두고 그보다
# 큰 것을 기다린다 — `--wait`(가장 최근)만으로는 직전 실행을 잡을 수 있다.
baseline=$(get "/migrations?limit=1" 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); rows=d.get("items") if isinstance(d,dict) else d
print(rows[0]["id"] if rows else 0)
' 2>/dev/null || echo 0)

resp_file="$OUTDIR/.post-out"
( api POST "/migrations" "$OUTDIR/request.json" > "$resp_file" 2>&1 ) &
post_pid=$!

echo "요청을 보냈습니다 — 대상 VM 생성이 끝날 때까지 응답이 오지 않습니다(약 1분)."
echo "그동안 백업은 이미 돌고 있으므로, migration 번호가 생기는 대로 붙습니다."

mig=""
for _ in $(seq 1 180); do
  cand=$(get "/migrations?limit=1" 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); rows=d.get("items") if isinstance(d,dict) else d
print(rows[0]["id"] if rows else 0)
' 2>/dev/null || echo 0)
  if [[ "$cand" =~ ^[0-9]+$ ]] && (( cand > baseline )); then mig="$cand"; break; fi
  kill -0 "$post_pid" 2>/dev/null || break
  sleep 1
done

watched=0
if [[ -n "$mig" ]]; then
  printf '%s\n' "$mig" > "$OUTDIR/migration-id"
  echo "$mig" > out/.last
  echo "✓ migration $mig — 바로 따라갑니다 (요청은 배경에서 계속)"
  echo "   끝난 뒤 대상 VM 을 지우려면:  ./migrate_full.sh --cleanup $mig"
  if (( watch )); then
    echo
    run_watch "$mig" || true
    watched=1
  fi
fi

# 응답을 거둔다. 감시를 Ctrl-C 로 끊었어도 요청은 끝까지 간다.
wait "$post_pid" 2>/dev/null || true
resp=$(cat "$resp_file" 2>/dev/null || echo "")
rm -f "$resp_file"
code=$(printf %s "$resp" | tail -n1)
printf %s "$resp" | sed '$d' > "$OUTDIR/response.json"

# **2xx 전체를 성공으로 본다.** `201` 과 `200` 만 보다가 2026-10-06 에 받는 쪽이
# `202` 로 바뀌면서 걸렸다 — 프로비저닝을 배경으로 돌리게 되어 응답 시점에는
# 아직 만들어지지 않았으므로 `201 Created` 가 거짓이 된 것이다. 코드 하나를 더
# 적는 것이 아니라 **범위로 받는다**: 다음에 또 바뀌어도 안 깨진다.
if [[ ! "$code" =~ ^2[0-9][0-9]$ ]]; then
  echo "✗ 요청이 거부됐습니다 (HTTP $code)" >&2
  python3 - "$OUTDIR/response.json" <<'PY' >&2 || cat "$OUTDIR/response.json" >&2
import json, sys
d = json.load(open(sys.argv[1]))
print("   이유: %s" % d.get("reason", "?"))
if d.get("detail"):
    print("   설명: %s" % d["detail"])
HINT = {
    "idempotency_key_required": "스크립트가 헤더를 못 붙였습니다 — 버그입니다. 알려 주십시오.",
    "backup_spec_required": "본문에 backup 묶음이 없습니다. --body 로 보낸 파일을 확인하십시오.",
    "mount_point_too_long": "mount_point 가 29바이트를 넘었습니다. 그 파티션은 이 흐름으로 못 옮깁니다.",
    "source_not_found": "원본 vm_id 가 등록돼 있지 않습니다.",
}
if d.get("reason") in HINT:
    print("   → %s" % HINT[d["reason"]])
PY
  echo "   본문: $OUTDIR/request.json" >&2
  echo "   응답: $OUTDIR/response.json" >&2
  exit 4
fi

if [[ -z "$mig" ]]; then
  mig=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$OUTDIR/response.json")
  printf '%s\n' "$mig" > "$OUTDIR/migration-id"
  echo "$mig" > out/.last
fi
req=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("request_id",""))' "$OUTDIR/response.json" 2>/dev/null || echo "")
echo
echo "✓ 요청 완료 — migration $mig  ($req)"

if (( ! watch )); then
  cat <<EOF
--no-watch 이므로 여기서 끝냅니다. 따라가려면:
  ./migrate_full.sh --watch $mig
기록을 파일로 모으려면:
  ./migrate_full.sh --logs $mig
끝난 뒤 대상 VM 을 지우려면:
  ./migrate_full.sh --cleanup $mig
EOF
  exit 0
fi

# 위에서 이미 붙었으면 다시 붙지 않는다. 못 붙은 경우(요청이 금방 실패)만 여기서.
if (( watch )) && (( ! watched )); then
  echo "이제 진행 상황을 따라갑니다. Ctrl-C 로 끊어도 작업은 계속 진행됩니다."
  echo
  run_watch "$mig" || true
fi
if (( autologs )); then
  echo
  "$HERE/collect_logs.sh" "$mig" || echo "  (기록 수집에 실패했습니다 — ./migrate_full.sh --logs $mig 로 다시 하실 수 있습니다)"
fi
