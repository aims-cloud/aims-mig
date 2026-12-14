"""Authentication primitives.

What is left after the 2026-09-18 redesign (RESTRUCTURE_PLAN_2026-09-21 §1.1):

1. Token generation, hashing and format checks.
2. API key issue / verification and role checks - the single credential the MQ
   still owns, used by rest-api on ``/api/v1``.

What went away, and where it went:

* The old HMAC request signing, nonce replay protection, encrypted agent
  secrets and the machine fingerprint. VM identity is now a header
  (``X-MIG-VM-ID``) checked against the command's ``vm_id`` - the user's
  decision for an internal-only deployment, and a deliberate security
  regression. The **test vectors of the removed scheme are preserved** so
  rest-api can reimplement it; the code itself is in git at ``b34c318``.
* Enrollment tokens: enrollment is rest-api's.

Pure functions take no DB handle. Functions that touch the DB take a PyMySQL
cursor that is already inside a transaction (see core/db.py).
"""

from __future__ import annotations

import base64
import hashlib
import re
import secrets
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any

from .states import API_ROLES


class AuthError(Exception):
    """Authentication failed. ``reason`` is a stable machine-readable code.

    The reason is for the audit trail; responses must not distinguish
    ``bad_api_key`` from ``api_key_expired``.
    """

    def __init__(self, reason: str, detail: str = ""):
        self.reason = reason
        self.detail = detail
        super().__init__(f"{reason}: {detail}" if detail else reason)


# ---------------------------------------------------------------------------
# 1. Tokens
# ---------------------------------------------------------------------------

API_KEY_PREFIX = "mgt_"        # operator / rest-api API key - the only token prefix left (plan §2.1)
TOKEN_RANDOM_BYTES = 32
_TOKEN_BODY_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")  # base64url(32 bytes), no padding
HINT_CHARS = 6


def generate_token(prefix: str) -> str:
    body = base64.urlsafe_b64encode(secrets.token_bytes(TOKEN_RANDOM_BYTES)).rstrip(b"=").decode("ascii")
    return prefix + body


def hash_token(token: str) -> str:
    """sha256 hex of the full token string (prefix included). Only this is stored."""
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def token_hint(token: str, prefix: str) -> str:
    """Short non-secret identifier shown to operators (``mgt_AbC123``)."""
    return token[: len(prefix) + HINT_CHARS]


def is_well_formed_token(token: Any, prefix: str) -> bool:
    return (
        isinstance(token, str)
        and token.startswith(prefix)
        and bool(_TOKEN_BODY_RE.match(token[len(prefix):]))
    )


# ---------------------------------------------------------------------------
# Time helpers (all DB datetimes are naive UTC)
# ---------------------------------------------------------------------------


def utc_datetime(epoch: float) -> datetime:
    return datetime.fromtimestamp(epoch, tz=timezone.utc).replace(tzinfo=None)


def _now(now: float | None) -> float:
    return time.time() if now is None else now


# ---------------------------------------------------------------------------
# 2. API keys
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ApiPrincipal:
    key_id: int
    name: str
    role: str


API_KEY_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$")


def role_allows(role: str, required: str) -> bool:
    if role not in API_ROLES or required not in API_ROLES:
        return False
    return API_ROLES.index(role) >= API_ROLES.index(required)


def issue_api_key(
    cur: Any,
    *,
    name: str,
    role: str,
    expires_at: datetime | None = None,
    created_by: str | None = None,
) -> tuple[str, int]:
    if role not in API_ROLES:
        raise ValueError(f"role must be one of {API_ROLES}")
    key = generate_token(API_KEY_PREFIX)
    cur.execute(
        "INSERT INTO api_key (sName, sKeyHash, sKeyHint, sRole, dtExpiresAt, sCreatedBy) "
        "VALUES (%s, %s, %s, %s, %s, %s)",
        (name, hash_token(key), token_hint(key, API_KEY_PREFIX), role, expires_at, created_by),
    )
    return key, cur.lastrowid


def verify_api_key(cur: Any, key: str | None, *, now: float | None = None) -> ApiPrincipal:
    if not key or not is_well_formed_token(key, API_KEY_PREFIX):
        raise AuthError("bad_api_key")
    cur.execute(
        "SELECT nID, sName, sRole, dtExpiresAt, dtRevokedAt FROM api_key WHERE sKeyHash = %s",
        (hash_token(key),),
    )
    row = cur.fetchone()
    now_dt = utc_datetime(_now(now))
    if row is None or row["dtRevokedAt"] is not None:
        raise AuthError("bad_api_key")
    if row["dtExpiresAt"] is not None and row["dtExpiresAt"] <= now_dt:
        raise AuthError("api_key_expired")
    # Throttled last-used stamp: at most one write per key per minute.
    cur.execute(
        "UPDATE api_key SET dtLastUsedAt = %s WHERE nID = %s "
        "AND (dtLastUsedAt IS NULL OR dtLastUsedAt < %s - INTERVAL 60 SECOND)",
        (now_dt, row["nID"], now_dt),
    )
    return ApiPrincipal(key_id=row["nID"], name=row["sName"], role=row["sRole"])
