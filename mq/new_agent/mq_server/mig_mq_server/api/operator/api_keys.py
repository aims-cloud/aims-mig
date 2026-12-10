"""API keys - how rest-api authenticates to the MQ. All endpoints require ``admin``.

* ``POST /api/v1/api-keys`` ``{name, role, expires_in_sec?}`` -> 201
  ``{id, name, role, key, key_hint, expires_at}``. ``key`` is returned exactly
  once (only its sha256 is stored). 409 ``name_taken``.
* ``GET /api/v1/api-keys`` -> ``{items: [{id, name, role, key_hint, expires_at,
  revoked_at, last_used_at, created_by, created_at, active}]}``.
* ``DELETE /api/v1/api-keys/{id}`` -> ``{id, revoked_at}``. 409
  ``last_admin_key`` when it is the last active admin key (the CLI bootstrap
  only works on an empty key table, so revoking it would lock everyone out).

The very first admin key is created with the CLI, not over HTTP:
``python -m mig_mq_server.cli create-api-key --role admin --name <name> --bootstrap``.

Keys carry the ``mgt_`` prefix (plan §2.1).
"""

from __future__ import annotations

import time
from typing import Any

from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from ...core import auth
from ...core.db import is_duplicate_key
from ...core.states import API_ROLES
from .deps import ADMIN, ApiError, OperatorPrincipal, get_ctx, json_body, path_id, require, ts

router = APIRouter()

NAME_RE = auth.API_KEY_NAME_RE
MAX_TTL_SEC = 10 * 365 * 86400


def _row(r: dict, now_dt: Any) -> dict:
    return {
        "id": r["nID"], "name": r["sName"], "role": r["sRole"], "key_hint": r["sKeyHint"],
        "expires_at": ts(r["dtExpiresAt"]), "revoked_at": ts(r["dtRevokedAt"]),
        "last_used_at": ts(r["dtLastUsedAt"]), "created_by": r["sCreatedBy"], "created_at": ts(r["dtCreatedAt"]),
        "active": r["dtRevokedAt"] is None and (r["dtExpiresAt"] is None or r["dtExpiresAt"] > now_dt),
    }


@router.post("/api-keys")
async def create_key(request: Request, principal: OperatorPrincipal = Depends(require(ADMIN))) -> JSONResponse:
    ctx = get_ctx(request)
    data = await json_body(request)
    name, role, ttl = data.get("name"), data.get("role"), data.get("expires_in_sec")
    if not isinstance(name, str) or not NAME_RE.match(name):
        raise ApiError(400, "bad_request", detail="name must match [A-Za-z0-9][A-Za-z0-9._@-]{0,127}")
    if role not in API_ROLES:
        raise ApiError(400, "bad_request", detail=f"role must be one of {list(API_ROLES)}")
    if ttl is not None and (not isinstance(ttl, int) or isinstance(ttl, bool) or not 0 < ttl <= MAX_TTL_SEC):
        raise ApiError(400, "bad_request", detail=f"expires_in_sec must be 1..{MAX_TTL_SEC}")
    expires_at = auth.utc_datetime(time.time() + ttl) if ttl else None

    def work(cur: Any) -> tuple[str, int]:
        return auth.issue_api_key(cur, name=name, role=role, expires_at=expires_at, created_by=principal.actor)

    try:
        key, key_id = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    except Exception as exc:
        if is_duplicate_key(exc):
            raise ApiError(409, "name_taken") from None
        raise
    body = {"id": key_id, "name": name, "role": role, "key": key,
            "key_hint": auth.token_hint(key, auth.API_KEY_PREFIX), "expires_at": ts(expires_at)}
    return JSONResponse(body, status_code=201, headers={"Cache-Control": "no-store"})


@router.get("/api-keys")
async def list_keys(request: Request, _: OperatorPrincipal = Depends(require(ADMIN))) -> dict:
    ctx = get_ctx(request)

    def work(cur: Any) -> list[dict]:
        cur.execute("SELECT nID, sName, sRole, sKeyHint, dtExpiresAt, dtRevokedAt, dtLastUsedAt, sCreatedBy, "
                    "dtCreatedAt FROM api_key ORDER BY nID")
        return list(cur.fetchall())

    rows = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    now_dt = auth.utc_datetime(time.time())
    return {"items": [_row(r, now_dt) for r in rows]}


@router.delete("/api-keys/{key_id}")
async def revoke_key(request: Request, key_id: str, principal: OperatorPrincipal = Depends(require(ADMIN))) -> dict:
    ctx = get_ctx(request)
    kid = path_id(key_id)
    now_dt = auth.utc_datetime(time.time())

    def work(cur: Any) -> Any:
        # lock every active admin key: two concurrent revocations cannot both pass the last-admin check
        cur.execute("SELECT nID, sRole, dtRevokedAt, dtExpiresAt FROM api_key WHERE sRole = 'admin' OR nID = %s "
                    "ORDER BY nID FOR UPDATE", (kid,))
        rows = {r["nID"]: r for r in cur.fetchall()}
        row = rows.get(kid)
        if row is None:
            raise ApiError(404, "not_found")
        if row["dtRevokedAt"] is not None:
            return row["dtRevokedAt"]
        active_admins = [r for r in rows.values() if r["sRole"] == "admin" and r["dtRevokedAt"] is None
                         and (r["dtExpiresAt"] is None or r["dtExpiresAt"] > now_dt)]
        if row["sRole"] == "admin" and [r["nID"] for r in active_admins] == [kid]:
            raise ApiError(409, "last_admin_key")
        cur.execute("UPDATE api_key SET dtRevokedAt = %s WHERE nID = %s AND dtRevokedAt IS NULL", (now_dt, kid))
        return now_dt

    revoked_at = await run_in_threadpool(ctx.pool.run_in_transaction, work)
    return {"id": kid, "revoked_at": ts(revoked_at), "revoked_by": principal.name}
