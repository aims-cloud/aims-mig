"""Shared plumbing of the ``/agent/v1`` router.

``/agent/v1/inbox`` is the only VM-facing surface left (plan §1.2), and the
gate in front of it is deliberately thin:

1. ``X-MIG-Protocol: 1``                         missing/other -> 400 ``unsupported_protocol``
2. ``User-Agent: mig-agent/<ver>[+build] [...]`` malformed -> 400 ``bad_user_agent``;
                                                older than ``MIG_MIN_AGENT_VERSION`` -> 426
3. ``X-MIG-VM-ID: <vm id>``                      missing/malformed -> 400 ``bad_vm_id``

**This is not authentication.** The old HMAC signing scheme, the nonce table and
the machine fingerprint are gone: a VM is whatever it says it is, and the only
real check is that the command it acknowledges carries the same ``vm_id``
(``inbox.py``, ``vm_id_mismatch``). That is the user's decision for an
internal-only deployment and a recorded security regression. The scheme's
test vectors are kept as a historical record for rest-api.

Error bodies are ``{"reason": "<code>", ...}`` throughout, in both routers.
"""

from __future__ import annotations

import ipaddress
import json
import logging
import re
import time
from dataclasses import dataclass
from typing import Any, Mapping

from fastapi import Request
from fastapi.responses import JSONResponse

from ...core import commands
from ...core.config import ApiConfig
from ...core.states import VM_ID_RE

log = logging.getLogger(__name__)

PROTOCOL_HEADER = "X-MIG-Protocol"
VM_ID_HEADER = "X-MIG-VM-ID"
SUPPORTED_PROTOCOLS = ("1",)
USER_AGENT_PRODUCT = "mig-agent"

_UA_RE = re.compile(r"^mig-agent/([0-9]{1,6}(?:\.[0-9]{1,6}){0,3})(?:[-+][0-9A-Za-z.+-]{1,64})?(?:\s.*)?$")


# ---------------------------------------------------------------------------
# errors
# ---------------------------------------------------------------------------


class AgentApiError(Exception):
    """Rendered as ``{"reason": ..., **extra}`` with ``status``."""

    def __init__(self, status: int, reason: str, *, headers: Mapping[str, str] | None = None, **extra: Any):
        self.status = status
        self.reason = reason
        self.headers = dict(headers or {})
        self.extra = extra
        super().__init__(f"{status} {reason}")

    def response(self) -> JSONResponse:
        return JSONResponse({"reason": self.reason, **self.extra}, status_code=self.status, headers=self.headers)


# ---------------------------------------------------------------------------
# app context
# ---------------------------------------------------------------------------


@dataclass
class ApiContext:
    """Everything a handler needs: configuration and the DB pool.

    No storage root and no log writer any more - files and logs do not pass
    through the MQ (plan §1.1).
    """

    cfg: ApiConfig
    pool: Any


def get_ctx(request: Request) -> ApiContext:
    return request.app.state.ctx


def server_time() -> str:
    return commands.format_ts(commands.utc_datetime(time.time()))


# ---------------------------------------------------------------------------
# request helpers
# ---------------------------------------------------------------------------


def client_ip(request: Request, cfg: ApiConfig) -> str | None:
    """Peer address; ``X-Forwarded-For`` is used only when the peer is a trusted proxy."""
    peer = request.client.host if request.client else None
    if not peer or not cfg.trusted_proxies:
        return peer
    nets = [ipaddress.ip_network(p, strict=False) for p in cfg.trusted_proxies]

    def trusted(addr: str) -> bool:
        try:
            ip = ipaddress.ip_address(addr)
        except ValueError:
            return False
        return any(ip in net for net in nets)

    if not trusted(peer):
        return peer
    forwarded = [p.strip() for p in request.headers.get("x-forwarded-for", "").split(",") if p.strip()]
    for addr in reversed(forwarded):  # right-most untrusted hop is the client
        if not trusted(addr):
            return addr[:64]
    return (forwarded[0] if forwarded else peer)[:64]


def parse_version(text: str) -> tuple[int, ...]:
    parts = tuple(int(p) for p in text.split("."))
    return parts + (0,) * (4 - len(parts))


def check_client(request: Request, cfg: ApiConfig) -> str:
    """Protocol header + User-Agent version gate. Returns the agent version."""
    proto = request.headers.get(PROTOCOL_HEADER)
    if proto not in SUPPORTED_PROTOCOLS:
        raise AgentApiError(400, "unsupported_protocol", supported=list(SUPPORTED_PROTOCOLS))
    m = _UA_RE.match(request.headers.get("user-agent", ""))
    if not m:
        raise AgentApiError(400, "bad_user_agent", expected=f"{USER_AGENT_PRODUCT}/<major.minor.patch>[+build]")
    version = m.group(1)
    if parse_version(version) < parse_version(cfg.min_agent_version):
        raise AgentApiError(426, "agent_upgrade_required", min_agent_version=cfg.min_agent_version,
                            agent_version=version)
    return version


async def read_body(request: Request, limit: int) -> bytes:
    length = request.headers.get("content-length")
    if length is not None:
        if not length.isdigit():
            raise AgentApiError(400, "bad_content_length")
        if int(length) > limit:
            raise AgentApiError(413, "body_too_large", limit=limit)
    chunks: list[bytes] = []
    size = 0
    async for chunk in request.stream():
        size += len(chunk)
        if size > limit:
            raise AgentApiError(413, "body_too_large", limit=limit)
        chunks.append(chunk)
    return b"".join(chunks)


def parse_json_object(body: bytes, *, allow_empty: bool = False) -> dict:
    if not body.strip():
        if allow_empty:
            return {}
        raise AgentApiError(400, "bad_json", detail="body must be a JSON object")
    try:
        data = json.loads(body)
    except (ValueError, UnicodeDecodeError):
        raise AgentApiError(400, "bad_json", detail="body is not valid JSON") from None
    if not isinstance(data, dict):
        raise AgentApiError(400, "bad_json", detail="body must be a JSON object")
    return data


def parse_id(value: str) -> int:
    """Path id segment. Anything but a plain decimal is 404."""
    if not isinstance(value, str) or not value.isascii() or not value.isdigit() or len(value) > 18:
        raise AgentApiError(404, "not_found")
    return int(value)


def is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


# ---------------------------------------------------------------------------
# the VM "principal"
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class VmPrincipal:
    vm_id: str
    agent_version: str
    source_ip: str | None
    body: bytes


async def vm_principal(request: Request) -> VmPrincipal:
    """Dependency for every ``/agent/v1`` request: client gate + ``X-MIG-VM-ID`` + buffered body."""
    ctx = get_ctx(request)
    version = check_client(request, ctx.cfg)   # cheap rejections before reading the body
    vm_id = (request.headers.get(VM_ID_HEADER) or "").strip()
    if not VM_ID_RE.match(vm_id):
        raise AgentApiError(400, "bad_vm_id", detail=f"{VM_ID_HEADER}: <vm id> is required")
    body = await read_body(request, ctx.cfg.request_max_bytes)
    return VmPrincipal(vm_id, version, client_ip(request, ctx.cfg), body)
