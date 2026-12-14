"""The sweeper's four items against the real schema (plan §1.3).

``redeliver`` · ``expire`` · ``report_retry`` · ``cleanup`` - and the named
lock that keeps a second instance from running a round at the same time.
"""

from __future__ import annotations

import time
import uuid

import pytest

from mig_mq_server.core import commands, report
from mig_mq_server.core.config import RestApiConfig, SweepItem
from mig_mq_server.core.states import DEAD_EXPIRED, DEAD_UNDELIVERABLE, REPORT_DEAD, REPORT_DELIVERED
from mig_mq_server.tests.test_schema_db import cfg, mariadb, migrated, pool  # noqa: F401  (fixtures)
from mig_mq_server.workers.sweeper import Sweeper, SweepSettings

NOW = 1_800_000_000


# --- helpers shared with other modules -------------------------------------------


def make_sweeper(pool, *, client=None, settings=None, **kw) -> Sweeper:
    return Sweeper(pool, settings=settings or SweepSettings(), client=client,
                   items={k: SweepItem(1, 500) for k in Sweeper.ITEMS}, **kw)


def sweep(sweeper: Sweeper, *items: str) -> dict:
    return sweeper.run_once(force=True, only=items or None)


class FakeClient:
    """Stands in for ``report.ReportClient``; records bodies and replays scripted outcomes."""

    def __init__(self, *outcomes):
        self.outcomes = list(outcomes)
        self.sent: list[dict] = []

    def send(self, body):
        self.sent.append(body)
        outcome = self.outcomes.pop(0) if self.outcomes else 202
        if isinstance(outcome, Exception):
            raise outcome
        return outcome


def vm_id() -> str:
    return f"vm-{uuid.uuid4().hex[:10]}"


def put(pool, vm=None, *, kind="noop", ttl_past=False, now=NOW):
    # the sweeper compares against the DB clock, so an "expired" ttl must be behind real time
    expires_at = commands.utc_datetime(time.time() - 60) if ttl_past else None
    return pool.run_in_transaction(lambda cur: commands.enqueue(
        cur, vm or vm_id(), kind, {"n": 1}, request_id=f"req-{uuid.uuid4().hex[:8]}",
        expires_at=expires_at, now=now))


def row(pool, cid):
    return pool.run_in_transaction(lambda cur: commands.load(cur, cid))


def reports(pool, cid):
    return pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT * FROM command_report WHERE nCommandID=%s ORDER BY nID", (cid,)),
        list(cur.fetchall()))[1])


@pytest.fixture(autouse=True)
def clean(pool):
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM vm_command"))
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM vm_command_seq"))
    yield


# --- item inventory ----------------------------------------------------------------


def test_the_sweeper_has_exactly_four_items(pool):
    assert Sweeper.ITEMS == ("redeliver", "expire", "report_retry", "cleanup")
    assert set(make_sweeper(pool)._scans) == set(Sweeper.ITEMS)


# --- redeliver ----------------------------------------------------------------------


def test_redeliver_leaves_a_command_with_attempts_left_alone(pool):
    """An expired lease is enough on its own: the next inbox pull picks the command up."""
    vm = vm_id()
    cmd = put(pool, vm)
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET nDeliveryCount = 3, dtDeliveredAt = UTC_TIMESTAMP(3) - INTERVAL %s SECOND "
        "WHERE nID=%s", (commands.LEASE_SEC + 5, cmd.command_id)))
    assert sweep(make_sweeper(pool), "redeliver")["redeliver"] == 0
    assert row(pool, cmd.command_id)["dtDeadAt"] is None
    assert len(commands.fetch(pool, vm, 0, 10).messages) == 1     # still deliverable


def test_redeliver_dead_letters_an_exhausted_command_and_reports_it(pool):
    cmd = put(pool)
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET nDeliveryCount = %s, dtDeliveredAt = UTC_TIMESTAMP(3) - INTERVAL %s SECOND "
        "WHERE nID=%s", (commands.MAX_DELIVERIES, commands.LEASE_SEC + 5, cmd.command_id)))
    assert sweep(make_sweeper(pool), "redeliver")["redeliver"] == 1
    assert row(pool, cmd.command_id)["sDeadReason"] == DEAD_UNDELIVERABLE
    (rep,) = reports(pool, cmd.command_id)
    assert rep["sEvent"] == REPORT_DEAD and '"reason":"undeliverable"' in rep["tBody"]
    # running again changes nothing and does not duplicate the report
    assert sweep(make_sweeper(pool), "redeliver")["redeliver"] == 0
    assert len(reports(pool, cmd.command_id)) == 1


def test_redeliver_waits_for_the_lease_of_the_last_attempt(pool):
    cmd = put(pool)
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET nDeliveryCount = %s, dtDeliveredAt = UTC_TIMESTAMP(3) WHERE nID=%s",
        (commands.MAX_DELIVERIES, cmd.command_id)))
    assert sweep(make_sweeper(pool), "redeliver")["redeliver"] == 0   # the VM may still be working on it


# --- expire -------------------------------------------------------------------------


def test_expire_dead_letters_a_command_past_its_ttl(pool):
    expired = put(pool, ttl_past=True)
    alive = put(pool)
    assert sweep(make_sweeper(pool), "expire")["expire"] == 1
    assert row(pool, expired.command_id)["sDeadReason"] == DEAD_EXPIRED
    assert row(pool, alive.command_id)["dtDeadAt"] is None
    (rep,) = reports(pool, expired.command_id)
    assert rep["sEvent"] == REPORT_DEAD and '"reason":"expired"' in rep["tBody"]


def test_expire_skips_commands_that_were_already_acked(pool):
    vm = vm_id()
    cmd = put(pool, vm, ttl_past=True)
    pool.run_in_transaction(lambda cur: commands.ack(cur, cmd.command_id))
    assert sweep(make_sweeper(pool), "expire")["expire"] == 0
    assert row(pool, cmd.command_id)["dtDeadAt"] is None


# --- report_retry -------------------------------------------------------------------


def _queue_report(pool, event=REPORT_DELIVERED, reason=None):
    cmd = put(pool)
    r = row(pool, cmd.command_id)
    rid = pool.run_in_transaction(lambda cur: report.enqueue_report(cur, r, event, reason=reason))
    return cmd, rid


def test_report_retry_is_a_no_op_without_a_configured_rest_api(pool):
    _queue_report(pool)
    result = sweep(make_sweeper(pool), "report_retry")["report_retry"]
    assert result == {"sent": 0, "retry": 0, "dead": 0, "skipped": 1}


def test_report_retry_sends_and_marks_sent(pool):
    cmd, rid = _queue_report(pool)
    client = FakeClient(202)
    assert sweep(make_sweeper(pool, client=client), "report_retry")["report_retry"]["sent"] == 1
    assert client.sent[0]["command_id"] == cmd.command_id
    assert client.sent[0]["event"] == "delivered"
    (rep,) = reports(pool, cmd.command_id)
    assert rep["sStatus"] == "sent" and rep["nLastStatus"] == 202 and rep["dtSentAt"] is not None
    # a sent report is not sent again
    assert sweep(make_sweeper(pool, client=FakeClient()), "report_retry")["report_retry"]["sent"] == 0


def test_report_retry_kills_a_4xx_immediately(pool):
    cmd, _ = _queue_report(pool)
    client = FakeClient(report.PermanentError("HTTP 400: bad body", status=400))
    assert sweep(make_sweeper(pool, client=client), "report_retry")["report_retry"]["dead"] == 1
    (rep,) = reports(pool, cmd.command_id)
    assert rep["sStatus"] == "dead" and rep["nLastStatus"] == 400 and rep["nAttemptCount"] == 1


def test_report_retry_backs_off_on_5xx_then_gives_up(pool):
    cmd, _ = _queue_report(pool)
    settings = SweepSettings(restapi=RestApiConfig(url="http://rest-api", token="t", max_attempts=3,
                                                   backoff_base_sec=1, backoff_max_sec=1))
    boom = report.TransientError("HTTP 503: down", status=503)
    for attempt in (1, 2):
        client = FakeClient(boom)
        assert sweep(make_sweeper(pool, client=client, settings=settings),
                     "report_retry")["report_retry"]["retry"] == 1
        (rep,) = reports(pool, cmd.command_id)
        assert rep["sStatus"] == "pending" and rep["nAttemptCount"] == attempt
        # the backoff is in the future, so an immediate second round skips it
        assert sweep(make_sweeper(pool, client=FakeClient(boom), settings=settings),
                     "report_retry")["report_retry"] == {"sent": 0, "retry": 0, "dead": 0, "skipped": 0}
        pool.run_in_transaction(lambda cur: cur.execute(
            "UPDATE command_report SET dtNextAttemptAt = UTC_TIMESTAMP(3) WHERE nCommandID=%s", (cmd.command_id,)))
    assert sweep(make_sweeper(pool, client=FakeClient(boom), settings=settings),
                 "report_retry")["report_retry"]["dead"] == 1
    (rep,) = reports(pool, cmd.command_id)
    assert rep["sStatus"] == "dead" and rep["nAttemptCount"] == 3


def test_report_retry_never_writes_the_token_into_the_row(pool):
    cmd, _ = _queue_report(pool)
    token = "super-secret-token"
    client = FakeClient(report.TransientError("HTTP 502: upstream said no", status=502))
    settings = SweepSettings(restapi=RestApiConfig(url="http://rest-api", token=token))
    sweep(make_sweeper(pool, client=client, settings=settings), "report_retry")
    (rep,) = reports(pool, cmd.command_id)
    assert token not in (rep["sLastError"] or "")


def test_report_retry_truncates_a_long_error(pool):
    cmd, _ = _queue_report(pool)
    client = FakeClient(report.TransientError("x" * 5000, status=500))
    sweep(make_sweeper(pool, client=client), "report_retry")
    (rep,) = reports(pool, cmd.command_id)
    assert len(rep["sLastError"]) <= report.MAX_ERROR_CHARS


# --- cleanup ------------------------------------------------------------------------


def _age(pool, cid, days):
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET dtAckedAt = UTC_TIMESTAMP(3) - INTERVAL %s DAY, sAckMode='explicit' WHERE nID=%s",
        (days, cid)))


def test_cleanup_deletes_old_finished_commands_and_their_reports(pool):
    old = put(pool)
    r = row(pool, old.command_id)
    pool.run_in_transaction(lambda cur: report.enqueue_report(cur, r, REPORT_DELIVERED))
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE command_report SET sStatus='sent', dtSentAt=UTC_TIMESTAMP(3) WHERE nCommandID=%s",
        (old.command_id,)))
    _age(pool, old.command_id, 40)
    recent = put(pool)
    _age(pool, recent.command_id, 1)

    result = sweep(make_sweeper(pool, settings=SweepSettings(command_retention_days=30)), "cleanup")["cleanup"]
    assert result["commands"] == 1
    assert row(pool, old.command_id) is None and row(pool, recent.command_id) is not None
    assert reports(pool, old.command_id) == []     # ON DELETE CASCADE


def test_cleanup_keeps_a_command_whose_report_was_never_delivered(pool):
    """The rest-api may be down for longer than the retention; a pending report pins its command."""
    stuck = put(pool)
    r = row(pool, stuck.command_id)
    pool.run_in_transaction(lambda cur: report.enqueue_report(cur, r, REPORT_DELIVERED))
    _age(pool, stuck.command_id, 100)
    result = sweep(make_sweeper(pool, settings=SweepSettings(command_retention_days=30)), "cleanup")["cleanup"]
    assert result["commands"] == 0
    assert row(pool, stuck.command_id) is not None


def test_cleanup_keeps_unfinished_commands_however_old(pool):
    cmd = put(pool)
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET dtIssuedAt = UTC_TIMESTAMP(3) - INTERVAL 400 DAY WHERE nID=%s", (cmd.command_id,)))
    sweep(make_sweeper(pool, settings=SweepSettings(command_retention_days=1)), "cleanup")
    assert row(pool, cmd.command_id) is not None


def test_cleanup_removes_sequence_rows_of_vms_with_no_commands(pool):
    vm = vm_id()
    cmd = put(pool, vm)

    def seqs(cur):
        cur.execute("SELECT COUNT(*) AS c FROM vm_command_seq WHERE sVMID=%s", (vm,))
        return cur.fetchone()["c"]

    assert pool.run_in_transaction(seqs) == 1
    sweep(make_sweeper(pool), "cleanup")
    assert pool.run_in_transaction(seqs) == 1     # the command is still there
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM vm_command WHERE nID=%s", (cmd.command_id,)))
    assert sweep(make_sweeper(pool), "cleanup")["cleanup"]["sequences"] == 1
    assert pool.run_in_transaction(seqs) == 0


def test_cleanup_applies_the_security_event_retention(pool):
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM security_event"))
    pool.run_in_transaction(lambda cur: cur.execute(
        "INSERT INTO security_event (dtCreatedAt, dtLastAt, sType, sReason) VALUES "
        "(UTC_TIMESTAMP(3) - INTERVAL 200 DAY, UTC_TIMESTAMP(3) - INTERVAL 200 DAY, 'api_forbidden', 'old'), "
        "(UTC_TIMESTAMP(3), UTC_TIMESTAMP(3), 'api_forbidden', 'new')"))
    result = sweep(make_sweeper(pool, settings=SweepSettings(security_event_retention_days=90)),
                   "cleanup")["cleanup"]
    assert result["security_events"] == 1
    remaining = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sReason FROM security_event"), list(cur.fetchall()))[1]
    )
    assert [r["sReason"] for r in remaining] == ["new"]


# --- the round itself ----------------------------------------------------------------


def test_only_one_instance_runs_a_round(pool, cfg):
    from mig_mq_server.core import db as dbmod

    other_pool = dbmod.ConnectionPool(cfg, max_size=2)
    try:
        first, second = make_sweeper(pool), make_sweeper(other_pool)
        blocked = {}

        def hook():
            blocked["result"] = second.run_once(force=True)

        first.round_hook = hook
        assert first.run_once(force=True) is not None
        assert blocked["result"] is None       # the second instance skipped the round
    finally:
        other_pool.close()


def test_a_failing_item_does_not_stop_the_others(pool, caplog):
    sweeper = make_sweeper(pool)
    sweeper._scans["expire"] = lambda batch: (_ for _ in ()).throw(RuntimeError("boom"))
    with caplog.at_level("ERROR", logger="mig_mq_server.workers.sweeper"):
        result = sweeper.run_once(force=True)
    assert result["expire"].startswith("error: RuntimeError")
    assert isinstance(result["redeliver"], int) and isinstance(result["cleanup"], dict)


def test_items_respect_their_interval(pool):
    sweeper = Sweeper(pool, items={k: SweepItem(3600, 10) for k in Sweeper.ITEMS})
    assert set(sweeper.run_once()) == set(Sweeper.ITEMS)   # first round: everything is due
    assert sweeper.run_once() == {}                        # nothing due yet
    assert set(sweeper.run_once(force=True)) == set(Sweeper.ITEMS)
