"""Pure (no DB) tests for core/config.py (DB + app settings) and the migrator's file handling."""

from __future__ import annotations

import pytest

from mig_mq_server.core.config import ConfigError, connect_kwargs, load_config, load_db_config
from mig_mq_server.migrations import migrate

BASE = {"MIG_DB_NAME": "mig_manager", "MIG_DB_USER": "mig_api", "MIG_DB_PASSWORD": "pw", "MIG_DB_HOST": "db"}
KEY = "A" * 43 + "="   # base64 of 32 bytes


# --- DB configuration ---------------------------------------------------------------


def test_tcp_defaults():
    cfg = load_db_config(BASE)
    assert cfg.transport == "tcp" and cfg.port == 3306 and cfg.pool_size == 8
    assert cfg.describe() == "mig_api@db:3306/mig_manager"
    assert "pw" not in repr(cfg)
    assert connect_kwargs(cfg)["host"] == "db" and "unix_socket" not in connect_kwargs(cfg)


def test_socket_transport():
    env = {k: v for k, v in BASE.items() if k != "MIG_DB_HOST"}
    cfg = load_db_config({**env, "MIG_DB_SOCKET": "/run/mysqld/mysqld.sock"})
    assert cfg.transport == "socket" and cfg.host is None
    assert connect_kwargs(cfg)["unix_socket"] == "/run/mysqld/mysqld.sock"


def test_role_prefix_overrides_then_falls_back():
    env = {**BASE, "MIG_MIGRATE_DB_USER": "mig_migrate", "MIG_MIGRATE_DB_PASSWORD": "ddl-pw"}
    migrator = load_db_config(env, role="MIGRATE")
    assert migrator.user == "mig_migrate" and migrator.password == "ddl-pw"
    assert migrator.name == "mig_manager"                    # not overridden -> falls back
    assert load_db_config(env, role="WORKER").user == "mig_api"


def test_every_problem_is_reported_at_once():
    with pytest.raises(ConfigError) as ei:
        load_db_config({})
    problems = ei.value.problems
    assert any("DB_NAME" in p for p in problems) and any("DB_USER" in p for p in problems)
    assert any("DB_HOST" in p for p in problems)
    assert all("pw" not in p for p in problems)              # names only, never values


@pytest.mark.parametrize("env,needle", [
    ({**BASE, "MIG_DB_SOCKET": "/s"}, "mutually exclusive"),
    ({k: v for k, v in BASE.items() if k != "MIG_DB_PASSWORD"}, "DB_PASSWORD"),
    ({**BASE, "MIG_DB_PORT": "0"}, "DB_PORT"),
    ({**BASE, "MIG_DB_POOL_SIZE": "x"}, "DB_POOL_SIZE"),
])
def test_db_config_rejections(env, needle):
    with pytest.raises(ConfigError) as ei:
        load_db_config(env)
    assert any(needle in p for p in ei.value.problems)


def test_secret_from_file(tmp_path):
    path = tmp_path / "db.pw"
    path.write_text("file-pw\n")
    env = {k: v for k, v in BASE.items() if k != "MIG_DB_PASSWORD"}
    assert load_db_config({**env, "MIG_DB_PASSWORD_FILE": str(path)}).password == "file-pw"
    with pytest.raises(ConfigError, match="mutually exclusive"):
        load_db_config({**BASE, "MIG_DB_PASSWORD_FILE": str(path)})
    (tmp_path / "empty").write_text("")
    with pytest.raises(ConfigError, match="is empty"):
        load_db_config({**env, "MIG_DB_PASSWORD_FILE": str(tmp_path / "empty")})
    with pytest.raises(ConfigError, match="unreadable"):
        load_db_config({**env, "MIG_DB_PASSWORD_FILE": str(tmp_path / "missing")})


# --- app configuration --------------------------------------------------------------


def test_app_config_requires_a_32_byte_key():
    cfg = load_config({**BASE, "MIG_SECRET_KEY": KEY})
    assert len(cfg.secret_key) == 32 and cfg.log_level == "INFO"
    assert "secret_key" not in repr(cfg).lower() or KEY not in repr(cfg)
    with pytest.raises(ConfigError, match="SECRET_KEY"):
        load_config(BASE)
    with pytest.raises(ConfigError, match="32 bytes"):
        load_config({**BASE, "MIG_SECRET_KEY": "QUJD"})
    with pytest.raises(ConfigError, match="base64"):
        load_config({**BASE, "MIG_SECRET_KEY": "not base64!!"})


def test_previous_keys_are_parsed_for_rotation():
    cfg = load_config({**BASE, "MIG_SECRET_KEY": KEY, "MIG_SECRET_KEYS_PREVIOUS": f"{KEY},{KEY}"})
    assert len(cfg.previous_secret_keys) == 2
    with pytest.raises(ConfigError, match=r"SECRET_KEYS_PREVIOUS\[1\]"):
        load_config({**BASE, "MIG_SECRET_KEY": KEY, "MIG_SECRET_KEYS_PREVIOUS": f"{KEY},short"})


def test_log_level_is_validated():
    assert load_config({**BASE, "MIG_SECRET_KEY": KEY, "MIG_LOG_LEVEL": "debug"}).log_level == "DEBUG"
    with pytest.raises(ConfigError, match="LOG_LEVEL"):
        load_config({**BASE, "MIG_SECRET_KEY": KEY, "MIG_LOG_LEVEL": "chatty"})


def test_app_config_lost_the_hmac_clock_skew():
    assert not hasattr(load_config({**BASE, "MIG_SECRET_KEY": KEY}), "auth_max_skew_sec")


# --- migrator ------------------------------------------------------------------------


def test_the_only_migration_is_the_redesign_schema():
    found = migrate.discover()
    assert [(m.version, m.name) for m in found] == [("0001", "mig_schema")]
    assert "vm_command" in found[0].sql and "CREATE TABLE `command_report`" in found[0].sql
    assert "job_info" not in found[0].sql and "agent_outbox" not in found[0].sql


def test_legacy_table_list_covers_v1_and_the_old_v2_schema():
    assert {"job_info", "server_basic", "module_info"} <= set(migrate.LEGACY_TABLES)      # v1
    assert {"agent_outbox", "enrollment_token", "tofu_state", "job_event_outbox"} <= set(migrate.LEGACY_TABLES)
    assert not set(migrate.LEGACY_TABLES) & {"vm_command", "command_report", "api_key", "security_event"}


def test_bad_migration_file_names_are_refused(tmp_path):
    (tmp_path / "1_x.sql").write_text("SELECT 1;")
    with pytest.raises(migrate.MigrationError, match="bad migration file name"):
        migrate.discover(tmp_path)


def test_duplicate_versions_are_refused(tmp_path):
    (tmp_path / "0001_a.sql").write_text("SELECT 1;")
    (tmp_path / "0001_b.sql").write_text("SELECT 2;")
    with pytest.raises(migrate.MigrationError, match="duplicate migration version"):
        migrate.discover(tmp_path)


def test_checksum_follows_the_bytes(tmp_path):
    path = tmp_path / "0001_a.sql"
    path.write_text("SELECT 1;")
    first = migrate.discover(tmp_path)[0].checksum
    path.write_text("SELECT 2;")
    assert migrate.discover(tmp_path)[0].checksum != first


def test_statement_splitter_understands_quotes_and_comments():
    sql = """
    -- a comment; with a semicolon
    CREATE TABLE t (s VARCHAR(10) DEFAULT 'a;b');
    /* block ; comment */
    INSERT INTO t VALUES ("x;y");   # trailing comment ;
    """
    statements = migrate.split_statements(sql)
    assert len(statements) == 2
    assert statements[0].startswith("CREATE TABLE") and "'a;b'" in statements[0]
    assert '"x;y"' in statements[1]


def test_the_real_schema_splits_into_five_create_tables():
    statements = migrate.split_statements(migrate.discover()[0].sql)
    creates = [s for s in statements if s.lstrip().upper().startswith("CREATE TABLE")]
    assert len(creates) == 5
    assert len(statements) == len(creates)      # nothing else in the file
