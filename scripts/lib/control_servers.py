"""`control.sh` 의 서버(client VM) 화면이 쓰는 조회.

**왜 `migrate_common.py` 가 아니라 따로 두는가** — 그 파일은 `migrate_watch.sh` 와
`control.sh` 가 **함께** 쓰는 것만 담는 자리다(그 docstring 에 그렇게 적혀 있다).
이 조회는 `control.sh` 만 쓰므로 거기 넣으면 그 약속이 깨진다. 그리고 `control.sh` 의
python 은 이미 heredoc 안에서 900줄이다 — **새 화면의 조회는 여기로 내린다.**

**이 표들에서 믿을 수 있는 값과 믿을 수 없는 값(2026-10-13 실측)**

    server_basic      22행   sAgentVersion 9종으로 갈린다 · sLastUpdateTime 살아 있다
                             sStatus  → 22행 전부 NULL   ← 죽었다
                             nOS      → 22행 전부 빈 값  ← 죽었다
    vm_identity       22행   nRegisterCount · dtFirstSeenAt · dtLastSeenAt · sMigRequest
    vm_server         22행   nServerID ↔ sVMID (구조 링크, 22/22 전부 이어진다)
    migration                nSourceServerID → 23행 전부 NULL  ← 죽었다
                             sSourceVMID 는 산다

그래서 **「상태」 칸을 상태 칼럼에서 만들 수 없다.** `sLastUpdateTime` 으로 「마지막
보고가 언제였나」까지만 말한다. **생존 판정을 하지 않는 이유**는 heartbeat 표가 없기
때문이다 — 에이전트가 살아 있는지는 이 DB 가 모른다. 없는 신호를 ●/○ 로 꾸미면
`provisioned` 를 성공으로 읽던 것과 같은 거짓말이 되고, 그 거짓말이 가장 오래 남는다.

**source/target 판별은 `sMigRequest` 다** — 지금 1 대 21 로 갈린다(원본 `vm-053c1fb13518`
하나, target 21). 쓰기 전에 그 값이 아직 갈리는지 세어 봐라(CLAUDE.md §4) — 한 줄로
모이면 그 판별자도 죽은 것이고, 그때는 화면이 전부 「알 수 없음」으로 나와야 맞다.
"""

import concurrent.futures
import subprocess

import migrate_common as mc

# 한 번에 가져올 최대 행수. 지금 22행이라 여유가 크다.
LIMIT = 500

_SQL = """
    SELECT b.nID,
           IFNULL(NULLIF(s.sVMID,''), IFNULL(b.sSystemName,'')),
           IFNULL(b.sAgentVersion,''),
           IFNULL(b.sLastUpdateTime,''),
           IFNULL(b.sOSVersion,''),
           IFNULL(b.sIPAddress,''),
           IFNULL(v.nRegisterCount,0),
           IFNULL(v.dtFirstSeenAt,''),
           IFNULL(v.dtLastSeenAt,''),
           IFNULL(v.sMigRequest,''),
           IFNULL(m.nID,0),
           IFNULL(m.sStatus,''),
           IFNULL(v.sHostname,''),
           IFNULL((SELECT MAX(p.sStatus = 'ok')
                     FROM vm_prov_run p
                     JOIN vm_prov_run c ON c.sRequestID = p.sRequestID
                                       AND c.nSeq       = p.nSeq
                                       AND c.sOp        = 'create'
                    WHERE p.sRequestID = v.sMigRequest
                      AND p.sOp = 'destroy'
                      AND (c.sAccessIP = b.sIPAddress
                        OR c.sFloatingIP = b.sIPAddress)), 0)
      FROM server_basic b
      LEFT JOIN vm_server   s ON s.nServerID = b.nID
      LEFT JOIN vm_identity v ON v.sVMID     = s.sVMID
      LEFT JOIN migration   m ON m.sRequestID = v.sMigRequest
     ORDER BY b.sLastUpdateTime DESC
     LIMIT %d;
"""

# 원본으로 쓰인 VM 들. **`migration` 쪽에서 따로 가져온다** — 위 조인은 `sMigRequest` 가
# 있는 행만 `migration` 에 닿으므로, 원본은 그 조인으로는 절대 걸리지 않는다.
_SRC_SQL = "SELECT DISTINCT IFNULL(sSourceVMID,'') FROM migration;"


def ago(when, now):
    """「마지막 보고」 칸에 넣을 짧은 꼴. **`mc.since` 를 쓰지 않는 이유는 폭이다** —
    그쪽은 `1시간 44분 0초` 처럼 세 토막을 내서 좁은 칸을 넘긴다. 여기는 눈으로 훑는
    칸이라 가장 큰 단위 하나로 줄인다. 판정이 아니라 **표시**다.
    """
    d = mc.dt(when)
    if not d:
        return "—"
    sec = int((now - d).total_seconds())
    if sec < 0:                      # DB 시계가 앞서 있는 경우. 숨기지 않는다.
        return "방금(+%d초)" % (-sec)
    if sec < 60:
        return "%d초 전" % sec
    if sec < 3600:
        return "%d분 전" % (sec // 60)
    if sec < 86400:
        return "%d시간 전" % (sec // 3600)
    return "%d일 전" % (sec // 86400)


# ── 닿는지 재기 ────────────────────────────────────────────────────
# **이것은 「에이전트가 연결돼 있다」가 아니다 — 그 IP 로 ping 이 닿는지다.** 그 구분을
# 화면에도 적는다. 이 DB 에는 에이전트 heartbeat 가 없고(`server_basic.sStatus` 는 전부
# `NULL`), `sLastUpdateTime` 은 **보고할 일이 있을 때만** 움직인다 — 실측으로 원본 VM 이
# 두 시간 동안 같은 값이었다. 그래서 「지금 살아 있나」를 DB 로는 알 수 없다.
#
# ping 은 그 대신 **지금 재는** 값이지만, **지워진 VM 을 가려 주지 못한다.** 2026-10-14 에
# 그렇게 적어 두었다가 2026-10-15 에 틀린 것을 확인했다 — 그때 본 것(삭제된 대상
# `10.77.0.76`·`10.77.0.92` 안 닿음)은 **그 IP 를 아직 아무도 안 물려받았을 뿐**이다.
#
# **IP 는 재사용된다 — 실측 2026-10-15: 겹치는 IP 가 4쌍.**
#
#     10.77.0.48   vm-4ae71acdb7c2 (mig 75, 살아 있음)  +  vm-96edb95a6e65 (mig 56, 삭제됨)
#     10.77.0.245 · 10.77.0.241 · 10.77.0.4            각각 두 행
#
# `10.77.0.48` 에 응답하는 것은 mig 75 의 대상 하나인데, **mig 56 의 행도 같은 IP 를 들고
# 있어 둘 다 「닿음」으로 떴다.** 즉 ping 이 말해 주는 것은 **그 IP 에 무엇인가 있다**이고,
# **그것이 이 행의 VM 인지는 말해 주지 않는다.**
#
# 그래서 **삭제 기록이 ping 보다 앞선다**(아래 `_SQL` 의 마지막 칸). `vm_prov_run` 의
# `destroy` 가 `ok` 면 그 VM 은 없는 것이고, 그 IP 에 무엇이 응답하든 **이 행의 것이
# 아니다.** 요청 단위가 아니라 **`nSeq` 단위**로 본다 — 대상이 셋인 요청에서 하나만
# 지워진 경우를 요청 단위로 보면 셋 다 지워진 것으로 읽힌다.
#
# **행과 삭제 기록을 잇는 고리는 `vm_prov_run` 안에서 닫는다 — 2026-10-16 에 바꿨다.**
# 전에는 `migration_target.sCloudIP` 를 거쳐 이었는데, **작업을 지우면 그 표가 사라져
# 삭제 판정이 통째로 죽는다**(사용자가 TUI 작업 삭제를 요청해 생긴 문제다). 지워진 VM
# 들이 한꺼번에 ping 기준으로 돌아가 **남의 기계를 「살아 있다」로 다시 말하게 된다** —
# 이 화면이 막으려던 그 거짓이다. `vm_prov_run` 은 프로비저닝 감사 기록이고
# `nMigrationID` 가 없어(`sRequestID` 만 있다) 작업 삭제와 함께 지워지지 않는다.
#
# 잇는 방법: **`destroy` 행에는 IP 가 없다**(실측 2026-10-16 — `sVMID`·`sAccessIP`·
# `sFloatingIP` 가 전부 NULL 이다). IP 는 같은 `sRequestID`+`nSeq` 의 **`create` 행**에만
# 있으므로 그 둘을 자가 조인해 짝지운다. `sAccessIP` 는 `migration_target.sCloudIP` 와
# **같은 식으로 채워진다**(`access_ip_v4 ?? fixed_ips[0]`, `api/src/migrate/provrecord.ts`)
# 이므로 고리의 값은 전과 같다. `sFloatingIP` 도 함께 본다 — floating IP 를 쓰는 환경에서는
# 보고의 출처 IP 가 그쪽이다.
#
# **`nSeq` 를 전역 유일로 보지 마라** — 작업 안에서만 1부터다. 그래서 `sRequestID` 가
# 함께 있어야 가려진다. 근거는 rest-api 의 `service.ts` 가 **target 마다 작업 내 순번**
# 으로 넣는다는 것이다. **실측 「4행 전부 `nSeq=1`」은
# 근거로 쓰지 마라** — 그때 DB 에 있던 작업 2건이 **둘 다 대상 1대**였을 뿐이고, 대상이
# 여러 대인 작업이 들어오면 2·3 이 생긴다.
#
# 바꾼 질의는 **쓰기 없이 CTE 로 모의해 검증했다**(2026-10-16). 네 경우 전부 맞았다 —
# 같은 IP 를 옛 주인(지워짐)과 지금 주인(안 지워짐)이 나눠 가진 경우에 지금 주인은 0 ·
# 옛 주인은 1, 그리고 대상 둘 중 `nSeq=2` 만 지워진 요청에서 `nSeq=1` 쪽은 0 · `nSeq=2`
# 쪽은 1. 현재 DB 3행에서도 옛 질의와 결과가 같았다(`10.77.0.78` 만 1).
#
# 실측 2026-10-15: 40행 중 **34행**이 삭제 기록이 있다. 남은 6행이 원본 둘과 대상 넷이다.
PING_TIMEOUT = 1          # 초. `ping -W` 에 그대로 준다.
PING_WORKERS = 24         # 전부 한 번에 — 24대 병렬 실측 1.02초.


def _ping(ip):
    try:
        r = subprocess.run(["ping", "-c", "1", "-W", str(PING_TIMEOUT), ip],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=PING_TIMEOUT + 2)
        return r.returncode == 0
    except Exception:
        return False


def probe(rows):
    """각 행의 IP 로 ping 한 번. `{ip: True/False}` 를 돌려준다.

    **IP 가 없는 행은 넣지 않는다** — 그 행은 `None`(모름)으로 남아야 하고, `False`(안
    닿음)와 섞으면 「없는 것」과 「죽은 것」이 같아진다.

    **삭제 기록이 있는 행의 IP 도 쏘지 않는다.** 답을 쓸 데가 없다(화면이 `deleted` 로
    적는다) — 그리고 그 IP 는 **이미 남의 기계일 수 있다.** 실측 2026-10-15 에 40행 중
    34행이 그런 행이었으니, 안 쏘면 남을 향한 핑 34발이 사라진다. **다만 같은 IP 를
    살아 있는 행도 들고 있으면 쏜다** — 그 행에는 그 답이 필요하다(겹치는 IP 가 4쌍
    있었고 `10.77.0.48` 이 바로 그 경우다).
    """
    ips = sorted({r.get("ip") for r in (rows or [])
                  if r.get("ip") and not r.get("deleted")})
    if not ips:
        return {}
    out = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=PING_WORKERS) as ex:
        for ip, ok in zip(ips, ex.map(_ping, ips)):
            out[ip] = ok
    return out


def fetch(biz_db):
    """`(행들, 오류)`. 행 하나가 **에이전트가 등록한 VM 하나**다.

    **`ago` 는 넣지 않는다 — 화면이 그릴 때 `ago(r["last"], now)` 로 계산한다.** 같은
    값을 수집 시각 기준으로도 들고 있으면 둘이 갈라지고, 갈라진 쪽이 조용히 낡는다.

    `role` 은 넷 중 하나다 — `source` · `target` · `source+target` · `unknown`.
    **영문으로 쓰는 이유는 따로 정해 둔 것이다.** DB·API·로그가 전부 그 말을
    쓰므로(`sSourceVMID` · `migration_target`), 화면만 한글이면 눈으로 잇는 비용이 든다.
    **마지막 것을 지우지 마라.** 판별자가 죽으면 전부 그리로 떨어져야 하고, 그것이
    화면에서 보이는 것이 맞다.
    """
    rows, err = mc.q(biz_db, _SQL % LIMIT)
    if err:
        return None, err
    srcs, serr = mc.q(biz_db, _SRC_SQL)
    if serr:
        return None, serr
    source_vms = set(r[0] for r in (srcs or []) if r and r[0])

    out = []
    for r in rows or []:
        if len(r) < 14:
            continue
        vm = r[1]
        request = r[9]
        mig = int(r[10] or 0)
        is_src = vm in source_vms
        if request and is_src:
            role = "source+target"
        elif request:
            role = "target"
        elif is_src:
            role = "source"
        else:
            role = "unknown"
        last = mc.ts(r[3])
        out.append(dict(
            server_id=int(r[0]), vm=vm, agent=r[2],
            last=last,
            os=r[4], ip=r[5],
            regs=int(r[6] or 0),
            first_seen=mc.ts(r[7]), last_seen=mc.ts(r[8]),
                request=request, mig=mig, mig_status=r[11], hostname=r[12],
            deleted=(len(r) > 13 and str(r[13]) == "1"),
            role=role,
        ))
    return out, None


def tally(rows):
    """꼬리말에 쓸 셈. `(전체, source, target, unknown, 오늘 보고한 수, 삭제됨)`.

    **`삭제됨` 을 뒤에 붙였다 — 앞에 끼우지 마라.** 부르는 쪽이 자리로 받으므로
    가운데에 넣으면 조용히 어긋난다(`unknown` 자리에 삭제 수가 들어간다).
    """
    if not rows:
        return 0, 0, 0, 0, 0, 0
    today = mc.utcnow().strftime("%Y-%m-%d")
    src = sum(1 for r in rows if "source" in r["role"])
    tgt = sum(1 for r in rows if "target" in r["role"])
    unk = sum(1 for r in rows if r["role"] == "unknown")
    fresh = sum(1 for r in rows if (r["last"] or "").startswith(today))
    gone = sum(1 for r in rows if r.get("deleted"))
    return len(rows), src, tgt, unk, fresh, gone
