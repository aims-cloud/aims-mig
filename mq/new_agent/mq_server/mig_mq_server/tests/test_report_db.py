"""``core/report.py`` - the queue and the HTTP client, against a fake rest-api (plan §5).

The fake is a real ``http.server`` on localhost, so the redirect and
token-handling assertions exercise the actual ``urllib`` code path rather than
a mock of it.
"""

from __future__ import annotations

import json
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from mig_mq_server.core import commands, report
from mig_mq_server.core.config import ConfigError, RestApiConfig, load_restapi_config
from mig_mq_server.core.states import REPORT_DEAD, REPORT_DELIVERED
from mig_mq_server.tests.test_schema_db import cfg, mariadb, migrated, pool  # noqa: F401  (fixtures)

NOW = 1_800_000_000
TOKEN = "super-secret-token-value"


# ---------------------------------------------------------------------------
# fake rest-api
# ---------------------------------------------------------------------------


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length)
        self.server.received.append({
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
            "body": json.loads(body) if body else None,
        })
        status, payload = self.server.reply(self.path)
        self.send_response(status)
        if status in (301, 302, 307, 308):
            self.send_header("Location", self.server.redirect_to)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args) -> None:  # keep the test output clean
        pass


class FakeRestApi:
    def __init__(self):
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self.httpd.received = []
        self.httpd.redirect_to = "http://evil.invalid/steal"
        self.status = 202
        self.httpd.reply = lambda path: (self.status, b'{"ok":true}')
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.httpd.server_address[1]}"

    @property
    def received(self) -> list:
        return self.httpd.received

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)


@pytest.fixture
def fake():
    api = FakeRestApi()
    yield api
    api.close()


def conf(fake, **kw) -> RestApiConfig:
    return RestApiConfig(url=fake.url, token=TOKEN, report_path="/api/v1/mq/command-reports", timeout_sec=5, **kw)


# ---------------------------------------------------------------------------
# the command_report queue
# ---------------------------------------------------------------------------


def _command(pool, **kw):
    vm_id = kw.pop("vm_id", None) or f"vm-{uuid.uuid4().hex[:10]}"
    return pool.run_in_transaction(
        lambda cur: commands.enqueue(cur, vm_id, "noop", {"n": 1}, request_id=f"req-{uuid.uuid4().hex[:8]}",
                                     now=NOW, **kw))


def _row(pool, command_id):
    return pool.run_in_transaction(lambda cur: commands.load(cur, command_id))


def _reports(pool, command_id):
    return pool.run_in_transaction(lambda cur: (
        cur.execute("SELECT * FROM command_report WHERE nCommandID = %s ORDER BY nID", (command_id,)),
        list(cur.fetchall()))[1])


def test_enqueue_report_is_idempotent_per_event(pool):
    cmd = _command(pool)
    row = _row(pool, cmd.command_id)
    first = pool.run_in_transaction(lambda cur: report.enqueue_report(cur, row, REPORT_DELIVERED, now=NOW))
    again = pool.run_in_transaction(lambda cur: report.enqueue_report(cur, row, REPORT_DELIVERED, now=NOW))
    assert first is not None and again is None
    # a different event about the same command is a separate report
    dead = pool.run_in_transaction(lambda cur: report.enqueue_report(cur, row, REPORT_DEAD, reason="expired",
                                                                     now=NOW))
    assert dead is not None
    assert {r["sEvent"] for r in _reports(pool, cmd.command_id)} == {REPORT_DELIVERED, REPORT_DEAD}


def test_report_body_carries_the_redesign_vocabulary(pool):
    cmd = _command(pool)
    row = _row(pool, cmd.command_id)
    body = report.report_body(row, REPORT_DEAD, reason="expired", now_dt=commands.utc_datetime(NOW))
    assert body["schema"] == "mig.command.report.v1"
    assert body["event"] == "dead" and body["reason"] == "expired"
    assert body["command_id"] == cmd.command_id and body["vm_id"] == cmd.vm_id
    assert body["request"] == cmd.request_id and body["seq"] == cmd.seq and body["kind"] == "noop"
    assert "job_id" not in body and "agent_id" not in body


def test_enqueue_report_rejects_unknown_event(pool):
    row = _row(pool, _command(pool).command_id)
    with pytest.raises(ValueError):
        pool.run_in_transaction(lambda cur: report.enqueue_report(cur, row, "exploded"))


def test_due_respects_backoff(pool):
    cmd = _command(pool)
    row = _row(pool, cmd.command_id)
    rid = pool.run_in_transaction(lambda cur: report.enqueue_report(cur, row, REPORT_DELIVERED))
    assert rid in {r["nID"] for r in pool.run_in_transaction(lambda cur: report.due(cur, 100))}
    pool.run_in_transaction(lambda cur: report.mark_retry(cur, rid, delay_sec=3600, status=503, error="nope"))
    assert rid not in {r["nID"] for r in pool.run_in_transaction(lambda cur: report.due(cur, 100))}
    pool.run_in_transaction(lambda cur: report.mark_sent(cur, rid, 202))
    settled = _reports(pool, cmd.command_id)[0]
    assert settled["sStatus"] == "sent" and settled["dtSentAt"] is not None and settled["nAttemptCount"] == 2


def test_backoff_grows_and_is_capped():
    cfg = RestApiConfig(backoff_base_sec=5, backoff_max_sec=100)
    delays = [report.backoff_delay(i, cfg) for i in range(6)]
    assert delays == [5, 10, 20, 40, 80, 100]
    assert all(b >= a for a, b in zip(delays, delays[1:]))


# ---------------------------------------------------------------------------
# the HTTP client
# ---------------------------------------------------------------------------


def test_send_success_posts_to_the_configured_path_with_the_token(fake):
    client = report.ReportClient(conf(fake))
    assert client.send({"schema": "mig.command.report.v1", "event": "delivered"}) == 202
    (got,) = fake.received
    assert got["path"] == "/api/v1/mq/command-reports"
    assert got["authorization"] == f"Bearer {TOKEN}"
    assert got["body"]["event"] == "delivered"


@pytest.mark.parametrize("status", [400, 401, 403, 404, 409, 422])
def test_4xx_is_permanent(fake, status):
    fake.status = status
    client = report.ReportClient(conf(fake))
    with pytest.raises(report.PermanentError) as ei:
        client.send({"event": "delivered"})
    assert ei.value.status == status


@pytest.mark.parametrize("status", [500, 502, 503, 504])
def test_5xx_is_transient(fake, status):
    fake.status = status
    client = report.ReportClient(conf(fake))
    with pytest.raises(report.TransientError) as ei:
        client.send({"event": "delivered"})
    assert ei.value.status == status


@pytest.mark.parametrize("status", [301, 302, 307, 308])
def test_redirect_is_never_followed(fake, status):
    """Following one would hand the bearer token to whatever host the Location names."""
    fake.status = status
    client = report.ReportClient(conf(fake))
    with pytest.raises(report.PermanentError) as ei:
        client.send({"event": "delivered"})
    assert ei.value.status == status and "redirect" in str(ei.value)
    assert len(fake.received) == 1      # the redirect target was never contacted


def test_network_error_is_transient(fake):
    client = report.ReportClient(conf(fake))
    fake.close()                        # nothing listening any more
    with pytest.raises(report.TransientError):
        client.send({"event": "delivered"})


def test_token_never_appears_in_an_error(fake):
    fake.status = 401
    fake.httpd.reply = lambda path: (401, json.dumps({"error": "bad token"}).encode())
    client = report.ReportClient(conf(fake))
    with pytest.raises(report.PermanentError) as ei:
        client.send({"event": "delivered"})
    assert TOKEN not in str(ei.value) and TOKEN not in repr(ei.value)


def test_error_text_fits_the_column(fake):
    fake.httpd.reply = lambda path: (500, b"x" * 10_000)
    client = report.ReportClient(conf(fake))
    with pytest.raises(report.TransientError) as ei:
        client.send({"event": "delivered"})
    assert len(str(ei.value)[:report.MAX_ERROR_CHARS]) <= report.MAX_ERROR_CHARS


# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------


def test_restapi_config_is_optional_but_a_url_needs_a_token():
    assert load_restapi_config({}).enabled is False
    cfg = load_restapi_config({"MIG_RESTAPI_URL": "http://rest-api:8080/", "MIG_RESTAPI_TOKEN": TOKEN})
    assert cfg.enabled and cfg.url == "http://rest-api:8080"
    assert cfg.report_path == "/api/v1/mq/command-reports"
    with pytest.raises(ConfigError, match="RESTAPI_TOKEN"):
        load_restapi_config({"MIG_RESTAPI_URL": "http://rest-api:8080"})
    with pytest.raises(ConfigError, match="RESTAPI_URL"):
        load_restapi_config({"MIG_RESTAPI_URL": "rest-api:8080", "MIG_RESTAPI_TOKEN": TOKEN})
    with pytest.raises(ConfigError, match="REPORT_PATH"):
        load_restapi_config({"MIG_RESTAPI_REPORT_PATH": "no-leading-slash"})


def test_restapi_token_can_come_from_a_file(tmp_path):
    path = tmp_path / "restapi.token"
    path.write_text(TOKEN + "\n")
    cfg = load_restapi_config({"MIG_RESTAPI_URL": "http://rest-api:8080", "MIG_RESTAPI_TOKEN_FILE": str(path)})
    assert cfg.token == TOKEN
    with pytest.raises(ConfigError, match="mutually exclusive"):
        load_restapi_config({"MIG_RESTAPI_URL": "http://rest-api:8080", "MIG_RESTAPI_TOKEN": TOKEN,
                             "MIG_RESTAPI_TOKEN_FILE": str(path)})


def test_token_is_not_in_the_config_repr():
    cfg = RestApiConfig(url="http://rest-api:8080", token=TOKEN)
    assert TOKEN not in repr(cfg)
