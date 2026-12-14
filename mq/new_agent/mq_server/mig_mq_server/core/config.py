"""Environment-based configuration for mig_mq_server.

All variables use the ``MIG_`` prefix (this module's :data:`PREFIX` is the
single place that decides). Configuration is
loaded once at process start; any missing or invalid required value raises
:class:`ConfigError`, which lists *every* problem found (names only, never
values) so the process fails fast with an actionable message.

Secrets may be supplied either directly (``MIG_X``) or via a file
(``MIG_X_FILE``, e.g. a Docker secret). Setting both is an error.

Database connection. The database runs in its own container, so the normal
transport is **TCP**:

* ``MIG_DB_HOST`` (required) [+ ``MIG_DB_PORT``, default 3306], with
  ``MIG_DB_PASSWORD``/``MIG_DB_PASSWORD_FILE`` (required)
* ``MIG_DB_SOCKET`` instead of ``MIG_DB_HOST`` is still accepted for a local
  unix socket (development / single-host setups; password optional there).

Common DB variables: ``MIG_DB_NAME`` (required), ``MIG_DB_USER`` (required),
``MIG_DB_CONNECT_TIMEOUT_SEC`` (5), ``MIG_DB_READ_TIMEOUT_SEC`` (30),
``MIG_DB_WRITE_TIMEOUT_SEC`` (30), ``MIG_DB_POOL_SIZE`` (8).

A role prefix lets one process use a different account than the default,
e.g. the migrator reads ``MIG_MIGRATE_DB_USER`` / ``MIG_MIGRATE_DB_PASSWORD``
first and falls back to ``MIG_DB_USER`` / ``MIG_DB_PASSWORD`` (application
accounts should not hold DDL privileges).

Application variables: ``MIG_SECRET_KEY``/``MIG_SECRET_KEY_FILE`` (required,
base64 of 32 random bytes), ``MIG_SECRET_KEYS_PREVIOUS`` (optional, comma
separated, decrypt-only keys for rotation), ``MIG_LOG_LEVEL`` (INFO).

Gone with the 2026-09-18 redesign (plan §1.1): every storage / module / log
path, the runner configuration, the OpenTofu settings and the HMAC clock skew.
New: the ``MIG_RESTAPI_*`` group that ``core/report.py`` uses.

Two kinds of stale variable make the process refuse to start rather than run
with a value that no longer does anything: a removed feature's variable
(:data:`REMOVED_SUFFIXES`) and *any* variable still using the pre-2026-09-21
prefix (:data:`LEGACY_PREFIX`) - see :func:`_refuse_removed`.
"""

from __future__ import annotations

import base64
import binascii
import ipaddress
import os
import re
from dataclasses import dataclass, field
from typing import Any, Mapping

PREFIX = "MIG_"

#: The environment prefix used before the 2026-09-21 rename (plan §2.1). Nothing
#: reads it any more, but an old ``.env`` still spells it, and a variable that is
#: merely ignored is worse than one that refuses to start: the operator thinks
#: the value took effect. Every variable with this prefix is therefore refused
#: with the new name in the message (:func:`_refuse_removed`).
LEGACY_PREFIX = "ZM_"
SECRET_KEY_BYTES = 32


class ConfigError(RuntimeError):
    """Raised when required configuration is missing or invalid."""

    def __init__(self, problems: list[str]):
        self.problems = list(problems)
        super().__init__("invalid configuration: " + "; ".join(self.problems))


@dataclass(frozen=True)
class DBConfig:
    name: str
    user: str
    password: str = field(repr=False)
    host: str | None = None
    port: int = 3306
    socket: str | None = None
    connect_timeout_sec: int = 5
    read_timeout_sec: int = 30
    write_timeout_sec: int = 30
    pool_size: int = 8

    @property
    def transport(self) -> str:
        return "socket" if self.socket else "tcp"

    def describe(self) -> str:
        """Human readable target without credentials (for logs)."""
        where = f"unix:{self.socket}" if self.socket else f"{self.host}:{self.port}"
        return f"{self.user}@{where}/{self.name}"


@dataclass(frozen=True)
class AppConfig:
    db: DBConfig
    secret_key: bytes = field(repr=False)
    previous_secret_keys: tuple[bytes, ...] = field(default=(), repr=False)
    log_level: str = "INFO"


class _Reader:
    """Collects problems instead of failing on the first one."""

    def __init__(self, environ: Mapping[str, str]):
        self.env = environ
        self.problems: list[str] = []

    def raw(self, name: str) -> str | None:
        value = self.env.get(PREFIX + name)
        if value is None:
            return None
        value = value.strip()
        return value or None

    def secret(self, name: str) -> str | None:
        direct = self.raw(name)
        path = self.raw(name + "_FILE")
        if direct is not None and path is not None:
            self.problems.append(f"{PREFIX}{name} and {PREFIX}{name}_FILE are mutually exclusive")
            return None
        if path is not None:
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    value = fh.read().strip()
            except OSError as exc:
                self.problems.append(f"{PREFIX}{name}_FILE unreadable ({exc.__class__.__name__})")
                return None
            if not value:
                self.problems.append(f"{PREFIX}{name}_FILE is empty")
                return None
            return value
        return direct

    def required(self, name: str, value: str | None = None) -> str:
        if value is None:
            value = self.raw(name)
        if value is None:
            self.problems.append(f"{PREFIX}{name} is required")
            return ""
        return value

    def boolean(self, name: str, default: bool) -> bool:
        value = self.raw(name)
        if value is None:
            return default
        lowered = value.lower()
        if lowered in ("1", "true", "yes", "on"):
            return True
        if lowered in ("0", "false", "no", "off"):
            return False
        self.problems.append(f"{PREFIX}{name} must be true or false")
        return default

    def integer(self, name: str, default: int, minimum: int, maximum: int) -> int:
        value = self.raw(name)
        if value is None:
            return default
        try:
            parsed = int(value, 10)
        except ValueError:
            self.problems.append(f"{PREFIX}{name} must be an integer")
            return default
        if not minimum <= parsed <= maximum:
            self.problems.append(f"{PREFIX}{name} must be between {minimum} and {maximum}")
            return default
        return parsed


def _db_config(reader: _Reader, role: str | None) -> DBConfig:
    def pick(name: str, secret: bool = False) -> str | None:
        getter = reader.secret if secret else reader.raw
        if role:
            value = getter(f"{role}_{name}")
            if value is not None:
                return value
        return getter(name)

    db_name = reader.required("DB_NAME", pick("DB_NAME"))
    user = reader.required("DB_USER", pick("DB_USER"))
    password = pick("DB_PASSWORD", secret=True)
    host = pick("DB_HOST")
    socket = pick("DB_SOCKET")

    if host and socket:
        reader.problems.append(f"{PREFIX}DB_HOST and {PREFIX}DB_SOCKET are mutually exclusive")
    elif not host and not socket:
        reader.problems.append(f"{PREFIX}DB_HOST is required (TCP to the DB container; "
                               f"{PREFIX}DB_SOCKET only for a local unix socket)")
    if host and password is None:
        reader.problems.append(f"{PREFIX}DB_PASSWORD (or {PREFIX}DB_PASSWORD_FILE) is required for TCP connections")

    return DBConfig(
        name=db_name,
        user=user,
        password=password or "",
        host=host if not socket else None,
        port=reader.integer("DB_PORT", 3306, 1, 65535),
        socket=socket if not host else None,
        connect_timeout_sec=reader.integer("DB_CONNECT_TIMEOUT_SEC", 5, 1, 300),
        read_timeout_sec=reader.integer("DB_READ_TIMEOUT_SEC", 30, 1, 3600),
        write_timeout_sec=reader.integer("DB_WRITE_TIMEOUT_SEC", 30, 1, 3600),
        pool_size=reader.integer("DB_POOL_SIZE", 8, 1, 256),
    )


def decode_secret_key(value: str) -> bytes:
    """Decode a base64 (standard or url-safe, padding optional) 32-byte key."""
    text = value.strip()
    padded = text + "=" * (-len(text) % 4)
    try:
        if "-" in text or "_" in text:
            key = base64.urlsafe_b64decode(padded)
        else:
            key = base64.b64decode(padded, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("not valid base64") from exc
    if len(key) != SECRET_KEY_BYTES:
        raise ValueError(f"must decode to {SECRET_KEY_BYTES} bytes")
    return key


def load_db_config(environ: Mapping[str, str] | None = None, *, role: str | None = None) -> DBConfig:
    reader = _Reader(os.environ if environ is None else environ)
    cfg = _db_config(reader, role.upper() if role else None)
    if reader.problems:
        raise ConfigError(reader.problems)
    return cfg


def load_config(environ: Mapping[str, str] | None = None) -> AppConfig:
    reader = _Reader(os.environ if environ is None else environ)
    db = _db_config(reader, None)

    secret_key = b""
    raw_key = reader.secret("SECRET_KEY")
    if raw_key is None:
        if not any(p.startswith(f"{PREFIX}SECRET_KEY") for p in reader.problems):
            reader.problems.append(f"{PREFIX}SECRET_KEY (or {PREFIX}SECRET_KEY_FILE) is required")
    else:
        try:
            secret_key = decode_secret_key(raw_key)
        except ValueError as exc:
            reader.problems.append(f"{PREFIX}SECRET_KEY {exc}")

    previous: list[bytes] = []
    raw_prev = reader.secret("SECRET_KEYS_PREVIOUS")
    if raw_prev:
        for idx, part in enumerate(p for p in raw_prev.split(",") if p.strip()):
            try:
                previous.append(decode_secret_key(part))
            except ValueError as exc:
                reader.problems.append(f"{PREFIX}SECRET_KEYS_PREVIOUS[{idx}] {exc}")

    log_level = (reader.raw("LOG_LEVEL") or "INFO").upper()
    if log_level not in {"DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"}:
        reader.problems.append(f"{PREFIX}LOG_LEVEL must be one of DEBUG/INFO/WARNING/ERROR/CRITICAL")

    cfg = AppConfig(
        db=db,
        secret_key=secret_key,
        previous_secret_keys=tuple(previous),
        log_level=log_level,
    )
    if reader.problems:
        raise ConfigError(reader.problems)
    return cfg


# ---------------------------------------------------------------------------
# rest-api reporting (core/report.py)
# ---------------------------------------------------------------------------

DEFAULT_REPORT_PATH = "/api/v1/mq/command-reports"
_PATH_RE = re.compile(r"^/[\x21-\x7e]{0,255}$")


@dataclass(frozen=True)
class RestApiConfig:
    """Where the MQ pushes delivery reports.

    ``MIG_RESTAPI_URL`` (e.g. ``http://rest-api:8080``) plus
    ``MIG_RESTAPI_TOKEN``/``MIG_RESTAPI_TOKEN_FILE`` (bearer token) and
    ``MIG_RESTAPI_REPORT_PATH`` (default :data:`DEFAULT_REPORT_PATH`).

    All three are **optional**: rest-api does not exist yet, so a deployment
    without them is valid and reports simply accumulate as ``pending`` rows
    (plan §8). :attr:`enabled` is what the sweeper checks. Setting the URL
    without a token is refused - an unauthenticated report would be silently
    dropped by any real rest-api.

    Tuning: ``MIG_RESTAPI_TIMEOUT_SEC`` (10), ``MIG_RESTAPI_MAX_ATTEMPTS`` (10;
    after this many failed attempts the report row is dead),
    ``MIG_RESTAPI_BACKOFF_BASE_SEC`` (5) and ``MIG_RESTAPI_BACKOFF_MAX_SEC``
    (3600).
    """

    url: str = ""
    token: str = field(default="", repr=False)
    report_path: str = DEFAULT_REPORT_PATH
    timeout_sec: float = 10.0
    max_attempts: int = 10
    backoff_base_sec: int = 5
    backoff_max_sec: int = 3600

    @property
    def enabled(self) -> bool:
        return bool(self.url)


def _restapi_config(reader: _Reader) -> RestApiConfig:
    url = reader.raw("RESTAPI_URL") or ""
    if url and not re.match(r"^https?://[^/\s]+", url):
        reader.problems.append(f"{PREFIX}RESTAPI_URL must be an http(s) URL")
    token = reader.secret("RESTAPI_TOKEN") or ""
    if url and not token and not any(p.startswith(f"{PREFIX}RESTAPI_TOKEN") for p in reader.problems):
        reader.problems.append(f"{PREFIX}RESTAPI_TOKEN (or {PREFIX}RESTAPI_TOKEN_FILE) is required "
                               f"when {PREFIX}RESTAPI_URL is set")
    path = reader.raw("RESTAPI_REPORT_PATH") or DEFAULT_REPORT_PATH
    if not _PATH_RE.match(path):
        reader.problems.append(f"{PREFIX}RESTAPI_REPORT_PATH must be an absolute path")
    return RestApiConfig(
        url=url.rstrip("/"),
        token=token,
        report_path=path,
        timeout_sec=float(reader.integer("RESTAPI_TIMEOUT_SEC", 10, 1, 600)),
        max_attempts=reader.integer("RESTAPI_MAX_ATTEMPTS", 10, 1, 1000),
        backoff_base_sec=reader.integer("RESTAPI_BACKOFF_BASE_SEC", 5, 1, 3600),
        backoff_max_sec=reader.integer("RESTAPI_BACKOFF_MAX_SEC", 3600, 1, 86400),
    )


def load_restapi_config(environ: Mapping[str, str] | None = None) -> RestApiConfig:
    reader = _Reader(os.environ if environ is None else environ)
    cfg = _restapi_config(reader)
    if reader.problems:
        raise ConfigError(reader.problems)
    return cfg


# ---------------------------------------------------------------------------
# HTTP API
# ---------------------------------------------------------------------------

API_ENVS = ("development", "test", "production")
_VERSION_RE = re.compile(r"^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$")


@dataclass(frozen=True)
class ApiConfig:
    """Settings of the API processes.

    Two listeners, each serving exactly one surface:

    * the public app (``api/main.py``, port 8000) serves ``/agent/v1`` - the
      VM inbox and nothing else. ``/api/`` is simply not mounted there, so the
      proxy no longer has to block it.
    * the rest-api listener (``api/internal_main.py``) serves ``/api/v1`` on
      ``MIG_INTERNAL_API_HOST``:``MIG_INTERNAL_API_PORT`` (default
      ``127.0.0.1:54000``). It must be reachable only from the rest-api
      container. (The ``INTERNAL`` part of these two variable names is kept -
      only the prefix was renamed; see plan §1.2.)

    ``MIG_MIN_AGENT_VERSION`` (``0`` = no check): an older
    ``User-Agent: mig-agent/<ver>`` gets 426. ``MIG_TRUSTED_PROXIES``: comma
    separated IPs/CIDRs whose ``X-Forwarded-For`` is believed (default none).
    ``MIG_INBOX_MAX_WAIT_SEC`` (30) and ``MIG_INBOX_POLL_INTERVAL_MS`` (1000)
    tune the long poll, ``MIG_REQUEST_MAX_BYTES`` (4 MiB) the body limit and
    ``MIG_SECURITY_EVENT_WINDOW_SEC`` (60) the audit folding window.
    ``MIG_VERSION``/``MIG_BUILD``/``MIG_SRC_SHA256`` are reported by ``/health``.
    ``MIG_ENV`` is ``development`` | ``test`` | ``production``.
    """

    env: str = "development"
    min_agent_version: str = "0"
    request_max_bytes: int = 4 * 1024 * 1024
    inbox_max_wait_sec: int = 30
    inbox_poll_interval_sec: float = 1.0
    trusted_proxies: tuple[str, ...] = ()
    security_event_window_sec: int = 60
    version: str = "unknown"
    build: str = "unknown"
    src_sha256: str = "unknown"
    internal_api_host: str = "127.0.0.1"
    internal_api_port: int = 54000


#: Suffixes of features that no longer exist, with the reason shown to the
#: operator. Refused under either prefix: an old ``.env`` usually carries the
#: legacy spelling, a half-migrated one the new spelling.
REMOVED_SUFFIXES: dict[str, str] = {
    "INTERNAL_API_ENABLED": ("the rest-api listener is a separate app (mig_mq_server.api.internal_main) "
                             f"on {PREFIX}INTERNAL_API_HOST:{PREFIX}INTERNAL_API_PORT"),
    "QUEUE_BACKEND": "there is no server-internal queue",
    "RUNNER_TOKEN": "there is no runner; the provisioner moved to tofu-prov",
    "INTERNAL_API_URL": "there is no /internal/v1 surface any more",
    "STORAGE_ROOT": "attachments and outputs do not pass through the MQ",
    "MODULE_ROOT": "the MQ does not serve modules",
    "SERVER_MODULE_ROOT": "the MQ does not serve modules",
    "LOG_ROOT": "VM logs go to rest-api directly",
}


def _refuse_removed(reader: "_Reader") -> None:
    """Refuse to start on variables that no longer mean anything.

    Two families, and the second is the one that catches a stale ``.env``:

    1. A **current-prefix** variable of a feature that was removed
       (:data:`REMOVED_SUFFIXES`).
    2. **Any** variable with :data:`LEGACY_PREFIX`. The whole prefix was renamed
       on 2026-09-21, so one of these can only be a leftover. The message names
       the current variable (or the reason the feature is gone), because the
       operator's next question is always "then what do I call it".
    """
    for name, why in REMOVED_SUFFIXES.items():
        if reader.raw(name) is not None:
            reader.problems.append(f"{PREFIX}{name} was removed: {why}")

    for key in sorted(reader.env):
        if not key.startswith(LEGACY_PREFIX):
            continue
        suffix = key[len(LEGACY_PREFIX):]
        if not suffix:
            continue
        base = suffix[:-5] if suffix.endswith("_FILE") else suffix
        why = REMOVED_SUFFIXES.get(base)
        if why is not None:
            reader.problems.append(f"{key} was removed: {why}")
        else:
            reader.problems.append(
                f"{key} is the pre-2026-09-21 name: use {PREFIX}{suffix} instead "
                f"(provisioning variables moved to the tofu-prov container, api/tofu-prov)")


def load_api_config(environ: Mapping[str, str] | None = None) -> ApiConfig:
    reader = _Reader(os.environ if environ is None else environ)
    min_version = reader.raw("MIN_AGENT_VERSION") or "0"
    if not _VERSION_RE.match(min_version):
        reader.problems.append(f"{PREFIX}MIN_AGENT_VERSION must look like 1.2.3")
    poll_ms = reader.integer("INBOX_POLL_INTERVAL_MS", 1000, 50, 30000)
    proxies = tuple(p.strip() for p in (reader.raw("TRUSTED_PROXIES") or "").split(",") if p.strip())
    for proxy in proxies:
        try:
            ipaddress.ip_network(proxy, strict=False)
        except ValueError:
            reader.problems.append(f"{PREFIX}TRUSTED_PROXIES contains an invalid address")
            break
    env = (reader.raw("ENV") or "development").lower()
    if env not in API_ENVS:
        reader.problems.append(f"{PREFIX}ENV must be one of {'/'.join(API_ENVS)}")
    cfg = ApiConfig(
        env=env,
        min_agent_version=min_version,
        request_max_bytes=reader.integer("REQUEST_MAX_BYTES", 4 * 1024 * 1024, 1024, 64 * 1024 * 1024),
        inbox_max_wait_sec=reader.integer("INBOX_MAX_WAIT_SEC", 30, 0, 120),
        inbox_poll_interval_sec=poll_ms / 1000.0,
        trusted_proxies=proxies,
        security_event_window_sec=reader.integer("SECURITY_EVENT_WINDOW_SEC", 60, 1, 86400),
        version=reader.raw("VERSION") or "unknown",
        build=reader.raw("BUILD") or "unknown",
        src_sha256=reader.raw("SRC_SHA256") or "unknown",
        internal_api_host=reader.raw("INTERNAL_API_HOST") or "127.0.0.1",
        internal_api_port=reader.integer("INTERNAL_API_PORT", 54000, 1, 65535),
    )
    _refuse_removed(reader)
    if reader.problems:
        raise ConfigError(reader.problems)
    return cfg


def connect_kwargs(cfg: DBConfig) -> dict[str, Any]:
    """PyMySQL ``connect()`` keyword arguments for a DBConfig."""
    kwargs: dict[str, Any] = {
        "user": cfg.user,
        "password": cfg.password,
        "database": cfg.name,
        "connect_timeout": cfg.connect_timeout_sec,
        "read_timeout": cfg.read_timeout_sec,
        "write_timeout": cfg.write_timeout_sec,
    }
    if cfg.socket:
        kwargs["unix_socket"] = cfg.socket
    else:
        kwargs["host"] = cfg.host
        kwargs["port"] = cfg.port
    return kwargs


# ---------------------------------------------------------------------------
# workers (python -m mig_mq_server.workers <role>)
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class SweepItem:
    interval_sec: int
    batch: int


SWEEP_ITEM_DEFAULTS: dict[str, tuple[int, int]] = {
    # name: (interval_sec, batch)
    "redeliver": (10, 200),
    "expire": (10, 200),
    "report_retry": (5, 100),
    "cleanup": (300, 1000),
}


@dataclass(frozen=True)
class WorkerConfig:
    """Worker settings (all optional; ``MIG_DB_*`` / ``MIG_ENV`` come from the common loaders).

    The only role is ``sweeper``, and it has exactly four items
    (:data:`SWEEP_ITEM_DEFAULTS`): ``redeliver``, ``expire``, ``report_retry``
    and ``cleanup``.

    ``MIG_SWEEPER_TICK_MS`` (1000), per item
    ``MIG_SWEEPER_<ITEM>_INTERVAL_SEC`` / ``MIG_SWEEPER_<ITEM>_BATCH``,
    ``MIG_COMMAND_RETENTION_DAYS`` (30; finished ``vm_command`` rows whose
    reports are all settled) and ``MIG_SECURITY_EVENT_RETENTION_DAYS`` (90).
    The ``MIG_RESTAPI_*`` group (:class:`RestApiConfig`) drives ``report_retry``.
    """

    env: str = "development"
    sweeper_tick_sec: float = 1.0
    sweep_items: Mapping[str, SweepItem] = field(
        default_factory=lambda: {k: SweepItem(*v) for k, v in SWEEP_ITEM_DEFAULTS.items()})
    command_retention_days: int = 30
    security_event_retention_days: int = 90
    restapi: RestApiConfig = field(default_factory=RestApiConfig)


def load_worker_config(environ: Mapping[str, str] | None = None, *, role: str | None = None) -> WorkerConfig:
    del role  # only 'sweeper' exists; kept for the caller's symmetry
    reader = _Reader(os.environ if environ is None else environ)
    env = (reader.raw("ENV") or "development").lower()
    if env not in API_ENVS:
        reader.problems.append(f"{PREFIX}ENV must be one of {'/'.join(API_ENVS)}")
    _refuse_removed(reader)
    items = {}
    for name, (interval, batch) in SWEEP_ITEM_DEFAULTS.items():
        up = name.upper()
        items[name] = SweepItem(reader.integer(f"SWEEPER_{up}_INTERVAL_SEC", interval, 1, 86400),
                                reader.integer(f"SWEEPER_{up}_BATCH", batch, 1, 100000))
    cfg = WorkerConfig(
        env=env,
        sweeper_tick_sec=reader.integer("SWEEPER_TICK_MS", 1000, 10, 60000) / 1000.0,
        sweep_items=items,
        command_retention_days=reader.integer("COMMAND_RETENTION_DAYS", 30, 1, 36500),
        security_event_retention_days=reader.integer("SECURITY_EVENT_RETENTION_DAYS", 90, 1, 36500),
        restapi=_restapi_config(reader),
    )
    if reader.problems:
        raise ConfigError(reader.problems)
    return cfg
