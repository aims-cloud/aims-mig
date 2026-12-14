"""Start-up check of a ``tofu-prov`` container (decision 69, REDESIGN_PLAN_v2 §5.8).

The provider plugins are a **host directory** mounted read-only into the container
while the ``.terraform.lock.hcl`` of each template is **baked into the image**: that is
what keeps a swapped or tampered mirror from going unnoticed (§5.8). A container that
cannot ``tofu init`` must say so before it touches a cloud, not half way through an
apply, so this runs first and a failure ends the run with exit 2 - nothing was done.

Two steps per template directory under the template root:

1. **lock vs. mirror.** ``template.json`` names the providers and their exact versions;
   the lock file must agree, and for every provider the packed artifact in the plugin
   directory
   (``<host>/<namespace>/<type>/terraform-provider-<type>_<version>_<os>_<arch>.zip``)
   must hash to one of the lock's ``zh:`` entries. An *unpacked* mirror
   (``.../<version>/<os>_<arch>/``) carries no zip to hash; it is accepted and left to
   step 2, which OpenTofu checks against the same lock.
2. **``tofu init -backend=false``** on a copy of the template in a scratch directory.
   This is the real thing: it resolves the provider through the CLI configuration
   (``filesystem_mirror`` + ``direct { exclude = ["*/*"] }``, ``/etc/mig/tofu.rc``) and
   verifies it against the lock. ``-backend=false`` is what keeps it from touching
   ``/state``.

``MIG_PREFLIGHT=0`` skips all of it (development, or an operator who knowingly runs a
container before the mirror is in place).

Run on its own - ``python -m prov preflight`` - it prints what passed and exits 0, or
prints one line to stderr and exits 2. That is also the image's health check.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

TEMPLATE_SCHEMA = 1
TEMPLATE_FILE = "template.json"
LOCK_FILE = ".terraform.lock.hcl"
PLATFORM = "linux_amd64"
INIT_TIMEOUT_SEC = 300

DEFAULT_TOFU_BIN = "/usr/local/bin/tofu"
DEFAULT_TEMPLATE_DIR = "/opt/mig/tofu/templates"
DEFAULT_PLUGIN_DIR = "/opt/mig/tofu/plugins"

_PROVIDER_RE = re.compile(r'provider\s+"([^"]+)"\s*\{(.*?)\n\}', re.S)
_VERSION_RE = re.compile(r'version\s*=\s*"([^"]+)"')
_ZH_RE = re.compile(r'"zh:([0-9a-f]{64})"')


class PreflightError(RuntimeError):
    """One line, no secrets: it goes to stderr and the process exits 2."""


@dataclass(frozen=True)
class Settings:
    """Where the image put OpenTofu, its templates and the mounted mirror."""

    tofu_bin: str = DEFAULT_TOFU_BIN
    template_dir: str = DEFAULT_TEMPLATE_DIR
    plugin_dir: str = DEFAULT_PLUGIN_DIR
    enabled: bool = True

    @classmethod
    def from_env(cls, env: "os._Environ[str] | dict[str, str] | None" = None) -> "Settings":
        e = os.environ if env is None else env
        flag = (e.get("MIG_PREFLIGHT") or "1").strip().lower()
        return cls(tofu_bin=e.get("MIG_TOFU_BIN") or DEFAULT_TOFU_BIN,
                   template_dir=e.get("MIG_TOFU_TEMPLATE_DIR") or DEFAULT_TEMPLATE_DIR,
                   plugin_dir=e.get("MIG_TOFU_PLUGIN_DIR") or DEFAULT_PLUGIN_DIR,
                   enabled=flag not in ("0", "false", "no", "off"))


@dataclass(frozen=True)
class Template:
    target: str
    path: Path
    resource_type: str
    address: str
    providers: dict[str, str] = field(default_factory=dict)

    @property
    def lock_path(self) -> Path:
        return self.path / LOCK_FILE


def load_template(directory: Path) -> Template:
    """Read and check one ``template.json``. Raises :class:`PreflightError`."""
    path = directory / TEMPLATE_FILE
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise PreflightError(f"{path}: unreadable ({type(exc).__name__})") from None
    if not isinstance(data, dict):
        raise PreflightError(f"{path}: must be a JSON object")
    if data.get("schema") != TEMPLATE_SCHEMA:
        raise PreflightError(f"{path}: schema must be {TEMPLATE_SCHEMA}, got {data.get('schema')!r}")
    providers = data.get("providers")
    if not isinstance(providers, dict) or not all(isinstance(v, str) for v in providers.values()):
        raise PreflightError(f"{path}: providers must be an object of source -> version")
    for key in ("target", "resource_type", "address"):
        if not isinstance(data.get(key), str) or not data[key]:
            raise PreflightError(f"{path}: {key} must be a non-empty string")
    if data["target"] != directory.name:
        raise PreflightError(f"{path}: target {data['target']!r} != directory {directory.name!r}")
    return Template(target=data["target"], path=directory, resource_type=data["resource_type"],
                    address=data["address"], providers=dict(providers))


def discover(template_dir: str | os.PathLike[str]) -> list[Template]:
    root = Path(template_dir)
    if not root.is_dir():
        raise PreflightError(f"template directory {root} does not exist")
    templates = [load_template(d) for d in sorted(root.iterdir())
                 if d.is_dir() and (d / TEMPLATE_FILE).is_file()]
    if not templates:
        raise PreflightError(f"no OpenTofu templates in {root}")
    return templates


def parse_lock(text: str) -> dict[str, tuple[str, set[str]]]:
    """``{source: (version, {zh hashes})}`` from a ``.terraform.lock.hcl``."""
    out: dict[str, tuple[str, set[str]]] = {}
    for match in _PROVIDER_RE.finditer(text):
        source, body = match.group(1), match.group(2)
        version = _VERSION_RE.search(body)
        out[source] = (version.group(1) if version else "", set(_ZH_RE.findall(body)))
    return out


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_lock(template: Template, plugin_dir: Path, *, platform: str = PLATFORM) -> list[str]:
    """Step 1. Returns the provider descriptions checked; raises :class:`PreflightError`."""
    if not template.providers:
        return []
    if not template.lock_path.is_file():
        raise PreflightError(f"{template.target}: {LOCK_FILE} is missing but the template needs "
                             f"{sorted(template.providers)}")
    locked = parse_lock(template.lock_path.read_text())
    checked = []
    for source, version in sorted(template.providers.items()):
        if source not in locked:
            raise PreflightError(f"{template.target}: {LOCK_FILE} has no entry for {source}")
        lock_version, hashes = locked[source]
        if lock_version != version:
            raise PreflightError(f"{template.target}: {source} is {version} in {TEMPLATE_FILE} but "
                                 f"{lock_version} in {LOCK_FILE}")
        try:
            host, namespace, ptype = source.split("/")
        except ValueError:
            raise PreflightError(f"{template.target}: {source} is not a <host>/<namespace>/<type> source") from None
        base = plugin_dir / host / namespace / ptype
        zip_path = base / f"terraform-provider-{ptype}_{version}_{platform}.zip"
        unpacked = base / version / platform
        try:
            is_zip, is_unpacked = zip_path.is_file(), unpacked.is_dir()
        except OSError as exc:
            # the mirror is a host directory mounted into the container: wrong ownership or
            # mode is a normal deployment mistake and must read like one, not like a crash
            raise PreflightError(f"{template.target}: cannot read the provider mirror {base} "
                                 f"({type(exc).__name__}); check the ownership and mode of the "
                                 f"mounted directory") from None
        if is_zip:
            if not hashes:
                raise PreflightError(f"{template.target}: {LOCK_FILE} carries no zh: hash for {source}; "
                                     f"regenerate it with scripts/tofu_lock.sh")
            try:
                digest = sha256_file(zip_path)
            except OSError as exc:
                raise PreflightError(f"{template.target}: cannot read {zip_path} "
                                     f"({type(exc).__name__})") from None
            if digest not in hashes:
                raise PreflightError(f"{template.target}: {zip_path.name} does not match any zh: hash of "
                                     f"{source} {version} in {LOCK_FILE}")
            checked.append(f"{source} {version} (zip sha256 ok)")
        elif is_unpacked:
            checked.append(f"{source} {version} (unpacked mirror, checked by tofu init)")
        else:
            raise PreflightError(f"{template.target}: {source} {version} is not in the provider mirror "
                                 f"{plugin_dir} (expected {zip_path} or {unpacked}/)")
    return checked


def tofu_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items()
           if k in ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "TF_CLI_CONFIG_FILE")}
    env.setdefault("PATH", "/usr/local/bin:/usr/bin:/bin")
    env.update({"TF_IN_AUTOMATION": "1", "CHECKPOINT_DISABLE": "1", "TF_INPUT": "0"})
    return env


def copy_template(source: Path, destination: Path) -> None:
    """Copy a template into a writable working directory.

    The templates are baked into the image read-only (nothing should be able to edit
    what the lock file covers), and ``copytree`` copies those modes, so the copy has to
    be made writable again or ``tofu init`` cannot create ``.terraform`` in it.
    """
    shutil.rmtree(destination, ignore_errors=True)
    shutil.copytree(source, destination)
    os.chmod(destination, 0o700)
    for root, dirs, files in os.walk(destination):
        for name in dirs:
            os.chmod(Path(root) / name, 0o700)
        for name in files:
            os.chmod(Path(root) / name, 0o600)


def check_init(template: Template, tofu_bin: str, scratch: Path) -> None:
    """Step 2: ``tofu init -backend=false`` on a copy. Raises :class:`PreflightError`."""
    work = scratch / template.target
    copy_template(template.path, work)
    try:
        proc = subprocess.run([tofu_bin, "init", "-backend=false", "-input=false", "-no-color"],
                              cwd=str(work), env=tofu_env(), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=INIT_TIMEOUT_SEC)
    except OSError as exc:
        raise PreflightError(f"{template.target}: cannot run {tofu_bin}: {type(exc).__name__}") from None
    except subprocess.TimeoutExpired:
        raise PreflightError(f"{template.target}: tofu init did not finish within {INIT_TIMEOUT_SEC}s") from None
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if proc.returncode != 0:
        tail = " | ".join(line.strip() for line in (proc.stderr or proc.stdout).splitlines() if line.strip())[-500:]
        raise PreflightError(f"{template.target}: tofu init -backend=false failed: {tail}")


def tofu_version(tofu_bin: str) -> str:
    try:
        proc = subprocess.run([tofu_bin, "version"], env=tofu_env(), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)
    except OSError as exc:
        raise PreflightError(f"cannot run {tofu_bin}: {type(exc).__name__}") from None
    except subprocess.TimeoutExpired:
        raise PreflightError(f"{tofu_bin} version did not answer") from None
    if proc.returncode != 0:
        raise PreflightError(f"{tofu_bin} version exited {proc.returncode}")
    return (proc.stdout.splitlines() or [""])[0].strip()


def run(settings: Settings, *, targets: list[str] | None = None) -> list[str]:
    """Everything decision 69 asks for. Raises :class:`PreflightError`; returns a log of what passed.

    ``targets`` limits the check to the templates a run actually needs; the standalone
    ``preflight`` command checks every template in the image.
    """
    lines = [tofu_version(settings.tofu_bin)]
    templates = discover(settings.template_dir)
    if targets is not None:
        wanted = set(targets)
        templates = [t for t in templates if t.target in wanted]
        missing = sorted(wanted - {t.target for t in templates})
        if missing:
            raise PreflightError(f"no OpenTofu template for {missing} in {settings.template_dir}")
    plugin_dir = Path(settings.plugin_dir)
    scratch = Path(tempfile.mkdtemp(prefix="mig-preflight."))
    try:
        for template in templates:
            for checked in check_lock(template, plugin_dir):
                lines.append(f"{template.target}: {checked}")
            check_init(template, settings.tofu_bin, scratch)
            lines.append(f"{template.target}: tofu init -backend=false ok")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    return lines


def main(argv: list[str] | None = None) -> int:
    """``python -m prov preflight`` - every template in the image. 0 ok, 2 refused."""
    settings = Settings.from_env()
    if not settings.enabled:
        print("preflight: skipped (MIG_PREFLIGHT=0)", file=sys.stderr)
        return 0
    try:
        for line in run(settings):
            print(f"preflight: {line}")
    except PreflightError as exc:
        print(f"preflight refused to start: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
