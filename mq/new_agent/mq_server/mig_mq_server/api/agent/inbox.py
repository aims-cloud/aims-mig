"""``GET /agent/v1/inbox`` long-poll and ``POST /agent/v1/inbox/ack`` - the only VM endpoint.

``GET /agent/v1/inbox?after=<seq>&wait=<sec>&limit=<n>``

* ``after`` (default 0): the VM's ``last_acked_seq``. Every unacked command
  with ``seq <= after`` is acknowledged implicitly (``sAckMode='implicit'``)
  and only ``seq > after`` is returned. Each implicit ack enqueues a
  ``delivered`` report just like an explicit one.
* ``wait`` (default and maximum ``MIG_INBOX_MAX_WAIT_SEC`` = 30; larger values
  are clamped): how long to hold the request when nothing is deliverable.
* ``limit`` (default 16, max 100).

Behaviour: fetch at once (``commands.fetch``, which leases the rows for 60 s);
if nothing is deliverable, sleep ``MIG_INBOX_POLL_INTERVAL_MS`` (default
1000 ms) between cheap non-locking probes and fetch again as soon as a probe
sees a deliverable row. The request returns as soon as at least one command is
leased, or with an empty list when ``wait`` elapses. The DB connection is
released while sleeping. If the client disconnects the loop stops before
leasing anything; commands leased just before a disconnect are redelivered
after the lease (60 s).

Response (200)::

    {"server_time": "...Z", "messages": [<mig.command.v1 envelope>, ...]}

Envelopes are rendered with ``payload`` spliced in byte-for-byte
(``Command.envelope_json``) so the bytes rest-api enqueued are the bytes the VM
receives.

``POST /agent/v1/inbox/ack {"command_id": n}`` -> 200
``{"command_id": n, "seq": n, "acked": true}``.

* 404 ``unknown_command`` - no such command (drop it locally).
* 403 ``vm_id_mismatch`` - the command belongs to a different VM. This is the
  one identity check the MQ still performs (plan §1.2, §8); it is audited as a
  ``vm_id_mismatch`` security event.

A dead-lettered command can still be acknowledged - the VM did run it, the
server had merely given up waiting - but the ``delivered`` report is only
enqueued for the first ack (UNIQUE ``(nCommandID, sEvent)``).
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from typing import Any

from fastapi import APIRouter, Depends, Request
from fastapi.responses import Response
from starlette.concurrency import run_in_threadpool

from ...core import commands, report, security_events
from ...core.states import REPORT_DEAD, REPORT_DELIVERED
from .deps import AgentApiError, VmPrincipal, get_ctx, is_int, parse_json_object, server_time, vm_principal

log = logging.getLogger(__name__)
router = APIRouter()


def _int_param(request: Request, name: str, default: int, minimum: int, maximum: int | None) -> int:
    raw = request.query_params.get(name)
    if raw is None or raw == "":
        return default
    if not raw.isascii() or not raw.isdigit() or len(raw) > 18:
        raise AgentApiError(400, "bad_request", detail=f"{name} must be a non-negative integer")
    value = int(raw)
    if value < minimum:
        raise AgentApiError(400, "bad_request", detail=f"{name} must be >= {minimum}")
    return value if maximum is None else min(value, maximum)


def _render(messages: list[commands.Command]) -> Response:
    head = json.dumps({"server_time": server_time()}, separators=(",", ":"))
    body = head[:-1] + ',"messages":[' + ",".join(m.envelope_json() for m in messages) + "]}"
    return Response(body.encode("utf-8"), media_type="application/json", headers={"Cache-Control": "no-store"})


def _implicit_ack(pool: Any, vm_id: str, after: int) -> int:
    """Implicit ack + one ``delivered`` report per acknowledged command, in one transaction."""

    def work(cur: Any) -> int:
        rows = commands.implicit_ack(cur, vm_id, after)
        for row in rows:
            report.enqueue_report(cur, row, REPORT_DELIVERED)
        return len(rows)

    return pool.run_in_transaction(work)


def _probe(pool: Any, vm_id: str, after: int) -> bool:
    return pool.run_in_transaction(lambda cur: commands.has_deliverable(cur, vm_id, after))


def _fetch(pool: Any, vm_id: str, after: int, limit: int) -> commands.FetchResult:
    """Lease, then enqueue a ``dead`` report for anything the fetch dead-lettered."""
    result = commands.fetch(pool, vm_id, after, limit)
    if result.dead:
        def work(cur: Any) -> None:
            for dead in result.dead:
                report.enqueue_report(
                    cur,
                    {"nID": dead.command_id, "sVMID": dead.vm_id, "nSeq": dead.seq,
                     "sRequestID": dead.request_id, "sKind": dead.kind,
                     "nDeliveryCount": dead.delivery_count},
                    REPORT_DEAD, reason=dead.reason)

        pool.run_in_transaction(work)
        log.warning("vm %s: %d command(s) dead-lettered on fetch", vm_id, len(result.dead))
    return result


@router.get("/inbox")
async def get_inbox(request: Request, principal: VmPrincipal = Depends(vm_principal)) -> Response:
    ctx = get_ctx(request)
    cfg = ctx.cfg
    after = _int_param(request, "after", 0, 0, None)
    wait = _int_param(request, "wait", cfg.inbox_max_wait_sec, 0, cfg.inbox_max_wait_sec)
    limit = _int_param(request, "limit", commands.DEFAULT_FETCH_LIMIT, 1, commands.MAX_FETCH_LIMIT)
    vm_id = principal.vm_id

    if after > 0:
        acked = await run_in_threadpool(_implicit_ack, ctx.pool, vm_id, after)
        if acked:
            log.info("vm %s implicitly acked %d command(s) up to seq %d", vm_id, acked, after)

    deadline = time.monotonic() + wait
    while True:
        result = await run_in_threadpool(_fetch, ctx.pool, vm_id, after, limit)
        if result.messages:
            return _render(result.messages)
        hit = False
        while not hit:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return _render([])
            await asyncio.sleep(min(cfg.inbox_poll_interval_sec, remaining))
            if await request.is_disconnected():
                log.debug("vm %s closed the inbox long-poll", vm_id)
                return Response(status_code=204)
            hit = await run_in_threadpool(_probe, ctx.pool, vm_id, after)


def _ack(pool: Any, vm_id: str, command_id: int) -> tuple[str, dict | None]:
    """Returns ``(outcome, row)`` with outcome in ``ok`` / ``already`` / ``unknown`` / ``mismatch``."""

    def work(cur: Any) -> tuple[str, dict | None]:
        row = commands.load(cur, command_id, lock=True)
        if row is None:
            return "unknown", None
        if row["sVMID"] != vm_id:
            return "mismatch", row
        if row["dtAckedAt"] is not None:
            return "already", row
        acked = commands.ack(cur, command_id)
        if acked is None:  # lost a race; the other side enqueued the report
            return "already", row
        report.enqueue_report(cur, acked, REPORT_DELIVERED)
        return "ok", acked

    return pool.run_in_transaction(work)


@router.get("/inbox/peek")
async def peek_inbox(request: Request, principal: VmPrincipal = Depends(vm_principal)) -> Response:
    """대기 중인 명령을 **아무것도 바꾸지 않고** 본다. 묵시적 ack 도 하지 않는다.

    **왜 `/inbox` 과 따로 있나.** agent 는 명령을 직렬로 처리하므로 백업이 도는
    30분 동안 다음 명령을 집어가지 않는다 — 취소 명령이 큐에 들어와도 백업이 끝난
    뒤에 받는다. 그런데 `/inbox` 를 폴링해서 미리 볼 수는 없다: `fetch` 가 호출마다
    `nDeliveryCount` 를 올리고 상한이 10 이라 **폴링 자체가 큐의 명령을 죽인다**.

    그래서 이 길은 **읽기만 한다** — lease 도, 전달 횟수도, 죽은 편지 처리도 없다.
    여기서 본 명령은 **배달된 것이 아니다.** 실행과 ack 은 `/inbox` 로만 한다.

    쓰는 쪽은 agent 의 취소 감시다: 프로그램이 도는 중에 이 길로 취소 명령이
    왔는지 보고, 왔으면 벤더 취소를 즉시 실행한다. 커서는 건드리지 않으므로 그
    명령은 나중에 본 루프가 평소대로 받아 ack 한다.
    """
    ctx = get_ctx(request)
    after = _int_param(request, "after", 0, 0, None)
    limit = _int_param(request, "limit", commands.DEFAULT_FETCH_LIMIT, 1, commands.MAX_FETCH_LIMIT)
    rows = await run_in_threadpool(commands.peek, ctx.pool, principal.vm_id, after, limit)
    msgs = [commands.Command(r["nID"], r["sVMID"], r["nSeq"], r["sRequestID"], r["sKind"],
                             r["sMessageID"], r["tPayload"], r["dtIssuedAt"], r["dtExpiresAt"],
                             r["nDeliveryCount"])
            for r in rows]
    return _render(msgs)


@router.post("/inbox/ack")
async def ack_inbox(request: Request, principal: VmPrincipal = Depends(vm_principal)) -> dict:
    ctx = get_ctx(request)
    data = parse_json_object(principal.body)
    command_id = data.get("command_id")
    if not is_int(command_id) or command_id < 1:
        raise AgentApiError(400, "bad_request", detail="command_id must be a positive integer")
    outcome, row = await run_in_threadpool(_ack, ctx.pool, principal.vm_id, command_id)
    if outcome == "unknown":
        raise AgentApiError(404, "unknown_command", command_id=command_id)
    if outcome == "mismatch":
        await run_in_threadpool(
            security_events.record, ctx.pool, security_events.VM_ID_MISMATCH, "ack_foreign_command",
            source_ip=principal.source_ip, vm_id=principal.vm_id,
            detail={"command_id": command_id, "owner": row["sVMID"]},
            window_sec=ctx.cfg.security_event_window_sec)
        log.warning("vm %s tried to ack command %d owned by %s", principal.vm_id, command_id, row["sVMID"])
        raise AgentApiError(403, "vm_id_mismatch", command_id=command_id)
    return {"command_id": command_id, "seq": row["nSeq"], "acked": True}
