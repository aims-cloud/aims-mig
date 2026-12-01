"""`control.sh` 상세 화면의 로그 칸이 쓰는 **기록 층** 조회 — `migration_log_file`.

**왜 이쪽으로 옮기나 (2026-10-14 사용자 지시)**

화면이 지금까지 쓰던 셋 중 하나가 `docker compose logs api·mq` 였다. 그 출처에는 두 가지
약점이 있다.

  ① **귀속이 추정이다.** 같은 원본 VM 으로 여러 번 돌리면 남의 실행 줄이 섞여, 화면이
     `~`(증명되지 않음) 표시를 붙여 가며 걸러야 했다(`migrate_common.weak_claim`).
  ② **컨테이너를 다시 만들면 사라진다.** 실측 2026-10-13 01:36 재생성으로 전날 로그가
     통째로 없어졌다. 그때 화면은 「그때 아무 일도 없었다」와 구분되지 않는다.

`migration_log_file` 은 그 둘이 없다. 행마다 `nMigrationID`·`nCommandID` 가 박혀 있어
**귀속이 사실**이고, DB 라서 **영구 보관**이다(`REPORT_PROGRESS_LOG_RETENTION_DAYS=0`,
`api/src/report/logfile.ts` 머리말). 게다가 `bComplete`·바이트·
sha256 이 붙은 **완전본**이라, 진행률 표본(명령당 512줄 상한, 5초 표본, 유실 허용)이 앞부분을
잃는 그 문제도 없다.

**실측 2026-10-14**: 179행 전부 `bComplete=1` — `api` 65 · `agent stdout` 39 · `agent stderr`
39 · `tofu` init 14/apply 12/output 10. migration 69 는 18개 74 KB. 최대 파일 47 KB, 평균 4 KB.

**전환 순서는 이미 정해져 있었다**:
**① 쓰는 쪽이 먼저 ② 컨테이너 로그 폴백은 유지 ③ 그 표에 그 마이그레이션 행이 있을 때만
전환.** ③의 근거는 실제 사고다 — rest-api 가 「표를 비어 있지 않게」 하려고 빈 행을 쌓았다가
**화면이 더 정확한 폴백을 꺼 버렸다.** 그래서 이 모듈은 **행이 있을 때만** 값을 내고, 없으면
빈 손으로 돌아간다(화면이 폴백으로 돈다).

**내용을 `HEX()` 로 받는다. 그대로 받으면 행이 깨진다.**
`tContent` 는 blob 이고 안에 실제 줄바꿈이 있다. `mariadb -N -B` 가 그것을 늘 escape 해
주지는 않아서, 그대로 읽으면 **한 파일이 여러 행으로 쪼개지고 칸 수가 맞지 않는다**
(2026-10-14 실측: 4행을 기대했는데 `not enough values to unpack`). `HEX()` 는 줄바꿈·탭이
없는 순수 16진 문자열이라 그 경로가 아예 없다 — 전송량이 2배지만 최대 47 KB 다.
**바이트 수가 `nStoredBytes` 와 맞는지 되재고 쓴다.**
"""

import json
import re

import migrate_common as mc

LIMIT = 500                  # 한 마이그레이션의 파일 수 상한. 실측 최대 18개다.
MAX_BYTES = 512 * 1024       # 파일 하나에서 읽을 최대 바이트. 넘으면 **자르고 자랐다고 적는다.**

_META = """
    SELECT nID, IFNULL(nCommandID,0), IFNULL(sSource,''), IFNULL(sKind,''), IFNULL(sName,''),
           IFNULL(nOriginalBytes,0), IFNULL(nStoredBytes,0), IFNULL(bComplete,0),
           IFNULL(dtAt,''), IFNULL(dtReceivedAt,'')
      FROM migration_log_file
     WHERE nMigrationID = %d
     ORDER BY dtAt, nID
     LIMIT %d;
"""

# 내용은 **따로, 캐시에 없는 것만** 받는다. 완전본은 다시 바뀌지 않으므로 한 번 읽으면 끝이다.
_BODY = """
    SELECT nID, HEX(SUBSTRING(tContent, 1, %d))
      FROM migration_log_file
     WHERE nID IN (%s);
"""

# 파일 하나당 (줄들, 가린 수, 잘렸나). **id 로 캐시한다** — 내용이 불변이라 안전하다.
_CACHE = {}

# ── 줄머리 시각 세 꼴 ───────────────────────────────────────────────
# 셋 다 실측으로 확인한 꼴이다(2026-10-14):
#   api        `2026-10-14 04:19:45.646 INFO  [migration 69] backup 명령 발행 …`
#   벤더 괄호  `[2026.10.14 04:23:48][Z000]Starting ZConverter Linux agent process`
#   벤더 JSON  `{"time":"2026-10-14 04:19:46","type":"info", … ,"message":"…"}`
# 못 알아보는 줄은 **파일의 `dtAt` 을 쓴다** — 시각을 지어내지 않는다.
_API_AT = re.compile(r"^(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})(?:\.\d+)?\s+(.*)$")
_BRK_AT = re.compile(r"^\[(\d{4})\.(\d{2})\.(\d{2})\s+(\d{2}:\d{2}:\d{2})\](?:\[[^\]]*\])?\s*(.*)$")


def _parse(raw, at):
    """한 줄 → `(시각, 글)`. 가려야 할 줄이면 `None`.

    **가리는 것은 하나다 — `message` 가 없는 벤더 JSON 줄**(`event=monit` 의 진행률
    감시가 그것이다). 한 파일에 수십~수백 줄이 들어오고 사람이 읽을 글이 없다.
    **지우지 않고 가린다**(이 저장소의 `muted` 와 같은 판단) — 몇 줄을 가렸는지 센다.
    """
    line = raw.rstrip("\r")
    if not line.strip():
        return None
    s = line.lstrip()
    if s.startswith("{") and s.endswith("}"):
        try:
            d = json.loads(s)
        except ValueError:
            return (at, line)                       # JSON 처럼 보였지만 아니다 — 원문을 둔다
        msg = (d.get("message") or "").strip()
        when = (d.get("time") or at or "")[:19].replace("T", " ")
        if not msg:
            return None                             # 진행률 감시 줄
        # **`str()` 로 감싼다** — `process_type` 이 숫자로 오는 줄이 있다(실측 2026-10-14:
        # `TypeError: expected str instance, int found`). 벤더 JSON 의 값 타입을 가정하지 않는다.
        bits = [str(x) for x in (d.get("operation"), d.get("process_type")) if x]
        ev = d.get("event")
        if ev and ev != "log":
            bits.append(str(ev))
        head = " · ".join(bits)
        return (when, ("%s: %s" % (head, msg)) if head else msg)
    m = _BRK_AT.match(line)
    if m:
        y, mo, da, hms, rest = m.groups()
        return ("%s-%s-%s %s" % (y, mo, da, hms), rest)
    m = _API_AT.match(line)
    if m:
        return (m.group(1).replace("T", " "), m.group(2))
    return (at, line)


def _load(biz_db, meta):
    """캐시에 없는 파일들의 내용을 **한 질의로** 받아 줄로 쪼갠다."""
    want = [m for m in meta if m["id"] not in _CACHE]
    if not want:
        return None
    ids = ",".join(str(m["id"]) for m in want)
    rows, err = mc.q(biz_db, _BODY % (MAX_BYTES, ids))
    if err:
        return err
    got = {}
    for r in rows or []:
        if len(r) < 2:
            continue
        try:
            blob = bytes.fromhex(r[1] or "")
        except ValueError:
            blob = b""
        got[int(r[0])] = blob
    for m in want:
        blob = got.get(m["id"], b"")
        # **받은 양을 적힌 양과 맞춰 본다.** 다르면 자른 것이거나 깨진 것이고, 둘 다
        # 화면이 알아야 한다 — 「조용히 짧아지는 것」이 오늘 한 번 물린 그 모양이다.
        short = (len(blob) < min(m["stored"], MAX_BYTES))
        cut = (m["stored"] > MAX_BYTES)
        text = blob.decode("utf-8", "replace")
        lines, hidden = [], 0
        for raw in text.splitlines():
            one = _parse(raw, m["at"])
            if one is None:
                hidden += 1
            else:
                lines.append(one)
        _CACHE[m["id"]] = dict(lines=lines, hidden=hidden, cut=cut, short=short,
                               got=len(blob))
    return None


def tag(m, seq=None):
    """줄 앞에 붙일 출처. `agent stdout` · `api` · `tofu-apply` 꼴.

    **대상이 여럿이면 `t2` 를 앞에 붙인다**(2026-10-14 사용자 지시). 대상 3개 작업은
    세 대상의 줄이 한 화면에 섞여 들어오는데, 전에는 꼬리표가 **명령 번호뿐**이라
    어느 대상인지 읽을 수 없었다(실측: migration 70 이 1,847줄 · 대상 3개).
    """
    src, kind = m["source"], m["kind"]
    base = "%s %s" % (src, kind) if (src and kind and kind != src) else (kind or src or "?")
    return ("t%s · %s" % (seq, base)) if seq else base


def fetch(biz_db, mig, cmd_target=None):
    """`(줄들, 셈, 오류)`. 줄 하나는 `(시각, 글, 종류)` 로 화면의 다른 출처와 같은 꼴이다.

    `cmd_target` 은 **MQ 명령 번호 → 대상 순번** 표다(`{147: 2, …}`). 주면 꼬리표에
    `t2` 가 붙고 **종류도 `기록 t2` 로 갈린다** — 화면이 대상별로 걸러 볼 수 있게 된다.

    **그 표를 이 모듈이 직접 만들지 않는 이유**는 호출부가 이미 명령을 읽어 두기
    때문이다(`collect()`). 같은 질의를 두 번 하지 않는다. 그리고 **`nID` 가 아니라
    `nCommandID` 로 맞춰야 한다** — 이 표가 드는 번호가 그쪽이다(실측 2026-10-14:
    migration 70 의 기록 표 번호 141~150 = `migration_command.nCommandID`. `nID` 는
    139~148 로 2 만큼 어긋난다. 그 함정은 `build_program_lines` 주석에도 적혀 있다).

    **행이 없으면 빈 손으로 돌아간다** — 화면이 폴백(컨테이너 로그)으로 돌아야 한다
    (머리말 ③). `셈` 의 `files` 가 0 이면 그 뜻이다.
    """
    rows, err = mc.q(biz_db, _META % (int(mig), LIMIT))
    if err:
        return None, None, err
    meta = []
    for r in rows or []:
        if len(r) < 10:
            continue
        meta.append(dict(id=int(r[0]), cmd=int(r[1] or 0), source=r[2], kind=r[3], name=r[4],
                         orig=int(r[5] or 0), stored=int(r[6] or 0),
                         complete=(str(r[7]) == "1"), at=mc.ts(r[8]), got_at=mc.ts(r[9])))
    stats = dict(files=len(meta), complete=sum(1 for m in meta if m["complete"]),
                 bytes=sum(m["stored"] for m in meta), shown=0, hidden=0, cut=0, short=0,
                 targets=0)
    if not meta:
        return [], stats, None
    err = _load(biz_db, meta)
    if err:
        return None, stats, err
    out = []
    cmd_target = cmd_target or {}
    for m in meta:
        c = _CACHE.get(m["id"]) or dict(lines=[], hidden=0, cut=False, short=False)
        seq = cmd_target.get(m["cmd"]) if m["cmd"] else None
        head = tag(m, seq)
        if m["cmd"]:
            head += " #%d" % m["cmd"]
        # **종류를 대상별로 갈라 둔다** — 화면의 필터가 이 값으로 고른다. 대상이 없는
        # 줄(백업·tofu·마이그레이션 수준의 api 보고)은 그냥 `기록` 이다.
        kind = ("%s t%s" % (KIND, seq)) if seq else KIND
        for when, text in c["lines"]:
            out.append((when, "[%s] %s" % (head, text), kind))
        stats["hidden"] += c["hidden"]
        stats["cut"] += 1 if c["cut"] else 0
        stats["short"] += 1 if c["short"] else 0
    stats["shown"] = len(out)
    stats["targets"] = len(set(v for v in (cmd_target or {}).values() if v))
    return out, stats, None


# 화면의 종류표에 들어가는 이름. `control.sh` 가 이 값으로 필터를 만든다.
KIND = "기록"


def note(stats):
    """로그 칸 머리에 적을 한 줄. **무엇을 보고 있는지 화면이 말한다.**

    `None` 이면 적을 것이 없다(행이 없어 폴백으로 도는 경우 — 그 문구는 화면이 적는다).
    """
    if not stats or not stats.get("files"):
        return None
    done = "전부 완전" if stats["complete"] == stats["files"] else \
           "완전 %d/%d" % (stats["complete"], stats["files"])
    bits = ["기록 표 %d개(%s)" % (stats["files"], done),
            "%.1f KB" % (stats["bytes"] / 1024.0),
            "%d줄" % stats["shown"]]
    if stats["hidden"]:
        bits.append("진행률 감시 %d줄 가림" % stats["hidden"])
    if stats["cut"]:
        bits.append("%d개는 %dKB 에서 잘림" % (stats["cut"], MAX_BYTES // 1024))
    if stats["short"]:
        bits.append("%d개는 적힌 바이트보다 적게 받음" % stats["short"])
    return " · ".join(bits)
