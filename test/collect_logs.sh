#!/usr/bin/env bash
# collect_logs.sh — 한 마이그레이션의 기록을 파일로 모은다
#
# **왜 따로 있나**: 지금까지 남는 것은 보낸 요청과 받은 응답뿐이었다. 진행 상황은
# 화면에만 흐르고, 그 원본은 세 곳에 흩어져 있으며 **셋 다 사라진다**:
#
#   · DB `migration_progress_log`      7일 뒤 쓸려 나간다 (REPORT_PROGRESS_LOG_RETENTION_DAYS)
#   · VM 의 work/<명령>/stdout.log      7일 뒤 지워진다 (work_retention_days)
#   · api·mq 컨테이너 로그             **컨테이너를 다시 만들면 즉시 사라진다**(실측 2026-10-06)
#
# 그래서 돌려 본 뒤 모아 두지 않으면 "그때 왜 실패했지" 를 답할 수 없다.
#
# 화면을 긁지 않는다. 화면은 뷰이고 **정본은 DB** 다 — 긁으면 터미널 제어문자가 섞이고
# 폴링 간격에 따라 줄이 빠진다.
#
# 사용법
#   ./collect_logs.sh 55              migration 55 의 기록을 out/<작업이름>/logs/ 에 모은다
#   ./collect_logs.sh last            이 스크립트로 마지막에 낸 것
#   ./collect_logs.sh 55 --dir 어디   저장 위치를 직접 정한다
#
# `migrate_full.sh` 가 모니터링이 끝나면 이것을 자동으로 부른다.
#
# ## **이 스크립트는 `control.sh` 화면이 쓰는 계약이다 — 고치기 전에 알려라.**
#
# `scripts/control.sh`(`잡부` 세션)가 2026-10-14 부터 마이그레이션이 끝나면 **상태가
# `안 끝남 → 끝남` 으로 바뀐 뒤 25초**에 `./collect_logs.sh <번호>` 를 `test/` 에서
# 자동으로 부른다. `migrate_full.sh` 는 **감시할 때만** 끝에서 이것을 부르는데,
# `control.sh` 는 요청을 `--no-watch` 로 보내고 감시를 자기가 하므로 그 자리가 비어 있었다.
# 그쪽이 의존하는 것은 **둘**이다:
#
#   1. `./collect_logs.sh <번호>` 호출 꼴과 **종료 코드 0 = 성공**
#   2. **마지막 줄 `모았습니다: <경로>`** — 그 문구에서 저장 위치를 집어내 화면에 적는다
#
# 그래서 **그 마지막 줄의 문구를 바꾸면 남의 화면이 조용히 틀린다**(경로 칸이 빈다).
# `--grace` 기본값 25초를 바꿀 때도 알려라 — 그쪽 상수가 같은 값으로 맞춰져 있다.
#
# **종료 코드에 뜻을 부여하지 마라 — 특히 22.** `잡부` 가 처음 「없는 번호면 22」로 읽고
# 기록에 그렇게 적었는데 **틀렸다.** 이 파일의 `die()` 는 **전부 2** 로 죽는다(두 번째
# 인자를 주는 호출이 한 곳도 없다). 22 는 `get()` 의 `curl -fsS` 가 4xx 에서 내는 코드가
# `set -euo pipefail` 로 새어 나온 것이다. 조회가 DB 로 옮겨가거나 그 호출이 `|| true` 로
# 감싸이면 **22 는 사라진다** — 그때 22 를 분기하던 쪽은 오류 없이 틀린다. 쓸 수 있는
# 구분은 **0 이냐 아니냐** 뿐이다.

set -euo pipefail
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)
cd "$HERE"

die() { echo "✗ $1" >&2; exit "${2:-2}"; }

# **줄 번호를 박지 않는다 — 주석이 끝나는 곳까지 읽는다.**
# `sed -n '2,24p'` 로 두었다가 머리말이 21행에서 끝나는데도 24행까지 읽어 **`set -euo
# pipefail` 과 `HERE=...` 두 줄이 도움말에 섞여 나왔다**(2026-10-06 실측). 반대로
# `migrate_full.sh` 는 머리말이 자라 범위를 넘겨 「종료 코드」 줄이 잘려 있었다. 같은 날
# `scripts/migrate_watch.sh` 에서도 똑같은 것을 찾았다 — **그때는 맞던 숫자가
# 구조가 바뀌며 거짓이 되고, 잘리거나 넘친 쪽은 아무 말도 하지 않는다.**
usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "${BASH_SOURCE[0]}"; exit "${1:-0}"; }

# root 로 돌면 만든 것을 저장소 소유자에게 돌려준다 — migrate_full.sh 와 같은 이유다.
OWNER=$(stat -c '%U:%G' "$HERE" 2>/dev/null || echo "")

# ## 실패한 실행은 **빈 자리를 남기지 않는다**
#
# 2026-10-14 에 없는 번호(9999)로 시험했더니
# `out/migration-9999/logs/migration.json` 이 **0바이트로 남았다.** 아래 ①이 리다이렉션으로
# 파일을 **먼저** 만들고 그 다음 `curl` 이 4xx 로 죽기 때문이다 — 디렉토리를 만든 뒤에
# 실패할 수 있는 구조라서 만든 것을 되돌리는 쪽이 맞다.
#
# **우리가 만든 것만, 건진 것이 없을 때만 지운다.** 실패해도 받은 파일이 하나라도 있으면
# 그것이 "그때 왜 실패했지" 의 답이므로 남긴다 — 이 스크립트가 있는 이유가 그것이다.
# 이미 있던 작업 디렉토리(`out/<작업이름>/logs`)는 **우리 것이 아니므로 손대지 않는다.**
MADE_DIR=""      # 우리가 만든 logs 디렉토리. **비어 있으면 아무것도 지우지 않는다.**
MADE_PARENT=""   # 우리가 만든 그 부모(`out/migration-<번호>`)
TMP_FETCH=""     # 받는 중인 임시 파일 — 죽으면 이것부터 치운다

# `mkdir` 하기 **전에** 불러야 한다 — 이미 있던 것인지는 그때만 알 수 있다.
note_new() {
  if [[ -d "$1" ]]; then MADE_DIR=""; MADE_PARENT=""; return; fi
  MADE_DIR="$1"
  local parent; parent="$(dirname -- "$1")"
  MADE_PARENT=""
  [[ -d "$parent" ]] || MADE_PARENT="$parent"
}

on_exit() {
  local rc=$?
  # **먼저 치운다** — 이것이 남아 있으면 아래 "비었나" 판정이 거짓이 된다.
  [[ -n "$TMP_FETCH" && -e "$TMP_FETCH" ]] && rm -f -- "$TMP_FETCH"
  if (( rc != 0 )) && [[ -n "$MADE_DIR" && -d "$MADE_DIR" ]] \
     && [[ -z "$(find "$MADE_DIR" -type f ! -size 0 -print -quit 2>/dev/null)" ]]; then
    rm -rf -- "$MADE_DIR"
    [[ -n "$MADE_PARENT" ]] && rmdir -- "$MADE_PARENT" 2>/dev/null || true
    rmdir -- "$HERE/out" 2>/dev/null || true   # 우리 것뿐이었으면 같이 치운다
  fi
  if [[ "$EUID" -eq 0 && -n "$OWNER" && "$OWNER" != "root:root" ]]; then
    chown -R "$OWNER" "$HERE/out" 2>/dev/null || true
  fi
  exit "$rc"
}
trap on_exit EXIT

mig=""; outdir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) outdir="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    *) mig="$1"; shift ;;
  esac
done

[[ -r config.env ]] || die "config.env 가 없습니다"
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
if [[ -z "${TOKEN:-}" && -n "${TOKEN_FILE:-}" && -r "$TOKEN_FILE" ]]; then
  TOKEN=$(tr -d ' \t\r\n' < "$TOKEN_FILE")
fi
[[ -n "${TOKEN:-}" ]] || die "키가 없습니다 (README 의 '처음 한 번만' 을 보십시오)"

[[ "$mig" == "last" ]] && { [[ -r out/.last ]] || die "아직 요청한 적이 없습니다"; mig=$(cat out/.last); }
[[ "$mig" =~ ^[0-9]+$ ]] || die "마이그레이션 번호를 주십시오 (또는 last)"

get() { curl -fsS "$API$1" -H "Authorization: Bearer $TOKEN"; }

# agent 쪽 파일을 가져오는 ssh. 키가 있으면 그대로 쓰고, 비밀번호로만 붙는
# 환경이면 `AGENT_SSH_ASKPASS` 에 암호를 출력하는 스크립트 경로를 준다
# (ssh 표준 방식이다 — 암호를 명령줄에 두지 않아 셸 기록·프로세스 목록에 안 남는다).
agent_ssh() {
  local host="$1"; shift
  if [[ -n "${AGENT_SSH_ASKPASS:-}" && -x "${AGENT_SSH_ASKPASS}" ]]; then
    SSH_ASKPASS="$AGENT_SSH_ASKPASS" SSH_ASKPASS_REQUIRE=force \
      setsid -w ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 \
                    -o NumberOfPasswordPrompts=1 "${AGENT_SSH_USER:-ubuntu}@$host" "$@"
  else
    ssh -o BatchMode="${AGENT_SSH_BATCH:-yes}" -o ConnectTimeout=8 \
        -o StrictHostKeyChecking=accept-new "${AGENT_SSH_USER:-ubuntu}@$host" "$@"
  fi
}

# VM 에서 root 권한으로 파일을 읽는다. 키 접속이면 `sudo -n`(암호 없이)이고,
# askpass 를 쓰는 환경이면 같은 암호를 sudo 에도 넘긴다.
agent_cat() {
  local host="$1" path="$2"
  if [[ -n "${AGENT_SSH_ASKPASS:-}" && -x "${AGENT_SSH_ASKPASS}" ]]; then
    # 로그인 암호는 SSH_ASKPASS 가, sudo 암호는 stdin 이 맡는다. 둘 다 같은
    # 스크립트에서 나오고 **명령줄에 실리지 않는다.**
    "$AGENT_SSH_ASKPASS" | agent_ssh "$host" "sudo -S cat $path 2>/dev/null" 2>/dev/null \
      | grep -v '^\[sudo\]'
  else
    agent_ssh "$host" "sudo -n cat $path"
  fi
}

# 저장 위치 — 그 마이그레이션을 낸 작업 디렉토리를 찾아 그 아래에 둔다.
if [[ -z "$outdir" ]]; then
  found=""
  for d in out/*/; do
    [[ -r "$d/migration-id" ]] || continue
    [[ "$(cat "$d/migration-id")" == "$mig" ]] && { found="${d%/}"; break; }
  done
  outdir="${found:-out/migration-$mig}/logs"
fi

# 못 쓰는 자리면 쓸 수 있는 데로 떨어진다. **조용히 실패하지 않는다** — 어디에 썼는지
# 말해 준다. root 로 실행한 적이 있으면 그때 만든 디렉토리가 root 소유로 남아 있다.
note_new "$outdir"
if ! mkdir -p "$outdir" 2>/dev/null || [[ ! -w "$outdir" ]]; then
  alt="out/migration-$mig/logs"
  echo "⚠ $outdir 에 쓸 수 없습니다 (소유자가 다릅니다 — 전에 sudo 로 실행하셨을 수 있습니다)"
  note_new "$alt"
  if mkdir -p "$alt" 2>/dev/null && [[ -w "$alt" ]]; then
    echo "  → $alt 에 모읍니다"
    outdir="$alt"
  else
    die "쓸 수 있는 자리가 없습니다. --dir 로 지정하시거나 소유자를 고치십시오:
   sudo chown -R \$(id -un): $HERE/out"
  fi
fi

echo "migration $mig 의 기록을 모읍니다 → $outdir"

# ── ① 최종 상태 ────────────────────────────────────────────────────
# **리다이렉션은 `curl` 보다 먼저 파일을 만든다.** 그래서 이 호출이 4xx 로 죽으면
# `migration.json` 이 0바이트로 남았다(2026-10-14, 없는 번호로 시험하다 드러났다).
# 임시 파일에 받아 **성공한 뒤에** 옮긴다 — 뒤의 모든 단계가 이 파일을 읽으므로
# 여기서 죽으면 `set -e` 로 아무것도 건지지 못하고 끝난다. 그때 반쪽 파일을 남기면
# 다음 사람이 그것을 "받긴 받았는데 비었다" 로 읽는다.
TMP_FETCH="$outdir/.migration.json.$$"
get "/migrations/$mig" > "$TMP_FETCH"
mv -f "$TMP_FETCH" "$outdir/migration.json"
TMP_FETCH=""
echo "  ✓ migration.json       최종 상태·명령별 시각"

# ── ② 진행률 이력 (벤더가 뱉은 줄) ─────────────────────────────────
# 500건씩 끊어 받는다. `next_since` 를 그대로 다시 넣는 것이 이 API 의 규약이다.
python3 - "$API" "$TOKEN" "$mig" "$outdir" <<'PY'
import json, subprocess, sys

api, token, mig, outdir = sys.argv[1:5]
rows, since = [], 0
while True:
    out = subprocess.run(
        ["curl", "-fsS", "-H", "Authorization: Bearer " + token,
         "%s/migrations/%s/progress-log?limit=500&since=%d" % (api, mig, since)],
        capture_output=True, text=True)
    if out.returncode != 0:
        break
    doc = json.loads(out.stdout)
    batch = doc.get("items") or []
    rows += batch
    nxt = doc.get("next_since") or 0
    if not batch or nxt <= since:
        break
    since = nxt

json.dump(rows, open(outdir + "/progress-log.json", "w"), ensure_ascii=False, indent=2)
print("  ✓ progress-log.json    %d행 (벤더 줄 원문 포함)" % len(rows))
PY

# ── ③ 사람이 읽는 타임라인 ─────────────────────────────────────────
# 화면 아래쪽에 흐르던 것과 같은 모양을 **DB 값으로** 다시 만든다. 폴링과 무관하므로
# 화면에서 놓친 줄도 여기에는 있다.
python3 - "$outdir" <<'PY'
import json, sys

outdir = sys.argv[1]
m = json.load(open(outdir + "/migration.json"))
rows = json.load(open(outdir + "/progress-log.json"))

KIND = {"backup.start": "백업", "recovery.start": "복구",
        "recoveryready.start": "복구 준비", "setupbootdisk.start": "복구 준비"}
name_of = {c.get("command_id"): KIND.get(c.get("kind"), c.get("kind"))
           for c in (m.get("commands") or [])}

ev = []


def add(when, text):
    if when:
        ev.append((str(when)[:19].replace("T", " "), text))


add(m.get("created_at") or m.get("started_at"), "요청 접수 (%s)" % m.get("request_id"))
for c in m.get("commands") or []:
    nm = KIND.get(c.get("kind"), c.get("kind"))
    add(c.get("started_at"), "%s 시작" % nm)
    if c.get("ended_at"):
        run = (c.get("run_status") or "").lower()
        word = "완료" if run in ("complete", "completed", "done") else (
            "중단" if run == "interrupted" else "실패")
        add(c.get("ended_at"), "%s %s" % (nm, word))
        if word != "완료" and c.get("error"):
            add(c.get("ended_at"), "  사유: %s" % c["error"])
for t in m.get("targets") or []:
    add(t.get("provisioned_at"), "target%s 프로비저닝 완료" % t.get("seq"))
    add(t.get("registered_at"), "target%s agent 등록" % t.get("seq"))
    add(t.get("ready_at"), "target%s 준비 완료" % t.get("seq"))
    if t.get("error"):
        add(t.get("ready_at") or m.get("ended_at"), "target%s 사유: %s" % (t.get("seq"), t["error"]))
add(m.get("ended_at"), "migration %s" % {"completed": "완료", "failed": "실패",
                                         "stopped": "정지"}.get(m.get("status"), m.get("status")))

# 벤더 줄. **문장은 원문에서 뽑는다** — 저장된 message 는 보정을 거친 사본일 수 있다.
for r in rows:
    raw = {}
    if r.get("raw"):
        try:
            raw = json.loads(r["raw"])
        except Exception:
            raw = {}
    msg = (raw.get("message") if raw else r.get("message")) or ""
    if not msg.strip():
        continue                  # 벤더가 그 줄에서 아무 말도 안 했다 — 퍼센트만 담은 줄
    tag = name_of.get(r.get("command_id"), "명령 %s" % r.get("command_id"))
    item = (raw.get("backup_name") or r.get("phase") or "").strip()
    if item:
        tag += " · " + item
    kindv = raw.get("event") or r.get("event") or ""
    if kindv and kindv != "log":
        tag += " · " + kindv
    add(r.get("at"), "· %s: %s" % (tag, msg))

ev.sort(key=lambda x: x[0])
with open(outdir + "/timeline.log", "w", encoding="utf-8") as f:
    f.write("migration %s  %s / %s   요청 %s\n" % (m.get("id"), m.get("status"),
                                                   m.get("phase"), m.get("request_id")))
    f.write("원본 %s   요청자 %s\n" % (m.get("source_vm_id"), m.get("created_by") or "-"))
    f.write("=" * 78 + "\n")
    for when, text in ev:
        f.write("[%s] %s\n" % (when, text))
print("  ✓ timeline.log         %d줄 (사람이 읽는 시간순 기록)" % len(ev))
PY

# ── ④ 원본 VM 의 stdout 전문 (가능하면) ────────────────────────────
# **빠짐 없는 기록은 이것뿐이다.** 진행률 경로는 유실을 허용하므로 DB 쪽은 표본이다.
# ssh 로 붙을 수 있을 때만 가져온다 — 못 붙으면 건너뛰고 이유를 적는다.
if [[ "${FETCH_AGENT_LOGS:-0}" == "1" ]]; then
  src_ip="${AGENT_SSH_HOST:-}"
  if [[ -z "$src_ip" ]]; then
    src_ip=$(get "/servers?limit=200" | python3 -c '
import json,sys
want=sys.argv[1]
for s in json.load(sys.stdin).get("items",[]):
    if s.get("vm_id")==want: print((s.get("private_ips") or "").split(",")[0]); break
' "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["source_vm_id"])' "$outdir/migration.json")")
  fi
  cmds=$(python3 -c '
import json,sys
m=json.load(open(sys.argv[1]))
print(" ".join(str(c["command_id"]) for c in (m.get("commands") or []) if c.get("vm_id")==m.get("source_vm_id")))
' "$outdir/migration.json")
  if [[ -n "$src_ip" && -n "$cmds" ]]; then
    for c in $cmds; do
      ok=0
      for f in stdout stderr; do
        if agent_cat "$src_ip" "/opt/mig/agent/work/$c/$f.log" \
             > "$outdir/agent-$f-$c.log" 2>/dev/null; then
          ok=1
          if [[ -s "$outdir/agent-$f-$c.log" ]]; then
            echo "  ✓ agent-$f-$c.log  ($(wc -l < "$outdir/agent-$f-$c.log")줄)"
          else
            # **빈 파일도 남긴다.** "stderr 가 비었다" 는 사실이고, 파일이 없는 것과
            # 다르다 — 없으면 "못 가져왔다" 로 읽힌다.
            echo "  ✓ agent-$f-$c.log  (0줄 — 그 명령은 $f 에 아무것도 쓰지 않았습니다)"
          fi
        else
          rm -f "$outdir/agent-$f-$c.log"
        fi
      done
      (( ok )) || echo "  — 명령 $c 의 전문을 가져오지 못했습니다 (ssh 또는 sudo 불가)"
    done
    # agent 자기 로그의 **이 실행 구간**. 전체는 수만 줄이라 통째로 받을 것이 아니다 —
    # 명령의 시작·종료 시각 사이만 자른다. 전송 실패·타임아웃·재부팅이 여기 남는다.
    win=$(python3 -c '
import json,sys
m=json.load(open(sys.argv[1]))
ts=[t for c in (m.get("commands") or []) for t in (c.get("started_at"), c.get("ended_at")) if t]
ts += [t for t in (m.get("started_at"), m.get("ended_at")) if t]
print("%s %s" % (min(ts)[:16], max(ts)[:16]) if ts else "")
' "$outdir/migration.json")
    if [[ -n "$win" ]]; then
      if agent_cat "$src_ip" "/opt/mig/agent/logs/agent.log" 2>/dev/null \
         | python3 -c '
import sys
lo, hi = sys.argv[1], sys.argv[2]
for line in sys.stdin:
    stamp = line[:16]
    if lo <= stamp <= hi:
        sys.stdout.write(line)
' $win > "$outdir/agent-log-구간.log" 2>/dev/null && [[ -s "$outdir/agent-log-구간.log" ]]; then
        echo "  ✓ agent-log-구간.log   agent 자기 로그의 이 실행 구간 ($(wc -l < "$outdir/agent-log-구간.log")줄)"
      else
        rm -f "$outdir/agent-log-구간.log"
        echo "  — agent 자기 로그 구간은 가져오지 못했습니다"
      fi
    fi
  else
    echo "  — 원본 VM 주소나 명령 번호를 찾지 못해 전문을 건너뜁니다"
  fi
else
  echo "  — stdout 전문은 건너뜁니다 (config.env 에 FETCH_AGENT_LOGS=1 을 켜면 가져옵니다)"
fi

# ── ④-3 프로비저닝(tofu) 로그 ──────────────────────────────────────
# **관리 VM 의 파일시스템에 있다.** VM 생성이 왜 실패했는지는 DB 에 요약 한 줄만 가고
# 전문은 여기 있다. 소유자가 컨테이너 uid(10001)라 `sudo` 가 필요하다.
req=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("request_id") or "")' "$outdir/migration.json")
if [[ -n "$req" ]]; then
  got=0
  for d in /var/lib/mig/prov/"$req"-*/; do
    [[ -d "$d" ]] || continue
    seq=$(basename "$d" | sed 's/.*-//')
    # **`sudo` 없이 먼저 해 본다.** `prov/run.py` 가 `tofu-prov:2.0.0-b16` 부터 `logs/` 를
    # 0750, 파일을 0640 으로 만들어서 새로 뜨는 프로비저닝은 그냥 읽힌다
    # (2026-10-06). **기존 것은 0600 이라 여전히 `sudo` 가 필요하다** — 그래서 둘 다 둔다.
    # 순서가 중요하다: `sudo -n` 이 막힌 환경에서도 새 로그는 모여야 한다.
    take() {
      local src="$1" dst="$2"
      cat "$src" > "$dst" 2>/dev/null && [[ -s "$dst" ]] && return 0
      sudo -n cat "$src" > "$dst" 2>/dev/null && [[ -s "$dst" ]] && return 0
      rm -f "$dst"; return 1
    }
    for f in spec.json result.json resources.json; do
      take "$d$f" "$outdir/prov-$seq-$f" && got=1
    done
    # **`tofu-destroy` 를 빠뜨리고 있었다(2026-10-12 보강).** 그 파일이 정리가 실제로
    # 됐는지 말해 주는 유일한 기록이다 — 실제 삭제는
    # `Destroy complete! Resources: 3 destroyed.` 로 끝나고, 아무것도 안 지운 실행은
    # `no resources in this state directory` 로 끝난다. 둘 다 종료 0 이라
    # **종료 코드로는 구분이 안 된다.** 그래서 이 로그가 증거다.
    for f in tofu-init tofu-apply tofu-output tofu-destroy; do
      take "$d/logs/$f.log" "$outdir/prov-$seq-$f.log" && got=1
    done
  done
  if (( got )); then
    echo "  ✓ prov-*                프로비저닝 사양·결과·tofu 로그 ($(ls "$outdir"/prov-* 2>/dev/null | wc -l)개)"
  else
    echo "  — 프로비저닝 로그는 가져오지 못했습니다 (sudo 불가 또는 디렉토리 없음)"
  fi
fi

# ── ④-4 컨테이너 로그의 이 마이그레이션 구간 ──────────────────────
# **컨테이너를 다시 만들면 사라진다**(실측 2026-10-06). 그래서 지금 떠 둔다 — 이것이
# 두 번째 사본이고, 오늘 그 사본이 없어서 migration 55 의 api 로그를 잃었다.
if command -v docker >/dev/null 2>&1; then
  : > "$outdir/container-구간.log"
  for svc in api mq; do
    docker compose -f "$ROOT/compose.yaml" logs --no-log-prefix --timestamps --no-color "$svc" 2>/dev/null       | grep -E "migration $mig |migration $mig\]|$req" | sed "s/^/[$svc] /" >> "$outdir/container-구간.log" || true
  done
  if [[ -s "$outdir/container-구간.log" ]]; then
    echo "  ✓ container-구간.log   api·mq 로그의 이 마이그레이션 구간 ($(wc -l < "$outdir/container-구간.log")줄)"
  else
    rm -f "$outdir/container-구간.log"
    echo "  — 컨테이너 로그에 이 마이그레이션 줄이 없습니다 (재생성돼 사라졌을 수 있습니다)"
  fi
fi

# ── ⑤ 유실 점검 ────────────────────────────────────────────────────
# 전문이 있으면 DB 와 줄 수를 맞춰 본다. 다르면 그 차이가 **유실**이다.
python3 - "$outdir" <<'PY'
import glob, json, os, sys

outdir = sys.argv[1]
rows = json.load(open(outdir + "/progress-log.json"))
files = sorted(glob.glob(outdir + "/agent-stdout-*.log"))
if not files:
    sys.exit(0)
report = []
for f in files:
    cid = int(os.path.basename(f).split("-")[-1].split(".")[0])
    src = [l for l in open(f, encoding="utf-8") if l.strip().startswith("{")]
    db = [r for r in rows if r.get("command_id") == cid]
    report.append("명령 %d: 원본 %d줄 · DB %d행 · 차이 %+d"
                  % (cid, len(src), len(db), len(db) - len(src)))
with open(outdir + "/유실점검.txt", "w", encoding="utf-8") as f:
    f.write("\n".join(report) + "\n")
    f.write("\n차이가 0 이 아니면 진행률 전송에서 빠진 줄이 있다는 뜻이다.\n"
            "진행률은 유실을 허용하는 경로이므로 그 자체가 결함은 아니다 —\n"
            "빠짐 없는 기록은 agent-stdout-*.log 쪽이다.\n")
print("  ✓ 유실점검.txt         " + " / ".join(report))
PY

echo
echo "모았습니다: $outdir"
echo "  사람이 읽을 것은 timeline.log 입니다."
