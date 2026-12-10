"""Delivery reports to rest-api (RESTRUCTURE_PLAN_2026-09-21 §0, §4 increment 1).

After the 2026-09-18 redesign the MQ knows exactly two facts about a command:
it was **delivered** (the VM acknowledged it) or it is **not deliverable**
(lease exhausted, ttl elapsed, cancelled). Both are pushed to rest-api over
plain HTTP. The transactional outbox + Debezium CDC path was dropped: if an
outbox is ever needed again it belongs on the rest-api side of the wire
(plan §0).

Two halves live here:

``command_report`` queue
    :func:`enqueue_report` writes one row inside the transaction that acked or
    dead-lettered the command, so a report is never lost and never duplicated
    (UNIQUE ``(nCommandID, sEvent)``). :func:`due` / :func:`mark_*` are what
    the sweeper's ``report_retry`` item drives.

:class:`ReportClient`
    The HTTP client. Rules, in order of how much trouble they save:

    * **Redirects are never followed.** A 3xx would send the bearer token to
      whatever host the redirect names, so it is refused outright and treated
      as a permanent failure - a redirect here means the URL is misconfigured,
      and retrying will not fix it.
    * **4xx is not retried**: rest-api rejected the body (bad token, unknown
      command, malformed report). Retrying an unchanged body is pointless, so
      the row goes straight to ``dead``.
    * **5xx and network errors are retried** with exponential backoff until
      ``max_attempts``, then ``dead``. This is the case that matters today:
      rest-api does not exist yet, so rows pile up as ``pending`` and the
      sweeper's ``cleanup`` retention is what bounds them (plan §8).
    * **The token never reaches a log or the database.** Error text is built
      from the status line and a truncated body, never from the request.
"""

from __future__ import annotations

import json
import logging
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime
from typing import Any, Mapping

from .commands import format_ts, utc_datetime
from .config import RestApiConfig
from .states import REPORT_DEAD, REPORT_DELIVERED

log = logging.getLogger(__name__)

USER_AGENT = "mig-mq/2"
MAX_ERROR_CHARS = 512
MAX_BODY_SNIPPET = 200


# ---------------------------------------------------------------------------
# the command_report queue
# ---------------------------------------------------------------------------


def report_body(row: Mapping[str, Any], event: str, *, reason: str | None, now_dt: datetime) -> dict:
    """The JSON rest-api receives. Keys are the redesign's vocabulary, not the DB's."""
    body = {
        "schema": "mig.command.report.v1",
        "event": event,
        "command_id": row["nID"],
        "request": row["sRequestID"],
        "vm_id": row["sVMID"],
        "seq": row["nSeq"],
        "kind": row["sKind"],
        "delivery_count": row["nDeliveryCount"],
        "at": format_ts(now_dt),
    }
    if reason is not None:
        body["reason"] = reason
    return body


def enqueue_report(cur: Any, row: Mapping[str, Any], event: str, *, reason: str | None = None,
                   now: float | None = None) -> int | None:
    """Queue one report inside the caller's transaction. Returns the row id, or ``None`` if it already existed.

    ``row`` is a ``vm_command`` row as returned by ``commands.ack`` /
    ``commands.mark_dead`` / the sweeper scans.
    """
    if event not in (REPORT_DELIVERED, REPORT_DEAD):
        raise ValueError(f"unknown report event {event!r}")
    now_dt = utc_datetime(time.time() if now is None else now)
    body = report_body(row, event, reason=reason, now_dt=now_dt)
    cur.execute(
        "INSERT IGNORE INTO command_report "
        "(nCommandID, sVMID, nSeq, sRequestID, sEvent, sStatus, tBody, nAttemptCount, dtNextAttemptAt, dtCreatedAt) "
        "VALUES (%s, %s, %s, %s, %s, 'pending', %s, 0, %s, %s)",
        (row["nID"], row["sVMID"], row["nSeq"], row["sRequestID"], event,
         json.dumps(body, separators=(",", ":"), ensure_ascii=False, sort_keys=True), now_dt, now_dt),
    )
    return cur.lastrowid if cur.rowcount == 1 else None


def due(cur: Any, limit: int) -> list[dict]:
    """Pending reports whose backoff elapsed, oldest first (DB clock)."""
    cur.execute(
        "SELECT nID, nCommandID, sEvent, tBody, nAttemptCount FROM command_report "
        "WHERE sStatus = 'pending' AND dtNextAttemptAt <= UTC_TIMESTAMP(3) ORDER BY dtNextAttemptAt, nID LIMIT %s",
        (limit,))
    return list(cur.fetchall())


def mark_sent(cur: Any, report_id: int, status: int, *, now: float | None = None) -> None:
    now_dt = utc_datetime(time.time() if now is None else now)
    cur.execute(
        "UPDATE command_report SET sStatus = 'sent', dtSentAt = %s, nAttemptCount = nAttemptCount + 1, "
        "nLastStatus = %s, sLastError = NULL WHERE nID = %s AND sStatus = 'pending'",
        (now_dt, status, report_id))


def mark_retry(cur: Any, report_id: int, *, delay_sec: float, status: int | None, error: str,
               now: float | None = None) -> None:
    next_dt = utc_datetime((time.time() if now is None else now) + delay_sec)
    cur.execute(
        "UPDATE command_report SET nAttemptCount = nAttemptCount + 1, dtNextAttemptAt = %s, nLastStatus = %s, "
        "sLastError = %s WHERE nID = %s AND sStatus = 'pending'",
        (next_dt, status, error[:MAX_ERROR_CHARS], report_id))


def mark_dead(cur: Any, report_id: int, *, status: int | None, error: str) -> None:
    cur.execute(
        "UPDATE command_report SET sStatus = 'dead', nAttemptCount = nAttemptCount + 1, nLastStatus = %s, "
        "sLastError = %s WHERE nID = %s AND sStatus = 'pending'",
        (status, error[:MAX_ERROR_CHARS], report_id))


def backoff_delay(attempt: int, cfg: RestApiConfig) -> float:
    """Exponential backoff for the *next* attempt after ``attempt`` failures."""
    return float(min(cfg.backoff_base_sec * (2 ** max(0, attempt)), cfg.backoff_max_sec))


# ---------------------------------------------------------------------------
# the HTTP client
# ---------------------------------------------------------------------------


class ReportError(Exception):
    """Base of the two outcomes; never carries the token."""

    def __init__(self, message: str, *, status: int | None = None):
        self.status = status
        super().__init__(message)


class PermanentError(ReportError):
    """4xx, a redirect, or a malformed response: retrying an unchanged body cannot help."""


class TransientError(ReportError):
    """5xx, timeout, DNS, connection refused: retry with backoff."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuse every redirect: following one would hand the bearer token to another host."""

    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        return None


@dataclass
class ReportClient:
    cfg: RestApiConfig

    @property
    def url(self) -> str:
        return self.cfg.url.rstrip("/") + self.cfg.report_path

    def send(self, body: Mapping[str, Any]) -> int:
        """POST one report. Returns the HTTP status, or raises :class:`ReportError`."""
        data = json.dumps(body, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        request = urllib.request.Request(self.url, data=data, method="POST")
        request.add_header("Content-Type", "application/json")
        request.add_header("User-Agent", USER_AGENT)
        if self.cfg.token:
            request.add_header("Authorization", f"Bearer {self.cfg.token}")
        opener = urllib.request.build_opener(_NoRedirect)
        try:
            with opener.open(request, timeout=self.cfg.timeout_sec) as resp:
                resp.read(MAX_BODY_SNIPPET)
                return int(resp.status)
        except urllib.error.HTTPError as exc:
            status = int(exc.code)
            snippet = _snippet(exc)
            if 300 <= status < 400:
                # urllib turns a refused redirect into an HTTPError; never follow it.
                raise PermanentError(f"redirect refused (HTTP {status})", status=status) from None
            if 400 <= status < 500:
                raise PermanentError(f"HTTP {status}: {snippet}", status=status) from None
            raise TransientError(f"HTTP {status}: {snippet}", status=status) from None
        except urllib.error.URLError as exc:
            raise TransientError(f"{type(exc.reason).__name__}: {exc.reason}") from None
        except OSError as exc:
            raise TransientError(f"{type(exc).__name__}: {exc}") from None


def _snippet(exc: urllib.error.HTTPError) -> str:
    try:
        raw = exc.read(MAX_BODY_SNIPPET)
    except Exception:
        return ""
    return raw.decode("utf-8", "replace").replace("\n", " ").strip()
