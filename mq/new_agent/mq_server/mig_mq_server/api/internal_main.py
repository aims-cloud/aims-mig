"""The rest-api listener: ``/api/v1`` on its own port.

This process used to serve ``/internal/v1`` for runners and server modules.
Those are gone; the listener is **repurposed** (user approved, plan §1.2) to
carry the surface rest-api calls - commands, API keys and security events -
so that the public port 8000 serves nothing but ``/agent/v1``.

Run (default port 54000)::

    uvicorn mig_mq_server.api.internal_main:create_rest_app --factory --host <host> --port 54000
    python -m mig_mq_server.api.internal_main      # same, host/port from MIG_INTERNAL_API_HOST / MIG_INTERNAL_API_PORT

Mounted: ``/api/v1`` (``X-API-Key``) and ``/health``. The agent router is not
mounted here and this router is not mounted in the public app - each surface
exists on exactly one port. The listener must be reachable only from the
rest-api container (never published outside the host network).

The module and factory keep their ``internal`` names; only the identifiers of
the §2.1 rename table changed (plan §1.2).
"""

from __future__ import annotations

import sys
from typing import Any

from fastapi import FastAPI

from ..core.config import ApiConfig, ConfigError, load_api_config
from .common import build_app
from .operator import PREFIX as API_PREFIX
from .operator import build_router as build_operator_router


def create_rest_app(api_config: ApiConfig | None = None, *, pool: Any = None) -> FastAPI:
    """Build the rest-api-facing app. Without arguments everything is loaded from ``MIG_*`` env vars."""
    app = build_app("mig-mq-rest-api", api_config, pool=pool)
    app.include_router(build_operator_router(), prefix=API_PREFIX)
    return app


def main() -> int:  # pragma: no cover - thin uvicorn launcher
    import uvicorn

    try:
        cfg = load_api_config()
    except ConfigError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    uvicorn.run("mig_mq_server.api.internal_main:create_rest_app", factory=True, host=cfg.internal_api_host,
                port=cfg.internal_api_port, proxy_headers=False)
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
