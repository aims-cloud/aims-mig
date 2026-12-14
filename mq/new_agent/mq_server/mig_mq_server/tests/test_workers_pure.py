"""Worker entry point, sweeper settings and the "nothing but the DB" invariants (no DB).

After the 2026-09-18 redesign the worker process needs no queue, no storage
volume, no log volume and no runner. These tests keep it that way by scanning
the package itself, not just the configuration dataclasses.
"""

from __future__ import annotations

import importlib.util
import os
import re
import signal
import threading
from pathlib import Path

import pytest

from mig_mq_server.core.config import (SWEEP_ITEM_DEFAULTS, ConfigError, RestApiConfig, load_api_config,
                                   load_worker_config)
from mig_mq_server.workers import __main__ as workers_main
from mig_mq_server.workers.base import signal_handlers
from mig_mq_server.workers.sweeper import Sweeper, SweepSettings

import mig_mq_server

PKG = Path(mig_mq_server.__file__).resolve().parent      # mig_mq_server/
TESTS = PKG / "tests"


# ``migrations/migrate.py`` names the dropped tables on purpose: its pre-flight
# check refuses a database that still holds any of them (plan §3).
LEGACY_NAME_ALLOWLIST = {PKG / "migrations" / "migrate.py"}


def _sources(*, skip_legacy_allowlist: bool = False):
    for path in sorted(PKG.rglob("*.py")):
        if TESTS in path.parents:
            continue
        if skip_legacy_allowlist and path in LEGACY_NAME_ALLOWLIST:
            continue
        yield path, path.read_text(encoding="utf-8")


# --- what must no longer exist ------------------------------------------------------


@pytest.mark.parametrize("name", [
    "mig_mq_server.core.queue",
    "mig_mq_server.core.state_machine",
    "mig_mq_server.core.outbox",
    "mig_mq_server.core.job_events",
    "mig_mq_server.core.storage",
    "mig_mq_server.core.agent_logs",
    "mig_mq_server.core.job_tokens",
    "mig_mq_server.core.runner_credentials",
    "mig_mq_server.workers.log_writer",
    "mig_mq_server.api.internal",
])
def test_removed_modules_are_gone(name):
    assert importlib.util.find_spec(name) is None, name


@pytest.mark.parametrize("word", [
    "state_machine", "job_event", "agent_outbox", "AgentLogWriter", "InMemoryQueue", "publish_dlq",
    "runner_credential", "enrollment_token", "agent_nonce", "tofu_state", "job_attachment",
])
def test_no_source_file_still_refers_to_a_removed_subsystem(word):
    """A stale import or SQL string against a dropped table only fails at runtime, so scan for it here."""
    offenders = [str(p) for p, text in _sources(skip_legacy_allowlist=True) if word in text]
    assert offenders == []


def test_no_source_file_outside_the_parked_tree_mentions_the_runner():
    pattern = re.compile(r"(?<![A-Za-z_])Runner\b|InternalApiClient")
    offenders = [str(p) for p, text in _sources()
                 if pattern.search(text) and "tofu_preflight" not in p.name]
    assert offenders == []


# --- worker entry point --------------------------------------------------------------


def test_workers_main_is_sweeper_only(capsys):
    assert workers_main.ROLES == ("sweeper",)
    for role in ("bogus", "log_writer", "server_action"):
        with pytest.raises(SystemExit) as ei:
            workers_main.main([role])
        assert ei.value.code == 2
    capsys.readouterr()


def test_workers_main_refuses_variables_of_removed_features(monkeypatch, capsys):
    monkeypatch.setenv("MIG_QUEUE_BACKEND", "memory")
    assert workers_main.main(["sweeper"]) == 2
    assert "MIG_QUEUE_BACKEND was removed" in capsys.readouterr().err
    monkeypatch.delenv("MIG_QUEUE_BACKEND")
    monkeypatch.setenv("MIG_STORAGE_ROOT", "/s")
    assert workers_main.main(["sweeper"]) == 2
    assert "MIG_STORAGE_ROOT was removed" in capsys.readouterr().err


def test_signal_handlers_stop_and_restore():
    class Stoppable:
        def __init__(self):
            self.stopped = threading.Event()

        def stop(self):
            self.stopped.set()

    s = Stoppable()
    previous = signal.getsignal(signal.SIGTERM)
    with signal_handlers(s):
        os.kill(os.getpid(), signal.SIGTERM)
        assert s.stopped.wait(5)
    assert signal.getsignal(signal.SIGTERM) is previous


# --- worker configuration --------------------------------------------------------------


def test_sweep_items_are_the_four_of_the_redesign():
    assert tuple(SWEEP_ITEM_DEFAULTS) == ("redeliver", "expire", "report_retry", "cleanup")
    assert Sweeper.ITEMS == tuple(SWEEP_ITEM_DEFAULTS)
    assert set(load_worker_config({}).sweep_items) == set(SWEEP_ITEM_DEFAULTS)


def test_worker_config_defaults():
    cfg = load_worker_config({})
    assert cfg.env == "development"
    assert cfg.command_retention_days == 30 and cfg.security_event_retention_days == 90
    assert cfg.sweep_items["cleanup"].interval_sec == 300
    assert cfg.sweep_items["report_retry"].interval_sec == 5
    assert cfg.restapi.enabled is False
    for gone in ("storage_root", "heartbeat_timeout_sec", "job_file_retention_days",
                 "job_event_outbox_retention_days", "token_retention_days", "action_timeout_grace_sec",
                 "queue_backend"):
        assert not hasattr(cfg, gone), gone


def test_worker_config_reads_the_environment():
    cfg = load_worker_config({
        "MIG_ENV": "production", "MIG_SWEEPER_EXPIRE_BATCH": "7", "MIG_SWEEPER_CLEANUP_INTERVAL_SEC": "60",
        "MIG_SWEEPER_TICK_MS": "250", "MIG_COMMAND_RETENTION_DAYS": "7",
        "MIG_RESTAPI_URL": "http://rest-api:8080", "MIG_RESTAPI_TOKEN": "t",
    }, role="sweeper")
    assert cfg.env == "production" and cfg.sweeper_tick_sec == 0.25
    assert cfg.sweep_items["expire"].batch == 7 and cfg.sweep_items["cleanup"].interval_sec == 60
    assert cfg.command_retention_days == 7 and cfg.restapi.enabled is True


def test_worker_config_needs_nothing_for_production():
    """The MQ worker talks to the database and (optionally) rest-api; that is the whole dependency list."""
    assert load_worker_config({"MIG_ENV": "production"}, role="sweeper").env == "production"


@pytest.mark.parametrize("env,needle", [
    ({"MIG_ENV": "staging"}, "MIG_ENV"),
    ({"MIG_COMMAND_RETENTION_DAYS": "0"}, "COMMAND_RETENTION_DAYS"),
    ({"MIG_SWEEPER_TICK_MS": "x"}, "SWEEPER_TICK_MS"),
    ({"MIG_QUEUE_BACKEND": "memory"}, "QUEUE_BACKEND"),
    ({"MIG_STORAGE_ROOT": "/s"}, "STORAGE_ROOT"),
    ({"MIG_RUNNER_TOKEN": "mgt_x"}, "RUNNER_TOKEN"),
])
def test_worker_config_rejects_bad_values(env, needle):
    with pytest.raises(ConfigError) as ei:
        load_worker_config(env, role="sweeper")
    assert any(needle in p for p in ei.value.problems)


def test_api_config_shares_the_removed_variable_refusals():
    with pytest.raises(ConfigError, match="QUEUE_BACKEND"):
        load_api_config({"MIG_QUEUE_BACKEND": "memory"})


# --- sweeper settings ------------------------------------------------------------------


def test_sweep_settings_from_config_carries_the_restapi_block():
    cfg = load_worker_config({"MIG_RESTAPI_URL": "http://rest-api:8080", "MIG_RESTAPI_TOKEN": "t",
                              "MIG_COMMAND_RETENTION_DAYS": "5"})
    settings = SweepSettings.from_config(cfg)
    assert settings.command_retention_days == 5
    assert settings.restapi.url == "http://rest-api:8080" and settings.restapi.enabled


def test_sweep_settings_default_to_reporting_disabled():
    settings = SweepSettings()
    assert isinstance(settings.restapi, RestApiConfig) and not settings.restapi.enabled


def test_sweeper_builds_a_client_only_when_the_url_is_configured():
    pool = _FakePool()
    assert Sweeper(pool).client is None
    enabled = SweepSettings(restapi=RestApiConfig(url="http://rest-api", token="t"))
    assert Sweeper(pool, settings=enabled).client is not None


def test_sweeper_lock_name_is_per_database():
    assert Sweeper(_FakePool("mig_manager")).lock_name == "mig.sweeper.mig_manager"
    assert Sweeper(_FakePool(), lock_name="custom").lock_name == "custom"
    assert len(Sweeper(_FakePool("d" * 200)).lock_name) == 64


class _FakePool:
    def __init__(self, name: str = "mig_test"):
        self.config = type("Cfg", (), {"name": name})()
