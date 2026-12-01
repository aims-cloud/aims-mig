"""PyMySQL connection pool and transaction helpers.

Rules enforced here:

* Connections are opened with ``autocommit=False``. Nothing in mig_mq_server may
  rely on autocommit; every write goes through :meth:`ConnectionPool.transaction`
  (or :meth:`ConnectionPool.run_in_transaction`), which commits on success and
  rolls back on any exception.
* A connection returned to the pool is always rolled back first, so a caller
  that forgot to commit can never leak an open transaction (and its locks) to
  the next borrower.
* Idle connections are pinged before reuse and replaced by a new connection if
  the ping fails; connections that raised a connection-level error are
  discarded instead of pooled.
* Every session runs with ``time_zone='+00:00'`` so ``CURRENT_TIMESTAMP`` and
  ``UTC_TIMESTAMP()`` agree; all ``dt*`` columns hold UTC.

Anything that decides on a row must read it with ``SELECT ... FOR UPDATE``
inside a transaction. Under InnoDB's default REPEATABLE READ a plain
``SELECT`` inside a transaction reads a snapshot and must not be used as the
basis of a conditional write.

Lock order in the command queue: the sequence counter first, then the command
row, then its report. Nothing else takes two locks at once.
"""

from __future__ import annotations

import logging
import re
import threading
import time
from collections import deque
from contextlib import contextmanager
from typing import Any, Callable, Iterator, TypeVar

import pymysql
import pymysql.cursors
from pymysql.err import InterfaceError, OperationalError

from .config import DBConfig, connect_kwargs

log = logging.getLogger(__name__)

T = TypeVar("T")

SESSION_INIT_SQL = (
    "SET time_zone='+00:00', "
    "sql_mode='STRICT_ALL_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_ZERO_DATE,NO_ZERO_IN_DATE,NO_ENGINE_SUBSTITUTION'"
)

# MariaDB/MySQL error codes.
ER_LOCK_WAIT_TIMEOUT = 1205
ER_LOCK_DEADLOCK = 1213
CR_CONN_HOST_ERROR = 2003
CR_SERVER_GONE_ERROR = 2006
CR_SERVER_LOST = 2013
ER_DUP_ENTRY = 1062

_CONNECTION_LOST_CODES = frozenset({CR_CONN_HOST_ERROR, CR_SERVER_GONE_ERROR, CR_SERVER_LOST})
READ_COMMITTED = "READ COMMITTED"
ISOLATION_LEVELS = frozenset({"READ UNCOMMITTED", READ_COMMITTED, "REPEATABLE READ", "SERIALIZABLE"})

_RETRYABLE_CODES = _CONNECTION_LOST_CODES | {ER_LOCK_WAIT_TIMEOUT, ER_LOCK_DEADLOCK}
_IDENTIFIER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,63}$")


class PoolTimeout(RuntimeError):
    """No connection became available within the requested timeout."""


def error_code(exc: BaseException) -> int | None:
    args = getattr(exc, "args", ())
    if args and isinstance(args[0], int):
        return args[0]
    return None


def is_connection_error(exc: BaseException) -> bool:
    if isinstance(exc, InterfaceError):
        return True
    return isinstance(exc, OperationalError) and error_code(exc) in _CONNECTION_LOST_CODES


def is_retryable(exc: BaseException) -> bool:
    """Deadlock, lock wait timeout, or lost connection."""
    if isinstance(exc, InterfaceError):
        return True
    return isinstance(exc, OperationalError) and error_code(exc) in _RETRYABLE_CODES


def is_duplicate_key(exc: BaseException) -> bool:
    return isinstance(exc, pymysql.err.IntegrityError) and error_code(exc) == ER_DUP_ENTRY


class ConnectionPool:
    """Bounded, thread-safe PyMySQL connection pool."""

    def __init__(
        self,
        cfg: DBConfig,
        *,
        max_size: int | None = None,
        ping_after_idle_sec: float = 5.0,
        acquire_timeout_sec: float = 30.0,
        connect: Callable[..., Any] = pymysql.connect,
    ):
        self._cfg = cfg
        self._max_size = max_size or cfg.pool_size
        self._ping_after = ping_after_idle_sec
        self._acquire_timeout = acquire_timeout_sec
        self._connect = connect
        self._slots = threading.BoundedSemaphore(self._max_size)
        self._lock = threading.Lock()
        self._idle: deque[tuple[Any, float]] = deque()
        self._closed = False

    @property
    def config(self) -> DBConfig:
        return self._cfg

    def _open(self) -> Any:
        return self._connect(
            **connect_kwargs(self._cfg),
            charset="utf8mb4",
            autocommit=False,
            init_command=SESSION_INIT_SQL,
            cursorclass=pymysql.cursors.DictCursor,
        )

    @staticmethod
    def _close_quietly(conn: Any) -> None:
        try:
            conn.close()
        except Exception:  # already closed / broken socket
            pass

    def _checkout(self) -> Any:
        while True:
            with self._lock:
                item = self._idle.pop() if self._idle else None
            if item is None:
                return self._open()
            conn, released_at = item
            if time.monotonic() - released_at < self._ping_after:
                return conn
            try:
                # No ping(reconnect=True) (deprecated in PyMySQL 1.2): a dead
                # connection is closed and replaced by a freshly opened one,
                # which runs SESSION_INIT_SQL again.
                conn.ping(reconnect=False)
                return conn
            except Exception as exc:
                log.warning("dropping pooled DB connection after failed ping: %s", exc)
                self._close_quietly(conn)

    def _release(self, conn: Any, broken: bool) -> None:
        if not broken:
            try:
                conn.rollback()
            except Exception:
                broken = True
        if broken or self._closed:
            self._close_quietly(conn)
            return
        with self._lock:
            self._idle.append((conn, time.monotonic()))

    @contextmanager
    def connection(self, timeout: float | None = None) -> Iterator[Any]:
        """Borrow a connection. Any uncommitted work is rolled back on return."""
        if self._closed:
            raise RuntimeError("connection pool is closed")
        wait = self._acquire_timeout if timeout is None else timeout
        if not self._slots.acquire(timeout=wait):
            raise PoolTimeout(f"no DB connection available within {wait}s")
        conn = None
        broken = False
        try:
            conn = self._checkout()
            yield conn
        except BaseException as exc:
            broken = is_connection_error(exc)
            raise
        finally:
            if conn is not None:
                self._release(conn, broken)
            self._slots.release()

    @contextmanager
    def transaction(self, isolation: str | None = None) -> Iterator[Any]:
        """Yield a DictCursor inside an explicit transaction.

        Commits when the block exits normally, rolls back on any exception.
        ``isolation`` (one of :data:`ISOLATION_LEVELS`) applies to this
        transaction only (``SET TRANSACTION ISOLATION LEVEL`` without
        ``SESSION``); the session default stays REPEATABLE READ. Queue-style
        reads (``FOR UPDATE SKIP LOCKED``) use ``READ COMMITTED``.
        """
        if isolation is not None and isolation not in ISOLATION_LEVELS:
            raise ValueError(f"invalid isolation level: {isolation!r}")
        with self.connection() as conn:
            if isolation is not None:
                with conn.cursor() as icur:
                    icur.execute(f"SET TRANSACTION ISOLATION LEVEL {isolation}")
            conn.begin()
            cur = conn.cursor()
            try:
                yield cur
                conn.commit()
            except BaseException:
                try:
                    conn.rollback()
                except Exception:
                    pass
                raise
            finally:
                try:
                    cur.close()
                except Exception:
                    pass

    def run_in_transaction(
        self,
        fn: Callable[[Any], T],
        *,
        retries: int = 3,
        backoff_sec: float = 0.05,
        isolation: str | None = None,
    ) -> T:
        """Run ``fn(cursor)`` in a transaction, retrying deadlocks/lost connections.

        ``fn`` must be safe to re-run: if the connection drops during COMMIT the
        outcome is unknown, so state transitions must be conditional
        (``UPDATE ... WHERE sStatus = <expected>``) to stay idempotent.
        """
        attempt = 0
        while True:
            try:
                with self.transaction(isolation) as cur:
                    return fn(cur)
            except Exception as exc:
                if attempt >= retries or not is_retryable(exc):
                    raise
                attempt += 1
                delay = backoff_sec * (2 ** (attempt - 1))
                log.warning("retrying transaction (attempt %d/%d) after %s", attempt, retries, exc)
                time.sleep(delay)

    def close(self) -> None:
        self._closed = True
        with self._lock:
            items = list(self._idle)
            self._idle.clear()
        for conn, _ in items:
            self._close_quietly(conn)


def quote_identifier(name: str) -> str:
    if not _IDENTIFIER_RE.match(name):
        raise ValueError(f"invalid SQL identifier: {name!r}")
    return f"`{name}`"


def lock_row(cur: Any, table: str, key_column: str, key: Any, columns: str = "*") -> dict | None:
    """``SELECT <columns> FROM <table> WHERE <key_column> = %s FOR UPDATE``.

    ``table`` and ``key_column`` are validated identifiers (never user input);
    ``columns`` must be a static column list chosen by the caller.
    """
    if columns != "*":
        cols = ", ".join(quote_identifier(c.strip()) for c in columns.split(","))
    else:
        cols = "*"
    sql = (
        f"SELECT {cols} FROM {quote_identifier(table)} "
        f"WHERE {quote_identifier(key_column)} = %s FOR UPDATE"
    )
    cur.execute(sql, (key,))
    return cur.fetchone()


def create_pool(cfg: DBConfig, **kwargs: Any) -> ConnectionPool:
    return ConnectionPool(cfg, **kwargs)
