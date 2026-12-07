"""``core/commands.py`` against the real schema (plan §5).

Covers what the queue promises: per-VM ordering, at-least-once delivery with a
lease, explicit and implicit ack, ttl expiry, dead-lettering after
``MAX_DELIVERIES``, cancellation, and that two concurrent fetches never hand
the same command to two readers.
"""

from __future__ import annotations

import time
import uuid

import pytest

from mig_mq_server.core import commands
from mig_mq_server.core.states import DEAD_CANCELLED, DEAD_EXPIRED, DEAD_UNDELIVERABLE
from mig_mq_server.tests.test_schema_db import cfg, mariadb, migrated, pool  # noqa: F401  (fixtures)

NOW = 1_800_000_000


def vm() -> str:
    return f"vm-{uuid.uuid4().hex[:10]}"


def req() -> str:
    return f"req-{uuid.uuid4().hex[:10]}"


def put(pool, vm_id, kind="noop", payload=None, *, request_id=None, ttl=None, now=NOW, **kw):
    expires_at = commands.utc_datetime(now + ttl) if ttl else None
    return pool.run_in_transaction(
        lambda cur: commands.enqueue(cur, vm_id, kind, payload or {"n": 1}, request_id=request_id or req(),
                                     expires_at=expires_at, now=now, **kw))


def row(pool, command_id):
    return pool.run_in_transaction(lambda cur: commands.load(cur, command_id))


# --- enqueue ---------------------------------------------------------------------


def test_seq_is_per_vm_and_monotonic(pool):
    a, b = vm(), vm()
    assert [put(pool, a).seq for _ in range(3)] == [1, 2, 3]
    assert [put(pool, b).seq for _ in range(2)] == [1, 2]    # a second VM starts at 1 again
    assert put(pool, a).seq == 4


def test_enqueue_stores_payload_bytes_and_vm_object(pool):
    vm_id = vm()
    payload = {"b": 2, "a": [1, {"z": None}]}
    cmd = put(pool, vm_id, payload=payload, vm={"id": vm_id, "name": "web-01", "ip": "10.0.0.7"})
    assert cmd.payload == payload
    env = cmd.envelope()
    assert env["schema"] == "mig.command.v1"
    assert env["payload"] == payload and env["vm_id"] == vm_id and env["command_id"] == cmd.command_id
    # the envelope splices the stored bytes in verbatim, it does not re-serialize
    assert cmd.payload_raw in cmd.envelope_json()
    stored = pool.run_in_transaction(
        lambda cur: (cur.execute("SELECT tVM FROM vm_command WHERE nID=%s", (cmd.command_id,)), cur.fetchone())[1])
    assert '"name":"web-01"' in stored["tVM"]


@pytest.mark.parametrize("kwargs", [
    {"vm_id": "bad id"},
    {"kind": "BadKind"},
    {"request_id": "-bad"},
])
def test_enqueue_rejects_malformed_identifiers(pool, kwargs):
    vm_id = kwargs.pop("vm_id", None) or vm()
    with pytest.raises(ValueError):
        pool.run_in_transaction(lambda cur: commands.enqueue(
            cur, vm_id, kwargs.get("kind", "noop"), {}, request_id=kwargs.get("request_id", req())))


def test_rolled_back_enqueue_rolls_the_counter_back_too(pool):
    """The counter lives in the caller's transaction, so a failed enqueue leaves no hole."""
    vm_id = vm()
    assert put(pool, vm_id).seq == 1

    class Boom(Exception):
        pass

    with pytest.raises(Boom):
        def work(cur):
            commands.enqueue(cur, vm_id, "noop", {}, request_id=req())
            raise Boom()
        pool.run_in_transaction(work)
    assert put(pool, vm_id).seq == 2
    assert pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT nLastSeq FROM vm_command_seq WHERE sVMID=%s", (vm_id,)),
        cur.fetchone())[1]["nLastSeq"]) == 2


def test_concurrent_enqueue_never_reuses_a_seq(pool, cfg):
    """The counter row is locked until commit, so two writers serialize instead of colliding."""
    from concurrent.futures import ThreadPoolExecutor

    from mig_mq_server.core import db as dbmod

    vm_id = vm()
    other = dbmod.ConnectionPool(cfg, max_size=4)
    try:
        with ThreadPoolExecutor(max_workers=4) as ex:
            futures = [ex.submit(put, other if i % 2 else pool, vm_id) for i in range(12)]
            seqs = sorted(f.result().seq for f in futures)
    finally:
        other.close()
    assert seqs == list(range(1, 13))


# --- fetch / lease ---------------------------------------------------------------


def test_fetch_returns_in_seq_order_and_leases(pool):
    vm_id = vm()
    ids = [put(pool, vm_id, now=NOW).command_id for _ in range(3)]
    got = commands.fetch(pool, vm_id, 0, 10, now=NOW)
    assert [m.command_id for m in got.messages] == ids
    assert [m.seq for m in got.messages] == [1, 2, 3]
    assert all(m.delivery_count == 1 for m in got.messages)
    # still leased: an immediate second fetch sees nothing
    assert commands.fetch(pool, vm_id, 0, 10, now=NOW).messages == []


def test_lease_expiry_redelivers(pool):
    vm_id = vm()
    put(pool, vm_id, now=NOW)
    assert len(commands.fetch(pool, vm_id, 0, 10, now=NOW).messages) == 1
    assert commands.fetch(pool, vm_id, 0, 10, now=NOW + commands.LEASE_SEC - 1).messages == []
    again = commands.fetch(pool, vm_id, 0, 10, now=NOW + commands.LEASE_SEC)
    assert len(again.messages) == 1 and again.messages[0].delivery_count == 2


def test_after_seq_filters_and_limit_caps(pool):
    vm_id = vm()
    for _ in range(5):
        put(pool, vm_id, now=NOW)
    got = commands.fetch(pool, vm_id, 2, 2, now=NOW)
    assert [m.seq for m in got.messages] == [3, 4]
    assert commands.fetch(pool, vm_id, 0, commands.MAX_FETCH_LIMIT + 50, now=NOW).messages != []
    with pytest.raises(ValueError):
        commands.fetch(pool, vm_id, -1)


def test_concurrent_fetch_never_hands_out_the_same_command(pool, cfg):
    from concurrent.futures import ThreadPoolExecutor

    from mig_mq_server.core import db as dbmod

    vm_id = vm()
    for _ in range(20):
        put(pool, vm_id, now=NOW)
    other = dbmod.ConnectionPool(cfg, max_size=2)
    try:
        with ThreadPoolExecutor(max_workers=2) as ex:
            futures = [ex.submit(commands.fetch, p, vm_id, 0, 20, now=NOW) for p in (pool, other)]
            seen = [m.command_id for f in futures for m in f.result().messages]
    finally:
        other.close()
    assert len(seen) == len(set(seen))    # SKIP LOCKED: no command goes to two readers


def test_dead_after_max_deliveries(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    for i in range(commands.MAX_DELIVERIES):
        got = commands.fetch(pool, vm_id, 0, 10, now=NOW + i * commands.LEASE_SEC)
        assert len(got.messages) == 1, i
    result = commands.fetch(pool, vm_id, 0, 10, now=NOW + commands.MAX_DELIVERIES * commands.LEASE_SEC)
    assert result.messages == []
    assert [(d.command_id, d.reason) for d in result.dead] == [(cmd.command_id, DEAD_UNDELIVERABLE)]
    assert row(pool, cmd.command_id)["sDeadReason"] == DEAD_UNDELIVERABLE


def test_expired_command_is_dead_lettered_on_fetch(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, ttl=60, now=NOW)
    result = commands.fetch(pool, vm_id, 0, 10, now=NOW + 61)
    assert result.messages == []
    assert [(d.command_id, d.reason) for d in result.dead] == [(cmd.command_id, DEAD_EXPIRED)]


def test_dead_rows_do_not_block_the_live_ones_behind_them(pool):
    vm_id = vm()
    expired = [put(pool, vm_id, ttl=1, now=NOW).command_id for _ in range(3)]
    alive = put(pool, vm_id, now=NOW).command_id
    result = commands.fetch(pool, vm_id, 0, 2, now=NOW + 10)   # limit smaller than the dead run
    assert [m.command_id for m in result.messages] == [alive]
    assert {d.command_id for d in result.dead} == set(expired)


def test_has_deliverable_and_pending_count(pool):
    vm_id = vm()
    assert pool.run_in_transaction(lambda cur: commands.has_deliverable(cur, vm_id, 0, now=NOW)) is False
    cmd = put(pool, vm_id, now=NOW)
    assert pool.run_in_transaction(lambda cur: commands.has_deliverable(cur, vm_id, 0, now=NOW)) is True
    assert pool.run_in_transaction(lambda cur: commands.pending_count(cur, vm_id)) == 1
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    assert pool.run_in_transaction(lambda cur: commands.has_deliverable(cur, vm_id, 0, now=NOW)) is False
    pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW))
    assert pool.run_in_transaction(lambda cur: commands.pending_count(cur, vm_id)) == 0


# --- ack -------------------------------------------------------------------------


def test_ack_is_idempotent_and_marked_explicit(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    first = pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW))
    assert first is not None and first["nSeq"] == 1
    assert pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW)) is None
    assert row(pool, cmd.command_id)["dtAckedAt"] is not None
    assert pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sAckMode FROM vm_command WHERE nID=%s", (cmd.command_id,)),
        cur.fetchone())[1]["sAckMode"]) == "explicit"


def test_acked_command_is_not_delivered_again(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW))
    assert commands.fetch(pool, vm_id, 0, 10, now=NOW + 10 * commands.LEASE_SEC).messages == []


def test_implicit_ack_covers_everything_up_to_after_seq(pool):
    vm_id = vm()
    ids = [put(pool, vm_id, now=NOW).command_id for _ in range(4)]
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    acked = pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 2, now=NOW))
    assert [r["nID"] for r in acked] == ids[:2]
    assert all(row(pool, i)["dtAckedAt"] is not None for i in ids[:2])
    assert all(row(pool, i)["dtAckedAt"] is None for i in ids[2:])
    # idempotent
    assert pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 2, now=NOW)) == []
    assert pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 0, now=NOW)) == []


def test_implicit_ack_skips_dead_commands(pool):
    vm_id = vm()
    dead = put(pool, vm_id, ttl=1, now=NOW)
    live = put(pool, vm_id, now=NOW)
    commands.fetch(pool, vm_id, 0, 10, now=NOW + 10)    # dead-letters the expired one
    acked = pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 5, now=NOW))
    assert [r["nID"] for r in acked] == [live.command_id]
    assert row(pool, dead.command_id)["dtAckedAt"] is None


def test_implicit_ack_never_acks_a_command_that_was_not_delivered(pool):
    """A cursor alone must not close a command the agent never received.

    `after` means "finished processing" (contract v3 §2), so an undelivered
    command cannot be covered by it no matter how high the cursor is.
    """
    vm_id = vm()
    undelivered = put(pool, vm_id, now=NOW)
    # No fetch(): nDeliveryCount stays 0.
    assert row(pool, undelivered.command_id)["nDeliveryCount"] == 0

    acked = pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 9999, now=NOW))
    assert acked == []
    assert row(pool, undelivered.command_id)["dtAckedAt"] is None

    # Once it really is delivered, the same cursor closes it.
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    acked = pool.run_in_transaction(lambda cur: commands.implicit_ack(cur, vm_id, 9999, now=NOW))
    assert [r["nID"] for r in acked] == [undelivered.command_id]


def test_a_stale_cursor_from_another_backend_does_not_bury_seq_1(pool):
    """The 2026-12-04 incident, as a test.

    An agent re-pointed at a different management VM kept `state/inbox.json`,
    so it polled the new backend with the old one's `after=1009`. The new
    backend's first command was `seq=1` and had not been delivered yet; it used
    to be acknowledged on the spot, which left the migration pending in
    `imaging` forever with no error line anywhere.
    """
    vm_id = vm()
    first = put(pool, vm_id, now=NOW)            # seq 1 on the new backend
    stale_cursor = 1009                          # carried over from the old one

    acked = pool.run_in_transaction(
        lambda cur: commands.implicit_ack(cur, vm_id, stale_cursor, now=NOW))
    assert acked == []

    r = row(pool, first.command_id)
    assert r["dtAckedAt"] is None, "a stale cursor buried an undelivered command"
    assert r["sAckMode"] is None

    # It is still deliverable, which is the whole point.
    delivered = commands.fetch(pool, vm_id, 0, 10, now=NOW)
    assert [c.command_id for c in delivered.messages] == [first.command_id]


# --- dead-lettering / cancel ------------------------------------------------------


def test_cancel_marks_dead_and_stops_delivery(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    cancelled = pool.run_in_transaction(lambda cur: commands.cancel(cur, cmd.command_id, now=NOW))
    assert cancelled is not None
    assert row(pool, cmd.command_id)["sDeadReason"] == DEAD_CANCELLED
    assert commands.fetch(pool, vm_id, 0, 10, now=NOW).messages == []
    # idempotent: a second cancel changes nothing
    assert pool.run_in_transaction(lambda cur: commands.cancel(cur, cmd.command_id, now=NOW)) is None


def test_cancel_refuses_an_acked_command(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW))
    assert pool.run_in_transaction(lambda cur: commands.cancel(cur, cmd.command_id, now=NOW)) is None
    assert row(pool, cmd.command_id)["dtDeadAt"] is None


# --- sweeper scans ----------------------------------------------------------------


def test_scan_undeliverable_only_returns_exhausted_expired_leases(pool):
    vm_id = vm()
    fresh = put(pool, vm_id, now=NOW)
    commands.fetch(pool, vm_id, 0, 10, now=time.time())          # one delivery, live lease
    exhausted = put(pool, vm_id, now=NOW)
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET nDeliveryCount = %s, dtDeliveredAt = UTC_TIMESTAMP(3) - INTERVAL %s SECOND "
        "WHERE nID = %s", (commands.MAX_DELIVERIES, commands.LEASE_SEC + 5, exhausted.command_id)))
    found = pool.run_in_transaction(lambda cur: commands.scan_undeliverable(cur, 50))
    ids = {r["nID"] for r in found}
    assert exhausted.command_id in ids and fresh.command_id not in ids


def test_scan_expired_only_returns_live_past_ttl(pool):
    vm_id = vm()
    no_ttl = put(pool, vm_id, now=NOW)
    future = put(pool, vm_id, ttl=3600, now=time.time())
    past = put(pool, vm_id, ttl=1, now=time.time() - 60)
    found = {r["nID"] for r in pool.run_in_transaction(lambda cur: commands.scan_expired(cur, 50))}
    assert past.command_id in found
    assert no_ttl.command_id not in found and future.command_id not in found


def test_status_of(pool):
    vm_id = vm()
    cmd = put(pool, vm_id, now=NOW)
    assert commands.status_of(row(pool, cmd.command_id)) == "pending"
    commands.fetch(pool, vm_id, 0, 10, now=NOW)
    assert commands.status_of(row(pool, cmd.command_id)) == "delivered"
    pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id, now=NOW))
    assert commands.status_of(row(pool, cmd.command_id)) == "acked"
    other = put(pool, vm_id, now=NOW)
    pool.run_in_transaction(lambda cur: commands.cancel(cur, other.command_id, now=NOW))
    assert commands.status_of(row(pool, other.command_id)) == "dead"
