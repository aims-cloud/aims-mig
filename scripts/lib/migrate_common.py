# -*- coding: utf-8 -*-
"""`migrate_watch.sh` 와 `control.sh` 가 함께 쓰는 것들.

**왜 빼냈나 — 같은 결함을 두 번 고쳤기 때문이다.**

2026-10-12 에 「컨테이너 로그에 같은 원본 VM 을 쓰는 **남의 마이그레이션** 줄이 섞인다」를
두 파일이 **각자** 고쳤다(당시 `migrate_tui.sh` 와 `migrate_watch.sh`).
둘 다 맞게 고쳤지만 **고친 내용이 달랐다** — 한쪽은 남의 명령 번호를 보고, 다른 쪽은 남의
마이그레이션 번호·요청 id 까지 봤다. 그래서 **다음에 한쪽만 고치면 갈라진다.** 재 보니
주석·빈 줄을 뺀 내용 줄 기준으로 **185줄이 겹쳐 있었다**(`migrate_watch.sh` 로직의 37%).

여기 있는 것은 **둘이 같은 답을 내야 하는 것들만**이다. 화면 그리기·사건 조립·메인 루프는
각 파일에 둔다 — 용도가 달라 같을 이유가 없다(하나는 줄을 덧붙이고 하나는 화면을 그린다).

**쓰는 쪽은 `init()` 을 먼저 불러야 한다.** 그러지 않으면 `q()` 가 RuntimeError 로 죽는다 —
조용히 빈 결과를 돌려주면 「0행」과 「설정이 안 됐다」가 구분되지 않는다.

진짜 갈라져야 하는 차이 둘은 **매개변수로 뺐다**:

  `q(..., nl=…)`   값 안의 줄바꿈을 무엇으로 되돌릴지. `migrate_watch.sh` 는 실제 줄바꿈
                   (`"\\n"`)이고 `control.sh` 는 **공백**이다 — curses 화면에서 줄바꿈
                   한 글자가 칸을 깨뜨린다.
  `bar(pct, width)` 막대 길이. 한쪽은 22, 다른 쪽은 16(단계 칸이 좁다).
"""

import datetime
import glob
import json
import os
import re
import subprocess
import unicodedata

# ── 설정 ────────────────────────────────────────────────────────────
_ROOT = None
_USER = None
_PWD = None


def init(root, user, pwd):
    """DB 호출에 쓸 것을 받아 둔다. 값은 찍지 않는다."""
    global _ROOT, _USER, _PWD
    _ROOT, _USER, _PWD = root, user, pwd


def _compose():
    if _ROOT is None:
        raise RuntimeError("migrate_common.init(root, user, pwd) 을 먼저 불러야 합니다")
    return ["docker", "compose", "-f", os.path.join(_ROOT, "compose.yaml")]


def compose():
    """`docker compose` 호출 앞머리. **`control_services.py` 가 쓴다.**

    공개해 두는 이유는 하나다 — **compose 파일 경로를 두 곳에 두지 않는다.** 그 경로가
    갈라지면 한쪽은 다른 프로젝트의 컨테이너를 보고도 오류를 내지 않는다(조용히 틀린다).
    """
    return _compose()


def _creds():
    """DB 자격증명을 꺼낸다. **셋 다 있어야 한다** — 하나라도 비면 여기서 멈춘다.

    `_compose()` 만 검사하면 `-u` 뒤에 `None` 이 붙어 mariadb 가 엉뚱한 오류를 내고, 그것이
    「칼럼이 없다」류와 섞여 읽힌다. 설정이 안 된 것과 질의가 틀린 것은 다른 사건이다.
    """
    if _ROOT is None or _USER is None or _PWD is None:
        raise RuntimeError("migrate_common.init(root, user, pwd) 을 먼저 불러야 합니다")
    return _USER, _PWD


# ── DB ──────────────────────────────────────────────────────────────
def q(db, sql, nl="\n"):
    """mariadb 호출. `(rows, err)` 를 돌려준다.

    **stderr 를 버리지 않는다** — mariadb 는 오류를 거기에 내고 stdout 을 비운다. 버리면
    「칼럼이 없다」가 「0행」으로 읽혀 **조용히 틀린 답**이 된다(2026-09-29 에 다섯 번 헤맸다).
    """
    user, pwd = _creds()
    try:
        out = subprocess.run(
            _compose() + ["exec", "-T", "db", "mariadb", "-N", "-B",
                          "-u" + user, "-p" + pwd, db, "-e", sql],
            capture_output=True, text=True, timeout=30)
    except Exception as exc:
        return None, str(exc)
    if out.returncode != 0:
        return None, (out.stderr or out.stdout).strip()
    rows = []
    for line in out.stdout.splitlines():
        if not line.strip():
            continue
        # **`-B` 는 값 안의 탭·줄바꿈을 `\t`·`\n` **글자**로 내보낸다**(탭이 칸 구분자라서다).
        # 그래서 칸으로 쪼갠 **뒤에** 되돌린다 — 먼저 되돌리면 칸 구분이 깨진다. 되돌리지
        # 않으면 벤더 줄이 `[Backup-root]System Name\t: source` 로 찍힌다(2026-10-06 실측).
        rows.append([c.replace("\\t", "\t").replace("\\n", nl).replace("\\\\", "\\")
                     for c in line.split("\t")])
    return rows, None


# ── 시각 ────────────────────────────────────────────────────────────
def ts(v):
    """DB 의 datetime 문자열을 그대로 쓴다. NULL 은 **사건이 아직 없다**는 뜻이다."""
    if not v or v in ("NULL", "None"):
        return None
    return v.split(".")[0]              # 밀리초는 버린다 — 눈으로 읽는 값이다


def dt(v):
    if not v:
        return None
    try:
        return datetime.datetime.strptime(v, "%Y-%m-%d %H:%M:%S")
    except (ValueError, TypeError):
        return None


def utcnow():
    return datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)


def human(sec):
    sec = int(sec)
    if sec < 0:
        return "—"
    if sec < 60:
        return "%d초" % sec
    if sec < 3600:
        return "%d분 %d초" % (sec // 60, sec % 60)
    return "%d시간 %d분 %d초" % (sec // 3600, (sec % 3600) // 60, sec % 60)


def span(a, b):
    x, y = dt(a), dt(b)
    return human((y - x).total_seconds()) if x and y else None


def since(when, now):
    d = dt(when)
    return human((now - d).total_seconds()) if d else "—"


# ── 폭 ──────────────────────────────────────────────────────────────
# 한글은 터미널에서 2칸, ASCII 는 1칸이다. 그래서 `ljust`(**문자 수**)로 채우면 라벨마다
# 열이 어긋난다 — `프로비저닝 target1` 과 `백업` 을 같은 수로 채우면 눈에 보이게 틀어진다.
def dwidth(text):
    return sum(2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1 for ch in text)


def dpad(text, width):
    gap = width - dwidth(text)
    return text + " " * gap if gap > 0 else text


def dcut(text, width):
    """**표시 폭** 기준으로 자른다. 문자 수로 자르면 한글에서 한 칸이 넘쳐 줄이 밀린다."""
    if width <= 0:
        return ""
    out, w = [], 0
    for ch in text:
        cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if w + cw > width:
            return "".join(out)
        out.append(ch)
        w += cw
    return "".join(out)


def bar(pct, width=22):
    pct = max(0, min(100, int(pct)))
    fill = pct * width // 100
    return "[" + "#" * fill + "." * (width - fill) + "]"


# ── 저장소에 쌓이는 이미지 ──────────────────────────────────────────
# **왜 이것을 보는가 — 퍼센트가 긴 구간 동안 한 값에 머물기 때문이다.**
#
# 진행률은 **벤더 프로그램이 `monit` 을 낼 때만** 움직인다. 그 간격이 길다 — 2026-10-15
# migration 75 는 `11% → 90%` 사이가 **4분 15초**였고, 10-16 migration 76 은 원본이 8.8배
# (1.98GB → 17.49GB)라 `2%` 에서 **30분 넘게** 머물렀다. 그 동안 에이전트는 30초마다
# keepalive 를 보내지만 **값을 싣지 않고**(`progress_keepalive_sec = 30`), rest-api 도
# 일부러 이력에 남기지 않는다(`report/routes.ts` — 낡은 값이 99%→0% 로 되돌린 전례).
#
# 그래서 **「살아 있다」는 알 수 있어도 「진행한다」는 알 수 없었다.** 이 함수가 그 자리를
# 메운다 — 관리 VM 이 저장소를 직접 들고 있으므로(㉨ 임시 구성) **쌓이는 이미지 파일을
# 그냥 재면 된다.** 벤더에게 묻지 않는다.
#
# **저장소가 이 호스트에 없으면 `None` 을 준다** — 전용 스토리지로 옮기면 그렇게 된다.
# 그때는 화면이 전처럼 퍼센트만 보여 준다. 없는 것을 0 으로 꾸미지 않는다.
REPO_ROOT = os.environ.get("MIG_REPO_ROOT", "/srv/mig-repository")


def image_bytes(job):
    """`job` 이름으로 쌓이고 있는 이미지의 현재 크기와 파일 수. 못 보면 None.

    경로는 `<REPO_ROOT>/<시스템>/<job>/*.ZLA|*.ZIA` 다. 시스템 칸을 glob 으로 두는
    이유 — 벤더 설정(`system_directory`·`job_directory`)에 따라 달라지는 값이라
    여기서 다시 계산하면 두 곳이 갈라진다.
    """
    if not job:
        return None
    pat = os.path.join(REPO_ROOT, "*", glob.escape(job), "*.Z[LI]A")
    total = count = 0
    for f in glob.glob(pat):
        try:
            total += os.path.getsize(f)
        except OSError:
            continue        # 쓰는 중에 사라질 수 있다 — 그 파일만 뺀다
        count += 1
    return (total, count) if count else None


_PART_RE = re.compile(r"Partition size\s*:\s*(\d+)")


def source_bytes(mig_id, biz_db):
    """원본에서 읽을 양(바이트). 못 구하면 None.

    **인벤토리를 먼저 본다 — 벤더 문구는 받침이다.** 두 가지 이유다.

    1. **시작 전부터 있다.** 벤더는 항목이 **시작할 때** 한 줄씩 찍으므로, 그것만 쓰면
       첫 항목이 돌기 전에는 분모가 없고 **뒤 항목이 시작할 때마다 분모가 커진다.**
       분모가 커지면 분수가 올라갔다 내려갔다 한다(rest-api·client 양쪽이 짚은 자리).
       인벤토리는 **백업 대상 전부**를 처음부터 들고 있어 **값이 고정**이다.
    2. **문구에 기대지 않는다.** `sMessage` 파싱은 벤더가 문구를 바꾸면 조용히 0이 된다.

    **같은 값이라는 근거(2026-10-16 실측, 쌍 넷):**

        77 /          nPartUsed 17,486,434,304  vs 벤더 17,486,819,328   차 0.002%
        77 /boot/efi  nPartUsed      6,399,488  vs 벤더      6,400,000   차 512 B
        75 /          nPartUsed  1,979,379,712  vs 벤더  1,979,412,480   차 32,768 B
        75 /boot/efi  nPartUsed      6,338,048  vs 벤더      6,338,560   차 512 B

    **벤더가 말하는 `Partition size` 는 이름과 달리 「용량」이 아니라 「쓰고 있는 양」이다**
    (77 의 `/` 는 용량 106 GB · 사용 17.5 GB 인데 벤더 값이 17.5 GB 쪽이다).

    **분수로 쓸 때 주의** — 이것은 **읽을 원본**이고 이미지는 **압축된 결과**다. 둘을 한
    분수에 넣으면 23% 처럼 보이는데 실제는 60% 일 수 있고 **이미지는 이 숫자에 닿지 않는다**
    (사용자와 확인 2026-10-16). 진짜 분수의 분자는 agent 가 보낼 `source_read_bytes` 다.

    **100% 에 못 미친 채 끝나는 것이 정상이다** — `--one-file-system` 과 `exclude`
    (`./proc`·`./mnt`·`./backup`·`./ZConverter` …) 때문에 실제로 읽는 양이 이보다 적다.
    """
    rows, _e = q(biz_db, """SELECT tPayload FROM migration_command
                             WHERE nMigrationID=%d AND sKind='backup.start' LIMIT 1;"""
                 % int(mig_id))
    mounts = []
    if rows:
        try:
            spec = json.loads(rows[0][0] or "{}")
            for item in (spec.get("backup") or []):
                mp = (item.get("mount_point") or "").strip()
                if mp:
                    mounts.append(mp)
        except (ValueError, AttributeError, TypeError):
            mounts = []          # 모양이 다르면 받침으로 간다. 꾸며 내지 않는다.
    if mounts:
        inlist = ",".join("'%s'" % m.replace("'", "''") for m in mounts)
        rows, _e = q(biz_db, """SELECT IFNULL(SUM(p.nPartUsed),0) FROM server_partition p
                                  JOIN vm_server v ON v.nServerID = p.nServerID
                                  JOIN migration m ON m.sSourceVMID = v.sVMID
                                 WHERE m.nID = %d AND p.sLetter IN (%s);"""
                     % (int(mig_id), inlist))
        if rows:
            try:
                n = int(rows[0][0])
            except (TypeError, ValueError):
                n = 0
            if n:
                return n
    return _source_bytes_from_log(mig_id, biz_db)


def _source_bytes_from_log(mig_id, biz_db):
    """받침 — 벤더가 시작할 때 찍는 「원본에서 읽을 양」의 합. 못 찾으면 None.

    **분수로 쓰지 마라 — 이미지와 단위가 다르다.** 이것은 **읽을 원본**이고 이미지는
    **압축된 결과**다. `이미지 3.9 / 원본 17 GB` 로 적으면 23% 처럼 보이는데 실제로는
    60% 일 수 있고, **이미지는 원본 크기에 영원히 도달하지 않는다**(6~8 GB 에서 끝난다).
    그렇게 적으면 화면이 「영영 안 끝나는 작업」이 된다 (사용자와 확인 2026-10-16).

    진짜 분수에 필요한 것은 **「원본에서 몇 바이트 읽었나」**인데 벤더가 주지 않는다.
    그래서 여기서는 **규모만** 보여 준다 — `이미지 3.9 GB ← 원본 16.3 GB 압축`.

    항목(root·efi·boot)마다 한 줄씩 찍히고 **시작한 것만** 찍히므로, 뒤 항목이 시작하면
    합이 커진다. 그것이 맞다 — 아직 모르는 것을 미리 더하지 않는다.
    """
    rows, _e = q(biz_db, """SELECT sMessage FROM migration_progress_log
                             WHERE nMigrationID=%d AND sMessage LIKE '%%Partition size%%';"""
                 % int(mig_id))
    total = 0
    for r in (rows or []):
        m = _PART_RE.search(r[0] or "")
        if m:
            total += int(m.group(1))
    return total or None


HIST_EVERY_SEC = 30     # 이력 표본 간격
HIST_KEEP      = 8      # 몇 개까지 보여 줄까 (8 × 30초 = 4분)


def image_hist(job, hist):
    """이미지 증가 이력 한 줄. 표본이 둘 미만이면 빈 문자열.

    **왜 필요한가 — 지금 속도 하나로는 추세를 못 본다.** 「+3.1 MB/s」는 그 순간이고,
    느려지는 중인지 회복 중인지는 **연속된 표본**에서만 보인다. 2026-10-16 에 사용자가
    바깥에서 돌리던 감시 로그가 정확히 이 모양이었고, 그것을 화면 안으로 들였다.

    `hist` 는 호출하는 쪽이 들고 있는 dict 다 — `{job: [(시각, 바이트), …]}`.
    표본은 `HIST_EVERY_SEC` 마다 하나만 남긴다. 화면은 0.4초마다 다시 그려지므로
    그리는 주기로 표본을 쌓으면 **같은 값 수백 개**가 된다.
    """
    cur = image_bytes(job)
    if not cur:
        return ""
    now = utcnow()
    rows = hist.setdefault(job, [])
    if not rows or (now - rows[-1][0]).total_seconds() >= HIST_EVERY_SEC:
        rows.append((now, cur[0]))
        del rows[:-(HIST_KEEP + 1)]
    if len(rows) < 2:
        return ""
    parts = []
    for (t0, b0), (t1, b1) in zip(rows, rows[1:]):
        parts.append("+%d" % round((b1 - b0) / 1024.0 ** 2))
    return "%d초마다  %s MB" % (HIST_EVERY_SEC, " ".join(parts))


# ── 복구가 NFS 로 읽는 양 ────────────────────────────────────────────
# **왜 이것을 보는가 — converting 구간에는 숫자가 하나도 없다.**
#
# 이미징은 저장소에 쌓이는 파일을 재서 메웠다(`image_note`). 복구는 **읽는 쪽**이라
# 새로 생기는 파일이 없고, 벤더가 `monit` 을 낼 때까지 화면이 백지다. 2026-10-16
# migration 77 에서 **복구 시작 뒤 5분 동안 보고가 한 건도 없었다** — 진행률도,
# 에이전트 keepalive 도(보낼 값이 아직 없으면 되풀이할 것이 없다). 그 5분 동안 대상 VM 은
# **16.25 MB/s 로 이미지를 읽고 있었다.**
#
# **관리 VM 이 그 NFS 서버라서 이미 아는 값이다.** 에이전트를 고칠 필요가 없다 —
# 소켓 계수기(`bytes_sent`)가 그 대상에게 보낸 바이트를 들고 있다.
#
# **「보고가 없다」로 멈춤을 재지 마라.** 그 판정으로 2026-10-16 에 거짓 경보를 두 번 냈다
# (① 이미징이 끝나면 파일이 안 커진다 ② 복구 시작 직후 벤더가 조용하다). 「없는 것」은
# 여러 원인을 가리킨다 — 세려면 **있는 것**을 세야 한다.
def nfs_read(ip):
    """그 IP 에게 NFS(2049)로 보낸 누적 바이트. 연결이 없으면 None.

    복구가 끝나거나 대상이 재부팅하면 연결이 사라져 None 이 된다 — 그때 0 으로 꾸미지
    않는다. 0 은 「안 읽었다」이고 None 은 「모른다」다.
    """
    if not ip or not re.match(r"^[0-9.]+$", ip):
        return None
    try:
        r = subprocess.run(["ss", "-tni", "state", "established",
                            "( sport = :2049 )"],
                           capture_output=True, text=True, timeout=5)
    except Exception:
        return None            # ss 가 없거나 막혔으면 「모른다」다
    if r.returncode != 0:
        return None
    hit = False
    for line in r.stdout.splitlines():
        if hit:
            m = re.search(r"bytes_sent:(\d+)", line)
            if m:
                return int(m.group(1))
            hit = False
        if (" " + ip + ":") in line or line.rstrip().endswith(" " + ip):
            hit = True            # 다음 줄에 tcp_info 가 온다
    return None


def nfs_note(ip, seen):
    """단계 줄에 붙일 「NFS +22.2 MB/s (누적 21.4 GB)」. 못 보면 빈 문자열.

    **속도를 앞에 둔다 — 쓸모 있는 것이 그쪽이다.** 누적값은 「이미지를 얼마나 읽었나」가
    **아니다**: 그 TCP 연결이 열린 뒤 그 대상에게 보낸 **전부**이고, 준비 2단계가 읽은 양과
    벤더가 되읽은 양이 다 들어 있다. 2026-10-16 실측으로 **이미지 9.9 GB 인데 누적 21.4 GB**
    였다 — 분수로 읽으면 216% 다. 그래서 `누적` 이라고 적고 뒤로 보낸다.
    """
    cur = nfs_read(ip)
    if cur is None:
        return ""
    now = utcnow()
    rate = None
    prev = seen.get(ip)
    if prev:
        dt_sec = (now - prev[1]).total_seconds()
        if dt_sec >= 1:
            rate = (cur - prev[0]) / dt_sec
    seen[ip] = (cur, now)
    if rate is None:
        return "NFS 누적 %s" % mib(cur)
    if rate < 1024:
        return "NFS 늘지 않음 (누적 %s)" % mib(cur)
    return "NFS +%.1f MB/s (누적 %s)" % (rate / 1024.0 ** 2, mib(cur))


def job_name(mig_id, biz_db):
    """그 마이그레이션의 작업 이름. 이미지 디렉토리 이름과 같다.

    `migration_command` 에는 이 칸이 없다 — 벤더가 보고에 실어 보내는 값이라
    `migration_progress_log` 에만 있다. 가장 최근 것을 쓴다.
    """
    rows, _e = q(biz_db, """SELECT sJobName FROM migration_progress_log
                             WHERE nMigrationID=%d AND sJobName IS NOT NULL AND sJobName <> ''
                             ORDER BY nID DESC LIMIT 1;""" % int(mig_id))
    return (rows[0][0] or "").strip() if rows else ""


def mib(n):
    """바이트를 사람이 읽는 크기로. 화면 칸이 좁아 소수점은 1자리까지만."""
    if n >= 1024 ** 3:
        return "%.1f GB" % (n / 1024.0 ** 3)
    return "%.0f MB" % (n / 1024.0 ** 2)


def image_note(job, seen):
    """단계 줄에 붙일 「이미지 N MB (+X MB/s)」. 못 보면 빈 문자열.

    `seen` 은 호출하는 쪽이 들고 있는 dict 다 — 이전 표본을 여기에 남겨 **증가 속도**를
    낸다. 속도는 **표본 둘 사이**로만 낸다(작업 시작부터의 평균이 아니다) — 지금 돌고
    있는지를 보려는 것이라 평균은 쓸모가 없다.
    """
    cur = image_bytes(job)
    if not cur:
        return ""
    total, nfile = cur
    now = utcnow()
    note = "이미지 %s" % mib(total)
    if nfile > 1:
        note += " (%d개)" % nfile
    prev = seen.get(job)
    if prev:
        dt_sec = (now - prev[1]).total_seconds()
        if dt_sec >= 1:
            rate = (total - prev[0]) / dt_sec
            if rate >= 1024:
                note += " +%.1f MB/s" % (rate / 1024.0 ** 2)
            elif total == prev[0]:
                note += " · 늘지 않음"
    seen[job] = (total, now)
    return note


# 「읽음」이 **마지막으로 늘어난 지** 이만큼 지나면 멈춘 것으로 본다. agent 의 표본 주기가
# 5초이고 keepalive 가 30초이므로, 30초면 「표본을 놓쳤다」와 「안 늘고 있다」가 갈린다.
READ_STALL_SEC = 30
# 속도를 내는 **창**. 표본 둘(바로 앞 변화)로만 내면 5초 창이라 ETA 가 20분↔5분으로 튄다 —
# 실제로 그렇게 나왔다. 이 창이면 이미징 2.8 MB/s 에서 표본 20여 개가 들어와 안정된다.
# 작업 전체 평균이 아닌 이유는 `read_note` 주석에 있다(구간마다 자릿수가 갈린다).
READ_WINDOW_SEC = 120
# ★ **분수·퍼센트·ETA 는 끈 상태다**(2026-10-16). 분자의 뜻이 확정되기 전까지.
#
# 첫 실값이 **분모의 181.8%** 로 왔다 — migration 3, 원본 `vm-053c1fb13518`(b25),
# 이미징 09:31:03 → 09:35:46:
#
#     분자  nSourceReadBytes   8,690,901,873  (8.09 GiB)
#     분모  nPartUsed 합        4,780,811,776  (4.45 GiB)
#     벤더  Partition size 합   4,781,598,720  ← 분모를 두 출처가 확인(787 KB · 0.016% 차)
#
# **틀린 쪽은 분모가 아니라 분자다.** 분모는 서로 다른 두 출처가 0.016% 안에서 일치하고,
# 압축은 분자에 영향이 없다(입력 측 계수이므로). rest-api 의 가설은 **파이프 이중 계수**다
# — `rchar` 은 `read()` 가 옮긴 양이고 agent 가 프로세스 그룹 **전체**를 합산하니, `tar` 이
# 디스크에서 읽은 4.45 GB 와 압축기가 파이프에서 읽은 4.45 GB 가 **둘 다** 들어간다
# (합 8.90 GB, 실측이 그 97.6%). **확정은 client(agent 영역)만 할 수 있다.**
#
# 그래서 지금은 **누적과 증가 속도만** 그린다. 그 둘로 애초의 목적인 「살아 있다 / 일이
# 움직인다」는 갈린다 — 값이 한 번도 뒷걸음질하지 않고 단조증가했다(벤더 항목이
# root→boot→efi 로 넘어가는 동안에도). **분수를 띄우면 1.8배 틀린 ETA 를 보여 주게 되고,
# 그것은 고치려던 「퍼센트가 멈춰 보인다」를 다른 거짓말로 바꾸는 것이다.**
#
# 다시 켜는 조건: client 가 분자의 뜻을 확정하고 **그 값이 원본에서 읽은 양과 1:1 이 되거나**
# 배수가 확정되는 것. 그때 이 값을 True 로 바꾸면 분수·퍼센트·ETA 가 한 줄도 안 고치고
# 돌아온다 — 호출하는 쪽은 지금도 분모를 넘겨 주고 있다.
READ_FRACTION_OK = False


def read_note(read, srcb, seen, key):
    """단계 줄에 붙일 「읽음 9.8 / 16.3 GB (60%) +25.5 MB/s · 남은 시간 12분」.

    `read` 는 `migration_command.nSourceReadBytes` 다 — agent 가 프로그램 프로세스 그룹의
    `/proc/<pid>/io` `rchar` 를 합산·적립해 올린 **누적 바이트**. 분모 `srcb` 는
    `source_bytes()`(인벤토리 `nPartUsed` 합)이고, 둘은 **같은 단위**다(원본을 읽은 양 대
    원본에 있는 양). `image_note` 의 숫자와 분수로 묶으면 안 된다 — 그쪽은 **압축된 산출물**이라
    단위가 다르다(그래서 60%% 가 170%% 로 보이던 일이 있었다).

    **「모름」은 빈 문자열이다 — 0 으로 그리지 않는다.** NULL 인 이유가 셋이고 화면에서
    가려지지 않는다:

        ① 보내지 않는 번들                  (2026-10-16 기준 43대 중 41대)
        ② agent.conf 의 progress_source=program  전달 게이트가 꺼진다(기본값은 agent)
        ③ 아직 첫 표본 전                   0 은 와이어가 omitempty 로 뺀다(조건이 > 0)

    증상은 셋 다 같고 **갈리는 것은 진단**이다. 그래서 이 함수는 숫자가 없을 때 아무 말도
    하지 않는다 — 「—」를 찍어 「올려라」로 읽히게 하면 원인이 ②일 때 사람을 헛수고시킨다.

    **②는 2026-10-16 현재 현장에 없다 — 다만 지우지 않는다.** 분자를 보내는 원본 두 대
    모두 `agent.conf` 에서 `progress_source = agent` 로 **확인됐다**(두 기계의
    파일을 직접 읽었다 — 기본값이라는 추정이 아니다). 그래도 이 줄을 남기는 이유는 **설정
    한 줄로 되살아나는 뜻**이기 때문이고, 지우면 다음 사람이 그 경로를 처음부터 다시
    찾아야 한다. 되살아났는지는 그 파일을 읽어야 알 수 있다 — 그 값은 서버로 올라오지
    않는다(인벤토리에 싣는 안은 「그런 기계가 보이면」으로 미뤄 두었다).

    `seen` 은 호출하는 쪽이 들고 있는 dict 다. **값이 바뀐 순간들 사이**로만 속도를 낸다 —
    화면 갱신 주기가 agent 표본 주기보다 짧아서, 매 호출을 표본으로 삼으면 같은 값이 두 번
    잡혀 「늘지 않음」이 거짓으로 뜬다. 작업 시작부터의 평균도 쓰지 않는다: 같은 작업 안에서
    이미징 2.8 MB/s · 복구 16~25 MB/s 로 자릿수가 갈려(migration 77 실측) 평균으로 낸 ETA 는
    크게 틀린다.
    """
    if read is None or read < 0:
        return ""
    # **0 도 「없다」로 본다 — 지금은.** agent 는 0 을 보내지 않으므로(와이어가 `omitempty`,
    # 조건이 `> 0`) 이 칸의 0 은 **agent 가 올린 값이 아니다.** 그런데 화면에는
    # `읽음 0 MB / 4.5 GB (0%) · 남은 시간 10846시간 24분 1초` 로 나왔다(사용자 실측
    # 2026-10-16) — 분모만 있고 분자가 0 이면 남은 시간이 그렇게 된다.
    #
    # **rest-api 의 ③(「start 에서 0 으로 비운다」)이 들어오면 0 은 참값이 된다.** 그때는
    # 이 두 줄을 지워야 한다 — 「세대가 막 시작했다」를 「값이 없다」로 숨기게 되므로.
    # 그 전까지는 0 이 어디서 왔는지 아무도 모르는 값이고, 모르는 값은 그리지 않는다.
    if read == 0:
        return ""
    now = utcnow()
    if srcb and not READ_FRACTION_OK:
        # 분모는 받았지만 쓰지 않는다 — 위 `READ_FRACTION_OK` 주석의 이유. 누적만 그린다.
        srcb = None
    if srcb:
        note = "읽음 %s / %s" % (mib(read), mib(srcb))
        # `rchar` 는 원본의 1.000배로 끝나지만 **살짝 넘을 수 있다**(실측 0.008%% 초과).
        # 깎지 않는다 — 1%% 넘게 넘으면 101%% 로 보이는 것이 맞다. 그 자리가 「분모가 틀렸다」를
        # 알려 주는 유일한 신호이고, 100%% 로 깎으면 그 신호가 사라진다.
        note += " (%d%%)" % (read * 100 // srcb)
    else:
        note = "읽음 %s" % mib(read)

    pts = seen.setdefault(key, [])
    if not pts or pts[-1][0] != read:
        pts.append((read, now))
    # **창보다 오래된 표본은 남기지 않는다 — 마지막 하나만 남을 수 있다.** 그러면 멈춤
    # 뒤에는 표본이 하나뿐이어서 **속도를 아예 말하지 않는다**(아래 `len(pts) >= 2`).
    # 묵은 기준점을 남겨 두면 다시 늘기 시작할 때 **죽은 시간이 분모에 들어가** 속도가 0 에
    # 가깝게 나오고 ETA 가 90시간 같은 값이 된다 — 실제로 그렇게 나왔다. 모르는 동안은
    # 분수만 보여 주고, 창 안에 변화가 둘 모이면 그때 속도가 다시 붙는다.
    #
    # **「표본 사이가 30초 이상 비면 멈춘 것」으로 끊는 방법은 버렸다.** 표본은 값이 바뀔
    # 때만 쌓이므로 그 간격은 **값이 멈춘 것**과 **이 함수가 그동안 불리지 않은 것**을
    # 구분하지 못한다. 화면이 멈춰 있거나 갱신 주기가 길면 멀쩡한 읽기도 멈춤으로 보인다.
    while len(pts) > 1 and (now - pts[0][1]).total_seconds() > READ_WINDOW_SEC:
        pts.pop(0)

    # **멈췄으면 속도와 ETA 를 말하지 않는다.** 마지막으로 늘어난 값으로 낸 속도는 이미
    # 지난 일이고, 「+51 MB/s · 남은 시간 5분 · 늘지 않음」처럼 서로 어긋난 말이 한 줄에
    # 나오면 어느 쪽을 믿어야 할지 알 수 없다.
    if (now - pts[-1][1]).total_seconds() >= READ_STALL_SEC:
        return note + " · 늘지 않음"

    if len(pts) >= 2:
        gap = (pts[-1][1] - pts[0][1]).total_seconds()
        if gap >= 1:
            rate = (pts[-1][0] - pts[0][0]) / gap
            # MB/s 로 0.0 이 되는 속도는 KB/s 로 적는다. 느린 것과 **안 움직이는 것**은
            # 다른 사실이고, `+0.0 MB/s` 는 그 둘을 같게 보이게 한다.
            if rate >= 1024.0 ** 2 * 0.05:
                note += " +%.1f MB/s" % (rate / 1024.0 ** 2)
            elif rate >= 1024:
                note += " +%.0f KB/s" % (rate / 1024.0)
            if rate > 0 and srcb and srcb > read:
                note += " · 남은 시간 %s" % human((srcb - read) / rate)
    return note


# ── 명령 어휘 ───────────────────────────────────────────────────────
# **단계 어휘는 DB 의 `sPhase` 와 같은 말을 쓴다**:
#
#     imaging · provisioning · converting · done
#
# 전에는 화면만 한글이었다 — 「백업」·「복구」. DB·API·로그는 `imaging`·`converting` 을
# 쓰는데 화면이 다른 말을 하면 **눈으로 잇는 비용**이 든다(`role` 을 영문으로 둔 것과 같은
# 판단, 2026-10-13). 그래서 명령 라벨도 그 단계 이름으로 맞췄다.
#
# **벤더 프로그램이 출력하는 `backup`·`recovery` 는 그대로 둔다** — 우리가 고칠 수 있는
# 값이 아니다. 바꾼 것은 **우리가 붙이는 라벨**뿐이고, 명령 종류(`backup.start` 등)도
# 그대로다. 그 경계를 섞으면 로그와 화면이 서로를 가리키지 못한다.
KIND = {
    "backup.start":        "imaging",
    "recovery.start":      "converting",
    "recoveryready.start": "converting 준비",
    "setupbootdisk.start": "converting 준비",
}
# 준비 2단계는 **한 줄로 묶는다.** 사용자에게는 "복구 준비가 도는가" 만 의미가 있고,
# 루트 복제/부팅 무장을 따로 보여 주면 줄만 늘어난다. 실패했을 때 어느 단계였는지는
# 실행 로그에 남는다. **`converting 준비` 라고 부르는 이유** — 이 둘은 `converting` 단계
# 안의 앞부분이고 따로 `sPhase` 값을 갖지 않는다.
PREP_KINDS = ("recoveryready.start", "setupbootdisk.start")
# **NFS 로 이미지를 읽는 명령들.** 복구와 그 준비 둘이다 — 이미징은 쓰는 쪽이라 빠진다
# (그쪽은 `image_note` 가 저장소 파일을 직접 잰다).
NFS_KINDS = ("recoveryready.start", "setupbootdisk.start", "recovery.start")
ORDER = {"backup.start": 0, "recoveryready.start": 1, "setupbootdisk.start": 1,
         "recovery.start": 2}


def kindname(k):
    """모르는 kind 는 그대로 보여 준다 — 새 kind 가 생겼을 때 **조용히 사라지는 것**보다
    낫다(2026-09-30 에 준비 2단계 kind 둘이 늘었다)."""
    return KIND.get(k, k)


# ── 컨테이너 로그 ───────────────────────────────────────────────────
LOG_SERVICES = ("api", "mq")

# 계측 줄은 **사건이 아니라 측정**이라 가린다 — 다만 뜻이 있을 때만 남긴다.
#
# 왜 — 아래 `fetch_logs` 의 약한 패턴에 **원본 vm_id** 가 들어 있어서 `vm=<원본>` 을 포함한
# 모든 api 로그가 끌려온다. rest-api 가 요청마다 찍는 `[report] 진행률 … 6ms` 가 생긴 뒤
# **한 실행에 56줄**이 벤더 문장과 섞여 화면 절반을 먹었다(2026-10-06, migration 55,
# *"저게 무엇을 의미하는지 알 수가 없음"*).
#
# **지우지 않고 가린다** — 그 계측이 답을 준 적이 있다(항목 수와 ms 가 무관하다는 것). 그래서
# **news 가 있는 줄만 통과**시킨다: 반영이 0이거나, 중복·건너뜀이 0이 아니거나, 1초 이상 걸린 줄.
# 정상 경로(반영=항목, 중복 0, 건너뜀 0, 한 자리 ms)만 사라진다.
#
# **그 「1초 이상」 조건이 실제로 쓸모를 보였다**(2026-10-12): `38204ms`·`20452ms`·`12739ms`
# 가 그 조건으로 통과해 눈에 띄었고, rest-api 가 추적해 **`backup.cancel` 발행 직후부터
# 서버가 멈춰 있다가 한꺼번에 풀린다**는 것을 찾았다. 가리는 장치에 **남기는 조건**을 둔 것이
# 그 발견의 경로였다.
#
# 비슷한 줄이 또 생기면 **여기에 한 쌍을 더한다** — (가릴 패턴, 그래도 남길 조건).
MUTED = [
    ("[report] 진행률 ",
     lambda b: ("반영=0" in b
                or re.search(r"(중복|건너뜀)=(?!0\b)\d+", b)
                or (lambda m: bool(m) and int(m.group(1)) >= 1000)(re.search(r"(\d+)ms\b", b)))),
]


def muted(body):
    """가릴 줄이면 True. 남길 조건에 걸리면 False(= 보여 준다)."""
    for pat, keep_if in MUTED:
        if pat in body:
            return not keep_if(body)
    return False


# 약한 패턴으로만 걸린 줄에 붙이는 표시 — "이 작업의 것이라고 **증명되지 않았다**".
WEAK_MARK = "~"
WEAK_HEAD_SEC = 5          # 시작 직전 몇 초(요청 접수 줄)
WEAK_TAIL_SEC = 120        # 끝난 뒤 늦게 찍히는 꼬리 (보고 간격 + 받는 쪽 일괄 처리)

_MIG_NO = re.compile(r"migration (\d+)")
_REQ_ID = re.compile(r"\bmig-[0-9a-f]{8,}\b")
# `command_id=126` 처럼 **번호가 붙은 것만** 집는다. `명령=1`(개수)은 집지 않는다 —
# `id` 를 요구해 개수 표기와 갈라낸다. 이 구분이 중요한 이유: 문제가 된 그 진행률 줄은
# `… 명령=1 38204ms` 이고 **`명령=1` 은 개수이지 번호가 아니다.** 번호로 읽으면 엉뚱한
# 명령과 비교해 제 줄을 남의 것으로 버린다.
_CMD_ID = re.compile(r"command[ _]?id[= ]+(\d+)", re.I)

_CMD_CACHE = {}


def cmd_id_set(mig_id, biz_db):
    """이 마이그레이션의 명령 번호 전부.

    **두 번호를 다 넣는다** — `migration_command.nID` 와 `nCommandID`(= MQ `vm_command.nID`)는
    나란히 흐르기만 하고 같지 않다(실측 49: nID 72·73·74·75 ↔ nCommandID 74·75·76·77).
    한쪽만 넣으면 **제 줄을 남의 것으로 읽는다.**

    실패하면 빈 집합을 돌려준다 — 그러면 부르는 쪽이 시간창만 쓴다.
    """
    key = (mig_id, biz_db)
    if key in _CMD_CACHE:
        return _CMD_CACHE[key]
    ids = set()
    try:
        rows, _ = q(biz_db, "SELECT nID, IFNULL(nCommandID,0) FROM migration_command "
                             "WHERE nMigrationID=%d;" % int(mig_id))
        for r in (rows or []):
            for v in r[:2]:
                if str(v).isdigit() and int(v) > 0:
                    ids.add(int(v))
    except Exception:
        ids = set()
    _CMD_CACHE[key] = ids
    return ids


def weak_claim(when, body, mig_id, request, cmd_ids, start, end):
    """약한 패턴(원본 vm_id)만 걸린 줄을 어떻게 볼지 — `(남길까, 증명됐나)`.

    **두 파일이 각자 고친 것을 합친 것이다.** 한쪽은 남의 **명령 번호**를 봤고 다른 쪽은 남의
    **마이그레이션 번호·요청 id** 까지 봤다. 둘 다 필요하다.

    판정 순서 — **번호가 적혀 있으면 번호로 가린다. 시간창보다 강하다**(동시에 돌아도 걸러진다):

      남의 번호·요청 id·명령 번호가 적혀 있다   → 버린다
      내 번호·요청 id·명령 번호가 적혀 있다     → 남기고 **증명됐다**(표시를 붙이지 않는다)
      번호가 없다                              → 시간창으로 가린다. 남더라도 **증명 안 됨**

    「증명됐나」를 따로 돌려주는 이유: 통과시킨 줄과 증명된 줄을 구분하지 않으면 화면이
    **「이 작업의 것」으로 단정**하게 된다. 그것이 애초에 `migration 62` 화면에 63·64 의 줄이
    섞여 보인 그 거짓이다.
    """
    proven = False
    for m in _MIG_NO.finditer(body):
        if m.group(1) != str(mig_id):
            return False, False
        proven = True
    for m in _REQ_ID.finditer(body):
        if m.group(0) != request:
            return False, False
        proven = True
    if cmd_ids:
        for m in _CMD_ID.finditer(body):
            if int(m.group(1)) not in cmd_ids:
                return False, False
            proven = True
    if proven:
        return True, True
    w = dt(when)
    if not w or not start:
        # 가릴 근거가 없으면 받아 준다 — 다만 **증명되지 않았다**는 표시는 남는다.
        return True, False
    if w < start - datetime.timedelta(seconds=WEAK_HEAD_SEC):
        return False, False
    if end and w > end + datetime.timedelta(seconds=WEAK_TAIL_SEC):
        return False, False
    return True, False


def fetch_logs(mig_id, request, source, started, created, ended, since_iso, biz_db):
    """이 마이그레이션에 해당하는 컨테이너 로그를 `[(시각, 문구, 서비스, 증명안됨)]` 로.

    **패턴을 두 등급으로 나눈다 — 안 나누면 남의 마이그레이션 줄이 섞인다.**

      강한 것   `migration <id>` · `sRequestID`   그 마이그레이션만 가리킨다
      약한 것   원본 `vm_id`                      **같은 원본을 쓰는 모든 실행이 걸린다**

    약한 것이 필요한 이유는 rest-api 가 `migration <id>` 를 못 붙이고 `vm=` 만 찍는 줄이
    있어서다(진행률 수신이 그렇다). 그래서 버리지 않고 `weak_claim()` 으로 가린다.

    실측 2026-10-12: `migration 62`(07:17~07:27)를 열었는데 **08:10 대 줄이 세 개** 떴다.
    `migration 63`·`64` 가 같은 원본 VM(`vm-053c1fb13518`)을 쓴 것이고, 그 줄들은
    `38204ms`·`20452ms`·`12739ms` 라 「1초 이상은 남긴다」 조건에 **정당하게** 걸려 있었다.
    **필터가 틀린 것이 아니라 귀속이 틀렸다** — 화면이 62 의 것으로 보여 주면 거짓이다.
    셋 다 같은 원본이므로 이것은 그때 한 번이 아니라 **원본을 공유하면 매번** 생긴다.

    돌려주는 네 번째 값이 `True` 면 **증명되지 않은 줄**이다. 부르는 쪽이 `WEAK_MARK` 를
    붙이거나 다르게 보여 줘야 한다 — 그냥 섞어 찍으면 위의 거짓이 돌아온다.
    """
    strong = ["migration %s " % mig_id, "migration %s]" % mig_id]
    if request:
        strong.append(request)
    weak = [source] if source else []
    start = dt(ts(started)) or dt(ts(created))
    end = dt(ts(ended))
    cmd_ids = cmd_id_set(mig_id, biz_db)

    out = []
    for svc in LOG_SERVICES:
        cmd = _compose() + ["logs", "--no-log-prefix", "--timestamps", "--no-color"]
        if since_iso:
            cmd += ["--since", since_iso]
        cmd.append(svc)
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        except Exception:
            continue
        if r.returncode != 0:
            continue
        for line in r.stdout.splitlines():
            hit_strong = any(pt in line for pt in strong)
            if not hit_strong and not any(pt in line for pt in weak):
                continue
            stamp, _, body = line.partition(" ")
            body = body.strip()
            if muted(body):
                continue
            when = stamp.replace("T", " ")[:19]
            unproven = False
            if not hit_strong:
                keep, proven = weak_claim(when, body, mig_id, request, cmd_ids, start, end)
                if not keep:
                    continue        # 같은 원본을 쓰는 **남의 실행** 줄이다
                unproven = not proven
            out.append((when, body, svc, unproven))
    return out


def log_window():
    """컨테이너 로그가 **어느 시각부터** 남아 있나 — `[(서비스, 생성시각)]`.

    `docker compose logs` 는 그 컨테이너의 로그 파일을 읽는다. **컨테이너를 다시 만들면 그
    파일도 새로 시작한다**(재시작이 아니라 재생성이다). 그래서 지난 실행을 다시 볼 때 로그
    칸이 **비어 있을 수 있고, 그것은 「그때 아무 일도 없었다」가 아니다.**

    실측 2026-10-06: `02:07` 에 api 를 재생성한 뒤 `migration 55` 의 `[api]` 줄이 0개가 됐고,
    그것을 본 쪽이 "필터가 과한가" 로 읽었다. 2026-10-13 에도 `01:36` 재생성으로 10-12 의
    로그가 통째로 사라져 **전날 실측을 재현할 수 없었다.** 화면이 말해 주지 않으면 그 착각을
    막을 방법이 없다 — **없는 것과 사라진 것은 화면에서 똑같이 보인다.**
    """
    out = []
    for svc in LOG_SERVICES:
        try:
            r = subprocess.run(_compose() + ["ps", "-q", svc],
                               capture_output=True, text=True, timeout=15)
            ids = [x for x in r.stdout.split() if x]
            if not ids:
                continue
            r = subprocess.run(["docker", "inspect", "-f", "{{.Created}}", ids[0]],
                               capture_output=True, text=True, timeout=15)
            when = r.stdout.strip()[:19].replace("T", " ")
            if dt(when):
                out.append((svc, when))
        except Exception:
            # 화면을 띄우는 것이 목적이다 — 이 정보를 못 구해도 멈추지 않는다.
            pass
    return out
