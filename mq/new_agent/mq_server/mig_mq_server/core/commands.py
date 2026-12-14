"""The command queue (RESTRUCTURE_PLAN_2026-09-21 §0, §1.1).

This is what is left of ``core/outbox.py`` after the 2026-09-18 redesign. The
mechanism is unchanged - per-VM sequence, lease, at-least-once delivery,
explicit and implicit ack, dead-lettering after ``MAX_DELIVERIES`` - but it no
longer knows anything about jobs:

* ``agent_id`` -> ``vm_id``: the MQ keeps no VM inventory, ``sVMID`` is
  whatever rest-api hands it and carries no foreign key.
* ``job_id`` -> ``request_id``: the rest-api request a command belongs to.
  rest-api de-duplicates on ``(request, vm, kind)``; the MQ does not.
* no state machine: a dead-lettered command used to fail a job here, now it
  only produces a ``command_report`` row that ``core/report.py`` POSTs back.

Rows in ``vm_command`` are the only way anything instructs a VM. ``tPayload``
stores the payload exactly as serialized once at enqueue time
(``payload_raw``) and the envelope is rendered around those raw bytes, so a
payload that came from rest-api reaches the VM byte-for-byte without a JSON
round trip.

Sequence numbers are per VM and allocated from ``vm_command_seq`` inside the
caller's transaction, which row-locks the counter until commit. Two concurrent
enqueues therefore cannot get the same number (and ``uk_vm_command_vm_seq``
would refuse it if they somehow did), and a rolled-back enqueue rolls the
counter back with it - the number is handed to the next enqueue instead of
leaving a hole.

Delivery: :func:`fetch` hands out unacked rows whose lease (``LEASE_SEC`` after
the last delivery) has expired, sets a new lease and increments
``nDeliveryCount``. A row already delivered ``MAX_DELIVERIES`` times, or past
its ttl, is not delivered again: it is dead-lettered and returned in
:attr:`FetchResult.dead` so the caller can enqueue the report.

The long-poll wait belongs to the router; :func:`fetch` returns at once.
"""

from __future__ import annotations

import json
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Any, Mapping

from . import db as dbmod
from .states import (DEAD_CANCELLED, DEAD_EXPIRED, DEAD_UNDELIVERABLE, COMMAND_KIND_RE, REQUEST_ID_RE, VM_ID_RE)

ENVELOPE_SCHEMA = "mig.command.v1"   # wire schema of an inbox message (plan §2.1)
LEASE_SEC = 60
MAX_DELIVERIES = 10
DEFAULT_FETCH_LIMIT = 16
MAX_FETCH_LIMIT = 100


def utc_datetime(epoch: float) -> datetime:
    """Epoch seconds -> the naive UTC datetime the DB stores."""
    return datetime.fromtimestamp(epoch, tz=timezone.utc).replace(tzinfo=None)


def format_ts(dt: datetime | None) -> str | None:
    """Naive-UTC DB datetime -> ``YYYY-MM-DDTHH:MM:SS.mmmZ``."""
    if dt is None:
        return None
    return dt.strftime("%Y-%m-%dT%H:%M:%S.") + f"{dt.microsecond // 1000:03d}Z"


def serialize_payload(payload: Mapping[str, Any]) -> str:
    return json.dumps(payload, separators=(",", ":"), ensure_ascii=False, sort_keys=True)


@dataclass(frozen=True)
class Command:
    command_id: int
    vm_id: str
    seq: int
    request_id: str
    kind: str
    message_id: str
    payload_raw: str
    issued_at: datetime
    expires_at: datetime | None
    delivery_count: int = 0

    @property
    def payload(self) -> Any:
        return json.loads(self.payload_raw)

    def envelope_json(self) -> str:
        """Envelope text with ``payload`` spliced in byte-for-byte."""
        head = {
            "schema": ENVELOPE_SCHEMA,
            "id": self.message_id,
            "command_id": self.command_id,
            "seq": self.seq,
            "vm_id": self.vm_id,
            "request": self.request_id,
            "kind": self.kind,
            "issued_at": format_ts(self.issued_at),
            "expires_at": format_ts(self.expires_at),
        }
        head_json = json.dumps(head, separators=(",", ":"), ensure_ascii=False)
        return head_json[:-1] + ',"payload":' + self.payload_raw + "}"

    def envelope(self) -> dict[str, Any]:
        return json.loads(self.envelope_json())


@dataclass(frozen=True)
class DeadCommand:
    command_id: int
    vm_id: str
    seq: int
    request_id: str
    kind: str
    reason: str
    delivery_count: int


@dataclass
class FetchResult:
    messages: list[Command] = field(default_factory=list)
    dead: list[DeadCommand] = field(default_factory=list)


def _row_to_dead(row: Mapping[str, Any], reason: str) -> DeadCommand:
    return DeadCommand(row["nID"], row["sVMID"], row["nSeq"], row["sRequestID"], row["sKind"], reason,
                       row["nDeliveryCount"])


# ---------------------------------------------------------------------------
# enqueue
# ---------------------------------------------------------------------------


def allocate_seq(cur: Any, vm_id: str) -> int:
    """Next per-VM seq. Row-locks ``vm_command_seq`` until commit."""
    cur.execute(
        "INSERT INTO vm_command_seq (sVMID, nLastSeq) VALUES (%s, 1) "
        "ON DUPLICATE KEY UPDATE nLastSeq = nLastSeq + 1",
        (vm_id,),
    )
    cur.execute("SELECT nLastSeq FROM vm_command_seq WHERE sVMID = %s FOR UPDATE", (vm_id,))
    return int(cur.fetchone()["nLastSeq"])


def enqueue(
    cur: Any,
    vm_id: str,
    kind: str,
    payload: Mapping[str, Any],
    *,
    request_id: str,
    vm: Mapping[str, Any] | None = None,
    expires_at: datetime | None = None,
    created_by: str | None = None,
    now: float | None = None,
) -> Command:
    """Insert one command for ``vm_id`` inside the caller's transaction.

    Format checks only: which ``kind`` values are meaningful is rest-api policy
    (plan §7), so anything matching :data:`states.COMMAND_KIND_RE` is accepted.
    """
    if not VM_ID_RE.match(vm_id):
        raise ValueError(f"invalid vm_id {vm_id!r}")
    if not REQUEST_ID_RE.match(request_id):
        raise ValueError(f"invalid request id {request_id!r}")
    if not COMMAND_KIND_RE.match(kind):
        raise ValueError(f"invalid command kind {kind!r}")
    issued_at = utc_datetime(time.time() if now is None else now)
    seq = allocate_seq(cur, vm_id)
    message_id = str(uuid.uuid4())
    raw = serialize_payload(payload)
    cur.execute(
        "INSERT INTO vm_command "
        "(sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload, tVM, sCreatedBy, dtIssuedAt, dtExpiresAt) "
        "VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
        (vm_id, seq, request_id, kind, message_id, raw,
         json.dumps(dict(vm), separators=(",", ":"), ensure_ascii=False, sort_keys=True) if vm else None,
         created_by, issued_at, expires_at),
    )
    return Command(cur.lastrowid, vm_id, seq, request_id, kind, message_id, raw, issued_at, expires_at, 0)


# ---------------------------------------------------------------------------
# fetch (lease)
# ---------------------------------------------------------------------------

_FETCH_SQL = (
    "SELECT nID, sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload, dtIssuedAt, dtExpiresAt, nDeliveryCount "
    "FROM vm_command "
    "WHERE sVMID = %s AND nSeq > %s AND dtAckedAt IS NULL AND dtDeadAt IS NULL "
    "AND (dtDeliveredAt IS NULL OR dtDeliveredAt <= %s) "
    "ORDER BY nSeq LIMIT %s "
    "FOR UPDATE SKIP LOCKED"
)


# **비파괴 조회.** `_FETCH_SQL` 과 조건은 같고 **`FOR UPDATE SKIP LOCKED` 가 없다** —
# 잠그지 않고, 호출하는 쪽도 `nDeliveryCount` 를 올리지 않으며 죽은 편지로 보내지도
# 않는다. 전달 시계(`dtDeliveredAt`)를 보지 않으므로 **이미 배달돼 VM 이 돌리고 있는
# 명령도 보인다** — 그것이 이 조회의 목적이다.
#
# **왜 필요한가.** agent 는 명령을 엄격히 직렬로 처리한다(`runner.go` 의 배치 루프).
# 그래서 백업이 도는 **30분 동안은 다음 명령을 집어가지 않는다** — 취소 명령이 큐에
# 들어와도 백업이 끝난 뒤에 받는다. 취소로서는 쓸모가 없다.
#
# **그렇다고 `/inbox` 를 폴링할 수는 없다.** `fetch` 는 호출마다
# `nDeliveryCount = nDeliveryCount + 1` 을 쓰고 상한이 `MAX_DELIVERIES = 10` 이다.
# 즉 **폴링 자체가 큐의 명령을 죽인다.** 그래서 읽기만 하는 길을 따로 둔다.
_PEEK_SQL = (
    "SELECT nID, sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload, dtIssuedAt, dtExpiresAt, nDeliveryCount "
    "FROM vm_command "
    "WHERE sVMID = %s AND nSeq > %s AND dtAckedAt IS NULL AND dtDeadAt IS NULL "
    "ORDER BY nSeq LIMIT %s"
)


def peek(pool: Any, vm_id: str, after_seq: int = 0, limit: int = DEFAULT_FETCH_LIMIT) -> list[dict]:
    """Read pending commands **without leasing them**. Never mutates a row.

    Returns raw rows ordered by ``nSeq``. Callers must not treat a row here as
    delivered - that is what :func:`fetch` is for.
    """
    if after_seq < 0:
        raise ValueError("after_seq must be >= 0")
    limit = max(1, min(int(limit), MAX_FETCH_LIMIT))

    def work(cur: Any) -> list[dict]:
        cur.execute(_PEEK_SQL, (vm_id, after_seq, limit))
        return list(cur.fetchall())

    return pool.run_in_transaction(work)


def fetch_in_cursor(cur: Any, vm_id: str, after_seq: int, limit: int, now: float) -> FetchResult:
    """Body of :func:`fetch`; ``cur`` must be in a READ COMMITTED transaction."""
    now_dt = utc_datetime(now)
    lease_expired_before = now_dt - timedelta(seconds=LEASE_SEC)
    result = FetchResult()
    for _ in range(5):  # dead rows consume LIMIT slots; look again a few times
        cur.execute(_FETCH_SQL, (vm_id, after_seq, lease_expired_before, limit - len(result.messages)))
        rows = cur.fetchall()
        if not rows:
            break
        deliver: list[dict] = []
        dead_this_round = 0
        for row in rows:
            reason = None
            if row["nDeliveryCount"] >= MAX_DELIVERIES:
                reason = DEAD_UNDELIVERABLE
            elif row["dtExpiresAt"] is not None and row["dtExpiresAt"] <= now_dt:
                reason = DEAD_EXPIRED
            if reason is None:
                deliver.append(row)
                continue
            dead_this_round += 1
            cur.execute("UPDATE vm_command SET dtDeadAt = %s, sDeadReason = %s WHERE nID = %s",
                        (now_dt, reason, row["nID"]))
            result.dead.append(_row_to_dead(row, reason))
        if deliver:
            ids = [r["nID"] for r in deliver]
            placeholders = ",".join(["%s"] * len(ids))
            cur.execute(
                f"UPDATE vm_command SET dtDeliveredAt = %s, nDeliveryCount = nDeliveryCount + 1 "
                f"WHERE nID IN ({placeholders})",
                (now_dt, *ids),
            )
            for r in deliver:
                result.messages.append(
                    Command(r["nID"], r["sVMID"], r["nSeq"], r["sRequestID"], r["sKind"], r["sMessageID"],
                            r["tPayload"], r["dtIssuedAt"], r["dtExpiresAt"], r["nDeliveryCount"] + 1))
        if len(result.messages) >= limit or dead_this_round == 0:
            break
    return result


def fetch(pool: Any, vm_id: str, after_seq: int = 0, limit: int = DEFAULT_FETCH_LIMIT, *,
          now: float | None = None) -> FetchResult:
    """Lease and return pending commands for ``vm_id`` (own READ COMMITTED transaction).

    Concurrent fetches for the same VM never receive the same row
    (``FOR UPDATE SKIP LOCKED``). Returns immediately; no long-poll wait.
    """
    if after_seq < 0:
        raise ValueError("after_seq must be >= 0")
    limit = max(1, min(int(limit), MAX_FETCH_LIMIT))
    now = time.time() if now is None else now
    return pool.run_in_transaction(
        lambda cur: fetch_in_cursor(cur, vm_id, after_seq, limit, now),
        isolation=dbmod.READ_COMMITTED,
    )


def has_deliverable(cur: Any, vm_id: str, after_seq: int, *, now: float | None = None) -> bool:
    """Cheap non-locking probe used by the long-poll loop before calling :func:`fetch`."""
    lease_expired_before = utc_datetime(time.time() if now is None else now) - timedelta(seconds=LEASE_SEC)
    cur.execute(
        "SELECT 1 AS x FROM vm_command WHERE sVMID = %s AND dtAckedAt IS NULL AND nSeq > %s "
        "AND dtDeadAt IS NULL AND (dtDeliveredAt IS NULL OR dtDeliveredAt <= %s) LIMIT 1",
        (vm_id, after_seq, lease_expired_before),
    )
    return cur.fetchone() is not None


def pending_count(cur: Any, vm_id: str) -> int:
    """Unacked, live commands for ``vm_id``."""
    cur.execute("SELECT COUNT(*) AS c FROM vm_command WHERE sVMID = %s AND dtAckedAt IS NULL AND dtDeadAt IS NULL",
                (vm_id,))
    return int(cur.fetchone()["c"])


# ---------------------------------------------------------------------------
# ack
# ---------------------------------------------------------------------------

_ACKED_COLUMNS = "nID, sVMID, nSeq, sRequestID, sKind, nDeliveryCount, dtDeadAt"


def load(cur: Any, command_id: int, *, lock: bool = False) -> dict | None:
    cur.execute(
        f"SELECT {_ACKED_COLUMNS}, dtAckedAt, dtDeliveredAt, sDeadReason FROM vm_command WHERE nID = %s"
        + (" FOR UPDATE" if lock else ""),
        (command_id,))
    return cur.fetchone()


def ack(cur: Any, command_id: int, *, now: float | None = None) -> dict | None:
    """Mark one command acked by id. Returns the row when it is newly acked, else ``None``.

    Idempotent: a second ack of the same command returns ``None`` so the caller
    does not enqueue a second report (the UNIQUE key would refuse it anyway).
    The caller must have checked that the row belongs to the requesting VM.
    """
    now_dt = utc_datetime(time.time() if now is None else now)
    cur.execute(
        "UPDATE vm_command SET dtAckedAt = %s, sAckMode = 'explicit' WHERE nID = %s AND dtAckedAt IS NULL",
        (now_dt, command_id))
    if cur.rowcount != 1:
        return None
    cur.execute(f"SELECT {_ACKED_COLUMNS} FROM vm_command WHERE nID = %s", (command_id,))
    return cur.fetchone()


def implicit_ack(cur: Any, vm_id: str, after_seq: int, *, now: float | None = None) -> list[dict]:
    """``inbox?after=N`` acknowledges every unacked live command with ``seq <= N``
    **that was actually delivered**.

    Recorded with ``sAckMode='implicit'`` so it can be told apart from
    ``POST /inbox/ack``. Returns the rows that were newly acknowledged.

    **Why ``nDeliveryCount > 0``.** The contract defines ``after`` as the seq of
    the last command the agent has *finished processing*, never the last one it
    received (agent ``internal/state/inbox.go:14-15``, contract v3 §2). A command
    that was never handed out cannot have been processed, so acknowledging it on
    the strength of a cursor alone is always wrong.

    Without the guard a **stale cursor silently buries new commands**. Measured
    2026-12-04: an agent was re-pointed at a different management VM without
    clearing ``state/inbox.json``, so it polled the new backend with the old
    backend's ``after=1009``. The new backend's ``backup.start`` was ``seq=1``,
    and this query acknowledged it **without ever delivering it**
    (``dtAckedAt`` set, ``nDeliveryCount=0``, ``sAckMode='implicit'``). The
    migration then sat in ``imaging`` forever and **not one error line was
    written anywhere** - the command had been "handled" as far as the queue knew.

    The same hole has a second entrance with no backend change at all: when a
    VM's rows are all gone the sweeper drops its ``vm_command_seq`` row, the next
    command comes out as ``seq=1``, and the agent's remembered cursor buries that
    one too (HANDOFF §1.2 92). One condition closes both doors.

    **Clamping the cursor instead does not work.** Capping ``after_seq`` at the
    VM's highest existing seq leaves 1009 -> 1 in the case above, and ``seq <= 1``
    still swallows the row.

    Peeking is safe to exclude: ``GET /inbox/peek`` deliberately does not bump
    ``nDeliveryCount`` (see ``_PEEK_SQL``), and nothing is ever executed from it -
    the cancel watch is its only caller and it acknowledges what it finds
    **explicitly**, through ``POST /inbox/ack`` (agent
    ``internal/agent/cancelwatch.go:55-58``). So no command the agent legitimately
    finished is left unacknowledged by this guard.
    """
    if after_seq <= 0:
        return []
    now_dt = utc_datetime(time.time() if now is None else now)
    cur.execute(
        f"SELECT {_ACKED_COLUMNS} FROM vm_command WHERE sVMID = %s AND dtAckedAt IS NULL AND nSeq <= %s "
        "AND dtDeadAt IS NULL AND nDeliveryCount > 0 ORDER BY nSeq FOR UPDATE",
        (vm_id, after_seq))
    rows = list(cur.fetchall())
    if not rows:
        return []
    placeholders = ",".join(["%s"] * len(rows))
    cur.execute(
        f"UPDATE vm_command SET dtAckedAt = %s, sAckMode = 'implicit' WHERE nID IN ({placeholders}) "
        "AND dtAckedAt IS NULL",
        (now_dt, *[r["nID"] for r in rows]))
    return rows


# ---------------------------------------------------------------------------
# dead-lettering
# ---------------------------------------------------------------------------


def mark_dead(cur: Any, command_id: int, reason: str, *, now: float | None = None) -> dict | None:
    """Dead-letter one live command. Returns the row when it was newly marked, else ``None``."""
    now_dt = utc_datetime(time.time() if now is None else now)
    cur.execute(
        "UPDATE vm_command SET dtDeadAt = %s, sDeadReason = %s "
        "WHERE nID = %s AND dtDeadAt IS NULL AND dtAckedAt IS NULL",
        (now_dt, reason, command_id))
    if cur.rowcount != 1:
        return None
    cur.execute(f"SELECT {_ACKED_COLUMNS} FROM vm_command WHERE nID = %s", (command_id,))
    return cur.fetchone()


def cancel(cur: Any, command_id: int, *, now: float | None = None) -> dict | None:
    """``POST /api/v1/commands/{id}/cancel``: dead-letter with reason ``cancelled``."""
    return mark_dead(cur, command_id, DEAD_CANCELLED, now=now)


def scan_undeliverable(cur: Any, limit: int) -> list[dict]:
    """Live commands whose lease expired and that hit ``MAX_DELIVERIES`` (sweeper ``redeliver``).

    A command below the limit needs nothing from the sweeper: its expired lease
    already makes it visible to the next :func:`fetch`.
    """
    cur.execute(
        f"SELECT {_ACKED_COLUMNS} FROM vm_command WHERE dtAckedAt IS NULL AND dtDeadAt IS NULL "
        "AND nDeliveryCount >= %s AND dtDeliveredAt IS NOT NULL "
        "AND dtDeliveredAt <= UTC_TIMESTAMP(3) - INTERVAL %s SECOND ORDER BY nID LIMIT %s",
        (MAX_DELIVERIES, LEASE_SEC, limit))
    return list(cur.fetchall())


def scan_expired(cur: Any, limit: int) -> list[dict]:
    """Live commands past their ttl (sweeper ``expire``)."""
    cur.execute(
        f"SELECT {_ACKED_COLUMNS} FROM vm_command WHERE dtAckedAt IS NULL AND dtDeadAt IS NULL "
        "AND dtExpiresAt IS NOT NULL AND dtExpiresAt <= UTC_TIMESTAMP(3) ORDER BY dtExpiresAt LIMIT %s",
        (limit,))
    return list(cur.fetchall())


def status_of(row: Mapping[str, Any]) -> str:
    """Derived status for ``GET /api/v1/commands`` (see ``states.COMMAND_STATUSES``)."""
    if row["dtDeadAt"] is not None:
        return "dead"
    if row["dtAckedAt"] is not None:
        return "acked"
    if row["dtDeliveredAt"] is not None:
        return "delivered"
    return "pending"
