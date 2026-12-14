"""Shared application plumbing of the public app (``api.main``) and the rest-api listener (``api.internal_main``).

Both apps use the same context (:class:`~mig_mq_server.api.agent.deps.ApiContext`:
configuration and DB pool) and the same error bodies
``{"reason": "<code>", ...}``.

Nothing but the database is needed at runtime any more: there is no storage
volume, no module repository, no log volume and no message queue
(RESTRUCTURE_PLAN_2026-09-21 §0).
"""

from __future__ import annotations

from contextlib import asynccontextmanager
from typing import Any, AsyncIterator

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

from ..core import db as dbmod
from ..core.config import ApiConfig, load_api_config, load_config
from .agent.deps import AgentApiError, ApiContext


def build_app(title: str, api_config: ApiConfig | None, *, pool: Any = None) -> FastAPI:
    """App with context, error handlers and ``/health``; the caller includes its routers.

    Without ``pool`` everything is built from ``MIG_*`` (``MIG_DB_*``,
    ``MIG_SECRET_KEY``) and the pool is closed on shutdown.
    """
    cfg = api_config or load_api_config()
    owns_pool = pool is None
    if owns_pool:
        app_cfg = load_config()
        pool = dbmod.create_pool(app_cfg.db)

    @asynccontextmanager
    async def lifespan(_: FastAPI) -> AsyncIterator[None]:
        yield
        if owns_pool:
            pool.close()

    app = FastAPI(title=title, docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
    app.state.ctx = ApiContext(cfg=cfg, pool=pool)

    @app.exception_handler(AgentApiError)
    async def _agent_error(_: Request, exc: AgentApiError) -> JSONResponse:
        return exc.response()

    @app.exception_handler(RequestValidationError)
    async def _validation_error(_: Request, exc: RequestValidationError) -> JSONResponse:
        return JSONResponse({"reason": "bad_request", "detail": str(exc.errors())[:500]}, status_code=400)

    @app.exception_handler(StarletteHTTPException)
    async def _http_error(_: Request, exc: StarletteHTTPException) -> JSONResponse:
        reason = {404: "not_found", 405: "method_not_allowed"}.get(exc.status_code, "http_error")
        return JSONResponse({"reason": reason}, status_code=exc.status_code, headers=getattr(exc, "headers", None))

    @app.get("/health")
    async def health() -> dict:
        return {"version": cfg.version, "build": cfg.build, "src_sha256": cfg.src_sha256}

    return app
