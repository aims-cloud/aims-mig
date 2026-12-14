"""Security events (``security_event``; written by core/security_events.py). Read-only.

``GET /api/v1/security-events?type=&vm_id=&source_ip=&since=&until=&limit=&offset=``
(readonly) -> ``{items: [{id, type, reason, vm_id, source_ip, count, first_at,
last_at, detail}], total, limit, offset}``, newest first.

``type`` may be a comma separated list of the three surviving types:
``api_auth_failed``, ``api_forbidden``, ``vm_id_mismatch``.
``since``/``until`` (ISO-8601) select rows whose ``[first_at, last_at]``
interval overlaps the range, so a folded row that is still growing shows up.
"""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Depends, Request
from starlette.concurrency import run_in_threadpool

from ...core.states import SECURITY_EVENT_TYPES
from .deps import READONLY, ApiError, OperatorPrincipal, get_ctx, load_json, page_params, parse_ts, require, ts

router = APIRouter()


@router.get("/security-events")
async def list_security_events(request: Request, _: OperatorPrincipal = Depends(require(READONLY))) -> dict:
    ctx = get_ctx(request)
    q = request.query_params
    limit, offset = page_params(request, default_limit=100, max_limit=1000)
    where, params = ["1=1"], []
    if q.get("type"):
        types = [t for t in q["type"].split(",") if t]
        if not types or any(t not in SECURITY_EVENT_TYPES for t in types):
            raise ApiError(400, "bad_request", detail=f"type must be among {sorted(SECURITY_EVENT_TYPES)}")
        where.append(f"sType IN ({','.join(['%s'] * len(types))})")
        params.extend(types)
    for key, col in (("vm_id", "sVMID"), ("source_ip", "sSourceIP")):
        if q.get(key):
            where.append(f"{col} = %s")
            params.append(q[key])
    since, until = parse_ts(q.get("since"), "since"), parse_ts(q.get("until"), "until")
    if since is not None:
        where.append("dtLastAt >= %s")
        params.append(since)
    if until is not None:
        where.append("dtCreatedAt <= %s")
        params.append(until)
    cond = " AND ".join(where)

    def work(cur: Any) -> tuple[list[dict], int]:
        cur.execute(f"SELECT COUNT(*) AS c FROM security_event WHERE {cond}", tuple(params))
        total = cur.fetchone()["c"]
        cur.execute(f"SELECT * FROM security_event WHERE {cond} ORDER BY dtLastAt DESC, nID DESC LIMIT %s OFFSET %s",
                    (*params, limit, offset))
        return list(cur.fetchall()), total

    rows, total = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    items = [{"id": r["nID"], "type": r["sType"], "reason": r["sReason"], "vm_id": r["sVMID"],
              "source_ip": r["sSourceIP"], "count": r["nCount"], "first_at": ts(r["dtCreatedAt"]),
              "last_at": ts(r["dtLastAt"]), "detail": load_json(r["tDetail"])} for r in rows]
    return {"items": items, "total": total, "limit": limit, "offset": offset}
