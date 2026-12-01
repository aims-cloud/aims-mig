"""Commands - the API rest-api uses to reach a VM (plan §1.2).

This replaces the whole job / stage / action surface: the MQ takes a command,
hands it to one VM exactly once in order, and reports back whether that
worked. Everything about *why* a command exists stays on the rest-api side.

* ``POST /api/v1/commands`` (operator) ->
  201 ``{"command_id": <int>, "seq": <int>}``

  Body::

      {"request": "<rest-api request id>",
       "vm": {"id": "<vm id>", ...},
       "kind": "<command kind>",
       "payload": {...},
       "ttl_sec": 3600}          # optional

  ``request`` and ``vm.id`` are format-checked (``states.REQUEST_ID_RE`` /
  ``VM_ID_RE``), ``kind`` only has to match ``states.COMMAND_KIND_RE``: the
  allow list of kinds is rest-api policy and is still undecided (plan §7).
  The whole ``vm`` object is stored (``vm_command.tVM``) so identity evidence
  is available later without a migration.

  **No de-duplication here.** rest-api de-duplicates on
  ``(request, vm, kind)`` - that is the contract that replaced the old
  ``job_info`` AUTO_INCREMENT trap (plan §3.5).

  ``ttl_sec`` becomes ``dtExpiresAt``: a command not delivered by then is
  dead-lettered by the sweeper's ``expire`` item and reported as such.

* ``GET /api/v1/commands?request=&vm=&status=&limit=&offset=`` (readonly) ->
  ``{items: [...], total, limit, offset}``, newest first. ``status`` may be a
  comma separated subset of ``pending``/``delivered``/``acked``/``dead``
  (derived, not a column - see ``commands.status_of``).

* ``POST /api/v1/commands/{id}/cancel`` (operator) -> 200
  ``{"command_id", "status", "dead_reason", "dead_at"}``. Idempotent: a
  command already dead comes back unchanged with its original reason.
  409 ``already_acked`` when the VM already ran it - there is nothing left to
  cancel. Cancelling enqueues a ``dead`` report so rest-api learns the outcome
  through the same channel as every other one.
"""

from __future__ import annotations

import logging
import time
from typing import Any

from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from ...core import commands as cmd
from ...core import report
from ...core.auth import utc_datetime
from ...core.states import COMMAND_KIND_RE, COMMAND_STATUSES, REPORT_DEAD, REQUEST_ID_RE, VM_ID_RE
from .deps import OPERATOR, READONLY, ApiError, OperatorPrincipal, get_ctx, json_body, load_json, page_params, \
    path_id, require, ts

log = logging.getLogger(__name__)
router = APIRouter()

MAX_TTL_SEC = 30 * 86400


def _row(r: dict) -> dict:
    return {
        "command_id": r["nID"],
        "request": r["sRequestID"],
        "vm_id": r["sVMID"],
        "vm": load_json(r["tVM"]),
        "seq": r["nSeq"],
        "kind": r["sKind"],
        "message_id": r["sMessageID"],
        "status": cmd.status_of(r),
        "payload": load_json(r["tPayload"]),
        "delivery_count": r["nDeliveryCount"],
        "created_by": r["sCreatedBy"],
        "issued_at": ts(r["dtIssuedAt"]),
        "expires_at": ts(r["dtExpiresAt"]),
        "delivered_at": ts(r["dtDeliveredAt"]),
        "acked_at": ts(r["dtAckedAt"]),
        "ack_mode": r["sAckMode"],
        "dead_at": ts(r["dtDeadAt"]),
        "dead_reason": r["sDeadReason"],
    }


# ---------------------------------------------------------------------------
# enqueue
# ---------------------------------------------------------------------------


@router.post("/commands")
async def create_command(request: Request,
                         principal: OperatorPrincipal = Depends(require(OPERATOR))) -> JSONResponse:
    ctx = get_ctx(request)
    data = await json_body(request)

    request_id = data.get("request")
    if not isinstance(request_id, str) or not REQUEST_ID_RE.match(request_id):
        raise ApiError(400, "bad_request", detail="request must match [A-Za-z0-9][A-Za-z0-9._:-]{0,63}")

    vm = data.get("vm")
    if not isinstance(vm, dict):
        raise ApiError(400, "bad_request", detail="vm must be an object with an id")
    vm_id = vm.get("id")
    if not isinstance(vm_id, str) or not VM_ID_RE.match(vm_id):
        raise ApiError(400, "bad_request", detail="vm.id must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}")

    kind = data.get("kind")
    if not isinstance(kind, str) or not COMMAND_KIND_RE.match(kind):
        raise ApiError(400, "bad_request", detail="kind must match [a-z][a-z0-9_.-]{0,31}")

    payload = data.get("payload")
    if not isinstance(payload, dict):
        raise ApiError(400, "bad_request", detail="payload must be a JSON object")

    ttl = data.get("ttl_sec")
    if ttl is not None and (not isinstance(ttl, int) or isinstance(ttl, bool) or not 0 < ttl <= MAX_TTL_SEC):
        raise ApiError(400, "bad_request", detail=f"ttl_sec must be 1..{MAX_TTL_SEC}")
    now = time.time()
    expires_at = utc_datetime(now + ttl) if ttl else None

    def work(cur: Any) -> cmd.Command:
        return cmd.enqueue(cur, vm_id, kind, payload, request_id=request_id, vm=vm, expires_at=expires_at,
                           created_by=principal.actor, now=now)

    command = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    log.info("command %d queued for vm %s (request %s, kind %s, seq %d)",
             command.command_id, vm_id, request_id, kind, command.seq)
    return JSONResponse({"command_id": command.command_id, "seq": command.seq}, status_code=201)


# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------

_STATUS_SQL = {
    "pending": "dtDeadAt IS NULL AND dtAckedAt IS NULL AND dtDeliveredAt IS NULL",
    "delivered": "dtDeadAt IS NULL AND dtAckedAt IS NULL AND dtDeliveredAt IS NOT NULL",
    "acked": "dtDeadAt IS NULL AND dtAckedAt IS NOT NULL",
    "dead": "dtDeadAt IS NOT NULL",
}


@router.get("/commands")
async def list_commands(request: Request, _: OperatorPrincipal = Depends(require(READONLY))) -> dict:
    ctx = get_ctx(request)
    limit, offset = page_params(request)
    q = request.query_params
    where, params = ["1=1"], []
    if q.get("request"):
        where.append("sRequestID = %s")
        params.append(q["request"])
    if q.get("vm"):
        where.append("sVMID = %s")
        params.append(q["vm"])
    if q.get("status"):
        wanted = [s for s in q["status"].split(",") if s]
        if not wanted or any(s not in COMMAND_STATUSES for s in wanted):
            raise ApiError(400, "bad_request", detail=f"status must be among {list(COMMAND_STATUSES)}")
        where.append("(" + " OR ".join(f"({_STATUS_SQL[s]})" for s in wanted) + ")")
    cond = " AND ".join(where)

    def work(cur: Any) -> tuple[list[dict], int]:
        cur.execute(f"SELECT COUNT(*) AS c FROM vm_command WHERE {cond}", tuple(params))
        total = cur.fetchone()["c"]
        cur.execute(f"SELECT * FROM vm_command WHERE {cond} ORDER BY nID DESC LIMIT %s OFFSET %s",
                    (*params, limit, offset))
        return list(cur.fetchall()), total

    rows, total = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    return {"items": [_row(r) for r in rows], "total": total, "limit": limit, "offset": offset}


# ---------------------------------------------------------------------------
# cancel
# ---------------------------------------------------------------------------


@router.post("/commands/{command_id}/cancel")
async def cancel_command(request: Request, command_id: str,
                         principal: OperatorPrincipal = Depends(require(OPERATOR))) -> dict:
    ctx = get_ctx(request)
    cid = path_id(command_id)

    def work(cur: Any) -> dict:
        row = cmd.load(cur, cid, lock=True)
        if row is None:
            raise ApiError(404, "not_found")
        if row["dtDeadAt"] is not None:      # already dead: idempotent
            return {"command_id": cid, "status": "dead", "dead_reason": row["sDeadReason"],
                    "dead_at": ts(row["dtDeadAt"])}
        if row["dtAckedAt"] is not None:
            raise ApiError(409, "already_acked")
        cancelled = cmd.cancel(cur, cid)
        if cancelled is None:                # lost a race with the sweeper
            row = cmd.load(cur, cid)
            return {"command_id": cid, "status": cmd.status_of(row), "dead_reason": row["sDeadReason"],
                    "dead_at": ts(row["dtDeadAt"])}
        report.enqueue_report(cur, cancelled, REPORT_DEAD, reason="cancelled")
        cur.execute("SELECT dtDeadAt FROM vm_command WHERE nID = %s", (cid,))
        return {"command_id": cid, "status": "dead", "dead_reason": "cancelled",
                "dead_at": ts(cur.fetchone()["dtDeadAt"])}

    body = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    log.info("command %d cancelled by %s", cid, principal.name)
    return body
