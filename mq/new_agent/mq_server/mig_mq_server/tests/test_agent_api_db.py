"""``/agent/v1`` against the real schema - the whole VM-facing surface.

That surface is two routes: ``GET /agent/v1/inbox`` and
``POST /agent/v1/inbox/ack``. Enrollment, heartbeat, events, output, logs,
modules and resources went to rest-api with the 2026-09-18 redesign, and the
old HMAC / fingerprint gate went with them (plan §1.2, §8).
"""

from __future__ import annotations

import threading
import time
import uuid

import pytest
from starlette.testclient import TestClient

from mig_mq_server.api.main import create_app
from mig_mq_server.core import commands
from mig_mq_server.core.config import ApiConfig
from mig_mq_server.tests.agent_client import VmClient
from mig_mq_server.tests.test_schema_db import cfg, mariadb, migrated, pool  # noqa: F401  (fixtures)

NOW = 1_800_000_000


@pytest.fixture(scope="module")
def api_config() -> ApiConfig:
    return ApiConfig(env="test", inbox_max_wait_sec=3, inbox_poll_interval_sec=0.05, version="9.9.9", build="42")


@pytest.fixture
def Api(pool, api_config):
    app = create_app(api_config, pool=pool)
    with TestClient(app) as client:
        yield client


@pytest.fixture
def vm(Api):
    return VmClient(Api, f"vm-{uuid.uuid4().hex[:10]}")


def put(pool, vm_id, kind="noop", payload=None, *, request_id=None, ttl=None, now=NOW):
    expires_at = commands.utc_datetime(now + ttl) if ttl else None
    return pool.run_in_transaction(
        lambda cur: commands.enqueue(cur, vm_id, kind, payload or {"n": 1},
                                     request_id=request_id or f"req-{uuid.uuid4().hex[:8]}",
                                     expires_at=expires_at, now=now))


def reports(pool, command_id):
    return pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sEvent, sStatus, tBody FROM command_report WHERE nCommandID=%s ORDER BY nID",
                    (command_id,)),
        list(cur.fetchall()))[1])


# --- the client gate ----------------------------------------------------------------


def test_health_reports_build_identity(Api):
    body = Api.get("/health").json()
    assert body == {"version": "9.9.9", "build": "42", "src_sha256": "unknown"}


def test_public_app_does_not_serve_the_rest_api_surface(Api):
    """Decision: /api/v1 lives only on the rest-api listener, so the proxy need not block it."""
    for path in ("/api/v1/commands", "/api/v1/api-keys", "/api/v1/security-events"):
        assert Api.get(path).status_code == 404
    assert Api.get("/internal/v1/runner/claim").status_code == 404


@pytest.mark.parametrize("headers,reason", [
    ({"X-MIG-Protocol": None}, "unsupported_protocol"),
    ({"X-MIG-Protocol": "2"}, "unsupported_protocol"),
    ({"User-Agent": "curl/8"}, "bad_user_agent"),
    ({"User-Agent": None}, "bad_user_agent"),
    ({"X-MIG-VM-ID": None}, "bad_vm_id"),
    ({"X-MIG-VM-ID": "bad vm id"}, "bad_vm_id"),
    ({"X-MIG-VM-ID": ""}, "bad_vm_id"),
])
def test_client_gate_rejections(vm, headers, reason):
    resp = vm.request("GET", "/agent/v1/inbox?wait=0", headers=headers)
    assert resp.status_code == 400 and resp.json()["reason"] == reason


def test_minimum_agent_version_enforced(pool):
    app = create_app(ApiConfig(env="test", min_agent_version="3.0.0"), pool=pool)
    with TestClient(app) as client:
        resp = VmClient(client, "vm-old", version="2.9.9").inbox()
        assert resp.status_code == 426
        assert resp.json()["min_agent_version"] == "3.0.0"
        assert VmClient(client, "vm-new", version="3.0.1").inbox().status_code == 200


def test_no_signature_is_required(vm):
    """The HMAC scheme is gone: a plain request with the three headers is enough (plan §8)."""
    resp = vm.inbox()
    assert resp.status_code == 200
    assert "Authorization" not in {k.title() for k in resp.request.headers}


# --- inbox --------------------------------------------------------------------------


def test_empty_inbox_returns_server_time_and_no_messages(vm):
    body = vm.inbox().json()
    assert body["messages"] == []
    assert body["server_time"].endswith("Z")


def test_inbox_delivers_in_order_with_the_payload_intact(vm, pool):
    payloads = [{"step": i, "nested": {"a": [1, 2]}} for i in range(3)]
    ids = [put(pool, vm.vm_id, kind="provision", payload=p).command_id for p in payloads]
    messages = vm.inbox().json()["messages"]
    assert [m["command_id"] for m in messages] == ids
    assert [m["seq"] for m in messages] == [1, 2, 3]
    assert [m["payload"] for m in messages] == payloads
    assert all(m["schema"] == "mig.command.v1" and m["kind"] == "provision" for m in messages)
    assert all(m["vm_id"] == vm.vm_id for m in messages)


def test_inbox_only_shows_this_vms_commands(vm, pool):
    mine = put(pool, vm.vm_id).command_id
    put(pool, f"vm-{uuid.uuid4().hex[:10]}")
    assert [m["command_id"] for m in vm.inbox().json()["messages"]] == [mine]


def test_inbox_limit_and_after(vm, pool):
    for _ in range(5):
        put(pool, vm.vm_id)
    assert [m["seq"] for m in vm.inbox(limit=2).json()["messages"]] == [1, 2]
    assert [m["seq"] for m in vm.inbox(after=3, limit=10).json()["messages"]] == [4, 5]


@pytest.mark.parametrize("query", ["after=-1", "after=x", "limit=abc", "wait=1.5"])
def test_inbox_rejects_malformed_query(vm, query):
    resp = vm.request("GET", f"/agent/v1/inbox?{query}")
    assert resp.status_code == 400 and resp.json()["reason"] == "bad_request"


def test_long_poll_returns_as_soon_as_a_command_arrives(vm, pool):
    started = time.monotonic()
    result = {}

    def late_enqueue():
        time.sleep(0.4)
        result["id"] = put(pool, vm.vm_id).command_id

    thread = threading.Thread(target=late_enqueue)
    thread.start()
    try:
        body = vm.inbox(wait=3).json()
    finally:
        thread.join()
    elapsed = time.monotonic() - started
    assert [m["command_id"] for m in body["messages"]] == [result["id"]]
    assert 0.3 < elapsed < 3.0       # woke up on the command, not on the deadline


def test_long_poll_wait_is_clamped_to_the_configured_maximum(vm):
    started = time.monotonic()
    assert vm.inbox(wait=600).json()["messages"] == []
    assert time.monotonic() - started < 10   # MIG_INBOX_MAX_WAIT_SEC = 3 in this fixture


def test_lease_hides_a_command_until_it_expires(vm, pool):
    put(pool, vm.vm_id)
    assert len(vm.inbox().json()["messages"]) == 1
    assert vm.inbox().json()["messages"] == []   # leased for LEASE_SEC


# --- ack ----------------------------------------------------------------------------


def test_ack_marks_delivered_and_queues_exactly_one_report(vm, pool):
    cmd = put(pool, vm.vm_id)
    (message,) = vm.inbox().json()["messages"]
    body = vm.ack(message["command_id"]).json()
    assert body == {"command_id": cmd.command_id, "seq": 1, "acked": True}
    rows = reports(pool, cmd.command_id)
    assert len(rows) == 1 and rows[0]["sEvent"] == "delivered" and rows[0]["sStatus"] == "pending"
    # acking twice must not enqueue a second report
    assert vm.ack(message["command_id"]).status_code == 200
    assert len(reports(pool, cmd.command_id)) == 1


def test_acked_command_is_not_redelivered(vm, pool):
    cmd = put(pool, vm.vm_id)
    vm.inbox()
    vm.ack(cmd.command_id)
    assert vm.inbox(after=0).json()["messages"] == []


def test_ack_of_a_foreign_command_is_403_and_audited(vm, pool):
    other_vm = f"vm-{uuid.uuid4().hex[:10]}"
    foreign = put(pool, other_vm)
    resp = vm.ack(foreign.command_id)
    assert resp.status_code == 403 and resp.json()["reason"] == "vm_id_mismatch"
    # the command is untouched and no report was queued for it
    assert pool.run_in_transaction(lambda cur: commands.load(cur, foreign.command_id))["dtAckedAt"] is None
    assert reports(pool, foreign.command_id) == []
    events = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sType, sReason, sVMID FROM security_event WHERE sType='vm_id_mismatch' "
                    "AND sVMID=%s", (vm.vm_id,)), list(cur.fetchall()))[1])
    assert events and events[0]["sReason"] == "ack_foreign_command"


def test_ack_of_an_unknown_command_is_404(vm):
    resp = vm.ack(10 ** 12)
    assert resp.status_code == 404 and resp.json()["reason"] == "unknown_command"


@pytest.mark.parametrize("body", [{}, {"command_id": 0}, {"command_id": -1}, {"command_id": "x"},
                                  {"command_id": True}, {"seq": 1}])
def test_ack_rejects_malformed_bodies(vm, body):
    resp = vm.request("POST", "/agent/v1/inbox/ack", json=body)
    assert resp.status_code == 400 and resp.json()["reason"] == "bad_request"


def test_ack_rejects_non_json(vm):
    resp = vm.request("POST", "/agent/v1/inbox/ack", content=b"not json",
                      headers={"Content-Type": "application/json"})
    assert resp.status_code == 400 and resp.json()["reason"] == "bad_json"


# --- implicit ack -------------------------------------------------------------------


def test_after_implicitly_acks_everything_below_it(vm, pool):
    ids = [put(pool, vm.vm_id).command_id for _ in range(3)]
    vm.inbox()                       # deliver all three
    vm.inbox(after=2)                # the VM reports it processed up to seq 2
    rows = [pool.run_in_transaction(lambda cur, i=i: commands.load(cur, i)) for i in ids]
    assert [r["dtAckedAt"] is not None for r in rows] == [True, True, False]
    for cid in ids[:2]:
        assert [r["sEvent"] for r in reports(pool, cid)] == ["delivered"]
    assert reports(pool, ids[2]) == []


def test_implicit_ack_mode_is_recorded_separately(vm, pool):
    cmd = put(pool, vm.vm_id)
    vm.inbox()
    vm.inbox(after=1)
    mode = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sAckMode FROM vm_command WHERE nID=%s", (cmd.command_id,)),
        cur.fetchone())[1]["sAckMode"]
    )
    assert mode == "implicit"


# --- dead-lettering seen from the endpoint ------------------------------------------


def test_expired_command_is_never_delivered_and_is_reported_dead(vm, pool):
    cmd = put(pool, vm.vm_id, ttl=1, now=time.time() - 60)
    assert vm.inbox().json()["messages"] == []
    rows = reports(pool, cmd.command_id)
    assert len(rows) == 1 and rows[0]["sEvent"] == "dead"
    assert '"reason":"expired"' in rows[0]["tBody"]


def test_a_dead_command_can_still_be_acked_once(vm, pool):
    """The VM did run it; the server had merely given up waiting."""
    cmd = put(pool, vm.vm_id)
    pool.run_in_transaction(lambda cur: commands.mark_dead(cur, cmd.command_id, "undeliverable"))
    assert vm.ack(cmd.command_id).status_code == 200
    assert {r["sEvent"] for r in reports(pool, cmd.command_id)} == {"delivered"}
