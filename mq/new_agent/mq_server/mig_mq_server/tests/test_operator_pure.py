"""Pure (no DB) tests of how the two apps are assembled and of the ``/api/v1`` helpers.

The point of these is the boundary decision: after the redesign each surface
exists on exactly one listener (plan §1.2), so the proxy no longer has to block
``/api/`` on the public port.
"""

from __future__ import annotations

from datetime import datetime
from types import SimpleNamespace

import pytest
from starlette.datastructures import QueryParams

from mig_mq_server.api.internal_main import create_rest_app
from mig_mq_server.api.main import create_app
from mig_mq_server.api.operator import deps as opdeps
from mig_mq_server.core.config import ApiConfig


def _paths(app) -> set[str]:
    """Every mounted path, flattening the ``_IncludedRouter`` wrappers FastAPI 0.141 uses."""
    found: set[str] = set()

    def walk(routes, prefix=""):
        for route in routes:
            inner = getattr(route, "original_router", None)
            if inner is not None:
                walk(inner.routes, prefix + getattr(route, "include_context").prefix)
            elif hasattr(route, "path"):
                found.add(prefix + route.path)

    walk(app.router.routes)
    return found


def test_public_app_serves_only_the_agent_surface():
    paths = _paths(create_app(ApiConfig(), pool=object()))
    assert "/agent/v1/inbox" in paths and "/agent/v1/inbox/ack" in paths
    assert "/health" in paths
    assert not any(p.startswith("/api/") for p in paths)
    assert not any(p.startswith("/internal/") for p in paths)


def test_rest_app_serves_only_the_api_surface():
    paths = _paths(create_rest_app(ApiConfig(), pool=object()))
    assert {"/api/v1/commands", "/api/v1/commands/{command_id}/cancel", "/api/v1/api-keys",
            "/api/v1/api-keys/{key_id}", "/api/v1/security-events"} <= paths
    assert "/health" in paths
    assert not any(p.startswith("/agent/") for p in paths)


def test_the_two_surfaces_do_not_overlap():
    public = _paths(create_app(ApiConfig(), pool=object()))
    rest = _paths(create_rest_app(ApiConfig(), pool=object()))
    assert public & rest == {"/health"}


def test_removed_routers_are_really_gone():
    import importlib

    for module in ("mig_mq_server.api.internal", "mig_mq_server.api.operator.jobs", "mig_mq_server.api.agent.enroll",
                   "mig_mq_server.api.operator.modules", "mig_mq_server.core.state_machine", "mig_mq_server.runner.core"):
        with pytest.raises(ModuleNotFoundError):
            importlib.import_module(module)


def test_apps_refuse_a_pool_they_cannot_build():
    from mig_mq_server.core.config import ConfigError

    with pytest.raises(ConfigError):
        create_app(ApiConfig())     # no pool and no MIG_DB_* in the environment


# --- /api/v1 helpers ---------------------------------------------------------------


def _request(params: str = ""):
    return SimpleNamespace(query_params=QueryParams(params))


def test_page_params_defaults_and_caps():
    assert opdeps.page_params(_request()) == (50, 0)
    assert opdeps.page_params(_request("limit=10&offset=5")) == (10, 5)
    assert opdeps.page_params(_request("limit=99999"))[0] == 500          # capped
    assert opdeps.page_params(_request("limit=&offset=")) == (50, 0)
    for bad in ("limit=0", "limit=x", "offset=-1", "limit=-5"):
        with pytest.raises(opdeps.ApiError) as ei:
            opdeps.page_params(_request(bad))
        assert ei.value.status == 400


def test_path_id():
    assert opdeps.path_id("7") == 7
    for bad in ("", "x", "-1", "1.0", "9" * 19):
        with pytest.raises(opdeps.ApiError) as ei:
            opdeps.path_id(bad)
        assert ei.value.status == 404


def test_parse_ts_accepts_iso_and_rejects_anything_else():
    assert opdeps.parse_ts(None, "since") is None
    assert opdeps.parse_ts("", "since") is None
    assert opdeps.parse_ts("2026-09-21T01:02:03Z", "since") == datetime(2026, 9, 21, 1, 2, 3)
    # an offset is normalized to naive UTC, the way the DB stores it
    assert opdeps.parse_ts("2026-09-21T10:02:03+09:00", "since") == datetime(2026, 9, 21, 1, 2, 3)
    for bad in ("yesterday", "2026-13-01", 17, []):
        with pytest.raises(opdeps.ApiError) as ei:
            opdeps.parse_ts(bad, "since")
        assert ei.value.status == 400


def test_ts_formats_milliseconds_with_a_z():
    assert opdeps.ts(datetime(2026, 9, 21, 1, 2, 3, 456789)) == "2026-09-21T01:02:03.456Z"
    assert opdeps.ts(None) is None


def test_load_json_passes_through_already_decoded_values():
    assert opdeps.load_json(None) is None
    assert opdeps.load_json('{"a":1}') == {"a": 1}
    assert opdeps.load_json({"a": 1}) == {"a": 1}


def test_principal_actor_is_the_key_name():
    principal = opdeps.OperatorPrincipal(key_id=1, name="rest-api", role="operator", source_ip=None)
    assert principal.actor == "apikey:rest-api"
    long_name = opdeps.OperatorPrincipal(key_id=1, name="n" * 200, role="admin", source_ip=None)
    assert len(long_name.actor) == 128
