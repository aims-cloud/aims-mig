"""mig-mq-api public application factory: ``/agent/v1`` only.

Run: ``uvicorn mig_mq_server.api.main:create_app --factory`` (plain HTTP; TLS is
terminated by the proxy). Mounted: ``/agent/v1`` (the VM inbox) and
``/health``.

``/api/v1`` is **not** part of this app any more. It is served only by
``mig_mq_server.api.internal_main:create_rest_app`` on its own listener
(``MIG_INTERNAL_API_HOST``:``MIG_INTERNAL_API_PORT``, default 127.0.0.1:54000),
which means the proxy no longer has to block ``/api/`` on the public port -
``/api/...`` there is a plain 404 (RESTRUCTURE_PLAN_2026-09-21 §1.2).

``/health`` returns ``{version, build, src_sha256}`` from ``MIG_VERSION``,
``MIG_BUILD``, ``MIG_SRC_SHA256`` (``unknown`` when unset).

Error bodies of all routers are ``{"reason": "<code>", ...}``.
"""

from __future__ import annotations

from typing import Any

from fastapi import FastAPI

from ..core.config import ApiConfig
from .agent import PREFIX as AGENT_PREFIX
from .agent import build_router
from .common import build_app


def create_app(api_config: ApiConfig | None = None, *, pool: Any = None) -> FastAPI:
    """Build the public app. Without arguments everything is loaded from ``MIG_*`` env vars."""
    app = build_app("mig-mq-api", api_config, pool=pool)
    app.include_router(build_router(), prefix=AGENT_PREFIX)
    return app
