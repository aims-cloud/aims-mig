"""``/agent/v1`` router - the VM inbox, and nothing else.

Mounted by ``mig_mq_server.api.main`` (public listener, port 8000). Enrollment,
heartbeat, events, output, logs, modules and resources are gone: VMs talk to
rest-api for all of those (RESTRUCTURE_PLAN_2026-09-21 §1.2).
"""

from fastapi import APIRouter

from . import inbox

PREFIX = "/agent/v1"


def build_router() -> APIRouter:
    router = APIRouter()
    router.include_router(inbox.router)
    return router
