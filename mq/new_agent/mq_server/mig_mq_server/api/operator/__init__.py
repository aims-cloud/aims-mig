"""``/api/v1`` router - the surface rest-api calls.

Mounted by ``mig_mq_server.api.internal_main`` on its own listener
(``MIG_INTERNAL_API_HOST``:``MIG_INTERNAL_API_PORT``, default 127.0.0.1:54000).
It is **not** part of the public app any more, so the proxy no longer has to
block ``/api/`` on port 8000 (RESTRUCTURE_PLAN_2026-09-21 §1.2, decision
"rest-api 전용 리스너 54000").

Authentication is ``X-API-Key`` (see ``deps.py``).
"""

from fastapi import APIRouter

from . import api_keys, commands, security_events

PREFIX = "/api/v1"


def build_router() -> APIRouter:
    router = APIRouter()
    for module in (api_keys, commands, security_events):
        router.include_router(module.router)
    return router
