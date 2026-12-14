#!/usr/bin/env python3
"""API 만으로 마이그레이션을 따라간다.

**왜 따로 있나.** `scripts/migrate_watch.sh` 는 화면이 더 좋지만 `env/root.env` 의 DB
자격증명과 `docker compose exec db` 를 요구한다 — 즉 **관리 VM 안에서만** 돈다. 그런데
`migrate_full.sh` 와 `collect_logs.sh` 는 API 하나만 쓰므로 토큰만 있으면 어디서든 돈다.
감시만 다른 전송을 요구하면 **스크립트 전체가 관리 VM 에 묶인다.**

그리고 소스가 갈리는 문제가 하나 더 있다. `migrate_watch.sh` 의 아래쪽 로그 칸은
**컨테이너 로그**를 섞는데 그것은 컨테이너를 다시 만들면 사라진다(실측 2026-10-06:
api 재생성 뒤 migration 55 의 줄이 전부 없어졌다). 이쪽은 **DB 에 남은 것만** 보여 준다 —
`collect_logs.sh` 가 파일로 떠 두는 것과 같은 소스다. 화면에서 본 것이 기록에도 있다.

빠지는 것: 컨테이너 로그, 프로비저닝 중간 상태의 일부. 그런 것까지 보려면
`migrate_watch.sh` 를 쓴다. 이쪽은 **의존이 적은 쪽**을 고른 것이다.
"""
import datetime
import json
import os
import subprocess
import sys
import time

API = os.environ.get("API", "").rstrip("/")
TOKEN = os.environ.get("TOKEN", "")
MIG = sys.argv[1] if len(sys.argv) > 1 else ""
INTERVAL = int(os.environ.get("WATCH_INTERVAL", "3"))
# 종료 상태를 본 뒤에도 이만큼 더 본다. **바로 끊으면 꼬리가 잘린다** — 상태가 찍힌
# 뒤에도 마지막 줄들이 조금 더 흘러든다(보고 간격 1초 + 받는 쪽 일괄 처리).
GRACE = int(os.environ.get("WATCH_GRACE", "25"))
# 0 이면 끝나도 멈추지 않는다 (`migrate_full.sh --no-exit`).
AUTOEXIT = os.environ.get("WATCH_AUTOEXIT", "1") != "0"

if not API or not TOKEN or not MIG:
    sys.exit("API · TOKEN 환경변수와 마이그레이션 번호가 필요합니다")

KIND = {
    "backup.start": "백업",
    "recovery.start": "복구",
    "recoveryready.start": "복구 준비",
    "setupbootdisk.start": "복구 준비",
}
DONE = {"complete", "completed", "done"}
FAIL = {"fail", "failed", "error"}
FINAL = {"completed", "failed", "stopped", "canceled", "cancelled"}


def get(path):
    out = subprocess.run(
        ["curl", "-fsS", "-H", "Authorization: Bearer " + TOKEN, API + path],
        capture_output=True, text=True)
    if out.returncode != 0:
        return None
    try:
        return json.loads(out.stdout)
    except Exception:
        return None


def width(text):
    """한글은 터미널에서 폭 2 다. 문자 수로 채우면 열이 어긋난다."""
    import unicodedata
    return sum(2 if unicodedata.east_asian_width(c) in ("W", "F") else 1 for c in text)


def pad(text, n):
    gap = n - width(text)
    return text + " " * gap if gap > 0 else text


def bar(pct, w=22):
    pct = max(0, min(100, int(pct or 0)))
    return "[" + "#" * (pct * w // 100) + "." * (w - pct * w // 100) + "]"


def stamp(v):
    return str(v)[:19].replace("T", " ") if v else None


def summary(m):
    out = ["=" * 66, " 작업 정보 요약  (API 전용 — 컨테이너 로그는 안 보입니다)", "=" * 66]
    out.append("  %s: #%s  (%s)" % (pad("마이그레이션", 14), m.get("id"), m.get("request_id")))
    out.append("  %s: %s" % (pad("원본 VM", 14), m.get("source_vm_id") or "—"))
    out.append("  %s: %s%s" % (pad("상태", 14), m.get("status") or "—",
                               " / %s" % m.get("phase") if m.get("phase") else ""))
    for t in m.get("targets") or []:
        out.append("  %s: %s%s" % (pad("target%s" % t.get("seq"), 14), t.get("status") or "—",
                                   " / %s" % t.get("phase") if t.get("phase") else ""))
        if t.get("error"):
            out.append("  %s: %s" % (pad("", 14), t["error"]))
    out.append("-" * 66)

    # 준비 2단계는 한 줄로 묶는다 — 사용자에게는 "복구 준비가 도는가" 만 의미가 있다.
    seen = []
    for c in m.get("commands") or []:
        name = KIND.get(c.get("kind"), c.get("kind"))
        run = (c.get("run_status") or "").lower()
        pct = c.get("percent")
        if seen and seen[-1][0] == name:
            prev = seen[-1]
            # 같은 이름이 이어지면 더 진행된 쪽으로 합친다.
            seen[-1] = (name, run if prev[1] in DONE or run not in DONE else prev[1], pct, c)
            continue
        seen.append((name, run, pct, c))
    for name, run, pct, c in seen:
        if run in DONE:
            state, extra = "완료", ""
        elif run in FAIL:
            state, extra = "실패", (c.get("error") or "")[:40]
        elif run == "interrupted":
            state, extra = "중단", ""
        elif not run:
            state, extra = "대기", ""
        else:
            state = "진행중"
            extra = "%s %3s%%" % (bar(pct), pct if pct is not None else "—")
            msg = (c.get("progress_message") or "").strip()
            if msg:
                extra += "  %s" % msg[:38]
        out.append("  %s%s%s" % (pad(name, 16), pad(state, 8), extra))
    out.append("=" * 66)
    return out


printed = set()
since = 0
deadline = None
name_of = {}

try:
    while True:
        m = get("/migrations/" + MIG)
        if m is None:
            print("[조회 실패] 잠시 뒤 다시 시도합니다", flush=True)
            time.sleep(INTERVAL)
            continue
        m = m.get("migration", m)
        name_of = {c.get("command_id"): KIND.get(c.get("kind"), c.get("kind"))
                   for c in (m.get("commands") or [])}

        for line in summary(m):
            print(line, flush=True)

        # 새로 들어온 벤더 줄만. `next_since` 를 그대로 되넘기는 것이 이 API 의 규약이다.
        doc = get("/migrations/%s/progress-log?since=%d&limit=400" % (MIG, since)) or {}
        rows = doc.get("items") or []
        if rows:
            since = doc.get("next_since") or since
        for r in rows:
            raw = {}
            if r.get("raw"):
                try:
                    raw = json.loads(r["raw"])
                except Exception:
                    raw = {}
            # **문장은 원문에서 뽑는다.** 저장된 message 는 보정을 거친 사본일 수 있다.
            msg = (raw.get("message") if raw else r.get("message")) or ""
            if not msg.strip():
                continue          # 벤더가 그 줄에서 아무 말도 안 했다 — 퍼센트만 담은 줄
            key = (r.get("id"),)
            if key in printed:
                continue
            printed.add(key)
            tag = name_of.get(r.get("command_id"), "명령 %s" % r.get("command_id"))
            item = (raw.get("backup_name") or r.get("phase") or "").strip()
            if item:
                tag += " · " + item
            ev = raw.get("event") or r.get("event") or ""
            if r.get("stream") == "stderr" or ev == "stderr":
                tag += " · stderr"
            elif ev and ev != "log":
                tag += " · " + ev
            print("[%s] · %s: %s" % (stamp(r.get("at")) or "", tag, msg), flush=True)

        if (m.get("status") or "").lower() in FINAL and AUTOEXIT:
            if deadline is None:
                print("=== 종료: %s — 늦게 오는 줄을 %d초 더 받습니다 ===" %
                      (m.get("status"), GRACE), flush=True)
                deadline = time.time() + GRACE
            elif time.time() >= deadline:
                print("=== 감시를 끊습니다. 마이그레이션은 끝났습니다 (%s) ===" %
                      m.get("status"), flush=True)
                break
        time.sleep(INTERVAL)
except KeyboardInterrupt:
    print("\n중단하셨습니다. 마이그레이션은 계속 진행됩니다.", flush=True)
