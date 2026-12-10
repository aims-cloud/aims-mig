#!/usr/bin/env python3
"""가짜 rest-api — E2E(증분 V9)에서 agent 의 보고를 받는 쪽.

실제 rest-api 는 아직 없다. 이 프로그램은 계약대로만 답하고
받은 것을 전부 기록한다. 검사는 e2e.sh 가 /_dump 를 읽어서 한다.

  POST /report/v1/register        -> {vm_id, token, token_expires_at}
  POST /report/v1/jobs/{id}/events-> 202
  POST /report/v1/jobs/progress   -> 202
  POST /report/v1/ready           -> 202
  GET  /_dump                     -> 받은 것 전부(JSON)

환경변수: MIG_E2E_VM_ID(기본 vm-e2e-01), MIG_E2E_TOKEN(기본 e2e-live-token),
         MIG_E2E_PORT(기본 8931)
"""
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VM_ID = os.environ.get("MIG_E2E_VM_ID", "vm-e2e-01")
TOKEN = os.environ.get("MIG_E2E_TOKEN", "e2e-live-token")
PORT = int(os.environ.get("MIG_E2E_PORT", "8931"))

lock = threading.Lock()
received = []


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _json(self, code, doc):
        body = json.dumps(doc).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/_dump":
            with lock:
                self._json(200, {"received": received})
            return
        if self.path == "/health":
            self._json(200, {"ok": True})
            return
        self._json(404, {"error": "not_found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode("utf-8", "replace")
        try:
            body = json.loads(raw) if raw else {}
        except ValueError:
            body = {"_unparsable": raw[:200]}
        record = {
            "path": self.path,
            "auth": self.headers.get("Authorization"),
            "vm_header": self.headers.get("X-MIG-VM-ID"),
            "protocol": self.headers.get("X-MIG-Protocol"),
            "user_agent": self.headers.get("User-Agent"),
            "body": body,
        }
        with lock:
            received.append(record)

        if self.path == "/report/v1/register":
            # 등록은 1회용 토큰으로 인증하고 이 VM 전용 장기 토큰을 발급한다.
            self._json(200, {
                "vm_id": VM_ID,
                "token": TOKEN,
                "token_expires_at": "2026-12-31T00:00:00Z",
            })
            return
        # 나머지는 전부 202 (중복 포함 "접수").
        self._json(202, {})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
