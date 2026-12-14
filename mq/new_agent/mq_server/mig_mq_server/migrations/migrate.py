"""Apply pending SQL migrations to the configured database.

Usage (from mq_server/)::

    python -m mig_mq_server.migrations.migrate            # apply pending
    python -m mig_mq_server.migrations.migrate --status   # list applied/pending
    python -m mig_mq_server.migrations.migrate --dry-run  # show what would run

Connection settings come from core/config.py with role ``MIGRATE``
(``MIG_MIGRATE_DB_USER``/``MIG_MIGRATE_DB_PASSWORD`` override ``MIG_DB_USER``/
``MIG_DB_PASSWORD``), since application accounts should not hold DDL rights.

Behaviour:

* Files ``NNNN_<name>.sql`` in this directory are applied in version order.
* History lives in ``schema_migration``; applied versions are skipped, so
  re-running is a no-op (idempotent).
* The checksum of each applied file is stored; if an applied file later
  changes, the run aborts (edit a new migration instead).
* MariaDB DDL commits implicitly, so a migration cannot be rolled back as a
  unit. A version is marked ``applying`` before its first statement and
  ``applied`` after the last. If a run dies in between, the row stays
  ``failed``/``applying`` and later runs refuse to continue until an operator
  repairs the schema and deletes that row ("dirty" state).
* Before the first migration is applied, a target DB already holding a
  **legacy** table (``LEGACY_TABLES``: the v1 names plus the tables of the
  pre-2026-09-18 v2 schema) is refused without running any statement. The
  redesign moved to a new database name, so there is no in-place upgrade;
  finding any of those tables means the wrong database was pointed at, and
  since DDL commits per statement a half-created schema would be dirty.
* ``GET_LOCK`` prevents two migrators from running concurrently.
* Migration files must not contain ``USE``; they run against the configured DB.
"""

from __future__ import annotations

import argparse
import hashlib
import logging
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

import pymysql
import pymysql.cursors

from mig_mq_server.core.config import ConfigError, DBConfig, connect_kwargs, load_db_config

log = logging.getLogger("mig_mq_server.migrate")

MIGRATIONS_DIR = Path(__file__).resolve().parent
HISTORY_TABLE = "schema_migration"
_FILE_RE = re.compile(r"^(\d{4})_([a-z0-9_]+)\.sql$")
# v1 schema tables whose names v2 migrations reuse; a target DB holding them is refused
# up front, because DDL commits per statement and a half-created v2 schema is dirty.
# Tables that must not exist in a fresh target database.
#   v1:      the original v1 product schema
#   old v2:  the pre-2026-09-18 schema this one replaces (plan §1.3)
LEGACY_TABLES = (
    # v1
    "job_detail", "job_info", "module_info", "server_basic", "server_module_info",
    # old v2
    "action_event", "agent_nonce", "agent_outbox", "agent_outbox_seq", "credential",
    "enrollment_token", "job_attachment", "job_event_outbox", "job_resource", "job_token",
    "runner_credential", "tofu_state",
)
V1_TABLES = LEGACY_TABLES  # backwards-compatible alias
_USE_RE = re.compile(r"^\s*USE\s", re.IGNORECASE)

HISTORY_DDL = f"""
CREATE TABLE IF NOT EXISTS `{HISTORY_TABLE}` (
  `nID` BIGINT NOT NULL AUTO_INCREMENT,
  `sVersion` VARCHAR(16) NOT NULL,
  `sName` VARCHAR(255) NOT NULL,
  `sChecksum` CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `sStatus` VARCHAR(16) NOT NULL,
  `sError` VARCHAR(2048) DEFAULT NULL,
  `nDurationMs` BIGINT DEFAULT NULL,
  `dtStartedAt` DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  `dtFinishedAt` DATETIME(3) DEFAULT NULL,
  PRIMARY KEY (`nID`),
  UNIQUE KEY `uk_schema_migration_version` (`sVersion`),
  CONSTRAINT `chk_schema_migration_status` CHECK (`sStatus` IN ('applying','applied','failed'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
"""


class MigrationError(RuntimeError):
    pass


@dataclass(frozen=True)
class Migration:
    version: str
    name: str
    path: Path
    sql: str
    checksum: str


def discover(directory: Path = MIGRATIONS_DIR) -> list[Migration]:
    found: dict[str, Migration] = {}
    for path in sorted(directory.iterdir()):
        if path.suffix != ".sql":
            continue
        m = _FILE_RE.match(path.name)
        if not m:
            raise MigrationError(f"bad migration file name: {path.name} (expected NNNN_name.sql)")
        version, name = m.group(1), m.group(2)
        if version in found:
            raise MigrationError(f"duplicate migration version {version}")
        raw = path.read_bytes()
        found[version] = Migration(version, name, path, raw.decode("utf-8"), hashlib.sha256(raw).hexdigest())
    return [found[v] for v in sorted(found)]


def split_statements(sql: str) -> list[str]:
    """Split a SQL script on ``;`` outside quotes/identifiers/comments.

    Supports '...', "...", `...`, -- and # line comments, /* */ block comments.
    DELIMITER / stored-program bodies are not supported.
    """
    statements: list[str] = []
    buf: list[str] = []
    i, n = 0, len(sql)
    quote: str | None = None
    while i < n:
        c = sql[i]
        nxt = sql[i + 1] if i + 1 < n else ""
        if quote:
            buf.append(c)
            if c == "\\" and quote != "`" and i + 1 < n:
                buf.append(nxt)
                i += 2
                continue
            if c == quote:
                if nxt == quote:  # doubled quote escape
                    buf.append(nxt)
                    i += 2
                    continue
                quote = None
            i += 1
            continue
        if c in ("'", '"', "`"):
            quote = c
            buf.append(c)
            i += 1
            continue
        if (c == "-" and nxt == "-" and (i + 2 >= n or sql[i + 2] in " \t\r\n")) or c == "#":
            end = sql.find("\n", i)
            i = n if end == -1 else end + 1
            buf.append("\n")
            continue
        if c == "/" and nxt == "*":
            end = sql.find("*/", i + 2)
            if end == -1:
                raise MigrationError("unterminated /* comment")
            i = end + 2
            buf.append(" ")
            continue
        if c == ";":
            stmt = "".join(buf).strip()
            if stmt:
                statements.append(stmt)
            buf = []
            i += 1
            continue
        buf.append(c)
        i += 1
    if quote:
        raise MigrationError("unterminated quoted string")
    tail = "".join(buf).strip()
    if tail:
        statements.append(tail)
    return statements


def open_connection(cfg: DBConfig) -> Any:
    return pymysql.connect(
        **connect_kwargs(cfg),
        charset="utf8mb4",
        autocommit=False,
        init_command="SET time_zone='+00:00'",
        cursorclass=pymysql.cursors.DictCursor,
    )


def _history(cur: Any) -> dict[str, dict]:
    cur.execute(f"SELECT sVersion, sName, sChecksum, sStatus FROM `{HISTORY_TABLE}` ORDER BY sVersion")
    return {row["sVersion"]: row for row in cur.fetchall()}


def _lock_name(db_name: str) -> str:
    return ("mig_migrate:" + db_name)[:64]


def _legacy_tables(cur: Any) -> list[str]:
    cur.execute(
        "SELECT TABLE_NAME AS t FROM information_schema.TABLES "
        "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME IN %s ORDER BY TABLE_NAME",
        (LEGACY_TABLES,),
    )
    return [row["t"] for row in cur.fetchall()]


def apply_migrations(
    cfg: DBConfig,
    *,
    directory: Path = MIGRATIONS_DIR,
    dry_run: bool = False,
    lock_timeout_sec: int = 30,
    connect: Callable[[DBConfig], Any] = open_connection,
) -> list[str]:
    """Apply pending migrations; return the versions applied (or that would be)."""
    migrations = discover(directory)
    for mig in migrations:
        if any(_USE_RE.match(s) for s in split_statements(mig.sql)):
            raise MigrationError(f"{mig.path.name}: USE statements are not allowed")

    conn = connect(cfg)
    try:
        cur = conn.cursor()
        cur.execute("SELECT DATABASE() AS db")
        current = cur.fetchone()["db"]
        if current != cfg.name:
            raise MigrationError(f"connected to database {current!r}, expected {cfg.name!r}")

        cur.execute("SELECT GET_LOCK(%s, %s) AS got", (_lock_name(cfg.name), lock_timeout_sec))
        if cur.fetchone()["got"] != 1:
            raise MigrationError("another migration is running (GET_LOCK timeout)")
        try:
            cur.execute(HISTORY_DDL)
            conn.commit()
            history = _history(cur)

            if not any(row["sStatus"] == "applied" for row in history.values()):
                leftover = _legacy_tables(cur)
                if leftover:
                    raise MigrationError(
                        f"database {cfg.name!r} already holds legacy tables ({', '.join(leftover)}); "
                        "the redesign uses a new database and has no in-place upgrade path. Use an empty "
                        "database or drop the old schema first — nothing was applied"
                    )

            dirty = [v for v, row in history.items() if row["sStatus"] != "applied"]
            if dirty:
                raise MigrationError(
                    f"database is dirty: migration(s) {dirty} did not finish; repair the schema manually "
                    f"and delete the row(s) from {HISTORY_TABLE} before re-running"
                )
            known = {m.version for m in migrations}
            for version in sorted(set(history) - known):
                log.warning("applied migration %s has no file in %s", version, directory)

            pending: list[Migration] = []
            for mig in migrations:
                row = history.get(mig.version)
                if row is None:
                    pending.append(mig)
                elif row["sChecksum"] != mig.checksum:
                    raise MigrationError(
                        f"checksum mismatch for applied migration {mig.path.name}; "
                        "applied migrations must not be edited"
                    )

            if dry_run or not pending:
                return [m.version for m in pending]

            applied: list[str] = []
            for mig in pending:
                _apply_one(conn, cur, mig)
                applied.append(mig.version)
            return applied
        finally:
            try:
                cur.execute("SELECT RELEASE_LOCK(%s)", (_lock_name(cfg.name),))
                cur.fetchall()
            except Exception:
                pass
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _apply_one(conn: Any, cur: Any, mig: Migration) -> None:
    statements = split_statements(mig.sql)
    log.info("applying %s (%d statements)", mig.path.name, len(statements))
    cur.execute(
        f"INSERT INTO `{HISTORY_TABLE}` (sVersion, sName, sChecksum, sStatus) VALUES (%s, %s, %s, 'applying')",
        (mig.version, mig.name, mig.checksum),
    )
    conn.commit()
    started = time.monotonic()
    for index, stmt in enumerate(statements, 1):
        try:
            cur.execute(stmt)
        except Exception as exc:
            try:
                conn.rollback()
            except Exception:
                pass
            message = f"statement {index}/{len(statements)} failed: {exc}"
            try:
                cur.execute(
                    f"UPDATE `{HISTORY_TABLE}` SET sStatus='failed', sError=%s, dtFinishedAt=UTC_TIMESTAMP(3) "
                    "WHERE sVersion=%s",
                    (message[:2048], mig.version),
                )
                conn.commit()
            except Exception:
                log.exception("could not record failure of %s", mig.path.name)
            raise MigrationError(f"{mig.path.name}: {message}") from exc
    conn.commit()
    cur.execute(
        f"UPDATE `{HISTORY_TABLE}` SET sStatus='applied', nDurationMs=%s, dtFinishedAt=UTC_TIMESTAMP(3) "
        "WHERE sVersion=%s",
        (int((time.monotonic() - started) * 1000), mig.version),
    )
    conn.commit()


def migration_status(cfg: DBConfig, *, directory: Path = MIGRATIONS_DIR) -> list[tuple[str, str, str]]:
    migrations = discover(directory)
    conn = open_connection(cfg)
    try:
        cur = conn.cursor()
        cur.execute(
            "SELECT COUNT(*) AS c FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = %s",
            (HISTORY_TABLE,),
        )
        history = _history(cur) if cur.fetchone()["c"] else {}
    finally:
        conn.close()
    rows = [(m.version, m.name, history.get(m.version, {}).get("sStatus", "pending")) for m in migrations]
    for version in sorted(set(history) - {m.version for m in migrations}):
        rows.append((version, history[version]["sName"], history[version]["sStatus"] + " (file missing)"))
    return rows


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Apply mig_mq_server schema migrations")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--status", action="store_true", help="show applied/pending migrations")
    group.add_argument("--dry-run", action="store_true", help="list pending migrations without applying")
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")

    try:
        cfg = load_db_config(role="MIGRATE")
    except ConfigError as exc:
        log.error("%s", exc)
        return 2
    try:
        if args.status:
            for version, name, status in migration_status(cfg):
                print(f"{version}  {status:<10}  {name}")
            return 0
        versions = apply_migrations(cfg, dry_run=args.dry_run)
    except (MigrationError, pymysql.MySQLError) as exc:
        log.error("migration failed on %s: %s", cfg.describe(), exc)
        return 1
    if args.dry_run:
        print("pending: " + (", ".join(versions) if versions else "none"))
    elif versions:
        log.info("applied: %s", ", ".join(versions))
    else:
        log.info("database %s is up to date", cfg.describe())
    return 0


if __name__ == "__main__":
    sys.exit(main())
