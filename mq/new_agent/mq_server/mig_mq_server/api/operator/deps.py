"""Shared plumbing of the ``/api/v1`` router (the surface rest-api calls).

Authentication: ``X-API-Key: mgt_...`` (``api_key`` row, only the sha256 is
stored). Missing, unknown, revoked and expired keys all get the same
``401 {"reason": "unauthorized"}``; the precise reason (``missing_api_key``,
``bad_api_key``, ``api_key_expired``) goes to ``security_event``
(``api_auth_failed``, folded per source IP) together with the key hint - never
the key.

Authorization: roles are ordered ``readonly < operator < admin``
(``core/states.API_ROLES``). :func:`require` builds the dependency for a
minimum role; a valid key with a lower role gets ``403 {"reason": "forbidden",
"required_role": ...}`` and an ``api_forbidden`` security event.

Errors use the same ``{"reason": "<code>", ...}`` body as the agent router
(:class:`ApiError` is the agent router's error class).

The listener itself is ``api/internal_main.py`` (default 127.0.0.1:54000);
the public app on 8000 does not mount this router at all.
"""

from __future__ import annotations

import json
import logging
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any, Awaitable, Callable

from fastapi import Request
from starlette.concurrency import run_in_threadpool

from ...core import auth, commands, security_events
from ..agent.deps import AgentApiError as ApiError
from ..agent.deps import ApiContext, client_ip, get_ctx, parse_json_object, read_body

log = logging.getLogger(__name__)

API_KEY_HEADER = "X-API-Key"
READONLY, OPERATOR, ADMIN = "readonly", "operator", "admin"

__all__ = ["ApiError", "ApiContext", "OperatorPrincipal", "require", "get_ctx", "client_ip", "json_body",
           "ts", "parse_ts", "page_params", "path_id", "load_json", "READONLY", "OPERATOR", "ADMIN"]


@dataclass(frozen=True)
class OperatorPrincipal:
    key_id: int
    name: str
    role: str
    source_ip: str | None

    @property
    def actor(self) -> str:
        """Value stored in ``sCreatedBy``-style columns."""
        return f"apikey:{self.name}"[:128]


def _verify(pool: Any, key: str | None) -> auth.ApiPrincipal:
    return pool.run_in_transaction(lambda cur: auth.verify_api_key(cur, key))


async def _authenticate(request: Request) -> OperatorPrincipal:
    ctx = get_ctx(request)
    ip = client_ip(request, ctx.cfg)
    key = request.headers.get(API_KEY_HEADER)
    try:
        if not key:
            raise auth.AuthError("missing_api_key")
        principal = await run_in_threadpool(_verify, ctx.pool, key)
    except auth.AuthError as exc:
        hint = auth.token_hint(key, auth.API_KEY_PREFIX) if auth.is_well_formed_token(
            key, auth.API_KEY_PREFIX) else None
        await run_in_threadpool(
            security_events.record, ctx.pool, security_events.API_AUTH_FAILED, exc.reason, source_ip=ip,
            detail={"method": request.method, "path": request.url.path, "key_hint": hint},
            window_sec=ctx.cfg.security_event_window_sec)
        raise ApiError(401, "unauthorized") from None
    return OperatorPrincipal(principal.key_id, principal.name, principal.role, ip)


def require(role: str) -> Callable[[Request], Awaitable[OperatorPrincipal]]:
    """Dependency: authenticated key whose role is at least ``role``."""

    async def dependency(request: Request) -> OperatorPrincipal:
        principal = await _authenticate(request)
        if not auth.role_allows(principal.role, role):
            ctx = get_ctx(request)
            await run_in_threadpool(
                security_events.record, ctx.pool, security_events.API_FORBIDDEN, f"requires_{role}",
                source_ip=principal.source_ip,
                detail={"method": request.method, "path": request.url.path, "key": principal.name,
                        "role": principal.role},
                window_sec=ctx.cfg.security_event_window_sec)
            raise ApiError(403, "forbidden", required_role=role)
        return principal

    dependency.__name__ = f"require_{role}"
    return dependency


# ---------------------------------------------------------------------------
# small helpers shared by the operator routers
# ---------------------------------------------------------------------------


async def json_body(request: Request) -> dict:
    ctx = get_ctx(request)
    return parse_json_object(await read_body(request, ctx.cfg.request_max_bytes))


def ts(value: datetime | None) -> str | None:
    return commands.format_ts(value)


def parse_ts(value: Any, name: str) -> datetime | None:
    """ISO-8601 (``...Z`` or offset) -> naive UTC datetime."""
    if value is None or value == "":
        return None
    if isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            parsed = None
        if parsed is not None:
            if parsed.tzinfo is not None:
                parsed = parsed.astimezone(timezone.utc).replace(tzinfo=None)
            return parsed
    raise ApiError(400, "bad_request", detail=f"{name} must be an ISO-8601 timestamp")


def page_params(request: Request, *, default_limit: int = 50, max_limit: int = 500) -> tuple[int, int]:
    def one(name: str, default: int, maximum: int | None) -> int:
        raw = request.query_params.get(name)
        if raw is None or raw == "":
            return default
        if not raw.isascii() or not raw.isdigit() or len(raw) > 9:
            raise ApiError(400, "bad_request", detail=f"{name} must be a non-negative integer")
        value = int(raw)
        return value if maximum is None else min(value, maximum)

    limit = one("limit", default_limit, max_limit)
    if limit < 1:
        raise ApiError(400, "bad_request", detail="limit must be >= 1")
    return limit, one("offset", 0, None)


def path_id(value: str) -> int:
    if not value.isascii() or not value.isdigit() or len(value) > 18:
        raise ApiError(404, "not_found")
    return int(value)


def load_json(value: Any) -> Any:
    if value is None:
        return None
    return json.loads(value) if isinstance(value, (str, bytes)) else value
