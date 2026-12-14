"""`control.sh` 의 서비스 화면이 쓰는 조회 — 관리 VM 안에서 도는 것들의 상태와 로그.

**이 화면은 읽기만 한다.** start·stop·restart 는 없다. 그쪽은 `compose.yaml`·`deploy/` 를
쥐는 일이라 이 도구의 범위를 벗어나고, 등급 분리(보기 / 마이그레이션 조작 / 인프라 조작)를
먼저 정해야 한다.

**무엇을 믿을 수 있고 무엇을 꾸미면 안 되는가 (2026-10-14 실측)**

    선언된 서비스      13개 — 기본 9 + `cdc` 3 + `tools` 1
    기본 구성 9개 중   8개 running · `mig-mq-migrate` 는 1회성(`restart: "no"`, Exited 0)
    healthcheck        **4개만 있다** — `db` · `rabbitmq` · `mig-mq-api` · `mig-mq-rest-api`
                       `api` · `mq` · `bundle` · `mig-mq-sweeper` 는 **없다**

그래서 **healthcheck 가 없는 서비스에 「정상」을 찍지 않는다.** `running` 은 「프로세스가
살아 있다」까지만이고, 그 안에서 일을 하는지는 모른다 — 없는 신호를 ●/정상으로 꾸미면
`provisioned` 를 성공으로 읽던 것과 같은 거짓말이 된다(`control_servers.py` 머리말과 같은
판단이다). health 칸은 `—` 로 비워 둔다.

**그리고 「안 도는 것」 셋을 구분한다.** 구분하지 않으면 **안 도는 게 정상인 줄까지 매일
붉게** 뜬다 — 지금 화면에서 그 줄은 둘(`mig-mq-migrate` · `mig-mq-cli`)이고, `cdc` 3개를
가리기 전에는 다섯이었다. 늘 붉은 줄이 있으면 **진짜 붉은 줄이 묻힌다.**

    상주   `restart: unless-stopped` — 안 돌면 **사고다**
    1회성  `restart: "no"` — DB 스키마 적용(`mig-mq-migrate`) 같은 것. `Exited (0)` 이 **정상**이다
    휴면   `profiles` 가 붙은 것 — `cdc` 3개와 `tools` 1개. **꺼져 있는 게 설계다**(CLAUDE.md §1)

**프로필 이름을 코드에 박지 않는다** — `docker compose config --profiles` 로 읽는다. 박아
두면 프로필이 하나 늘 때 그 서비스가 「상주인데 죽어 있는 것」으로 보인다.

**`tofu-prov` 컨테이너는 이 목록에 안 나온다.** compose 서비스가 아니고(요청 1건당 1개),
끝나면 지워진다(`api/src/migrate/provisioner.ts:256`). 그래서 **끝난 프로비저닝의 로그는
docker 에 없다** — 그 기록은 DB(`vm_prov_run.sResultJSON`)에 있고 마이그레이션 상세
화면이 이미 그것을 읽는다. 요청이 도는 중에는 `docker ps` 에 보인다.

**로그는 컨테이너를 다시 만들면 통째로 새로 시작한다**(재시작이 아니라 재생성이다 —
`migrate_common.log_window` 머리말의 그 자리다. 실측: 10-13 01:36 재생성으로 10-12 의
로그가 사라져 전날 실측을 재현할 수 없었다). 그래서 로그 화면이 **그 컨테이너가 언제
만들어졌는지**를 함께 적는다. **없는 것과 사라진 것은 화면에서 똑같이 보인다.**

비용 — `compose ps` 0.08초 · `inspect`(한 번에 전부) 0.01초 · `config` 0.05초(세션당 1회)
· `docker logs --tail 5` 0.016초. 1초 주기로 돌려도 싸다.
"""

import json
import subprocess

import migrate_common as mc

TIMEOUT = 20

LOG_TAIL = 400            # 로그 화면이 기본으로 뜨는 줄 수
LOG_TAIL_MAX = 4000       # `]` 로 늘릴 수 있는 한도

# 이 값들은 `docker` 가 쓰는 말 그대로다. **번역해서 들고 다니지 않는다** — 화면에 찍을 때만
# 한글로 바꾼다. 들고 다니면 다음 docker 판에서 새 상태가 생겼을 때 조용히 `알 수 없음` 이 된다.
RUNNING = "running"

# ── 화면에서 가리는 프로필 ──────────────────────────────────────────
# **사용자 지시 2026-10-14: "여기서도 kafka 관련은 굳이 출력할 필요는 없어보임".**
# 같은 날 구조도에서도 같은 지시가 있었다(실제 사용은 안 하니 그림에서 빼라).
#
# **서비스 이름(`kafka*`)으로 가리지 않는 이유** — 이름은 바뀌고, 이 묶음에는 이름에
# `kafka` 가 없는 `cdc-init` 도 들어 있다. `cdc` 는 **그 묶음 자체의 이름**이고 CLAUDE.md
# §1 이 「Kafka·CDC 는 compose profile `cdc` 로 꺼져 있다」로 그렇게 적는다. 프로필이
# 기준이면 CDC 서비스가 하나 늘어도 따라 가려진다.
#
# **지우지 않고 표시만 한다(`hidden`).** `fetch()` 는 그 행도 그대로 돌려주고 화면이 건너
# 뛴다. 그리고 **몇 개를 가렸는지 꼬리말에 적는다** — 조용히 빼면 「없는 것」과 「가린
# 것」이 화면에서 똑같아지고, 그 둘을 섞은 대가를 이 저장소가 이미 치렀다.
HIDE_PROFILES = ("cdc",)


def _run(args, timeout=TIMEOUT, merge=False):
    """`(stdout, 오류)`. **stderr 는 실패했을 때만 본다** — compose 는 성공해도 환경변수
    경고를 거기에 낸다. 그것을 오류로 읽으면 멀쩡한 화면이 매번 붉어진다.

    `merge=True` 는 **stderr 를 stdout 에 합친다.** `docker logs` 에만 쓴다 — 아래
    `logs()` 에 이유가 적혀 있다.

    **자식에게 fd 0 을 주지 않는다** — 이 화면이 터미널을 쥐고 있다(`control_create.py`
    머리말의 그 자리다. 자식이 터미널을 읽으면 사용자의 키를 조용히 가로챈다).
    """
    try:
        r = subprocess.run(args, stdout=subprocess.PIPE, text=True,
                           stderr=(subprocess.STDOUT if merge else subprocess.PIPE),
                           stdin=subprocess.DEVNULL, timeout=timeout)
    except Exception as exc:
        return None, str(exc)
    if r.returncode != 0:
        msg = (r.stderr or r.stdout or "").strip().splitlines()
        return None, (msg[-1] if msg else "docker 호출이 %d 로 끝났습니다" % r.returncode)
    return r.stdout, None


# ── 선언 — 무엇이 상주이고 무엇이 1회성·휴면인가 ──────────────────
_DECL = None


def declared(force=False):
    """`{서비스: {"profiles": [...], "restart": "unless-stopped"|"no"|None}}`.

    **세션당 한 번만 읽는다.** 이 값은 `compose.yaml` 이 바뀔 때만 바뀌고, 그때는 화면을
    다시 띄우게 된다. 매 주기에 읽으면 1초마다 compose 를 두 번 더 부르는 셈이다.
    """
    global _DECL
    if _DECL is not None and not force:
        return _DECL, None
    out, err = _run(mc.compose() + ["config", "--profiles"])
    if err:
        return None, err
    args = []
    for name in (out or "").split():
        args += ["--profile", name]
    out, err = _run(mc.compose() + args + ["config", "--format", "json"])
    if err:
        return None, err
    try:
        cfg = json.loads(out or "{}")
    except ValueError as exc:
        return None, "compose config 를 읽지 못했습니다: %s" % exc
    got = {}
    for name, spec in (cfg.get("services") or {}).items():
        spec = spec or {}
        got[name] = dict(profiles=list(spec.get("profiles") or []),
                         restart=spec.get("restart"))
    _DECL = got
    return got, None


def _ps():
    """`compose ps --all` 의 행들. **`--all` 이라 끝난 컨테이너도 들어온다** — 1회성이
    끝난 것과 상주가 죽은 것을 **둘 다 보여야** 하기 때문이다."""
    out, err = _run(mc.compose() + ["ps", "--all", "--format", "json"])
    if err:
        return None, err
    text = (out or "").strip()
    if not text:
        return [], None
    # compose 판에 따라 **JSON 배열**이거나 **한 줄에 하나**다. 둘 다 받는다 — 판을
    # 가정하면 다음 업그레이드에서 목록이 조용히 빈다.
    try:
        got = json.loads(text)
        return (got if isinstance(got, list) else [got]), None
    except ValueError:
        pass
    rows = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except ValueError:
            continue
    return rows, None


def _inspect(ids):
    """`{id: (시작시각, 끝난시각, 재시작횟수)}`. **한 번에 전부 묻는다**(실측 0.01초).

    컨테이너마다 부르면 9번이 되고, 그 9번이 1초 주기에 들어간다.
    """
    if not ids:
        return {}
    fmt = "{{.Id}}|{{.State.StartedAt}}|{{.State.FinishedAt}}|{{.RestartCount}}"
    out, err = _run(["docker", "inspect", "--format", fmt] + list(ids))
    if err:
        return {}
    got = {}
    for line in (out or "").splitlines():
        part = line.split("|")
        if len(part) != 4:
            continue
        cid, started, finished, restarts = part
        try:
            n = int(restarts)
        except ValueError:
            n = 0
        # **짧은 id 로도 찾을 수 있게 둘 다 넣는다.** `compose ps` 가 주는 `ID` 는 12자리
        # 짧은 id 인데 `docker inspect` 는 64자리 전체를 돌려준다 — 그대로 키로 쓰면
        # **한 행도 안 맞고**, 그러면 가동 시간이 전부 `—` 로 나온다(2026-10-14 실측).
        got[cid] = got[cid[:12]] = (_stamp(started), _stamp(finished), n)
    return got


def _stamp(v):
    """`2026-10-13T01:52:14.718408073Z` → `2026-10-13 01:52:14`. 못 읽으면 빈 값."""
    v = (v or "").strip()
    if not v or v.startswith("0001-01-01"):     # docker 가 「없음」을 이 값으로 쓴다
        return ""
    return v[:19].replace("T", " ")


def span(start, now):
    """가동 시간 — 가장 큰 단위 하나. `control_servers.ago` 와 같은 이유로 `mc.since` 를
    쓰지 않는다(좁은 칸에 세 토막이 들어가면 열이 어긋난다)."""
    d = mc.dt(start)
    if not d:
        return "—"
    sec = int((now - d).total_seconds())
    if sec < 0:
        return "방금"
    if sec < 60:
        return "%d초" % sec
    if sec < 3600:
        return "%d분" % (sec // 60)
    if sec < 86400:
        return "%d시간" % (sec // 3600)
    return "%d일" % (sec // 86400)


def uptime(r, now):
    """「가동」 칸. **도는 것은 켜진 지, 끝난 것은 끝난 지를 말한다.**

    둘을 같은 말로 찍으면 거짓이 된다 — 끝난 1회성 컨테이너에 `StartedAt` 기준 「1일」을
    찍으면 **하루 동안 돌고 있는 것처럼 읽힌다.** 끝난 쪽은 `… 전` 을 붙여 구분한다.
    """
    if r.get("state") == RUNNING and r.get("started"):
        return span(r["started"], now)
    if r.get("finished"):
        return "%s 전" % span(r["finished"], now)
    return "—"


def fetch():
    """`(행들, 오류)`. 행 하나가 **선언된 compose 서비스 하나**다.

    **컨테이너가 없는 서비스도 행으로 낸다.** 없는 것을 목록에서 빼면 「상주인데 죽어
    있는 것」이 화면에서 사라진다 — 가장 보고 싶은 행이 그것이다.

    `hidden` 이 `True` 면 **화면이 건너뛰는 행**이다(`HIDE_PROFILES` 참조) — 행 자체는
    지우지 않으므로 셈과 조회는 그대로 할 수 있다.

    `kind` 는 셋 중 하나(`상주` · `1회성` · `휴면`), `ok` 는 색을 정하는 값이다:
    `True` 초록 · `False` 붉음 · `None` **색 없음(판정하지 않는다)**. 1회성이 `Exited (0)`
    으로 끝난 것과 휴면이 안 뜬 것은 **사고가 아니므로 붉게 칠하지 않는다.**
    """
    decl, err = declared()
    if err:
        return None, err
    rows, err = _ps()
    if err:
        return None, err
    byname = {}
    for c in rows or []:
        svc = c.get("Service") or ""
        if not svc:
            continue
        # 같은 서비스에 컨테이너가 여럿일 수 있다(scale). **가장 최근 것을 쓴다.**
        prev = byname.get(svc)
        if prev is None or (c.get("CreatedAt") or "") > (prev.get("CreatedAt") or ""):
            byname[svc] = c
    extra = _inspect([c.get("ID") for c in byname.values() if c.get("ID")])

    out = []
    for svc in sorted(decl):
        spec = decl[svc]
        prof = spec.get("profiles") or []
        oneshot = (spec.get("restart") == "no")
        c = byname.get(svc) or {}
        state = (c.get("State") or "").strip()
        health = (c.get("Health") or "").strip()
        cid = c.get("ID") or ""
        started, finished, restarts = extra.get(cid, ("", "", 0))
        try:
            code = int(c.get("ExitCode") or 0)
        except (TypeError, ValueError):
            code = 0

        if prof:
            kind = "휴면"
        elif oneshot:
            kind = "1회성"
        else:
            kind = "상주"

        if state == RUNNING:
            ok = True
            shown = "running"
        elif not state:
            # 컨테이너가 아예 없다. **휴면이면 그것이 정상이다.**
            ok = None if kind == "휴면" else False
            shown = ("꺼짐(%s)" % ",".join(prof)) if prof else "없음"
        elif kind == "1회성" and code == 0:
            ok = None
            shown = "완료(0)"
        else:
            ok = False
            shown = "%s(%d)" % (state, code)

        out.append(dict(
            svc=svc, kind=kind,
            hidden=any(x in HIDE_PROFILES for x in prof), container=c.get("Name") or "", cid=cid,
            state=state, shown=shown, ok=ok, health=health, exit=code,
            image=c.get("Image") or "", ports=c.get("Ports") or "",
            created=_stamp((c.get("CreatedAt") or "").replace(" +0000 UTC", "").replace(" ", "T", 1)),
            started=started, finished=finished, restarts=restarts,
            profiles=prof, oneshot=oneshot,
        ))
    # **상주를 먼저, 휴면을 끝으로.** 사고가 날 수 있는 쪽이 위에 있어야 한다.
    rank = {"상주": 0, "1회성": 1, "휴면": 2}
    out.sort(key=lambda r: (rank.get(r["kind"], 9), r["svc"]))
    return out, None


def visible(rows):
    """화면에 보이는 행만. **`fetch()` 의 결과를 쓰는 쪽은 전부 이것을 거친다.**

    **한 자리에 두는 이유** — 그리는 쪽과 키를 처리하는 쪽이 **각자** 걸러내면 두 목록의
    길이가 달라지고, 그러면 커서 3번이 가리키는 줄과 `Enter` 가 여는 서비스가 **다른
    것이 된다.** 2026-10-14 에 이 자리를 실제로 그렇게 두었다(화면만 걸러냈다).
    """
    return [r for r in (rows or []) if not r.get("hidden")]


def tally(rows):
    """꼬리말에 쓸 셈 — `(상주, 상주 중 running, 1회성, 휴면, health 가 있는 수, 문제 수,
    가려둔 수)`.

    **셈은 보이는 행만 센다**(가린 것은 마지막 값으로 따로 말한다). 가린 행을 셈에 넣으면
    「휴면 4」인데 화면에 1줄만 있는 꼴이 되고, 그 어긋남이 **화면을 못 믿게 만든다.**

    **「문제」는 `ok is False` 인 것만이다** — 1회성이 끝난 것과 휴면은 들어가지 않는다.
    """
    if not rows:
        return 0, 0, 0, 0, 0, 0, 0
    gone = sum(1 for r in rows if r.get("hidden"))
    rows = [r for r in rows if not r.get("hidden")]
    live = [r for r in rows if r["kind"] == "상주"]
    return (len(live),
            sum(1 for r in live if r["ok"]),
            sum(1 for r in rows if r["kind"] == "1회성"),
            sum(1 for r in rows if r["kind"] == "휴면"),
            sum(1 for r in rows if r["health"]),
            sum(1 for r in rows if r["ok"] is False),
            gone)


def logs(cid, tail=LOG_TAIL):
    """`([(시각, 글)], 오류)` — 그 컨테이너의 최근 `tail` 줄.

    **`docker logs` 를 쓴다(`compose logs` 가 아니다).** 컨테이너 id 를 이미 들고 있으므로
    서비스 이름으로 다시 찾을 이유가 없고, 같은 서비스에 컨테이너가 여럿일 때 **보고 있는
    그 컨테이너**의 로그가 나와야 한다.

    **stderr 를 합쳐 받는다(`merge=True`). 합치지 않으면 줄이 조용히 사라진다.**
    `docker logs` 는 컨테이너의 stdout 을 우리 stdout 으로, **stderr 를 우리 stderr 로**
    내보낸다. stdout 만 읽으면 **오류 줄이 통째로 빠지고**, 그런데 화면은 아무 표시 없이
    그냥 짧아진다 — 가장 보고 싶은 줄이 가장 조용히 사라지는 셈이다. 2026-10-14 에 이
    자리가 실제로 그랬다: `--tail 400` 인데 화면 꼬리말이 `270줄` 이었고(stdout 270 +
    stderr 130 = 400), **그 숫자가 안 맞는 것이 유일한 단서였다.**
    합쳐도 순서는 지켜진다(실측: 565줄 전부 시각 단조증가).
    """
    if not cid:
        return [], None
    tail = max(1, min(int(tail), LOG_TAIL_MAX))
    out, err = _run(["docker", "logs", "--tail", str(tail), "--timestamps", cid], merge=True)
    if err:
        return None, err
    got = []
    for line in (out or "").splitlines():
        stamp, _, body = line.partition(" ")
        when = _stamp(stamp)
        if when:
            got.append((when, body.rstrip()))
        else:
            # 시각이 안 붙은 줄(멀티라인 스택트레이스 등). **버리지 않는다.**
            got.append(("", line.rstrip()))
    return got, None
