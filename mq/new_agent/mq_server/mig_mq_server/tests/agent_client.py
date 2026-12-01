"""Test helper: a VM-side HTTP client for ``/agent/v1``.

Mirrors what the agent must send after the 2026-09-18 redesign - which is very
little:

* ``X-MIG-Protocol: 1``
* ``User-Agent: mig-agent/<version>``
* ``X-MIG-VM-ID: <vm id>``

The old HMAC request signature, the nonce and the machine-fingerprint header
are gone. That is a deliberate security regression for an internal-only
deployment; the removed scheme's test vectors are kept as a historical record.
"""

from __future__ import annotations

import json as jsonlib
from typing import Any, Mapping


class VmClient:
    def __init__(self, http: Any, vm_id: str, *, version: str = "2.0.0"):
        self.http = http
        self.vm_id = vm_id
        self.version = version
        self.last_seq = 0

    # --- raw ----------------------------------------------------------------------

    def base_headers(self, *, vm_id: str | None = None) -> dict[str, str]:
        headers = {"X-MIG-Protocol": "1", "User-Agent": f"mig-agent/{self.version}"}
        vid = self.vm_id if vm_id is None else vm_id
        if vid is not None:
            headers["X-MIG-VM-ID"] = vid
        return headers

    def request(self, method: str, target: str, *, json: Any = None, content: bytes | None = None,
                headers: Mapping[str, str | None] | None = None, vm_id: str | None = None, **kw: Any):
        body: bytes = b""
        if json is not None:
            body = jsonlib.dumps(json).encode()
        elif content is not None:
            body = content
        h = self.base_headers(vm_id=vm_id)
        if json is not None:
            h["Content-Type"] = "application/json"
        for k, v in (headers or {}).items():
            if v is None:
                h.pop(k, None)
            else:
                h[k] = v
        return self.http.request(method, target, content=body, headers=h, **kw)

    # --- endpoints ------------------------------------------------------------------

    def inbox(self, after: int | None = None, wait: int = 0, limit: int | None = None, **kw: Any):
        after = self.last_seq if after is None else after
        target = f"/agent/v1/inbox?after={after}&wait={wait}"
        if limit is not None:
            target += f"&limit={limit}"
        return self.request("GET", target, **kw)

    def ack(self, command_id: int, **kw: Any):
        return self.request("POST", "/agent/v1/inbox/ack", json={"command_id": command_id}, **kw)

    def receive(self, wait: int = 0, **kw: Any) -> list[dict]:
        """inbox + ack every envelope; returns the envelopes."""
        resp = self.inbox(wait=wait, **kw)
        assert resp.status_code == 200, resp.text
        messages = resp.json()["messages"]
        for m in messages:
            assert self.ack(m["command_id"]).status_code == 200
            self.last_seq = max(self.last_seq, m["seq"])
        return messages
