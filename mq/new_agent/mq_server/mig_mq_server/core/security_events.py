"""Audit trail for rejected API-key authentication and VM id mismatches (``security_event``).

Three event types survive the 2026-09-18 redesign (plan §1.1): enrollment,
HMAC authentication, fingerprint conflicts and rebinds are all gone with the
features that produced them.

Records are written in their **own** transaction: the request being rejected
usually never opened one, and the audit row must survive either way.

Flood control: a repeat of the same ``(sType, sSourceIP, sReason)`` within
``window_sec`` of the row's first occurrence increments ``nCount`` and moves
``dtLastAt`` instead of inserting a new row, so a brute-force loop costs one
row per window. Concurrent first occurrences may still insert two rows; that
is acceptable for an audit counter. Recording never raises: a failing audit
write is logged and the request outcome stays what it was.
"""

from __future__ import annotations

import json
import logging
import time
from datetime import timedelta
from typing import Any, Mapping

from .auth import utc_datetime
from .states import SECURITY_EVENT_TYPES

log = logging.getLogger(__name__)

API_AUTH_FAILED = "api_auth_failed"    # /api/v1 missing/unknown/revoked/expired X-API-Key
API_FORBIDDEN = "api_forbidden"        # /api/v1 key valid but role too low
VM_ID_MISMATCH = "vm_id_mismatch"      # /agent/v1 X-MIG-VM-ID does not own the command it acknowledged

DEFAULT_WINDOW_SEC = 60
MAX_DETAIL_CHARS = 4000


def _detail_json(detail: Mapping[str, Any] | None) -> str | None:
    if not detail:
        return None
    text = json.dumps(detail, separators=(",", ":"), ensure_ascii=False, default=str, sort_keys=True)
    if len(text) > MAX_DETAIL_CHARS:
        text = json.dumps({"truncated": True, "head": text[:MAX_DETAIL_CHARS - 64]})
    return text


def record_in_cursor(cur: Any, event_type: str, reason: str, *, source_ip: str | None,
                     vm_id: str | None = None, detail: Mapping[str, Any] | None = None,
                     window_sec: int = DEFAULT_WINDOW_SEC, now: float | None = None) -> int:
    """Insert or fold one event; returns the row id."""
    if event_type not in SECURITY_EVENT_TYPES:
        raise ValueError(f"unknown security event type {event_type!r}")
    now_dt = utc_datetime(time.time() if now is None else now)
    reason = reason[:64]
    source_ip = source_ip[:64] if source_ip else None
    vm_id = vm_id[:128] if vm_id else None
    cur.execute(
        "SELECT nID FROM security_event WHERE sType = %s AND sSourceIP <=> %s AND sReason = %s "
        "AND dtCreatedAt >= %s ORDER BY nID DESC LIMIT 1 FOR UPDATE",
        (event_type, source_ip, reason, now_dt - timedelta(seconds=window_sec)),
    )
    row = cur.fetchone()
    if row is not None:
        cur.execute("UPDATE security_event SET nCount = nCount + 1, dtLastAt = %s WHERE nID = %s",
                    (now_dt, row["nID"]))
        return row["nID"]
    cur.execute(
        "INSERT INTO security_event (dtCreatedAt, dtLastAt, nCount, sType, sVMID, sSourceIP, sReason, tDetail) "
        "VALUES (%s, %s, 1, %s, %s, %s, %s, %s)",
        (now_dt, now_dt, event_type, vm_id, source_ip, reason, _detail_json(detail)),
    )
    return cur.lastrowid


def record(pool: Any, event_type: str, reason: str, *, source_ip: str | None, vm_id: str | None = None,
           detail: Mapping[str, Any] | None = None, window_sec: int = DEFAULT_WINDOW_SEC,
           now: float | None = None) -> int | None:
    """Record in a separate transaction; never raises."""
    try:
        return pool.run_in_transaction(
            lambda cur: record_in_cursor(cur, event_type, reason, source_ip=source_ip, vm_id=vm_id,
                                         detail=detail, window_sec=window_sec, now=now),
            retries=2,
        )
    except Exception:
        log.exception("failed to record security event %s/%s from %s", event_type, reason, source_ip)
        return None
