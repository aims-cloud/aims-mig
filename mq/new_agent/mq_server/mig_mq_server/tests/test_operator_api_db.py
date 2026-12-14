"""``/api/v1`` against the real schema - the surface rest-api calls.

Three routers survive the 2026-09-18 redesign: API keys, commands and the
read-only security event log (plan §1.2). They are served by the repurposed
54000 listener, never by the public app.
"""

from __future__ import annotations

import uuid
from datetime import timedelta

import pytest
from starlette.testclient import TestClient

from mig_mq_server import cli
from mig_mq_server.api.internal_main import create_rest_app
from mig_mq_server.core import auth, commands
from mig_mq_server.core.config import ApiConfig
from mig_mq_server.tests.test_schema_db import cfg, mariadb, migrated, pool  # noqa: F401  (fixtures)


@pytest.fixture(scope="module")
def api_config() -> ApiConfig:
    return ApiConfig(env="test", version="9.9.9", build="42")


@pytest.fixture
def Op(pool, api_config):
    with TestClient(create_rest_app(api_config, pool=pool)) as client:
        yield client


def make_key(pool, role="admin", name=None, expires_at=None):
    return pool.run_in_transaction(lambda cur: auth.issue_api_key(
        cur, name=name or f"k-{uuid.uuid4().hex[:8]}", role=role, expires_at=expires_at, created_by="test"))[0]


@pytest.fixture
def admin_key(pool):
    return make_key(pool, "admin")


def hdr(key):
    return {"X-API-Key": key}


def vm_id():
    return f"vm-{uuid.uuid4().hex[:10]}"


def req_id():
    return f"req-{uuid.uuid4().hex[:8]}"


def body(request=None, vm=None, kind="provision", payload=None, **extra):
    out = {"request": request or req_id(), "vm": {"id": vm or vm_id()}, "kind": kind,
           "payload": payload if payload is not None else {"n": 1}}
    out.update(extra)
    return out


# --- authentication / authorization -------------------------------------------------


def test_missing_key_is_401_and_audited(Op, pool):
    resp = Op.get("/api/v1/commands")
    assert resp.status_code == 401 and resp.json() == {"reason": "unauthorized"}
    rows = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sReason FROM security_event WHERE sType='api_auth_failed'"),
        list(cur.fetchall()))[1])
    assert any(r["sReason"] == "missing_api_key" for r in rows)


@pytest.mark.parametrize("key", ["", "not-a-key", "mgt_short", "mgt_" + "A" * 43])
def test_bad_keys_all_get_the_same_401(Op, key):
    assert Op.get("/api/v1/commands", headers=hdr(key)).status_code == 401


def test_revoked_and_expired_keys_are_refused(Op, pool):
    key, key_id = pool.run_in_transaction(lambda cur: auth.issue_api_key(
        cur, name=f"k-{uuid.uuid4().hex[:8]}", role="operator"))
    assert Op.get("/api/v1/commands", headers=hdr(key)).status_code == 200
    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE api_key SET dtRevokedAt = UTC_TIMESTAMP(3) WHERE nID=%s", (key_id,)))
    assert Op.get("/api/v1/commands", headers=hdr(key)).status_code == 401

    expired = make_key(pool, "operator", expires_at=auth.utc_datetime(0) + timedelta(days=1))
    assert Op.get("/api/v1/commands", headers=hdr(expired)).status_code == 401


def test_roles_are_ordered_and_enforced(Op, pool):
    readonly, operator = make_key(pool, "readonly"), make_key(pool, "operator")
    assert Op.get("/api/v1/commands", headers=hdr(readonly)).status_code == 200
    resp = Op.post("/api/v1/commands", json=body(), headers=hdr(readonly))
    assert resp.status_code == 403 and resp.json()["required_role"] == "operator"
    assert Op.post("/api/v1/commands", json=body(), headers=hdr(operator)).status_code == 201
    # api-keys needs admin
    assert Op.get("/api/v1/api-keys", headers=hdr(operator)).status_code == 403


def test_forbidden_is_audited(Op, pool):
    readonly = make_key(pool, "readonly")
    Op.post("/api/v1/commands", json=body(), headers=hdr(readonly))
    rows = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sReason FROM security_event WHERE sType='api_forbidden'"),
        list(cur.fetchall()))[1])
    assert any(r["sReason"] == "requires_operator" for r in rows)


def test_last_used_is_stamped_but_the_key_is_never_stored(Op, pool, admin_key):
    Op.get("/api/v1/api-keys", headers=hdr(admin_key))
    rows = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sKeyHash, sKeyHint, dtLastUsedAt FROM api_key"), list(cur.fetchall()))[1])
    assert all(admin_key not in r["sKeyHash"] and admin_key not in r["sKeyHint"] for r in rows)
    assert any(r["dtLastUsedAt"] is not None for r in rows)


# --- api keys -----------------------------------------------------------------------


def test_create_list_and_revoke_a_key(Op, pool, admin_key):
    name = f"rest-api-{uuid.uuid4().hex[:8]}"
    resp = Op.post("/api/v1/api-keys", json={"name": name, "role": "operator", "expires_in_sec": 3600},
                   headers=hdr(admin_key))
    assert resp.status_code == 201
    created = resp.json()
    assert created["key"].startswith("mgt_") and created["key_hint"] == created["key"][:10]
    assert created["role"] == "operator" and created["expires_at"].endswith("Z")
    # the new key works
    assert Op.get("/api/v1/commands", headers=hdr(created["key"])).status_code == 200

    listed = Op.get("/api/v1/api-keys", headers=hdr(admin_key)).json()["items"]
    mine = next(i for i in listed if i["name"] == name)
    assert mine["active"] is True and "key" not in mine

    assert Op.delete(f"/api/v1/api-keys/{created['id']}", headers=hdr(admin_key)).status_code == 200
    assert Op.get("/api/v1/commands", headers=hdr(created["key"])).status_code == 401


def test_duplicate_key_name_is_409(Op, admin_key):
    name = f"dup-{uuid.uuid4().hex[:8]}"
    assert Op.post("/api/v1/api-keys", json={"name": name, "role": "readonly"},
                   headers=hdr(admin_key)).status_code == 201
    resp = Op.post("/api/v1/api-keys", json={"name": name, "role": "readonly"}, headers=hdr(admin_key))
    assert resp.status_code == 409 and resp.json()["reason"] == "name_taken"


@pytest.mark.parametrize("payload", [
    {"name": "ok", "role": "root"},
    {"name": "bad name", "role": "readonly"},
    {"role": "readonly"},
    {"name": "ok2", "role": "readonly", "expires_in_sec": 0},
    {"name": "ok3", "role": "readonly", "expires_in_sec": True},
])
def test_create_key_validation(Op, admin_key, payload):
    resp = Op.post("/api/v1/api-keys", json=payload, headers=hdr(admin_key))
    assert resp.status_code == 400 and resp.json()["reason"] == "bad_request"


def test_last_admin_key_cannot_be_revoked(pool, api_config):
    """Otherwise nobody could ever create a key again over HTTP."""
    with TestClient(create_rest_app(api_config, pool=pool)) as client:
        pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM api_key"))
        key, key_id = pool.run_in_transaction(lambda cur: auth.issue_api_key(cur, name="only-admin", role="admin"))
        resp = client.delete(f"/api/v1/api-keys/{key_id}", headers=hdr(key))
        assert resp.status_code == 409 and resp.json()["reason"] == "last_admin_key"
        # a second admin makes the first revocable
        _, second = pool.run_in_transaction(lambda cur: auth.issue_api_key(cur, name="second-admin", role="admin"))
        assert client.delete(f"/api/v1/api-keys/{key_id}", headers=hdr(key)).status_code == 200
        pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM api_key WHERE nID=%s", (second,)))


def test_cli_bootstrap_only_works_on_an_empty_key_table(pool, cfg):
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM api_key"))
    key, _ = cli.create_api_key(pool, name="boot", role="admin", bootstrap=True)
    assert key.startswith("mgt_")
    with pytest.raises(cli.Refused):
        cli.create_api_key(pool, name="boot2", role="admin", bootstrap=True)
    with pytest.raises(cli.Refused):                       # duplicate name
        cli.create_api_key(pool, name="boot", role="operator")
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM api_key"))


def test_cli_has_no_runner_credential_command(capsys):
    assert cli.main(["create-runner-credential", "--kind", "module", "--name", "x"]) == cli.EXIT_USAGE


# --- commands: enqueue ---------------------------------------------------------------


def test_enqueue_returns_command_id_and_seq(Op, pool, admin_key):
    vm = vm_id()
    request = req_id()
    first = Op.post("/api/v1/commands", json=body(request, vm), headers=hdr(admin_key))
    assert first.status_code == 201
    assert set(first.json()) == {"command_id", "seq"}
    assert first.json()["seq"] == 1
    second = Op.post("/api/v1/commands", json=body(request, vm, kind="recovery"), headers=hdr(admin_key)).json()
    assert second["seq"] == 2 and second["command_id"] > first.json()["command_id"]
    # the command is really queued for that VM
    got = commands.fetch(pool, vm, 0, 10)
    assert [m.command_id for m in got.messages] == [first.json()["command_id"], second["command_id"]]


def test_enqueue_stores_the_whole_vm_object(Op, pool, admin_key):
    vm = vm_id()
    payload = {"image": "ubuntu-22.04", "flavor": "m1.large"}
    resp = Op.post("/api/v1/commands",
                   json=body(vm=vm, payload=payload) | {"vm": {"id": vm, "name": "db-01", "ip": "10.0.0.9"}},
                   headers=hdr(admin_key))
    cid = resp.json()["command_id"]
    row = Op.get(f"/api/v1/commands?vm={vm}", headers=hdr(admin_key)).json()["items"][0]
    assert row["command_id"] == cid
    assert row["vm"] == {"id": vm, "name": "db-01", "ip": "10.0.0.9"}
    assert row["payload"] == payload and row["status"] == "pending"


def test_enqueue_does_not_de_duplicate(Op, admin_key):
    """rest-api owns de-duplication on (request, vm, kind); the MQ takes what it is given."""
    same = body()
    ids = [Op.post("/api/v1/commands", json=same, headers=hdr(admin_key)).json()["command_id"] for _ in range(2)]
    assert ids[0] != ids[1]


def test_ttl_becomes_an_expiry(Op, admin_key):
    resp = Op.post("/api/v1/commands", json=body() | {"ttl_sec": 3600}, headers=hdr(admin_key))
    cid = resp.json()["command_id"]
    row = Op.get("/api/v1/commands?limit=200", headers=hdr(admin_key)).json()["items"]
    mine = next(i for i in row if i["command_id"] == cid)
    assert mine["expires_at"] is not None and mine["expires_at"].endswith("Z")


@pytest.mark.parametrize("payload", [
    {},
    body() | {"request": "-bad"},
    body() | {"request": 1},
    body() | {"vm": {"id": "bad id"}},
    body() | {"vm": {}},
    body() | {"vm": "vm-1"},
    body() | {"kind": "BadKind"},
    body() | {"kind": ""},
    body() | {"payload": "text"},
    body() | {"payload": None},
    body() | {"ttl_sec": 0},
    body() | {"ttl_sec": -1},
    body() | {"ttl_sec": 31 * 86400},
    body() | {"ttl_sec": "3600"},
])
def test_enqueue_validation(Op, admin_key, payload):
    resp = Op.post("/api/v1/commands", json=payload, headers=hdr(admin_key))
    assert resp.status_code == 400 and resp.json()["reason"] == "bad_request"


def test_any_kind_matching_the_pattern_is_accepted(Op, admin_key):
    """The allow list of kinds is rest-api policy and still undecided (plan §7)."""
    for kind in ("provision", "recovery", "backup", "verify", "some.new-thing_2"):
        assert Op.post("/api/v1/commands", json=body(kind=kind), headers=hdr(admin_key)).status_code == 201, kind


def test_created_by_records_the_key(Op, pool, admin_key):
    name = f"caller-{uuid.uuid4().hex[:8]}"
    key = make_key(pool, "operator", name=name)
    vm = vm_id()
    Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(key))
    row = Op.get(f"/api/v1/commands?vm={vm}", headers=hdr(admin_key)).json()["items"][0]
    assert row["created_by"] == f"apikey:{name}"


# --- commands: list ------------------------------------------------------------------


def test_list_filters_by_request_and_vm(Op, admin_key):
    request, other_request = req_id(), req_id()
    vm_a, vm_b = vm_id(), vm_id()
    Op.post("/api/v1/commands", json=body(request, vm_a), headers=hdr(admin_key))
    Op.post("/api/v1/commands", json=body(request, vm_b), headers=hdr(admin_key))
    Op.post("/api/v1/commands", json=body(other_request, vm_a), headers=hdr(admin_key))

    by_request = Op.get(f"/api/v1/commands?request={request}", headers=hdr(admin_key)).json()
    assert by_request["total"] == 2
    assert {i["vm_id"] for i in by_request["items"]} == {vm_a, vm_b}
    by_vm = Op.get(f"/api/v1/commands?vm={vm_a}", headers=hdr(admin_key)).json()
    assert by_vm["total"] == 2
    both = Op.get(f"/api/v1/commands?request={request}&vm={vm_a}", headers=hdr(admin_key)).json()
    assert both["total"] == 1


def test_list_status_filter_tracks_the_lifecycle(Op, pool, admin_key):
    vm = vm_id()
    pending = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
    delivered = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
    acked = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
    dead = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]

    pool.run_in_transaction(lambda cur: cur.execute(
        "UPDATE vm_command SET dtDeliveredAt = UTC_TIMESTAMP(3), nDeliveryCount = 1 WHERE nID IN (%s, %s)",
        (delivered, acked)))
    pool.run_in_transaction(lambda cur: commands.ack(cur, acked))
    pool.run_in_transaction(lambda cur: commands.cancel(cur, dead))

    def ids(status):
        url = f"/api/v1/commands?vm={vm}&status={status}"
        return {i["command_id"] for i in Op.get(url, headers=hdr(admin_key)).json()["items"]}

    assert ids("pending") == {pending}
    assert ids("delivered") == {delivered}
    assert ids("acked") == {acked}
    assert ids("dead") == {dead}
    assert ids("pending,dead") == {pending, dead}
    resp = Op.get("/api/v1/commands?status=bogus", headers=hdr(admin_key))
    assert resp.status_code == 400


def test_list_is_newest_first_and_paginates(Op, admin_key):
    vm = vm_id()
    ids = [Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
           for _ in range(5)]
    page = Op.get(f"/api/v1/commands?vm={vm}&limit=2", headers=hdr(admin_key)).json()
    assert [i["command_id"] for i in page["items"]] == list(reversed(ids))[:2]
    assert page["total"] == 5 and page["limit"] == 2 and page["offset"] == 0
    second = Op.get(f"/api/v1/commands?vm={vm}&limit=2&offset=2", headers=hdr(admin_key)).json()
    assert [i["command_id"] for i in second["items"]] == list(reversed(ids))[2:4]


def test_list_rejects_bad_paging(Op, admin_key):
    assert Op.get("/api/v1/commands?limit=x", headers=hdr(admin_key)).status_code == 400
    assert Op.get("/api/v1/commands?limit=0", headers=hdr(admin_key)).status_code == 400


# --- commands: cancel ----------------------------------------------------------------


def test_cancel_marks_dead_queues_a_report_and_is_idempotent(Op, pool, admin_key):
    vm = vm_id()
    cid = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
    resp = Op.post(f"/api/v1/commands/{cid}/cancel", headers=hdr(admin_key))
    assert resp.status_code == 200
    assert resp.json()["status"] == "dead" and resp.json()["dead_reason"] == "cancelled"
    assert resp.json()["dead_at"].endswith("Z")
    # never delivered again
    assert commands.fetch(pool, vm, 0, 10).messages == []
    # exactly one dead report
    rows = pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT sEvent, tBody FROM command_report WHERE nCommandID=%s", (cid,)),
        list(cur.fetchall()))[1])
    assert len(rows) == 1 and rows[0]["sEvent"] == "dead" and '"reason":"cancelled"' in rows[0]["tBody"]
    # idempotent
    again = Op.post(f"/api/v1/commands/{cid}/cancel", headers=hdr(admin_key))
    assert again.status_code == 200 and again.json()["dead_reason"] == "cancelled"
    assert len(pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT nID FROM command_report WHERE nCommandID=%s", (cid,)), list(cur.fetchall()))[1])) == 1


def test_cancel_of_an_acked_command_is_409(Op, pool, admin_key):
    vm = vm_id()
    cid = Op.post("/api/v1/commands", json=body(vm=vm), headers=hdr(admin_key)).json()["command_id"]
    commands.fetch(pool, vm, 0, 10)
    pool.run_in_transaction(lambda cur: commands.ack(cur, cid))
    resp = Op.post(f"/api/v1/commands/{cid}/cancel", headers=hdr(admin_key))
    assert resp.status_code == 409 and resp.json()["reason"] == "already_acked"


def test_cancel_unknown_is_404(Op, admin_key):
    assert Op.post("/api/v1/commands/999999999/cancel", headers=hdr(admin_key)).status_code == 404
    assert Op.post("/api/v1/commands/abc/cancel", headers=hdr(admin_key)).status_code == 404


# --- security events ------------------------------------------------------------------


def test_security_events_are_listed_and_filtered(Op, pool, admin_key):
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM security_event"))
    Op.get("/api/v1/commands")                                 # api_auth_failed
    Op.post("/api/v1/commands", json=body(), headers=hdr(make_key(pool, "readonly")))   # api_forbidden
    pool.run_in_transaction(lambda cur: cur.execute(
        "INSERT INTO security_event (sType, sReason, sVMID, sSourceIP) "
        "VALUES ('vm_id_mismatch', 'ack_foreign_command', 'vm-x', '10.1.2.3')"))

    all_items = Op.get("/api/v1/security-events", headers=hdr(admin_key)).json()
    assert {i["type"] for i in all_items["items"]} == {"api_auth_failed", "api_forbidden", "vm_id_mismatch"}
    one = Op.get("/api/v1/security-events?type=vm_id_mismatch", headers=hdr(admin_key)).json()
    assert one["total"] == 1 and one["items"][0]["vm_id"] == "vm-x"
    assert Op.get("/api/v1/security-events?vm_id=vm-x", headers=hdr(admin_key)).json()["total"] == 1
    assert Op.get("/api/v1/security-events?source_ip=10.1.2.3", headers=hdr(admin_key)).json()["total"] == 1
    assert Op.get("/api/v1/security-events?type=enroll_rejected", headers=hdr(admin_key)).status_code == 400
    assert Op.get("/api/v1/security-events?since=yesterday", headers=hdr(admin_key)).status_code == 400


def test_security_events_fold_repeats(Op, pool, admin_key):
    pool.run_in_transaction(lambda cur: cur.execute("DELETE FROM security_event"))
    for _ in range(3):
        Op.get("/api/v1/commands")
    items = Op.get("/api/v1/security-events?type=api_auth_failed", headers=hdr(admin_key)).json()["items"]
    assert len(items) == 1 and items[0]["count"] == 3
