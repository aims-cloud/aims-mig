"""Pure (no DB) tests of the ``/agent/v1`` plumbing and ``ApiConfig``."""

from __future__ import annotations

from types import SimpleNamespace

import pytest
from starlette.datastructures import Headers

from mig_mq_server.api.agent import deps
from mig_mq_server.core.config import LEGACY_PREFIX, ApiConfig, ConfigError, load_api_config


def _request(headers: dict, *, peer: str | None = "203.0.113.9"):
    return SimpleNamespace(
        headers=Headers(headers),
        client=SimpleNamespace(host=peer) if peer else None,
        method="GET",
        scope={},
    )


# --- client gate -------------------------------------------------------------------


def test_check_client_accepts_a_current_agent():
    cfg = ApiConfig(min_agent_version="1.2.0")
    assert deps.check_client(_request({"X-MIG-Protocol": "1", "User-Agent": "mig-agent/1.2.0"}), cfg) == "1.2.0"
    assert deps.check_client(_request({"X-MIG-Protocol": "1", "User-Agent": "mig-agent/2.0.0+b17 (linux)"}),
                             cfg) == "2.0.0"


@pytest.mark.parametrize("headers,reason", [
    ({"User-Agent": "mig-agent/1.0.0"}, "unsupported_protocol"),
    ({"X-MIG-Protocol": "2", "User-Agent": "mig-agent/1.0.0"}, "unsupported_protocol"),
    ({"X-MIG-Protocol": "1", "User-Agent": "curl/8.0"}, "bad_user_agent"),
    ({"X-MIG-Protocol": "1"}, "bad_user_agent"),
    ({"X-MIG-Protocol": "1", "User-Agent": "mig-agent/"}, "bad_user_agent"),
])
def test_check_client_rejections(headers, reason):
    with pytest.raises(deps.AgentApiError) as ei:
        deps.check_client(_request(headers), ApiConfig())
    assert ei.value.reason == reason and ei.value.status == 400


def test_old_agent_gets_426():
    with pytest.raises(deps.AgentApiError) as ei:
        deps.check_client(_request({"X-MIG-Protocol": "1", "User-Agent": "mig-agent/1.0.0"}),
                          ApiConfig(min_agent_version="2.0.0"))
    assert ei.value.status == 426 and ei.value.reason == "agent_upgrade_required"


def test_version_comparison_is_numeric_not_lexicographic():
    assert deps.parse_version("2.10.0") > deps.parse_version("2.9.0")
    assert deps.parse_version("2") == deps.parse_version("2.0.0.0")


# --- errors ------------------------------------------------------------------------


def test_error_response_shape():
    err = deps.AgentApiError(409, "vm_id_mismatch", command_id=7, headers={"Retry-After": "5"})
    resp = err.response()
    assert resp.status_code == 409 and resp.headers["Retry-After"] == "5"
    assert b'"reason":"vm_id_mismatch"' in resp.body and b'"command_id":7' in resp.body


# --- client ip ---------------------------------------------------------------------


def test_forwarded_for_is_ignored_without_trusted_proxies():
    req = _request({"X-Forwarded-For": "1.2.3.4"}, peer="10.0.0.5")
    assert deps.client_ip(req, ApiConfig()) == "10.0.0.5"


def test_forwarded_for_is_used_only_from_a_trusted_peer():
    cfg = ApiConfig(trusted_proxies=("10.0.0.0/8",))
    req = _request({"X-Forwarded-For": "1.2.3.4, 10.0.0.9"}, peer="10.0.0.5")
    assert deps.client_ip(req, cfg) == "1.2.3.4"
    untrusted = _request({"X-Forwarded-For": "1.2.3.4"}, peer="203.0.113.1")
    assert deps.client_ip(untrusted, cfg) == "203.0.113.1"


def test_client_ip_without_a_peer():
    assert deps.client_ip(_request({}, peer=None), ApiConfig()) is None


# --- body parsing ------------------------------------------------------------------


def test_parse_json_object():
    assert deps.parse_json_object(b'{"a":1}') == {"a": 1}
    assert deps.parse_json_object(b"  ", allow_empty=True) == {}
    for bad in (b"", b"[]", b'"x"', b"{", b"\xff\xfe"):
        with pytest.raises(deps.AgentApiError) as ei:
            deps.parse_json_object(bad)
        assert ei.value.status == 400


def test_parse_id_and_is_int():
    assert deps.parse_id("42") == 42
    for bad in ("", "-1", "1.5", "x", "0" * 20, None):
        with pytest.raises(deps.AgentApiError) as ei:
            deps.parse_id(bad)
        assert ei.value.status == 404
    assert deps.is_int(3) and not deps.is_int(True) and not deps.is_int("3") and not deps.is_int(1.0)


def test_server_time_is_iso_with_milliseconds():
    value = deps.server_time()
    assert value.endswith("Z") and value[10] == "T" and len(value) == 24


# --- configuration -----------------------------------------------------------------


def test_api_config_defaults():
    cfg = load_api_config({})
    assert cfg.env == "development" and cfg.min_agent_version == "0"
    assert cfg.inbox_max_wait_sec == 30 and cfg.inbox_poll_interval_sec == 1.0
    assert cfg.internal_api_host == "127.0.0.1" and cfg.internal_api_port == 54000
    assert cfg.version == cfg.build == cfg.src_sha256 == "unknown"


def test_api_config_reads_the_environment():
    cfg = load_api_config({
        "MIG_ENV": "production", "MIG_MIN_AGENT_VERSION": "2.1", "MIG_INBOX_MAX_WAIT_SEC": "10",
        "MIG_INBOX_POLL_INTERVAL_MS": "250", "MIG_TRUSTED_PROXIES": "10.0.0.0/8, 192.168.1.1",
        "MIG_INTERNAL_API_HOST": "0.0.0.0", "MIG_INTERNAL_API_PORT": "5555", "MIG_VERSION": "2.0.0",
    })
    assert cfg.env == "production" and cfg.min_agent_version == "2.1"
    assert cfg.inbox_max_wait_sec == 10 and cfg.inbox_poll_interval_sec == 0.25
    assert cfg.trusted_proxies == ("10.0.0.0/8", "192.168.1.1")
    assert cfg.internal_api_host == "0.0.0.0" and cfg.internal_api_port == 5555


@pytest.mark.parametrize("env,needle", [
    ({"MIG_ENV": "staging"}, "MIG_ENV"),
    ({"MIG_MIN_AGENT_VERSION": "two"}, "MIN_AGENT_VERSION"),
    ({"MIG_TRUSTED_PROXIES": "not-an-ip"}, "TRUSTED_PROXIES"),
    ({"MIG_INBOX_MAX_WAIT_SEC": "999"}, "INBOX_MAX_WAIT_SEC"),
    ({"MIG_REQUEST_MAX_BYTES": "1"}, "REQUEST_MAX_BYTES"),
])
def test_api_config_rejects_bad_values(env, needle):
    with pytest.raises(ConfigError) as ei:
        load_api_config(env)
    assert any(needle in p for p in ei.value.problems)


@pytest.mark.parametrize("name", [
    "MIG_STORAGE_ROOT", "MIG_MODULE_ROOT", "MIG_SERVER_MODULE_ROOT", "MIG_LOG_ROOT",
    "MIG_RUNNER_TOKEN", "MIG_INTERNAL_API_URL", "MIG_QUEUE_BACKEND", "MIG_INTERNAL_API_ENABLED",
])
def test_variables_of_removed_features_are_refused_not_ignored(name):
    """Starting with a stale value that now means nothing would be worse than failing."""
    with pytest.raises(ConfigError) as ei:
        load_api_config({name: "x"})
    assert any(name in p and "removed" in p for p in ei.value.problems)


def test_variables_of_the_old_prefix_are_refused_with_the_new_name():
    """An untouched pre-rename .env must fail loudly and say what the value is called now.

    The removed-feature list above only spells current names, so an old file
    slipped through every check: its variables simply did not exist.
    """
    old = LEGACY_PREFIX + "DB_HOST"
    with pytest.raises(ConfigError) as ei:
        load_api_config({old: "db"})
    assert any(old in p and "MIG_DB_HOST" in p for p in ei.value.problems)


def test_a_removed_feature_keeps_its_reason_under_the_old_prefix():
    old = LEGACY_PREFIX + "STORAGE_ROOT"
    with pytest.raises(ConfigError) as ei:
        load_api_config({old: "/var/lib/x"})
    assert any(old in p and "removed" in p for p in ei.value.problems)


def test_api_config_has_no_storage_or_runner_fields():
    cfg = ApiConfig()
    for gone in ("storage_root", "module_root", "log_root", "runner_claim_max_wait_sec", "tofu_state_max_bytes",
                 "auth_max_skew_sec", "attachment_max_bytes"):
        assert not hasattr(cfg, gone), gone
