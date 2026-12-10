"""Cloud credentials as they arrive on a ``tofu-prov`` container (decision 67, §5.7).

rest-api puts the credential on the container as environment variables - the same
``OS_*`` names the OpenStack provider reads itself. There is no way to put a proxy
between a provider binary and Keystone, so the credential is in this process and the
only defence left is *what kind* of credential may be there:

**an OpenStack application credential when the deployment can issue one** (§5.7). An
application credential has an expiry set on the OpenStack side, so a leak is bounded by
construction; a password is not. This module is the rule that used to live in
``core/connectors.py`` ``validate_openstack_config`` / ``cloud_payload``, moved to the
side that now receives the values.

**2026-09-22: a password is now accepted, but only when it is asked for by name.** The
field deployment handed over an ``openrc`` with a user name and password and no
application credential at all, so the old rule made the container fail before it started
(exit 2) - the only credential the site has was in the refused list. Refusing it does not
make the site safer, it makes provisioning impossible.

What is kept is the part that was actually load-bearing: **a password never works by
accident.** ``OS_AUTH_TYPE`` selects the mode and password auth requires
``OS_AUTH_TYPE=v3password`` spelled out. So an ``OS_PASSWORD`` that leaks into the
container's environment from somewhere else still fails closed, which is the case the
original rule was really guarding against. The two modes never mix: application
credential variables are refused in password mode and the other way round.

What is given up, plainly: a password does not expire, and it carries every role that
user has in the project - not the narrowed set an application credential can be cut down
to. Ask the deployment for an application credential when it can issue one; the site
handing out an openrc does not prove Keystone forbids them.

What it does:

* :func:`check_env` - one target's credential rules. ``openstack`` needs
  ``OS_AUTH_URL`` + ``OS_APPLICATION_CREDENTIAL_ID`` + ``OS_APPLICATION_CREDENTIAL_SECRET``,
  refuses ``OS_PASSWORD`` / ``OS_USERNAME`` / ``OS_TOKEN`` and friends, and accepts
  ``OS_REGION_NAME``, ``OS_CACERT`` (a path to a readable PEM **file** - the container
  gets a mounted file, not the PEM text), ``OS_INSECURE``, ``OS_INTERFACE``.
  A target without rules here (``local``) needs no credential at all.
* :func:`provider_env` - the subset handed to ``tofu`` (nothing else of the container's
  environment reaches it).
* :func:`secrets` - the values the masker must never let out.

Every failure is :class:`CredentialError`, which ``run.py`` turns into exit 2: a
credential that is missing or of a refused kind is an environment problem, and
nothing has run yet.
"""

from __future__ import annotations

import os
import re
from typing import Mapping

OPENSTACK = "openstack"
#: targets whose template talks to a cloud API; everything else runs credential-less
CLOUD_TARGETS = (OPENSTACK,)

AUTH_APP_CRED = "v3applicationcredential"
AUTH_PASSWORD = "v3password"
#: the modes this container knows. The default is the application credential - a password
#: has to be asked for by name so it can never be reached by accident.
OPENSTACK_AUTH_TYPES = (AUTH_APP_CRED, AUTH_PASSWORD)

OPENSTACK_REQUIRED = ("OS_AUTH_URL", "OS_APPLICATION_CREDENTIAL_ID", "OS_APPLICATION_CREDENTIAL_SECRET")
#: v3password. The project scope is one of ID or NAME, checked separately.
OPENSTACK_PASSWORD_REQUIRED = ("OS_AUTH_URL", "OS_USERNAME", "OS_PASSWORD")
OPENSTACK_OPTIONAL = ("OS_AUTH_TYPE", "OS_REGION_NAME", "OS_CACERT", "OS_INSECURE", "OS_INTERFACE",
                      "OS_IDENTITY_API_VERSION")

#: refused in application-credential mode (the default) - nothing that fails to expire
OPENSTACK_REFUSED = ("OS_PASSWORD", "OS_USERNAME", "OS_USER_NAME", "OS_USER_ID", "OS_TOKEN",
                     "OS_PROJECT_ID", "OS_PROJECT_NAME", "OS_TENANT_ID", "OS_TENANT_NAME",
                     "OS_APPLICATION_CREDENTIAL_NAME", "OS_DOMAIN_NAME", "OS_USER_DOMAIN_NAME",
                     "OS_PROJECT_DOMAIN_NAME")
#: refused in password mode. A bare token is refused in **both**: it is neither a
#: credential we can reason about the lifetime of nor one the provider needs here.
#: Application-credential variables are refused so the two modes can never be half mixed -
#: which one won would then depend on the provider, not on us.
OPENSTACK_PASSWORD_REFUSED = ("OS_TOKEN", "OS_USER_NAME", "OS_TENANT_ID", "OS_TENANT_NAME",
                              "OS_APPLICATION_CREDENTIAL_ID", "OS_APPLICATION_CREDENTIAL_SECRET",
                              "OS_APPLICATION_CREDENTIAL_NAME")
#: the secret-bearing variables, for the masker. Both modes' secrets are listed: the
#: masker must cover whatever happens to be present, not just the mode in use.
OPENSTACK_SECRET_KEYS = ("OS_APPLICATION_CREDENTIAL_SECRET", "OS_APPLICATION_CREDENTIAL_ID",
                         "OS_PASSWORD")

#: kept for callers that referred to the single old name
AUTH_TYPE = AUTH_APP_CRED
CACERT_MAX_BYTES = 64 * 1024
SECRET_MAX_CHARS = 1024

_URL_RE = re.compile(r"^https?://[^\s/]+(/[^\s]*)?$")
_OS_ID_RE = re.compile(r"^[A-Za-z0-9_.-]{1,255}$")
#: names, unlike ids, may carry spaces and @ (project and domain names often do)
_OS_NAME_RE = re.compile(r"^[A-Za-z0-9_.@ -]{1,255}$")
_REGION_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
_INTERFACE = ("public", "internal", "admin")
_TRUE = ("1", "true", "yes", "on")
_FALSE = ("0", "false", "no", "off", "")


class CredentialError(ValueError):
    """The credential is missing, malformed or of a kind §5.7 refuses."""


def is_cloud(target: str) -> bool:
    return target in CLOUD_TARGETS


def check_env(target: str, env: Mapping[str, str]) -> dict[str, str]:
    """Check one target's credential and return the normalized provider variables.

    Raises :class:`CredentialError`. A target with no rules (``local``) returns ``{}``.
    """
    if target != OPENSTACK:
        return {}

    # The mode is chosen by name. Absent means application credential, so nothing changes
    # for a caller that never heard of password auth - and a stray OS_PASSWORD still fails.
    auth_type = (env.get("OS_AUTH_TYPE") or "").strip() or AUTH_APP_CRED
    if auth_type not in OPENSTACK_AUTH_TYPES:
        raise CredentialError(
            f"OS_AUTH_TYPE must be one of {list(OPENSTACK_AUTH_TYPES)} or absent, got {auth_type!r}")

    auth_url = (env.get("OS_AUTH_URL") or "").strip()
    if not auth_url:
        raise CredentialError("openstack needs OS_AUTH_URL; rest-api did not put it on the container")
    if not _URL_RE.match(auth_url) or len(auth_url) > 512:
        raise CredentialError("OS_AUTH_URL must be an http(s) URL (<= 512 chars)")
    out = {"OS_AUTH_URL": auth_url.rstrip("/"), "OS_AUTH_TYPE": auth_type}

    if auth_type == AUTH_APP_CRED:
        _check_app_credential(env, out)
    else:
        _check_password(env, out)

    region = env.get("OS_REGION_NAME")
    if region:
        if not _REGION_RE.match(region):
            raise CredentialError("OS_REGION_NAME must be 1..64 chars [A-Za-z0-9_.-]")
        out["OS_REGION_NAME"] = region

    interface = env.get("OS_INTERFACE")
    if interface:
        if interface not in _INTERFACE:
            raise CredentialError(f"OS_INTERFACE must be one of {list(_INTERFACE)}")
        out["OS_INTERFACE"] = interface

    cacert = env.get("OS_CACERT")
    if cacert:
        out["OS_CACERT"] = _check_cacert(cacert)

    # 현장 openrc 가 함께 내보내는 값이다. 3 만 의미가 있고, 그대로 넘겨 주면
    # provider 가 v3 엔드포인트를 고르는 데 쓴다.
    api_version = env.get("OS_IDENTITY_API_VERSION")
    if api_version:
        if api_version.strip() != "3":
            raise CredentialError("OS_IDENTITY_API_VERSION must be '3' (this container speaks Keystone v3 only)")
        out["OS_IDENTITY_API_VERSION"] = "3"

    insecure = env.get("OS_INSECURE")
    if insecure is not None and insecure != "":
        low = insecure.strip().lower()
        if low not in _TRUE and low not in _FALSE:
            raise CredentialError("OS_INSECURE must be a boolean (1/0, true/false)")
        if low in _TRUE:
            if cacert:
                raise CredentialError("OS_INSECURE and OS_CACERT contradict each other")
            out["OS_INSECURE"] = "true"
    return out


def _check_app_credential(env: Mapping[str, str], out: dict[str, str]) -> None:
    """The default mode. Refuses anything that identifies a *user* — that is the whole point."""
    refused = sorted(k for k in OPENSTACK_REFUSED if env.get(k))
    if refused:
        raise CredentialError(
            f"openstack is in application-credential mode; refused variables {refused}. "
            f"To use a user name and password, set OS_AUTH_TYPE={AUTH_PASSWORD!r} explicitly "
            f"(it is never reached by accident)")
    missing = [k for k in OPENSTACK_REQUIRED if not env.get(k)]
    if missing:
        raise CredentialError(f"openstack needs {missing}; rest-api did not put them on the container")

    cred_id = env["OS_APPLICATION_CREDENTIAL_ID"]
    if not _OS_ID_RE.match(cred_id):
        raise CredentialError("OS_APPLICATION_CREDENTIAL_ID must be 1..255 chars [A-Za-z0-9_.-]")
    out["OS_APPLICATION_CREDENTIAL_ID"] = cred_id

    secret = env["OS_APPLICATION_CREDENTIAL_SECRET"]
    if len(secret) > SECRET_MAX_CHARS:
        raise CredentialError(f"OS_APPLICATION_CREDENTIAL_SECRET must be <= {SECRET_MAX_CHARS} chars")
    out["OS_APPLICATION_CREDENTIAL_SECRET"] = secret


def _check_password(env: Mapping[str, str], out: dict[str, str]) -> None:
    """Explicit ``OS_AUTH_TYPE=v3password``.

    A password is not scoped by itself, so Keystone needs three more things: which user
    domain the name belongs to, and which project to scope the token to (by id, or by name
    plus that project's domain). Leaving the scope out yields a token with no project,
    and every later call fails with something that reads like a permission problem.
    """
    refused = sorted(k for k in OPENSTACK_PASSWORD_REFUSED if env.get(k))
    if refused:
        raise CredentialError(
            f"openstack is in password mode; refused variables {refused} "
            f"(a bare token is never allowed, and the two auth modes must not be mixed)")
    missing = [k for k in OPENSTACK_PASSWORD_REQUIRED if not env.get(k)]
    if missing:
        raise CredentialError(f"openstack password auth needs {missing}")

    user = env["OS_USERNAME"]
    if not _OS_NAME_RE.match(user):
        raise CredentialError("OS_USERNAME must be 1..255 chars [A-Za-z0-9_.@ -]")
    out["OS_USERNAME"] = user

    password = env["OS_PASSWORD"]
    if len(password) > SECRET_MAX_CHARS:
        raise CredentialError(f"OS_PASSWORD must be <= {SECRET_MAX_CHARS} chars")
    out["OS_PASSWORD"] = password

    # The user's domain. Default is not assumed: a wrong domain authenticates as a
    # different user with the same name, which is worse than failing.
    user_domain = env.get("OS_USER_DOMAIN_NAME") or env.get("OS_USER_DOMAIN_ID")
    if not user_domain:
        raise CredentialError("openstack password auth needs OS_USER_DOMAIN_NAME or OS_USER_DOMAIN_ID")
    for key in ("OS_USER_DOMAIN_NAME", "OS_USER_DOMAIN_ID"):
        value = env.get(key)
        if value:
            if not _OS_NAME_RE.match(value):
                raise CredentialError(f"{key} must be 1..255 chars [A-Za-z0-9_.@ -]")
            out[key] = value

    # Project scope. ID is unambiguous; a name needs its domain to be unambiguous.
    project_id, project_name = env.get("OS_PROJECT_ID"), env.get("OS_PROJECT_NAME")
    if not project_id and not project_name:
        raise CredentialError(
            "openstack password auth needs a project scope: OS_PROJECT_ID, or "
            "OS_PROJECT_NAME with OS_PROJECT_DOMAIN_NAME / OS_PROJECT_DOMAIN_ID")
    if project_id:
        if not _OS_ID_RE.match(project_id):
            raise CredentialError("OS_PROJECT_ID must be 1..255 chars [A-Za-z0-9_.-]")
        out["OS_PROJECT_ID"] = project_id
    if project_name:
        if not _OS_NAME_RE.match(project_name):
            raise CredentialError("OS_PROJECT_NAME must be 1..255 chars [A-Za-z0-9_.@ -]")
        out["OS_PROJECT_NAME"] = project_name
        project_domain = env.get("OS_PROJECT_DOMAIN_NAME") or env.get("OS_PROJECT_DOMAIN_ID")
        if not project_domain and not project_id:
            raise CredentialError(
                "OS_PROJECT_NAME needs OS_PROJECT_DOMAIN_NAME or OS_PROJECT_DOMAIN_ID "
                "(a project name is only unique inside its domain)")
    for key in ("OS_PROJECT_DOMAIN_NAME", "OS_PROJECT_DOMAIN_ID"):
        value = env.get(key)
        if value:
            if not _OS_NAME_RE.match(value):
                raise CredentialError(f"{key} must be 1..255 chars [A-Za-z0-9_.@ -]")
            out[key] = value


def _check_cacert(path: str) -> str:
    """``OS_CACERT`` is a path into the container: rest-api mounts the PEM, it is not env text."""
    if not os.path.isabs(path):
        raise CredentialError("OS_CACERT must be an absolute path to a PEM file mounted into the container")
    try:
        with open(path, "rb") as fh:
            blob = fh.read(CACERT_MAX_BYTES + 1)
    except OSError as exc:
        raise CredentialError(f"OS_CACERT {path} is not readable ({type(exc).__name__}); "
                              f"check the mount and its mode") from None
    if len(blob) > CACERT_MAX_BYTES:
        raise CredentialError(f"OS_CACERT {path} must be <= {CACERT_MAX_BYTES} bytes")
    text = blob.decode("utf-8", "replace")
    if "-----BEGIN CERTIFICATE-----" not in text or "-----END CERTIFICATE-----" not in text:
        raise CredentialError(f"OS_CACERT {path} is not a PEM certificate")
    return path


def provider_env(target: str, env: Mapping[str, str]) -> dict[str, str]:
    """The checked provider variables, ready to be put on the ``tofu`` process."""
    return check_env(target, env)


def secrets(env: Mapping[str, str]) -> list[str]:
    """Values that must never appear in a log line, an error detail or a result file."""
    return [env[k] for k in OPENSTACK_SECRET_KEYS if env.get(k)]
