"""Schema + DB-backed tests against a disposable ``mariadb:11`` container.

Skipped (with the reason) when docker is unavailable. Set
``MIG_TEST_REQUIRE_DOCKER=1`` to turn a missing/failed docker into a test error
instead of a skip. The container is always removed afterwards.

This module also owns the fixtures every other DB test imports:
``mariadb`` -> ``cfg`` -> ``migrated`` -> ``pool``.

All credentials here are throwaway dummies for the disposable container.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import time
import uuid
from pathlib import Path

import pymysql
import pytest

from mig_mq_server.core import auth, db as dbmod, states
from mig_mq_server.core.config import DBConfig
from mig_mq_server.migrations import migrate

IMAGE = "mariadb:11"
DB_NAME = "mig_test"
ROOT_PW = "dummy-root-pw"
APP_USER = "mig_test_user"
APP_PW = "dummy-test-pw"

# The whole schema after the 2026-09-18 redesign: five tables plus the
# migrator's own history table.
EXPECTED_TABLES = {
    "schema_migration",
    "vm_command",
    "vm_command_seq",
    "command_report",
    "api_key",
    "security_event",
}


def _unavailable(reason: str):
    if os.environ.get("MIG_TEST_REQUIRE_DOCKER") == "1":
        pytest.fail(f"docker required but unavailable: {reason}")
    pytest.skip(f"docker unavailable: {reason}")


def _docker(*args: str, check: bool = True, timeout: int = 120) -> subprocess.CompletedProcess:
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, timeout=timeout)


@pytest.fixture(scope="module")
def mariadb(tmp_path_factory):
    if shutil.which("docker") is None:
        _unavailable("docker CLI not found")
    probe = _docker("version", "--format", "{{.Server.Version}}", check=False)
    if probe.returncode != 0:
        _unavailable((probe.stderr or probe.stdout).strip().splitlines()[-1])

    sock_dir = tmp_path_factory.mktemp("mysqld")
    os.chmod(sock_dir, 0o777)
    name = f"mig-test-mariadb-{uuid.uuid4().hex[:8]}"
    run = _docker(
        "run", "-d", "--rm", "--name", name,
        "-e", f"MARIADB_ROOT_PASSWORD={ROOT_PW}",
        "-e", f"MARIADB_DATABASE={DB_NAME}",
        "-e", f"MARIADB_USER={APP_USER}",
        "-e", f"MARIADB_PASSWORD={APP_PW}",
        "-p", "127.0.0.1::3306",
        "-v", f"{sock_dir}:/run/mysqld",
        IMAGE,
        check=False, timeout=300,
    )
    if run.returncode != 0:
        _unavailable(f"docker run failed: {run.stderr.strip()}")
    try:
        port_out = _docker("port", name, "3306/tcp").stdout.strip().splitlines()[0]
        port = int(port_out.rsplit(":", 1)[1])
        deadline = time.monotonic() + 120
        last_exc: Exception | None = None
        while time.monotonic() < deadline:
            try:
                conn = pymysql.connect(host="127.0.0.1", port=port, user=APP_USER, password=APP_PW,
                                       database=DB_NAME, connect_timeout=2)
                conn.close()
                break
            except pymysql.MySQLError as exc:
                last_exc = exc
                time.sleep(1)
        else:
            logs = _docker("logs", name, check=False).stderr[-2000:]
            pytest.fail(f"mariadb did not become ready: {last_exc}\n{logs}")
        yield {"name": name, "port": port, "socket": str(sock_dir / "mysqld.sock")}
    finally:
        _docker("rm", "-f", "-v", name, check=False)


@pytest.fixture(scope="module")
def cfg(mariadb) -> DBConfig:
    return DBConfig(name=DB_NAME, user=APP_USER, password=APP_PW, host="127.0.0.1", port=mariadb["port"])


@pytest.fixture(scope="module")
def migrated(cfg):
    first = migrate.apply_migrations(cfg)
    second = migrate.apply_migrations(cfg)
    return first, second


@pytest.fixture(scope="module")
def pool(cfg, migrated):
    p = dbmod.ConnectionPool(cfg, max_size=4)
    yield p
    p.close()


# --- migration ------------------------------------------------------------------


def test_migration_applies_once_and_is_idempotent(cfg, migrated):
    first, second = migrated
    assert first == ["0001"]
    assert second == []
    assert migrate.apply_migrations(cfg, dry_run=True) == []
    assert migrate.migration_status(cfg) == [("0001", "mig_schema", "applied")]


def test_all_tables_created(pool):
    with pool.transaction() as cur:
        cur.execute(
            "SELECT TABLE_NAME, ENGINE, TABLE_COLLATION FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()"
        )
        rows = cur.fetchall()
    assert {r["TABLE_NAME"] for r in rows} == EXPECTED_TABLES
    assert all(r["ENGINE"] == "InnoDB" and r["TABLE_COLLATION"].startswith("utf8mb4") for r in rows)


def test_no_table_of_the_old_design_survives(pool):
    """The redesign dropped jobs, agents, modules, attachments, tofu state and the CDC outbox."""
    with pool.transaction() as cur:
        cur.execute("SELECT TABLE_NAME AS t FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()")
        present = {r["t"] for r in cur.fetchall()}
    assert not present & set(migrate.LEGACY_TABLES)


def _columns(cur, table):
    cur.execute(
        "SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = %s",
        (table,),
    )
    return {r["COLUMN_NAME"] for r in cur.fetchall()}


def test_required_columns(pool):
    with pool.transaction() as cur:
        vc = _columns(cur, "vm_command")
        vs = _columns(cur, "vm_command_seq")
        cr = _columns(cur, "command_report")
        se = _columns(cur, "security_event")
    assert {"sVMID", "nSeq", "sRequestID", "sKind", "sMessageID", "tPayload", "tVM", "sCreatedBy", "dtIssuedAt",
            "dtExpiresAt", "dtDeliveredAt", "dtAckedAt", "sAckMode", "nDeliveryCount", "dtDeadAt",
            "sDeadReason"} <= vc
    # the job world is gone from the queue row itself
    assert not {"sAgentID", "nJobID", "sType"} & vc
    assert vs == {"sVMID", "nLastSeq"}
    assert {"nCommandID", "sVMID", "nSeq", "sRequestID", "sEvent", "sStatus", "tBody", "nAttemptCount",
            "dtNextAttemptAt", "nLastStatus", "sLastError", "dtSentAt"} <= cr
    assert "sVMID" in se and "sAgentID" not in se


def test_identifier_columns_share_type_and_collation(pool):
    """Every sVMID must compare byte-for-byte the same way, or joins/FKs silently misbehave."""
    with pool.transaction() as cur:
        cur.execute(
            "SELECT TABLE_NAME AS t, COLUMN_TYPE AS ct, COLLATION_NAME AS c FROM information_schema.COLUMNS "
            "WHERE TABLE_SCHEMA = DATABASE() AND COLUMN_NAME = 'sVMID'")
        rows = cur.fetchall()
    assert {r["t"] for r in rows} == {"vm_command", "vm_command_seq", "command_report", "security_event"}
    assert {(r["ct"], r["c"]) for r in rows} == {("varchar(128)", "ascii_bin")}


def test_indexes_and_unique_keys(pool):
    def idx(cur, table):
        cur.execute("SELECT INDEX_NAME AS n, NON_UNIQUE AS nu, GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX) AS c "
                    "FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = %s "
                    "GROUP BY INDEX_NAME, NON_UNIQUE", (table,))
        return {r["n"]: (r["nu"], r["c"]) for r in cur.fetchall()}

    with pool.transaction() as cur:
        vc = idx(cur, "vm_command")
        cr = idx(cur, "command_report")
    assert vc["uk_vm_command_vm_seq"] == (0, "sVMID,nSeq")     # per-VM ordering is enforced, not hoped for
    assert vc["uk_vm_command_message"] == (0, "sMessageID")
    assert vc["idx_vm_command_request"][1] == "sRequestID,nID"
    # one report per (command, event): a repeated ack cannot enqueue a duplicate
    assert cr["uk_command_report_command_event"] == (0, "nCommandID,sEvent")


def test_report_cascades_with_its_command(pool):
    with pool.transaction() as cur:
        cur.execute("INSERT INTO vm_command (sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload) "
                    "VALUES ('vm-casc', 1, 'req-casc', 'noop', %s, '{}')", (str(uuid.uuid4()),))
        cid = cur.lastrowid
        cur.execute("INSERT INTO command_report (nCommandID, sVMID, nSeq, sRequestID, sEvent, tBody) "
                    "VALUES (%s, 'vm-casc', 1, 'req-casc', 'delivered', '{}')", (cid,))
        cur.execute("DELETE FROM vm_command WHERE nID = %s", (cid,))
        cur.execute("SELECT COUNT(*) AS c FROM command_report WHERE nCommandID = %s", (cid,))
        assert cur.fetchone()["c"] == 0


# --- CHECK constraints match states.py -----------------------------------------


class _Rollback(Exception):
    pass


def _accepts(pool, sql, params=()) -> bool:
    try:
        with pool.transaction() as cur:
            cur.execute(sql, params)
            raise _Rollback()
    except _Rollback:
        return True
    except pymysql.err.OperationalError as exc:
        if dbmod.error_code(exc) == 4025:  # ER_CONSTRAINT_FAILED
            return False
        raise


_INSERT_CMD = ("INSERT INTO vm_command (sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload) "
               "VALUES (%s, %s, %s, %s, %s, '{}')")


def _mid() -> str:
    return str(uuid.uuid4())


def test_vm_command_identifier_checks_match_states(pool):
    ok_kinds = ["provision", "recovery", "a", "x.y-z_1", "a" * 32]
    for kind in ok_kinds:
        assert states.COMMAND_KIND_RE.match(kind), kind
        assert _accepts(pool, _INSERT_CMD, (f"vm-{uuid.uuid4().hex[:8]}", 1, "req-1", kind, _mid())), kind
    for kind in ("Provision", "1x", "a b", ""):
        assert not states.COMMAND_KIND_RE.match(kind), kind
        assert not _accepts(pool, _INSERT_CMD, (f"vm-{uuid.uuid4().hex[:8]}", 1, "req-1", kind, _mid())), kind
    assert not states.COMMAND_KIND_RE.match("a" * 33)   # over-length is stopped by VARCHAR(32), not the CHECK

    for req in ("req-1", "REQ_1", "a:b.c-d", "9", "r" * 64):
        assert states.REQUEST_ID_RE.match(req), req
        assert _accepts(pool, _INSERT_CMD, (f"vm-{uuid.uuid4().hex[:8]}", 1, req, "noop", _mid())), req
    for req in ("-lead", "", "a b"):
        assert not states.REQUEST_ID_RE.match(req), req
        assert not _accepts(pool, _INSERT_CMD, (f"vm-{uuid.uuid4().hex[:8]}", 1, req, "noop", _mid())), req
    assert not states.REQUEST_ID_RE.match("r" * 65)

    for vm in ("vm-1", "VM.1_a", "9", "v" * 128):
        assert states.VM_ID_RE.match(vm), vm
        assert _accepts(pool, _INSERT_CMD, (vm, 1, "req-1", "noop", _mid())), vm
    assert not states.VM_ID_RE.match("v" * 129)
    for vm in ("-lead", "", "vm 1", "vm:1"):
        assert not states.VM_ID_RE.match(vm), vm
        assert not _accepts(pool, _INSERT_CMD, (vm, 1, "req-1", "noop", _mid())), vm


def test_vm_command_state_checks(pool):
    base = ("INSERT INTO vm_command (sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload, "
            "dtAckedAt, sAckMode, dtDeadAt, sDeadReason) VALUES (%s, 1, 'req-1', 'noop', %s, '{}', %s, %s, %s, %s)")
    now = "2026-09-21 00:00:00"
    for mode in sorted(states.ACK_MODES):
        assert _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), now, mode, None, None)), mode
    for bad in (("x", now, "bogus", None, None), ("x", now, None, None, None), ("x", None, "explicit", None, None)):
        assert not _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), *bad[1:]))
    for reason in sorted(states.DEAD_REASONS):
        assert _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), None, None, now, reason)), reason
    # dead_at and dead_reason travel together, and the reason is from the closed set
    assert not _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), None, None, now, None))
    assert not _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), None, None, None, "expired"))
    assert not _accepts(pool, base, (f"vm-{uuid.uuid4().hex[:8]}", _mid(), None, None, now, "bogus"))
    # seq starts at 1 and delivery counts never go negative
    assert not _accepts(pool, _INSERT_CMD, (f"vm-{uuid.uuid4().hex[:8]}", 0, "req-1", "noop", _mid()))
    assert not _accepts(pool, "INSERT INTO vm_command (sVMID, nSeq, sRequestID, sKind, sMessageID, tPayload, "
                              "nDeliveryCount) VALUES (%s, 1, 'req-1', 'noop', %s, '{}', -1)",
                        (f"vm-{uuid.uuid4().hex[:8]}", _mid()))
    assert not _accepts(pool, "INSERT INTO vm_command_seq (sVMID, nLastSeq) VALUES (%s, -1)",
                        (f"vm-{uuid.uuid4().hex[:8]}",))


def test_command_report_checks(pool):
    with pool.transaction() as cur:
        cur.execute(_INSERT_CMD, ("vm-rep", 1, "req-rep", "noop", _mid()))
        cid = cur.lastrowid
    ins = ("INSERT INTO command_report (nCommandID, sVMID, nSeq, sRequestID, sEvent, sStatus, tBody, "
           "nAttemptCount, dtSentAt) VALUES (%s, 'vm-rep', 1, 'req-rep', %s, %s, '{}', %s, %s)")
    for event in sorted(states.REPORT_EVENTS):
        assert _accepts(pool, ins, (cid, event, "pending", 0, None)), event
    assert not _accepts(pool, ins, (cid, "bogus", "pending", 0, None))
    for status in sorted(states.REPORT_STATUSES):
        sent_at = "2026-09-21 00:00:00" if status == "sent" else None
        assert _accepts(pool, ins, (cid, "delivered", status, 0, sent_at)), status
    assert not _accepts(pool, ins, (cid, "delivered", "bogus", 0, None))
    assert not _accepts(pool, ins, (cid, "delivered", "sent", 0, None))     # 'sent' needs dtSentAt
    assert not _accepts(pool, ins, (cid, "delivered", "pending", -1, None))
    with pytest.raises(pymysql.err.IntegrityError):                        # FK to vm_command
        with pool.transaction() as cur:
            cur.execute(ins, (10 ** 12, "delivered", "pending", 0, None))


def test_api_key_and_security_event_checks(pool):
    for role in states.API_ROLES:
        assert _accepts(pool, "INSERT INTO api_key (sName, sKeyHash, sKeyHint, sRole) VALUES (%s,%s,'h',%s)",
                        (uuid.uuid4().hex, uuid.uuid4().hex * 2, role)), role
    assert not _accepts(pool, "INSERT INTO api_key (sName, sKeyHash, sKeyHint, sRole) VALUES (%s,%s,'h','root')",
                        (uuid.uuid4().hex, uuid.uuid4().hex * 2))
    ins = "INSERT INTO security_event (sType, sReason, sSourceIP) VALUES (%s, 'r', '10.0.0.1')"
    for etype in sorted(states.SECURITY_EVENT_TYPES):
        assert _accepts(pool, ins, (etype,)), etype
    # types of the removed features must not be accepted any more
    for gone in ("enroll_rejected", "auth_failed", "identity_conflict", "job_token_failed", "runner_auth_failed"):
        assert not _accepts(pool, ins, (gone,)), gone
    assert not _accepts(pool, "INSERT INTO security_event (sType, sReason, nCount) VALUES "
                              "('api_forbidden', 'r', 0)")


# --- auth against the real schema ---------------------------------------------------


def test_api_key_issue_verify(pool):
    name = f"k-{uuid.uuid4().hex[:8]}"
    with pool.transaction() as cur:
        key, key_id = auth.issue_api_key(cur, name=name, role="operator", created_by="test")
    assert key.startswith(auth.API_KEY_PREFIX)
    with pool.transaction() as cur:
        principal = auth.verify_api_key(cur, key)
    assert principal.key_id == key_id and principal.name == name and principal.role == "operator"
    with pytest.raises(auth.AuthError):
        with pool.transaction() as cur:
            auth.verify_api_key(cur, key[:-1] + ("A" if key[-1] != "A" else "B"))


# --- pool behaviour ------------------------------------------------------------------


def _command(cur, vm_id=None, seq=1, request_id="req-pool", kind="noop"):
    cur.execute(_INSERT_CMD, (vm_id or f"vm-{uuid.uuid4().hex[:8]}", seq, request_id, kind, _mid()))
    return cur.lastrowid


def test_transaction_rolls_back_on_error(pool):
    marker = f"req-{uuid.uuid4().hex[:8]}"
    with pytest.raises(ValueError):
        with pool.transaction() as cur:
            _command(cur, request_id=marker)
            raise ValueError("boom")
    with pool.transaction() as cur:
        cur.execute("SELECT COUNT(*) AS c FROM vm_command WHERE sRequestID=%s", (marker,))
        assert cur.fetchone()["c"] == 0


def test_uncommitted_work_not_leaked_back_to_pool(pool):
    marker = f"req-{uuid.uuid4().hex[:8]}"
    with pool.connection() as conn:
        with conn.cursor() as cur:
            _command(cur, request_id=marker)
        # no commit
    with pool.transaction() as cur:
        cur.execute("SELECT COUNT(*) AS c FROM vm_command WHERE sRequestID=%s", (marker,))
        assert cur.fetchone()["c"] == 0


def test_session_is_utc_and_not_autocommit(pool):
    with pool.connection() as conn:
        assert conn.get_autocommit() is False
        with conn.cursor() as cur:
            cur.execute("SELECT @@session.time_zone AS tz, TIMESTAMPDIFF(SECOND, UTC_TIMESTAMP(), NOW()) AS d")
            row = cur.fetchone()
    assert row["tz"] == "+00:00" and abs(row["d"]) <= 1


def test_select_for_update_blocks_concurrent_writer(cfg, pool):
    with pool.transaction() as cur:
        cid = _command(cur)
    other = dbmod.ConnectionPool(cfg, max_size=1)
    try:
        with pool.transaction() as cur:
            row = dbmod.lock_row(cur, "vm_command", "nID", cid, columns="nID, sKind")
            assert row["sKind"] == "noop"
            with pytest.raises(pymysql.err.OperationalError) as ei:
                with other.transaction() as cur2:
                    cur2.execute("SET SESSION innodb_lock_wait_timeout = 1")
                    cur2.execute("SELECT nID FROM vm_command WHERE nID=%s FOR UPDATE", (cid,))
            assert dbmod.error_code(ei.value) == dbmod.ER_LOCK_WAIT_TIMEOUT
    finally:
        other.close()
    with pytest.raises(ValueError):
        dbmod.lock_row(None, "vm_command; DROP TABLE x", "nID", 1)


def test_ping_reconnects_after_server_kills_connection(cfg, mariadb):
    p = dbmod.ConnectionPool(cfg, max_size=1, ping_after_idle_sec=0)
    try:
        with p.connection() as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT CONNECTION_ID() AS id")
                first_id = cur.fetchone()["id"]
        killer = pymysql.connect(host="127.0.0.1", port=mariadb["port"], user="root", password=ROOT_PW)
        try:
            with killer.cursor() as kc:
                kc.execute(f"KILL {int(first_id)}")
        finally:
            killer.close()
        time.sleep(0.2)
        with p.transaction() as cur:
            cur.execute("SELECT CONNECTION_ID() AS id, @@session.time_zone AS tz")
            row = cur.fetchone()
        assert row["id"] != first_id and row["tz"] == "+00:00"
    finally:
        p.close()


def test_run_in_transaction_retries_lost_connection(cfg, mariadb, caplog):
    p = dbmod.ConnectionPool(cfg, max_size=1, ping_after_idle_sec=3600)  # no ping: force the failure path
    try:
        with p.connection() as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT CONNECTION_ID() AS id")
                cid = cur.fetchone()["id"]
        killer = pymysql.connect(host="127.0.0.1", port=mariadb["port"], user="root", password=ROOT_PW)
        with killer.cursor() as kc:
            kc.execute(f"KILL {int(cid)}")
        killer.close()
        time.sleep(0.2)

        def work(cur):
            cur.execute("SELECT CONNECTION_ID() AS id")
            return cur.fetchone()["id"]

        with caplog.at_level("WARNING", logger="mig_mq_server.core.db"):
            new_id = p.run_in_transaction(work, backoff_sec=0)
        assert new_id != cid
        assert any("retrying transaction" in r.message for r in caplog.records)
    finally:
        p.close()


def test_unix_socket_connection_still_supported(mariadb, migrated):
    # TCP (every other test here) is the normal transport; the socket path stays usable
    sock = mariadb["socket"]
    if not Path(sock).exists():
        pytest.fail(f"socket {sock} not visible on host (bind mount)")
    scfg = DBConfig(name=DB_NAME, user=APP_USER, password=APP_PW, socket=sock)
    p = dbmod.ConnectionPool(scfg, max_size=1)
    try:
        with p.transaction() as cur:
            cur.execute("SELECT COUNT(*) AS c FROM schema_migration")
            assert cur.fetchone()["c"] == len(migrate.discover())
    finally:
        p.close()


# --- migrator failure modes ----------------------------------------------------------


def _fresh_db(mariadb, name):
    conn = pymysql.connect(host="127.0.0.1", port=mariadb["port"], user="root", password=ROOT_PW)
    with conn.cursor() as cur:
        cur.execute(f"DROP DATABASE IF EXISTS `{name}`")
        cur.execute(f"CREATE DATABASE `{name}` CHARACTER SET utf8mb4")
    conn.close()
    return DBConfig(name=name, user="root", password=ROOT_PW, host="127.0.0.1", port=mariadb["port"])


@pytest.mark.parametrize("legacy", ["job_info", "agent_outbox", "tofu_state"])
def test_migrate_refuses_database_with_legacy_tables(mariadb, legacy):
    """v1 *and* the pre-redesign v2 tables are refused: there is no in-place upgrade (plan §3)."""
    cfg = _fresh_db(mariadb, f"mig_legacy_{legacy}")
    conn = migrate.open_connection(cfg)
    with conn.cursor() as cur:
        cur.execute(f"CREATE TABLE `{legacy}` (nID BIGINT PRIMARY KEY) ENGINE=InnoDB")
    conn.close()
    for _ in range(2):  # refused the same way every run: no dirty half-applied schema
        with pytest.raises(migrate.MigrationError, match="legacy tables"):
            migrate.apply_migrations(cfg)
    with pytest.raises(migrate.MigrationError, match="legacy tables"):
        migrate.apply_migrations(cfg, dry_run=True)

    conn = migrate.open_connection(cfg)
    with conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) AS c FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()")
        assert cur.fetchone()["c"] == 2  # the legacy table + schema_migration only
        cur.execute(f"SELECT COUNT(*) AS c FROM `{migrate.HISTORY_TABLE}`")
        assert cur.fetchone()["c"] == 0
        cur.execute(f"DROP TABLE `{legacy}`")
    conn.commit()
    conn.close()
    assert migrate.apply_migrations(cfg) == ["0001"]


def test_migrate_checksum_mismatch_detected(mariadb, tmp_path):
    cfg = _fresh_db(mariadb, "mig_checksum")
    (tmp_path / "0001_a.sql").write_text("CREATE TABLE t1 (nID BIGINT PRIMARY KEY);\n")
    assert migrate.apply_migrations(cfg, directory=tmp_path) == ["0001"]
    (tmp_path / "0002_b.sql").write_text("CREATE TABLE t2 (nID BIGINT PRIMARY KEY);\n")
    assert migrate.apply_migrations(cfg, directory=tmp_path) == ["0002"]
    assert migrate.apply_migrations(cfg, directory=tmp_path) == []
    (tmp_path / "0001_a.sql").write_text("CREATE TABLE t1 (nID BIGINT PRIMARY KEY, x INT);\n")
    with pytest.raises(migrate.MigrationError, match="checksum"):
        migrate.apply_migrations(cfg, directory=tmp_path)


def test_migrate_rejects_use_statement(mariadb, tmp_path):
    cfg = _fresh_db(mariadb, "mig_use")
    (tmp_path / "0001_a.sql").write_text("USE other;\nCREATE TABLE t1 (nID BIGINT PRIMARY KEY);\n")
    with pytest.raises(migrate.MigrationError, match="USE"):
        migrate.apply_migrations(cfg, directory=tmp_path)
