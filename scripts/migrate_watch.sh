#!/usr/bin/env bash
# migrate_watch.sh — 마이그레이션 한 건을 실시간으로 따라가며 사건을 한 줄씩 찍는다.
#
# 왜 있나: 진행 상황이 DB 여러 표에 흩어져 있다(migration · migration_target ·
# migration_command). 돌려 보는 동안 `SELECT` 를 손으로 반복하면 **무엇이 언제
# 일어났는지**가 안 남는다. 소요 시간을 재려면 그 시각이 필요하다.
#
# 찍는 시각은 **폴링한 시각이 아니라 DB 에 기록된 사건 시각**이다
# (`dtRunStartedAt` · `dtRunEndedAt` · `dtProvisionedAt` …). 그래서 폴링 간격이
# 성겨도 시각이 밀리지 않고, 소요 시간이 실제 값이다.
#
# 사용법
#   scripts/migrate_watch.sh                     # 가장 최근 마이그레이션을 따라간다
#   scripts/migrate_watch.sh 42                  # nID 42 를 따라간다
#   scripts/migrate_watch.sh --request mig-abc…  # sRequestID 로 찾는다
#   scripts/migrate_watch.sh --once              # 지금 상태만 한 번 찍고 끝낸다
#   scripts/migrate_watch.sh --append            # 화면을 다시 그리지 않고 새 사건만 덧붙인다
#   scripts/migrate_watch.sh --interval 5        # 갱신 간격(초, 기본 1)
#   scripts/migrate_watch.sh --progress          # 진행률 변화도 사건으로 찍는다
#   scripts/migrate_watch.sh --wait              # 아직 없으면 생길 때까지 기다린다
#
# 로그 줄 앞의 `~` 는 **이 작업의 것이라고 증명되지 않은 줄**이다 — 원본 `vm_id` 로만
#   걸렸고, 같은 원본으로 돌린 다른 마이그레이션의 줄일 수 있다(`fetch_logs` 머리말).
#
# 끝나는 조건: **사용자가 Ctrl-C 로 끊을 때까지 끝나지 않는다** — 또는 밖에서 끊는다
#   (`test/migrate_full.sh` 가 그렇게 쓴다). 마이그레이션이 끝난 뒤에도 계속 갱신한다.
#
#   **근거가 2026-10-06 에 바뀌었다 — 전에 적어 둔 이유는 틀렸다.** 그때는 *"`dtReadyAt` 처럼
#   완료 뒤에 도착하는 사건이 있어서 종료 상태를 보고 멈추면 놓친다(migration 40 에서 1시간
#   30분 뒤에 찍혔다)"* 로 적혀 있었다. **`dtReadyAt` 은 완료 뒤에 오지 않는다** —
#   `api/src/migrate/service.ts` 로 확인했다:
#
#     :607  target 이 `completed` 가 되는 UPDATE 가 `dtReadyAt = COALESCE(dtReadyAt, 지금)` 을
#           **같은 문장에서** 넣는다 → `completed` 면 `dtReadyAt` 은 이미 있다
#     :713  마이그레이션은 **모든 target 이 끝났을 때만**(`done < total` 이면 그대로) 종료 상태가 된다
#
#   그래서 migration 40 의 1시간 30분 동안 그 마이그레이션은 계속 `running` 이었고, 종료 상태를
#   보고 멈추는 감시는 **그것을 놓치지 않는다.** 이 문장 때문에 자동 종료를
#   위험하다고 판단했다가 코드를 보고 뒤집었다 — 틀린 근거가 설계 판단을 한 번 돌렸다.
#
#   **그래도 스스로 멈추지 않는 이유는 따로 있다**: 상태가 종료로 찍힌 뒤에도 **마지막 줄
#   몇 개가 더 흘러든다**(agent 보고 간격 1초 + 받는 쪽 일괄 처리). 바로 끊으면 꼬리가 잘린다.
#   밖에서 끊는 쪽이 유예를 두는 것이 맞다(`migrate_full.sh` 의 `--grace`, 기본 25초).
#
#   기본은 **1초마다 화면을 다시 그린다** — 소요 시간이 살아 움직인다. 로그로 남기려면
#   `--append` 를 써라(파일로 리다이렉트할 때 이쪽이 맞다).
#
# 종료 코드: 0 (Ctrl-C 포함), 2 사용법·환경 오류

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

# 머리말 전체를 그대로 도움말로 쓴다. **줄 번호를 박지 않는다** — 2026-10-06 에 머리말이
# 길어지면서 `sed -n '2,36p'` 가 설명 중간을 자르고 「종료 코드」 줄까지 날렸다(그때까지는
# 맞던 숫자다). 첫 줄(`#!`) 다음부터 **주석이 끝나는 곳까지** 읽으면 머리말이 자라도 따라온다.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit "${1:-2}"; }

mig_id=""
request=""
once=0
wait_for=0
show_progress=0
interval=1
append=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --request)  request="${2:-}"; shift 2 || usage 2 ;;
    --interval) interval="${2:-}"; shift 2 || usage 2 ;;
    --once)     once=1; shift ;;
    --append)   append=1; shift ;;
    --wait)     wait_for=1; shift ;;
    --progress) show_progress=1; shift ;;
    -h|--help)  usage 0 ;;
    -*)         echo "모르는 옵션입니다: $1" >&2; usage 2 ;;
    *)          mig_id="$1"; shift ;;
  esac
done

[[ "$interval" =~ ^[0-9]+$ ]] && (( interval >= 1 )) || { echo "--interval 은 1 이상의 정수로 주셔야 합니다" >&2; exit 2; }
[[ -z "$mig_id" || "$mig_id" =~ ^[0-9]+$ ]] || { echo "마이그레이션 id 는 숫자로 주셔야 합니다 (받은 값: $mig_id)" >&2; exit 2; }

# 환경 — DB 접속값은 env/root.env 에서 읽는다. 값은 찍지 않는다.
ENV_FILE="${WATCH_ENV_FILE:-$ROOT/env/root.env}"
[[ -r "$ENV_FILE" ]] || { echo "환경 파일을 읽을 수 없습니다: $ENV_FILE" >&2; exit 2; }
set -a; . "$ENV_FILE"; set +a
: "${DB_USER:?env 에 DB_USER 가 없습니다}"
: "${DB_PASSWORD:?env 에 DB_PASSWORD 가 없습니다}"
BIZ_DB="${DB_NAME:-cloud_dr_manager}"

# mariadb 는 오류를 stderr 로 내고 stdout 을 비운다. 그래서 2>&1 로 합쳐 받는다 —
# 그렇지 않으면 "칼럼이 없다" 가 "0행" 으로 읽혀 조용히 틀린 답을 낸다(2026-09-29 에
# 이 착각으로 다섯 번 헤맸다).
q() { docker compose -f "$ROOT/compose.yaml" exec -T db \
        mariadb -N -B -u"$DB_USER" -p"$DB_PASSWORD" "$1" -e "$2" 2>&1; }

db_guard() {
  local out; out=$(q "$BIZ_DB" "SELECT 1;")
  [[ "$out" == "1" ]] || { echo "DB 에 접속하지 못했습니다:" >&2; echo "$out" >&2; exit 2; }
}
db_guard

# 대상 고르기
resolve() {
  if [[ -n "$request" ]]; then
    q "$BIZ_DB" "SELECT nID FROM migration WHERE sRequestID='${request//\'/}' ORDER BY nID DESC LIMIT 1;"
  elif [[ -n "$mig_id" ]]; then
    q "$BIZ_DB" "SELECT nID FROM migration WHERE nID=$mig_id;"
  else
    q "$BIZ_DB" "SELECT nID FROM migration ORDER BY nID DESC LIMIT 1;"
  fi
}

target_id=$(resolve)
if [[ ! "$target_id" =~ ^[0-9]+$ ]]; then
  if (( wait_for )); then
    echo "아직 없습니다 — 생길 때까지 기다립니다 (Ctrl-C 로 중단하실 수 있습니다)"
    while :; do
      sleep "$interval"
      target_id=$(resolve)
      [[ "$target_id" =~ ^[0-9]+$ ]] && break
    done
  else
    echo "마이그레이션을 찾지 못했습니다. --wait 를 주시면 생길 때까지 기다립니다." >&2
    [[ -n "$target_id" ]] && echo "$target_id" >&2
    exit 2
  fi
fi

export WATCH_MIG_ID="$target_id"
export WATCH_ONCE="$once"
export WATCH_INTERVAL="$interval"
export WATCH_PROGRESS="$show_progress"
export WATCH_APPEND="$append"
export WATCH_BIZ_DB="$BIZ_DB"
export WATCH_ROOT="$ROOT"

# 조회는 python 이 돌린다. 사건을 모아 **아직 안 찍은 것만** 시각 순서로 찍는다.
# **`exec` 다 — pid 를 하나로 만든다.** 이 heredoc 이 이 파일의 끝이고 뒤에 아무것도 없으므로
# 껍데기 bash 를 남길 이유가 없다. 남기면 이 스크립트의 pid 는 bash 이고 화면을 그리는 python 은
# 그 자식이라, 밖에서 `SIGTERM` 을 보내면 **bash 만 죽고 python 이 `ppid 1` 로 살아남는다**
# (2026-10-06 실측: 시험 다섯 번에 `python3 -` 다섯 개가 고아로 남았고, 파이프를
# 붙인 명령이 영원히 끝나지 않았다). `exec` 면 같은 pid 라 끊는 쪽이 자식을 찾을 필요가 없다.
exec python3 - <<'PY'
import atexit, os, re, shutil, signal, subprocess, sys, time, datetime, unicodedata

# **공용 부분은 `scripts/lib/migrate_common.py` 에 있다** — `control.sh` 와 **같은 답을
# 내야 하는 것들**이다(귀속 판정 · 시각 · 폭 · 가리기 · DB 호출). 2026-10-12 에 「같은 원본
# VM 을 쓰는 남의 마이그레이션 줄이 섞인다」를 두 파일이 **각자** 고쳤고, 고친 내용이 달랐다
# — 한쪽은 남의 명령 번호를, 다른 쪽은 남의 마이그레이션 번호·요청 id 까지 봤다. 둘을 합쳐
# 2026-10-13 에 빼냈다(겹친 내용 줄 185).
#
# **없으면 종료 2 로 끝낸다.** `test/migrate_full.sh` 는 이 파일이 0 이 아니면 **API 전용
# 감시로 넘어간다**(그 파일 424-425행) — 조용히 깨지지 않고 폴백한다.
sys.path.insert(0, os.path.join(os.environ["WATCH_ROOT"], "scripts", "lib"))
try:
    import migrate_common as mc
except ImportError as exc:
    sys.stderr.write("scripts/lib/migrate_common.py 를 불러오지 못했습니다: %s\n" % exc)
    sys.exit(2)

MIG      = os.environ["WATCH_MIG_ID"]
ONCE     = os.environ["WATCH_ONCE"] == "1"
INTERVAL = int(os.environ["WATCH_INTERVAL"])
PROGRESS = os.environ["WATCH_PROGRESS"] == "1"
APPEND   = os.environ["WATCH_APPEND"] == "1"
BIZ      = os.environ["WATCH_BIZ_DB"]
ROOT     = os.environ["WATCH_ROOT"]
USER     = os.environ["DB_USER"]
PWD      = os.environ["DB_PASSWORD"]

TERMINAL = {"completed", "failed", "stopped", "canceled", "cancelled"}

# ── 공용 모듈 별칭 ──────────────────────────────────────────────────
# 이름을 그대로 둔다 — **호출부를 건드리지 않는다.** 193줄을 지우면서 호출을 같이 고치면
# 어디가 틀렸는지 가릴 수 없다. 지우는 것과 고치는 것을 한 번에 하지 않는다.
dwidth, dpad = mc.dwidth, mc.dpad
q, ts, dt, human, span, since = mc.q, mc.ts, mc.dt, mc.human, mc.span, mc.since
kindname, log_window, muted = mc.kindname, mc.log_window, mc.muted
KIND, PREP_KINDS, ORDER = mc.KIND, mc.PREP_KINDS, mc.ORDER
LOG_SERVICES, WEAK_MARK = mc.LOG_SERVICES, mc.WEAK_MARK

mc.init(ROOT, USER, PWD)

BAR_W = 22                 # `control.sh` 는 단계 칸이 좁아 16 이다


def bar(pct):
    return mc.bar(pct, BAR_W)


def fetch_logs(summary, since_iso):
    """공용 `fetch_logs` 를 이 파일이 쓰는 모양(시각·문구·서비스)으로 바꾼다.

    **약한 패턴으로만 걸린 줄에는 `~` 가 앞에 붙는다** — "이 작업의 것이라고 증명되지
    않았다". 다만 그 줄에 **내 마이그레이션 번호·요청 id·명령 번호가 적혀 있으면 증명된
    것으로 보고 표시를 붙이지 않는다**(`control.sh` 쪽 정밀화를 합친 것이다).
    """
    out = []
    for when, body, svc, unproven in mc.fetch_logs(
            summary["id"], summary["request"], summary["source"],
            summary["started"], summary["created"], summary["ended"], since_iso, BIZ):
        if unproven:
            body = "%s %s" % (WEAK_MARK, body)
        out.append((when, body, svc))
    return out

# 명령 kind 를 사람이 읽는 말로. 모르는 kind 는 그대로 보여 준다 — 새 kind 가
# 생겼을 때 조용히 사라지는 것보다 낫다(2026-09-30 에 준비 2단계 kind 두 개가 늘었다).
# 준비 2단계는 **한 줄로 묶는다.** 사용자에게는 "복구 준비가 도는가" 만 의미가 있고,
# 루트 복제/부팅 무장을 따로 보여 주면 줄만 늘어난다. 실패했을 때 어느 단계였는지는
# 아래 실행 로그에 남는다.












# 한글은 터미널에서 폭 2, ASCII 는 1 이다. 그래서 `ljust`(문자 수)로 채우면 라벨마다
# 열이 어긋난다 — `프로비저닝 target1` 과 `백업` 을 같은 수로 채우면 눈에 보이게 틀어진다.
# East Asian Width 가 W(Wide)·F(Fullwidth) 인 문자를 2로 세어 **표시 폭**으로 채운다.












def collect():
    """지금 DB 상태에서 요약·사건·단계를 만든다."""
    rows, err = q(BIZ, f"""
        SELECT nID, sRequestID, IFNULL(sStatus,''), IFNULL(sPhase,''), IFNULL(sSourceVMID,''),
               IFNULL(sPlatform,''), IFNULL(nTargetCount,0), IFNULL(sCreatedBy,''),
               IFNULL(dtCreatedAt,''), IFNULL(dtStartedAt,''), IFNULL(dtEndedAt,''),
               IFNULL(sError,'')
          FROM migration WHERE nID={MIG};""")
    if err:
        return None, [], err, [], []
    if not rows:
        return None, [], "migration %s 이 사라졌습니다" % MIG, [], []
    r = rows[0]
    summary = dict(id=r[0], request=r[1], status=r[2], phase=r[3], source=r[4],
                   platform=r[5], targets=r[6], by=r[7],
                   created=ts(r[8]), started=ts(r[9]), ended=ts(r[10]), error=r[11])

    STAGE = {"created": 0, "started": 1, "prov": 2, "provdone": 3, "registered": 4,
             "start": 5, "end": 6, "why": 7, "done": 9}

    def rank(key):
        head, _, tail = key.partition(".")
        stage = STAGE.get(tail, 7)
        if head == "mig":
            return (0, 0, stage)
        try:
            ident = int(head[1:])
        except ValueError:
            ident = 0
        return (1 if head.startswith("t") else 2, ident, stage)

    ev = []

    def add(when, key, text):
        w = ts(when)
        if w:
            ev.append((w, rank(key), key, text))

    add(summary["created"], "mig.created", "요청 접수 (%s)" % summary["request"])

    # ── 프로비저닝. `migration_target.dtProvisionedAt` 은 채워지지 않으므로
    #    `vm_prov_run`(rest-api 가 남기는 실행 기록)을 본다. 거기에 시작·종료·종료코드가
    #    다 있어서 **걸린 시간을 실제로 말할 수 있다.**
    prows, _e = q(BIZ, f"""
        SELECT nSeq, sOp, IFNULL(sStatus,''), IFNULL(nExitCode,-1),
               IFNULL(sStartedAt,''), IFNULL(sFinishedAt,''), IFNULL(sAccessIP,'')
          FROM vm_prov_run
         WHERE sRequestID='{summary["request"]}' AND sOp='create' ORDER BY nSeq;""")
    provs = []
    for pr in (prows or []):
        seq, st, ex = pr[0], ts(pr[4]), ts(pr[5])
        provs.append(dict(seq=seq, status=pr[2], exit=int(pr[3]), started=st, ended=ex,
                          ip=pr[6], took=span(st, ex)))
        add(st, f"t{seq}.prov", f"target{seq} provisioning 시작")
        if ex:
            ok = pr[2] == "ok" and int(pr[3]) == 0
            add(ex, f"t{seq}.provdone",
                f"target{seq} provisioning {'완료' if ok else '실패'}"
                + (f" ({pr[6]})" if pr[6] else ""))

    trows, err = q(BIZ, f"""
        SELECT nID, nSeq, IFNULL(sStatus,''), IFNULL(sPhase,''), IFNULL(nPercent,0),
               IFNULL(sCloudIP,''), IFNULL(dtRegisteredAt,''), IFNULL(dtReadyAt,''),
               IFNULL(sError,'')
          FROM migration_target WHERE nMigrationID={MIG} ORDER BY nSeq;""")
    if err:
        return summary, ev, err, [], []
    targets = []
    target_err = ""
    for t in trows:
        targets.append(dict(id=int(t[0]), seq=t[1], status=t[2], phase=t[3], pct=t[4],
                            ip=t[5], error=t[8]))
        if t[8] and not target_err:
            target_err = t[8]
        add(t[6], f"t{t[0]}.registered", f"target{t[1]} agent 등록 — 관리 대상이 됨")
        # migration 레벨 사유는 **일부러 비어 있다**(대상이 여럿일 때 어느 것을 올릴지
        # 모호해 짐작으로 고르지 않기로 했다). 그래서 거기서 찾지 않는다.

    # 마지막 칼럼 `nCommandID` 는 **MQ 의 vm_command.nID** 다 — `nID` 와 다른 값이고
    # `migration_progress_log.nCommandID` 가 가리키는 쪽이 이것이다(표 주석에 그렇게 적혀
    # 있다). 이력 줄에 단계 이름을 붙일 때 이 값으로 맞춰야 한다. 뒤에 붙인 이유는 앞의
    # 자리 번호(c[8]·c[9])를 쓰는 코드가 이미 있어서다.
    crows, err = q(BIZ, f"""
        SELECT nID, sKind, IFNULL(sRunStatus,''), IFNULL(nPercent,-1),
               IFNULL(dtRunStartedAt,''), IFNULL(dtRunEndedAt,''), IFNULL(dtProgressAt,''),
               IFNULL(sError,''), IFNULL(sProgressPhase,''), IFNULL(sProgressMessage,''),
               IFNULL(nCommandID,0), IFNULL(nSourceReadBytes,-1)
          FROM migration_command WHERE nMigrationID={MIG} ORDER BY nID;""")
    if err:
        return summary, ev, err, targets, []
    raw = []
    for c in crows:
        raw.append(dict(id=int(c[0]), kind=c[1], run=(c[2] or "").lower(), pct=int(c[3]),
                        started=ts(c[4]), ended=ts(c[5]), progress=ts(c[6]), error=c[7],
                        phase=c[8] if len(c) > 8 else "",
                        message=c[9] if len(c) > 9 else "",
                        mqid=int(c[10]) if len(c) > 10 else 0,
                        # **`-1` 은 NULL 이고 `0` 과 다른 뜻이다.** NULL 은 「숫자가 없다」
                        # (번들이 b23 미만 · `progress_source=program` · 아직 첫 표본 전),
                        # 0 은 「rest-api 가 세대 시작에서 비웠다」다. agent 는 0 을 보내지
                        # 않는다 — 와이어가 `omitempty` 이고 조건이 `> 0` 이다.
                        read=int(c[11]) if len(c) > 11 else -1))

    # **이미징 줄에 쓸 작업 이름.** 저장소에 쌓이는 이미지를 직접 재서 보여 주기 위한
    # 것이고, 퍼센트가 긴 구간 동안 멈춰 보이는 자리를 메운다(`migrate_common.image_note`).
    job = mc.job_name(MIG, BIZ)
    # 원본에서 읽을 양. **이미지와 분수로 묶지 마라** — 단위가 다르다(함수 주석).
    srcb = mc.source_bytes(MIG, BIZ) if job else None

    # 준비 2단계를 한 단계로 접는다.
    stages = []
    prep = [c for c in raw if c["kind"] in PREP_KINDS]
    for c in raw:
        if c["kind"] in PREP_KINDS:
            continue
        stages.append(dict(key="c%d" % c["id"], name=kindname(c["kind"]),
                           order=ORDER.get(c["kind"], 5), run=c["run"], pct=c["pct"],
                           started=c["started"], ended=c["ended"],
                           progress=c["progress"], error=c["error"], cid=c["id"],
                           kind=c["kind"], phase=c["phase"], message=c["message"],
                           tseq=0, nfs=c["kind"] in mc.NFS_KINDS,
                           job=job if c["kind"] == "backup.start" else "",
                           srcb=srcb if c["kind"] == "backup.start" else None,
                           read=c["read"],
                           mqids=[c["mqid"]] if c["mqid"] else []))
    if prep:
        st = min([c["started"] for c in prep if c["started"]], default=None)
        runs = [c["run"] for c in prep]
        errs = [c["error"] for c in prep if c["error"]]
        failed = any(r in ("fail", "failed", "error", "interrupted") for r in runs)
        alldone = all(r in ("complete", "completed", "done") for r in runs) and len(prep) >= 2
        en = max([c["ended"] for c in prep if c["ended"]], default=None) if (alldone or failed) else None
        stages.append(dict(key="prep", name="converting 준비", order=1,
                           run="fail" if failed else ("complete" if alldone else ("start" if st else "")),
                           pct=-1, started=st, ended=en, progress=None,
                           error="; ".join(errs), cid=0, kind="", tseq=0, nfs=True,
                           phase=next((c["phase"] for c in reversed(prep) if c["phase"]), ""),
                           message=next((c["message"] for c in reversed(prep) if c["message"]), ""),
                           mqids=[c["mqid"] for c in prep if c["mqid"]]))
    stages.sort(key=lambda x: (x["order"], x["key"]))

    for sg in stages:
        add(sg["started"], f"c{sg['cid'] or 90}.start", f"{sg['name']} 시작")
        if sg["ended"]:
            run = sg["run"]
            word = ("완료" if run in ("complete", "completed", "done")
                    else ("중단" if run == "interrupted" else "실패"))
            add(sg["ended"], f"c{sg['cid'] or 90}.end", f"{sg['name']} {word}")
            # 사유는 **자기 줄로** 낸다. `migration_command.sError` 가 그 시각에 실패한
            # 그 명령의 사유라 `migration_target.sError`(대상의 최종 사유) 보다 정확하다.
            if word != "완료":
                # `migration_command.sError` 를 우선한다 — 그 시각에 실패한 그 명령의
                # 사유다. 비어 있으면 `migration_target.sError` 로 떨어진다(2026-09-30
                # 실측: 명령 사유를 채우는 수정이 들어오기 전 실행은 대상에만 있다).
                why = sg["error"] or target_err
                if why:
                    add(sg["ended"], f"c{sg['cid'] or 90}.why", why)

    # **마지막 사건은 "migration 완료" 다.** `dtReadyAt` 을 "복구본 준비 완료" 로 찍으면
    # 사용자는 그것이 끝인지 모른다 — migration 이 닫힌 시각을 끝으로 말해야 한다.
    fin = summary["ended"] or max([ts(t[7]) for t in trows if ts(t[7])], default=None)
    if fin and (summary["status"] or "").lower() in ("completed", "failed", "stopped"):
        word = {"completed": "완료", "failed": "실패", "stopped": "정지"}[(summary["status"]).lower()]
        add(fin, "mig.done", "migration %s" % word)

    return summary, ev, None, targets, stages


def stage_lines(provs, stages, now, stalls, targets=()):
    """고정 영역의 단계 표. 프로비저닝도 포함한다.

    `targets` 를 받는 이유 — 복구 계열 줄에 붙일 **대상 IP** 를 여기서 만든다. 전에는
    `collect()` 안에서 만들어 두고 이 함수에서 그 이름을 썼는데, **두 함수는 다른
    네임스페이스라 `NameError` 였다.** 끝난 작업에는 도는 단계가 없어 그 줄이 평가되지
    않으므로 **실데이터로는 평생 안 보이는 고장**이었다 — 「도는 중」 스냅샷을
    합성해 시험하다 찾았다(2026-10-16). `sg.get("nfs") and …` 의 단축 평가 때문에 터지는
    자리도 **복구 구간을 보는 순간** 하나뿐이었다.
    """
    out = ["-" * 66]
    # 단계 줄에 붙일 대상 IP. `seq` 로 찾는다.
    ip_by_tseq = {t["seq"]: t["ip"] for t in targets if t.get("ip")}

    def row(name, state, extra=""):
        # **상태 칸이 12다 — 8 이면 `interrupted`(11칸)가 붙는다.** `control.sh` 가
        # 같은 표를 그리므로 두 파일이 같아야 한다(그쪽도 12).
        return "  %s%s%s" % (dpad(name, 26), dpad(state, 12), extra)

    for pv in provs:
        if pv["ended"]:
            ok = pv["status"] == "ok" and pv["exit"] == 0
            out.append(row("provisioning target%s" % pv["seq"], "done" if ok else "failed",
                           ("(%s 걸림)" % pv["took"] if pv["took"] else "")
                           + (("  %s" % pv["ip"]) if pv["ip"] else "")))
        elif pv["started"]:
            out.append(row("provisioning target%s" % pv["seq"], "running",
                           "경과 %s" % since(pv["started"], now)))
        else:
            out.append(row("provisioning target%s" % pv["seq"], "pending"))

    for sg in stages:
        run, name = sg["run"], sg["name"]
        if run in ("complete", "completed", "done"):
            out.append(row(name, "done", "(%s 걸림)" % sg["took"] if sg.get("took") else
                           ("(%s 걸림)" % span(sg["started"], sg["ended"]) if sg["ended"] else "")))
        elif run in ("fail", "failed", "error"):
            out.append(row(name, "failed"))
        elif run == "interrupted":
            out.append(row(name, "interrupted"))
        elif not sg["started"]:
            out.append(row(name, "pending"))
        else:
            pct = sg["pct"] if sg["pct"] >= 0 else None
            extra = "경과 %s" % since(sg["started"], now)
            if pct is not None:
                extra = "%s %3d%%  %s" % (bar(pct), pct, extra)
                if sg["progress"]:
                    extra += " · 갱신 %s 전" % since(sg["progress"], now)
                held = stalls.get(sg["cid"])
                if held and (now - held).total_seconds() >= 90:
                    extra += "  ⚠ %s 동안 진행 없음" % human((now - held).total_seconds())
            # **퍼센트가 멈춰 보일 때 「정말 멈췄나」에 답하는 줄이다.** 벤더가 `monit` 을
            # 낼 때까지 퍼센트는 한 값에 머무는데, 그 동안에도 이미지는 쌓인다. 저장소가
            # 이 호스트에 없으면 아무것도 붙지 않는다.
            note = mc.image_note(sg.get("job"), img_seen) if sg.get("job") else ""
            if note:
                extra += " · %s" % note
                # **화살표로 적는 이유 — 분수로 읽히면 안 된다.** 왼쪽은 압축된 결과이고
                # 오른쪽은 읽을 원본이라, 「3.9 / 16.3」 처럼 적으면 24% 로 보이는데 실제
                # 진행은 그보다 앞서 있다. 그리고 이미지는 저 숫자에 닿지 않는다.
                if sg.get("srcb"):
                    extra += " ← 원본 %s 압축" % mc.mib(sg["srcb"])
            # **복구 구간의 숫자** — 관리 VM 이 NFS 서버이므로 그 대상에게 보낸 바이트를
            # 그대로 센다. 이 파일은 대상별 번호를 안 붙이므로 **대상이 하나일 때만** 붙인다
            # (여럿이면 어느 대상의 숫자인지 줄에서 가려지지 않는다).
            if sg.get("nfs") and len(ip_by_tseq) == 1:
                n = mc.nfs_note(list(ip_by_tseq.values())[0], nfs_seen)
                if n:
                    extra += " · %s" % n
            # **`phase` 가 작업 이름과 같으면 감춘다.** 벤더는 `backup_name` 한 칸에 항목
            # 이름과 작업 이름을 섞어 넣는다 — 진행 중에는 `root`·`boot` 처럼 **어느 항목을
            # 하는 중인지**를 주지만, 마지막 요약 줄에서는 그 칸에 `recovery` 를 넣는다.
            # 단계 줄 라벨이 이미 `복구` 이므로 그것을 붙이면 같은 말을 두 번 한다.
            # **항목 이름은 살리고 작업 이름만 버린다**.
            ph = (sg.get("phase") or "").strip()
            if ph and ph.lower() != (sg.get("kind") or "").split(".")[0].lower():
                extra += "  · %s" % ph
            out.append(row(name, "running", extra))
            # **증가 이력 한 줄.** 지금 속도 하나로는 느려지는 중인지 회복 중인지 안 보인다
            # (사용자 지시 2026-10-16 — 바깥에서 돌리던 감시 로그를 화면 안으로 들였다).
            # 표본이 둘 미만이면 아무것도 붙지 않는다.
            # **진짜 분수는 이 줄이다.** 위의 `이미지 … ← 원본 … 압축` 은 압축된 산출물이라
            # 분수로 묶을 수 없었는데, 이 값은 **원본을 읽은 양**이라 분모와 단위가 같다
            # (사용자 지시 2026-10-16: 「읽음 9.8 / 16.3 GB (60%) 남은 시간 12분」).
            # 숫자가 없으면 아무것도 붙지 않는다 — 0%% 로 그리면 b23 미만 41대가 전부
            # 「진행 0%%」로 보인다(`read_note` 주석의 세 가지 이유).
            # **지금은 이 줄을 안 그린다**(2026-10-16). `control.sh` 도 같은 이유로 꺼져 있다.
            # b27 에서 분자가 다시 흐르지만 그 값이 **원본의 1.8배**이고(실측 8,448,596,798 /
            # 4,792,088,064 = 1.763), 같은 줄의 `← 원본 4.5 GB 압축` 과 나란히 놓이면
            # 「원본보다 많이 읽었다」가 화면에 그대로 보인다. 원인은 미상이다 — 벤더가
            # 자식을 fork 하지 않는 것이 확인됐으므로(client 실측: 그룹 멤버 1개) 파이프
            # 이중 계수가 아니고, **벤더가 원본을 1.8번 읽는다**.
            # 켜는 법: 아래 세 줄의 주석을 벗긴다. 분모·호출 자리는 그대로 살려 두었다.
            # rn = mc.read_note(sg.get("read", -1), sg.get("srcb"), read_seen, sg["cid"])
            # if rn:
            #     out.append("    └ %s" % rn)
            # **증가 이력(`30초마다 +159 +762 MB`) 줄은 뺐다**(사용자 지시 2026-10-16).
            # 「읽음」 줄이 같은 질문(움직이는가)에 더 짧게 답하므로 두 줄이 겹쳤다.
            # `mc.image_hist()` 는 남겨 둔다 — 되살리려면 이 자리에 세 줄이면 된다.
    return out


def header_lines(s, targets, now, provs=(), stages=(), stalls=None):
    started = dt(s["started"]) or dt(s["created"])
    end     = dt(s["ended"]) or now
    elapsed = human((end - started).total_seconds()) if started and end else "—"
    when    = "완료까지" if s["ended"] else "지금까지"
    def kv(label, value):
        return "  %s: %s" % (dpad(label, 14), value)

    lines = ["=" * 66, " 작업 정보 요약", "=" * 66,
             kv("마이그레이션", "#%s  (%s)" % (s["id"], s["request"])),
             kv("원본 VM", s["source"] or "—"),
             kv("요청자", s["by"] or "—"),
             kv("상태", "%s%s" % (s["status"] or "—",
                                  " / %s" % s["phase"] if s["phase"] else "")),
             kv("소요 시간", "%s (%s)" % (elapsed, when))]
    # 이 마이그레이션이 시작된 뒤에 만들어진 컨테이너가 있으면, 그 서비스의 로그는 앞부분이
    # 없다. **비어 있는 칸을 "일이 없었다" 로 읽지 않게** 한 줄로 알린다(위 log_window 참고).
    gaps = [(svc, c) for svc, c in LOG_WINDOW
            if started and dt(c) and dt(c) > started]
    if gaps:
        lines.append(kv("로그 주의", "%s — 그 뒤 로그만 남아 있다(컨테이너 재생성). "
                                    "아래 칸이 비어도 '일이 없었다'는 뜻이 아니다"
                        % " · ".join("[%s] %s" % (svc, c[11:]) for svc, c in gaps)))
    # **요약 행에 사유를 붙이지 않는다.** 요약은 *지금 상태*이고 사유는 *그 순간에 일어난
    # 사실*이라 아래 로그 쪽이다. 요약에 두면 "지금도 계속 그 상태인가" 로 읽히고, 사유
    # 문장이 100자를 넘어 **고정 폭 열을 무너뜨린다**(들여쓰기를 맞춘 것과 같은 화면이다).
    for t in targets:
        lines.append(kv("target%s" % t["seq"],
                        "%s%s  %s" % (t["status"] or "—",
                                      " / %s" % t["phase"] if t["phase"] else "",
                                      t["ip"] or "—")))
    lines.extend(stage_lines(provs, stages, now, stalls or {}, targets))
    lines.append("=" * 66)
    return lines


# ── 실제 실행 로그 ────────────────────────────────────────────────
# 상태 전이만 보면 "무엇이 일어났나" 는 알고 "왜" 는 모른다. rest-api·MQ 컨테이너의
# 로그에 그 이유가 있다(flavor 결정 근거, 발행 command_id, 보고 수신…). 이 마이그레이션에
# 해당하는 줄만 골라 아래에 섞어 준다.
#
# agent 로그는 여기에 없다 — client VM 안에 있고 이 스크립트가 닿지 못한다.




LOG_WINDOW = log_window()


# 계측 줄은 **사건이 아니라 측정**이라 기본으로 접는다 — 다만 뜻이 있을 때만 남긴다.
#
# 왜 — `fetch_logs` 의 패턴에 **원본 vm_id** 가 들어 있어서(그 줄이 "이 마이그레이션에 해당하는
# 줄" 을 넓게 잡아 준다) `vm=<원본>` 을 포함한 모든 api 로그가 끌려온다. rest-api 가 요청마다
# 찍는 `[report] 진행률 … 6ms` 가 생긴 뒤 **한 실행에 56줄**이 벤더 문장과 섞여 화면 절반을
# 먹었다(2026-10-06, migration 55 — *"저게 무엇을 의미하는지 알 수가 없음"*).
#
# **지우지 않고 가린다** — 그 계측이 답을 준 적이 있다(항목 수와 ms 가 무관하다는 것). 그래서
# **news 가 있는 줄만 통과**시킨다: 반영이 0이거나, 중복·건너뜀이 0이 아니거나, 1초 이상 걸린 줄.
# 정상 경로(반영=항목, 중복 0, 건너뜀 0, 한 자리 ms)만 사라진다.
#
# 비슷한 줄이 또 생기면 **여기에 한 쌍을 더한다** — (가릴 패턴, 그래도 남길 조건).




# 패턴은 두 종류다 — **강한 것은 그 줄이 이 작업의 것임을 증명하고, 약한 것은 증명하지 않는다.**
#
#   강: `migration <번호>` · 요청 id(`mig-…`) — 그 줄은 이 마이그레이션의 것이다.
#   약: **원본 `vm_id`** — 그 VM 을 쓰는 **모든** 마이그레이션 줄이 걸린다.
#
# 원본 하나로 여러 번 돌리는 것이 보통이라 약한 패턴에는 **남의 줄이 섞인다.** 2026-10-13 에
# 실측했다 — `migration 62`(07:17~07:27)를 보는데 `63`(07:51) · `64`(08:10) 의
# `38204ms` · `20452ms` · `12739ms` 줄 셋이 떴다. 셋 다 계측 줄이라 아래 `MUTED` 의 "1초 이상은
# 남긴다" 에 **정당하게** 걸려 통과한 것이다 — 가리는 장치의 잘못이 아니고 **귀속의 잘못**이다.
# 코드로 기전을 확인했고(DB 로 셋이 같은 원본 `vm-053c1fb13518` 임을 대조),
# 그 세 줄 자체는 재현하지 못했다 — api 컨테이너를 재생성해 그날 로그가 사라졌다.
#
# **그 줄에는 귀속할 키가 없다.** `api/src/report/routes.ts` 가 일부러 문맥을 싣지 않는다 —
# *"한 배치가 여러 명령에 걸칠 수 있고, 이 줄은 기록이 아니라 계측이다 — 어느 마이그레이션의
# 사건도 아니다."* 그래서 명령 id 로 교차검증할 방법이 **없다**. 할 수 있는 것은 둘뿐이다:
#
#   ① **시간창 밖이면 버린다.** 위 사례는 이것으로 걸러진다(08:10 은 07:27 종료 + 유예 밖).
#      동시에 돌는 두 마이그레이션은 **이것으로 못 가린다** — 그때 남는 것이 ②다.
#   ② 통과시킨 줄은 `~` 로 **표시한다.** "원본 vm_id 로만 걸렸고 이 작업의 사건이라고
#      증명되지 않았다" 는 뜻이다. **틀린 귀속보다 표시한 추측이 낫다** — 이 저장소에서
#      "조용히 틀린 값" 이 반복해서 비싼 쪽이었다.
#
# 다른 마이그레이션 번호나 다른 요청 id 가 **적혀 있는** 줄은 그쪽 것이므로 시간창을 보기
# 전에 버린다(강한 증거가 반대를 가리키는 경우).


# **`명령=1` 을 명령 번호로 집지 않는다 — 그것은 개수다.** 네 가지로 시험해
# 좁힌 모양을 그대로 쓴다: `id` 를 요구하므로 위 진행률 줄에서는 하나도 추출되지 않고,
# `command_id=126` · `command id 121` 에서는 번호가 나온다.







printed = set()
stalls = {}
last_seen_pct = {}
last_run = {}       # cid -> 직전 run_status (재시작 판별)
pct_high = {}       # cid -> 지금까지의 최고 퍼센트
img_seen = {}
nfs_seen = {}       # 대상 IP -> (바이트, 잰 시각). 복구가 읽는 속도를 낸다
img_hist = {}       # job -> [(시각, 바이트)]. 증가 이력 한 줄을 만드는 데 쓴다
read_seen = {}      # 명령 id -> [(바이트, 시각)]. 읽은 양의 속도·ETA 를 내는 창(2분)
log_lines = []       # 화면을 다시 잡을 때 되살릴 아래쪽 내용
log_since = None     # 컨테이너 로그를 이 시각 뒤로만 가져온다
rc = 0
FINAL = {"completed", "failed", "stopped", "canceled", "cancelled"}

IS_TTY = sys.stdout.isatty()
LIVE = IS_TTY and not APPEND and not ONCE


def esc(code):
    sys.stdout.write("\033[" + code)


def restore_terminal():
    """스크롤 영역을 반드시 되돌린다. 안 풀면 그 뒤 셸 출력이 아래 몇 줄에 갇힌다.
    `finally` 와 `atexit` 양쪽에 걸어 둔다 — 어느 경로로 빠져나가도 한 번은 돈다."""
    if not LIVE:
        return
    try:
        sys.stdout.write("\033[r")
        sys.stdout.flush()
    except Exception:
        pass


atexit.register(restore_terminal)

head_rows = 0


def paint_header(lines):
    esc("s")
    for i, line in enumerate(lines, start=1):
        esc("%d;1H" % i)
        esc("2K")
        sys.stdout.write(line)
    esc("u")
    sys.stdout.flush()


def setup_region(nrows):
    """위 nrows 줄을 고정하고 그 아래만 스크롤되게 한다."""
    rows = shutil.get_terminal_size((80, 24)).lines
    bottom = max(nrows + 2, rows)
    esc("2J")
    esc("%d;%dr" % (nrows + 1, bottom))
    esc("%d;1H" % (nrows + 1))
    sys.stdout.flush()


def _bye(signum, frame):
    raise KeyboardInterrupt


for _sig in (signal.SIGTERM, signal.SIGHUP):
    try:
        signal.signal(_sig, _bye)
    except (ValueError, OSError):
        pass

try:
    while True:
        summary, ev, err, targets, stages = collect()
        if err:
            print("[조회 오류] %s" % err, file=sys.stderr, flush=True)
            if summary is None:
                rc = 2
                break

        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)

        pending = []
        # 퍼센트가 **언제부터 그 값에 머물러 있는지** 센다. `dtProgressAt` 은 keepalive 로
        # 계속 새로워지므로 그것만으로는 멈춤을 알 수 없다(2026-09-30 실측).
        #
        # 그리고 **퍼센트가 내려가는 것도 본다.** 2026-09-30 에 백업 퍼센트가 `89 → 92 → 93`
        # 사이에서 한 번 내려갔는데(벤더가 `percent: 0` 인 텍스트 줄을 섞어 보낸 것)
        # **이 화면을 보고 있던 사람이 아무도 읽지 못했다** — 로그 전문을 열어서야 찾았다.
        # 그래서 눈에 의존하지 않고 검사로 박는다. b8 이 원인을 고쳤으므로 **이 줄이 나오면
        # 그것이 회귀의 신호**다.
        #
        # **다만 이 검사는 "하강이 없다" 를 보증하지 않는다.** DB 에 남은 마지막 값을 1초마다
        # 보는 방식이라, 낮은 값이 온 뒤 같은 1초 안에 다음 보고가 덮으면 놓친다. 실측으로
        # `migration 46` 에서 경고가 나오지 않았는데 그것은 하강이 없었다는 뜻이 아니라 그
        # 값이 폴링 사이에 남지 않았다는 뜻이다. **"보이면 회귀" 로만 읽어라** — 확실한 근거는
        # agent 쪽 `stdout.log` 의 `percent: 0` 유무다.
        #
        # 재시작은 빼야 한다 — 명령이 다시 시작되면 낮은 값부터 올라오는 것이 정당하다.
        # `run_status` 가 종료 상태에서 `start` 로 되돌아간 것을 재시작으로 본다.
        for sg in stages:
            cid, run = sg["cid"], sg["run"]
            prev_run = last_run.get(cid)
            restarted = prev_run is not None and prev_run != run and run in ("start", "running")
            last_run[cid] = run
            if restarted:
                pct_high.pop(cid, None)          # 기준을 새로 잡는다. 경고하지 않는다.
            if sg["pct"] < 0:
                continue
            high = pct_high.get(cid)
            if high is not None and sg["pct"] < high:
                k = ("drop", cid, high, sg["pct"], sg["progress"])
                if k not in printed:
                    printed.add(k)
                    pending.append((sg["progress"] or now.strftime("%Y-%m-%d %H:%M:%S"),
                                    "⚠ %s 진행률이 %d%% → %d%% 로 내려갔습니다 "
                                    "(재시작이 아닙니다 — 회귀일 수 있습니다)"
                                    % (sg["name"], high, sg["pct"])))
            pct_high[cid] = max(high or 0, sg["pct"])
            if last_seen_pct.get(cid) != sg["pct"]:
                last_seen_pct[cid] = sg["pct"]
                stalls[cid] = now

        provs = []
        prows, _e = q(BIZ, f"""
            SELECT nSeq, IFNULL(sStatus,''), IFNULL(nExitCode,-1), IFNULL(sStartedAt,''),
                   IFNULL(sFinishedAt,''), IFNULL(sAccessIP,'')
              FROM vm_prov_run WHERE sRequestID='{summary["request"]}' AND sOp='create'
             ORDER BY nSeq;""")
        for pr in (prows or []):
            st, en = ts(pr[3]), ts(pr[4])
            provs.append(dict(seq=pr[0], status=pr[1], exit=int(pr[2]), started=st,
                              ended=en, ip=pr[5], took=span(st, en)))

        hl = header_lines(summary, targets, now, provs, stages, stalls)

        # 아래쪽에 넣을 것 = 상태 전이 사건 + 실제 실행 로그
        for when, _rk, key, text in ev:
            if key not in printed:
                printed.add(key)
                pending.append((when, "  %s" % text))
        # 프로그램이 뱉은 줄을 로그 영역에 찍는다.
        #
        # **두 자리에서 읽는다.** `migration_progress_log`(0012·0013)가 있으면 그것을 쓴다 —
        # 보고마다 한 행이라 같은 문장이 다시 와도 시각이 달라 순서가 보인다. 그 표가 비어
        # 있으면(rest-api 가 아직 INSERT 를 넣지 않았으면) `migration_command` 의 마지막 한
        # 줄로 떨어진다 — 값이 바뀔 때만 한 줄 쌓는 방식이다.
        #
        # **빠질 수 있는 원인은 하나다** — 진행률 경로가 outbox 를 쓰지 않아 네트워크가 끊긴
        # 배치가 재시도 없이 사라진다(계약 §5.2). agent 가 원문을 그대로 싣고 모든 줄을
        # 배치로 보내게 되면 덮어쓰기로 인한 유실은 없다(0014). **그래도 "빠진 줄 = 결함" 은
        # 아니다** — 빠짐 없는 기록은 `work/<command_id>/stdout.log` 전문이고 그 업로드
        # 경로는 미구현이다.
        #
        # `sEvent` 가 비어 있으면 **agent 가 아직 원문을 싣지 않는 것**이다(0014 주석). 그때도
        # `sMessage` 는 오므로 화면은 그대로 돈다 — 라벨만 덜 붙는다.
        hist, _e = q(BIZ, f"""
            SELECT nCommandID, dtAt, IFNULL(sPhase,''), IFNULL(nPercent,-1), IFNULL(sMessage,''),
                   IFNULL(sEvent,''), IFNULL(sJobName,'')
              FROM migration_progress_log
             WHERE nMigrationID={MIG} AND sMessage IS NOT NULL AND sMessage <> ''
             ORDER BY dtAt, nID;""")
        if hist:
            # **`nID` 로 맞추면 안 된다 — 다른 단계 이름이 붙는다.** 이력 표가 드는 값은
            # MQ 의 `vm_command.nID`(= `migration_command.nCommandID`)이고 두 번호는 나란히
            # 흐르기만 한다(실측 49: nID 72·73·74·75 ↔ nCommandID 74·75·76·77). 그래서
            # `nID` 로 맞추면 **`recoveryready` 의 줄이 `recovery` 로 찍히는 식으로** 조용히
            # 어긋난다. 접은 「복구 준비」는 명령 두 개를 들고 있어 둘 다 같은 이름으로 맞춘다.
            名 = {m: sg["name"] for sg in stages for m in sg.get("mqids", [])}
            for row in hist:
                cid, at, ph, pct, msg = int(row[0]), ts(row[1]), row[2], int(row[3]), row[4]
                ev = row[5] if len(row) > 5 else ""
                job = row[6] if len(row) > 6 else ""
                # 같은 문장이 다른 시각에 다시 올 수 있다(벤더가 반복해서 낸다). 그래서
                # 시각까지 키에 넣어 **반복을 지우지 않는다** — 두 번 일어난 일은 두 번 보여야
                # 한다. 같은 시각 같은 문장만 중복으로 본다.
                k = ("hist", cid, at, ev, msg)
                if k in printed:
                    continue
                printed.add(k)
                label = 名.get(cid, "명령 %d" % cid)
                # 라벨에 붙이는 순서: 단계 → 항목(phase) → event. event 는 `log` 가 대부분이라
                # 그것은 생략하고 **`summary`·`monit` 처럼 뜻이 다른 것만** 보여 준다.
                tag = label
                if ph:
                    tag += " · %s" % ph
                if ev and ev != "log":
                    tag += " · %s" % ev
                pending.append((at or now.strftime("%Y-%m-%d %H:%M:%S"), "· %s: %s" % (tag, msg)))
        else:
            # 이력 표가 비어 있다 — 마지막 한 줄로 떨어진다.
            for sg in stages:
                msg = sg.get("message") or ""
                if not msg:
                    continue
                k = ("msg", sg["cid"], msg)
                if k not in printed:
                    printed.add(k)
                    pending.append((sg["progress"] or now.strftime("%Y-%m-%d %H:%M:%S"),
                                    "· %s: %s" % (sg["name"], msg)))

        try:
            for when, body, svc in fetch_logs(summary, log_since):
                k = ("log", svc, when, body)
                if k not in printed:
                    printed.add(k)
                    pending.append((when, "· [%s] %s" % (svc, body)))
        except Exception as exc:                      # 로그 수집 실패로 감시를 멈추지 않는다
            k = ("logerr", str(exc))
            if k not in printed:
                printed.add(k)
                pending.append((now.strftime("%Y-%m-%d %H:%M:%S"),
                                "· [경고] 컨테이너 로그를 읽지 못했습니다: %s" % exc))
        log_since = (now - datetime.timedelta(seconds=30)).strftime("%Y-%m-%dT%H:%M:%S")

        if LIVE:
            if len(hl) != head_rows:
                # 고정 영역의 크기가 바뀌었다(단계가 늘었다). 다시 잡으면 화면이 지워지므로
                # **이미 찍은 것을 되살린다** — 안 하면 보고 있던 기록이 사라진다.
                head_rows = len(hl)
                setup_region(head_rows)
                for line in log_lines:
                    sys.stdout.write(line)
            paint_header(hl)
        elif not log_lines and not pending:
            for line in hl:
                print(line, flush=True)
        elif not log_lines:
            for line in hl:
                print(line, flush=True)

        for when, text in sorted(pending, key=lambda x: x[0]):
            line = "[%s] %s\n" % (when, text)
            log_lines.append(line)
            sys.stdout.write(line)
        if pending:
            sys.stdout.flush()

        if ONCE:
            break
        time.sleep(INTERVAL)
except KeyboardInterrupt:
    rc = 0
finally:
    restore_terminal()
    if LIVE:
        sys.stdout.write("\n")
        sys.stdout.flush()
    if not ONCE:
        print("중단하셨습니다. 마이그레이션은 이 스크립트와 무관하게 계속 진행됩니다.", flush=True)

sys.exit(rc)
PY
