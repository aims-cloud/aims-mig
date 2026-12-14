"""Sweeper - four periodic scans (RESTRUCTURE_PLAN_2026-09-21 §1.3).

Each item has its own interval and per-round batch limit
(``MIG_SWEEPER_<ITEM>_INTERVAL_SEC`` / ``_BATCH``):

============ ====================================================================================
redeliver    A leased command whose lease expired becomes deliverable again on its own - the
             next ``GET /agent/v1/inbox`` picks it up, so nothing has to push it. What the
             sweeper does have to do is end the ones that will never arrive: a command already
             delivered ``commands.MAX_DELIVERIES`` (10) times whose lease expired again is
             dead-lettered (``undeliverable``) and reported, instead of being handed out an
             eleventh time.
expire       A live command past its ``ttl_sec`` (``dtExpiresAt``) is dead-lettered
             (``expired``) and reported, whether or not a VM ever asked for it.
report_retry Pending ``command_report`` rows whose backoff elapsed are POSTed to rest-api
             (``core/report.py``): 2xx -> ``sent``, 4xx / redirect -> ``dead`` at once,
             5xx / network -> exponential backoff until ``MIG_RESTAPI_MAX_ATTEMPTS``.
             Without ``MIG_RESTAPI_URL`` the item is a no-op and rows stay ``pending``
             (rest-api does not exist yet - plan §8).
cleanup      ``vm_command`` rows finished (acked or dead) longer ago than
             ``MIG_COMMAND_RETENTION_DAYS``, whose reports are all settled, are deleted -
             their ``command_report`` rows go with them (ON DELETE CASCADE), and so do the
             ``vm_command_seq`` rows of VMs with no commands left. ``security_event`` rows
             older than ``MIG_SECURITY_EVENT_RETENTION_DAYS`` are deleted too.
============ ====================================================================================

Single active instance: a round runs only while holding the MariaDB named lock
``GET_LOCK('mig.sweeper.<db>', 0)`` on a dedicated connection; other instances
skip the round. Every change is a conditional, row-locked UPDATE anyway, so a
lost lock (connection drop) can at worst duplicate a no-op.

Clock: every comparison uses the DB server clock (``UTC_TIMESTAMP(3)`` in the
scan SQL), never the worker host clock. The one exception is the report
backoff, which is computed from the worker clock and written as an absolute
DB timestamp.

Isolation: an exception in one item (or one row) is logged and does not stop
the other items, the rest of the batch or the loop.
"""

from __future__ import annotations

import logging
import threading
import time
from dataclasses import dataclass
from typing import Any, Callable

from ..core import commands, report
from ..core.config import SWEEP_ITEM_DEFAULTS, RestApiConfig, SweepItem, WorkerConfig
from ..core.states import DEAD_EXPIRED, DEAD_UNDELIVERABLE, REPORT_DEAD

log = logging.getLogger(__name__)

LOCK_TIMEOUT_SEC = 0


@dataclass
class SweepSettings:
    command_retention_days: int = 30
    security_event_retention_days: int = 90
    restapi: RestApiConfig = None  # type: ignore[assignment]

    def __post_init__(self) -> None:
        if self.restapi is None:
            self.restapi = RestApiConfig()

    @classmethod
    def from_config(cls, cfg: WorkerConfig) -> "SweepSettings":
        return cls(cfg.command_retention_days, cfg.security_event_retention_days, cfg.restapi)


def _execute_count(cur: Any, sql: str, params: tuple) -> int:
    cur.execute(sql, params)
    return cur.rowcount


class Sweeper:
    ITEMS = tuple(SWEEP_ITEM_DEFAULTS)

    def __init__(self, pool: Any, *, settings: SweepSettings | None = None,
                 items: dict[str, SweepItem] | None = None, tick_sec: float = 1.0,
                 lock_name: str | None = None, client: Any = None):
        self.pool = pool
        self.settings = settings or SweepSettings()
        self.items = {k: SweepItem(*v) for k, v in SWEEP_ITEM_DEFAULTS.items()}
        self.items.update(items or {})
        self.tick_sec = tick_sec
        self.lock_name = (lock_name or f"mig.sweeper.{pool.config.name}")[:64]
        # tests inject a fake rest-api client; otherwise one is built when the URL is configured
        self.client = client if client is not None else (
            report.ReportClient(self.settings.restapi) if self.settings.restapi.enabled else None)
        self._next_due: dict[str, float] = {k: 0.0 for k in self.ITEMS}
        self._stop = threading.Event()
        self.round_hook: Callable[[], None] | None = None   # tests: runs inside the lock
        self._scans: dict[str, Callable[[int], Any]] = {
            "redeliver": self.scan_redeliver,
            "expire": self.scan_expire,
            "report_retry": self.scan_report_retry,
            "cleanup": self.scan_cleanup,
        }

    # -- loop -------------------------------------------------------------------
    def stop(self) -> None:
        self._stop.set()

    def run(self) -> None:
        log.info("sweeper started (lock=%s, reporting=%s)", self.lock_name,
                 "on" if self.client is not None else "off")
        while not self._stop.is_set():
            try:
                self.run_once()
            except Exception:  # never exit on a failed round (DB down, lock connection lost, ...)
                log.exception("sweeper round failed")
            self._stop.wait(self.tick_sec)
        log.info("sweeper stopped")

    def run_once(self, *, force: bool = False, only: tuple[str, ...] | None = None) -> dict[str, Any] | None:
        """One round over due items (``force``: all selected items). None if another instance holds the lock."""
        now_mono = time.monotonic()
        names = [n for n in (only or self.ITEMS) if force or self._next_due.get(n, 0.0) <= now_mono]
        if not names:
            return {}
        with self.pool.connection() as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT GET_LOCK(%s, %s) AS got", (self.lock_name, LOCK_TIMEOUT_SEC))
                got = cur.fetchone()["got"]
            if got != 1:
                log.debug("sweeper lock %s held by another instance; skipping round", self.lock_name)
                return None
            try:
                if self.round_hook is not None:
                    self.round_hook()
                results: dict[str, Any] = {}
                for name in names:
                    if self._stop.is_set() and not force:
                        break
                    item = self.items[name]
                    self._next_due[name] = time.monotonic() + item.interval_sec
                    try:
                        results[name] = self._scans[name](item.batch)
                    except Exception as exc:
                        log.exception("sweeper item %s failed", name)
                        results[name] = f"error: {type(exc).__name__}: {exc}"
                return results
            finally:
                try:
                    with conn.cursor() as cur:
                        cur.execute("SELECT RELEASE_LOCK(%s) AS r", (self.lock_name,))
                except Exception:  # connection gone: the server released the lock with it
                    log.warning("releasing sweeper lock failed", exc_info=True)

    # -- helpers ----------------------------------------------------------------
    def _select(self, fn: Callable[[Any], list[dict]]) -> list[dict]:
        return self.pool.run_in_transaction(fn)

    def _dead_letter(self, name: str, rows: list[dict], reason: str) -> int:
        """Dead-letter each candidate and queue its report; a failing row is logged and skipped."""
        done = 0
        for row in rows:
            try:
                def work(cur: Any, rid: int = row["nID"]) -> bool:
                    marked = commands.mark_dead(cur, rid, reason)
                    if marked is None:
                        return False       # acked or dead-lettered meanwhile
                    report.enqueue_report(cur, marked, REPORT_DEAD, reason=reason)
                    return True

                if self.pool.run_in_transaction(work):
                    done += 1
            except Exception:
                log.exception("sweeper %s failed for command %s", name, row.get("nID"))
        if done:
            log.info("sweeper %s: %d of %d candidates dead-lettered (%s)", name, done, len(rows), reason)
        return done

    # -- scans ------------------------------------------------------------------
    def scan_redeliver(self, batch: int) -> int:
        """Commands that exhausted their delivery attempts. Everything else redelivers itself."""
        rows = self._select(lambda cur: commands.scan_undeliverable(cur, batch))
        return self._dead_letter("redeliver", rows, DEAD_UNDELIVERABLE)

    def scan_expire(self, batch: int) -> int:
        rows = self._select(lambda cur: commands.scan_expired(cur, batch))
        return self._dead_letter("expire", rows, DEAD_EXPIRED)

    def scan_report_retry(self, batch: int) -> dict[str, int]:
        out = {"sent": 0, "retry": 0, "dead": 0, "skipped": 0}
        if self.client is None:
            rows = self._select(lambda cur: report.due(cur, 1))
            out["skipped"] = len(rows)
            if rows:
                log.debug("report_retry: no %sRESTAPI_URL configured; %d+ report(s) waiting", "MIG_", len(rows))
            return out
        cfg = self.settings.restapi
        for row in self._select(lambda cur: report.due(cur, batch)):
            if self._stop.is_set():
                break
            body = row["tBody"]
            if isinstance(body, (str, bytes)):
                import json as _json
                body = _json.loads(body)
            attempts = row["nAttemptCount"] + 1
            try:
                status = self.client.send(body)
            except report.PermanentError as exc:
                self._settle(report.mark_dead, row["nID"], status=exc.status, error=str(exc))
                out["dead"] += 1
                log.error("report %d rejected by rest-api: %s", row["nID"], exc)
            except report.TransientError as exc:
                if attempts >= cfg.max_attempts:
                    self._settle(report.mark_dead, row["nID"], status=exc.status, error=str(exc))
                    out["dead"] += 1
                    log.error("report %d given up after %d attempts: %s", row["nID"], attempts, exc)
                else:
                    delay = report.backoff_delay(attempts, cfg)
                    self._settle(report.mark_retry, row["nID"], delay_sec=delay, status=exc.status, error=str(exc))
                    out["retry"] += 1
                    log.warning("report %d failed (attempt %d), retrying in %.0fs: %s",
                                row["nID"], attempts, delay, exc)
            else:
                self._settle(report.mark_sent, row["nID"], status)
                out["sent"] += 1
        return out

    def _settle(self, fn: Callable[..., None], report_id: int, *args: Any, **kw: Any) -> None:
        try:
            self.pool.run_in_transaction(lambda cur: fn(cur, report_id, *args, **kw))
        except Exception:
            log.exception("sweeper report_retry could not record the outcome of report %d", report_id)

    def scan_cleanup(self, batch: int) -> dict[str, int]:
        out: dict[str, int] = {}
        steps = {
            # A finished command is deleted only once every report about it is settled, so a
            # rest-api outage can never make a report disappear before it was delivered.
            "commands": (
                "DELETE FROM vm_command WHERE (dtAckedAt IS NOT NULL OR dtDeadAt IS NOT NULL) "
                "AND COALESCE(dtAckedAt, dtDeadAt) <= UTC_TIMESTAMP(3) - INTERVAL %s DAY "
                "AND NOT EXISTS (SELECT 1 FROM command_report r "
                "                WHERE r.nCommandID = vm_command.nID AND r.sStatus = 'pending') "
                "ORDER BY nID LIMIT %s",
                (self.settings.command_retention_days, batch)),
            # A VM that has no commands left needs no sequence row; a new one starts at 1 again,
            # which is fine because nothing remembers the old numbers either.
            "sequences": (
                "DELETE FROM vm_command_seq WHERE NOT EXISTS "
                "(SELECT 1 FROM vm_command c WHERE c.sVMID = vm_command_seq.sVMID) LIMIT %s",
                (batch,)),
            "security_events": (
                "DELETE FROM security_event WHERE dtLastAt <= UTC_TIMESTAMP(3) - INTERVAL %s DAY LIMIT %s",
                (self.settings.security_event_retention_days, batch)),
        }
        for name, (sql, params) in steps.items():
            try:
                out[name] = self.pool.run_in_transaction(lambda cur, q=sql, p=params: _execute_count(cur, q, p))
            except Exception:
                log.exception("sweeper cleanup %s failed", name)
                out[name] = -1
        return out
