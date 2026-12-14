#!/usr/bin/env python3
"""One request, one container, one VM through OpenTofu (TOFU_PROV.md).

This is the whole program of the ``tofu-prov`` image. rest-api starts one container
per provisioning request::

    docker run --rm --name prov-<request 8>-<seq 2> \\
      -e MIG_REQUEST=... -e MIG_SEQ=... -e MIG_OP=create \\
      -e MIG_TOKEN=... -e MIG_SERVER=https://... -e MIG_CLOUD_TYPE=openstack \\
      -e OS_AUTH_URL=... -e OS_APPLICATION_CREDENTIAL_ID=... -e OS_APPLICATION_CREDENTIAL_SECRET=... \\
      -v <state dir>:/state -v <mirror>:/opt/mig/tofu/plugins:ro \\
      tofu-prov:<tag>

**env is the wiring, /state/spec.json is the VM specification.** The wiring (which
request, which operation, which cloud, the enrolment token, the URL the agent in the VM
will talk to) is environment, because a token must not show up in a process listing or
in ``docker inspect``'s command line. The specification (name, image, flavor, networks,
volumes, timeouts, metadata, ...) is a file rest-api writes into the state directory
before it starts the container.

Why a file and not a call back to rest-api: the container then talks to nobody but the
cloud, it needs no credential of its own, an unreachable rest-api is not a new class of
failure, and the request that produced a VM stays next to what happened to it -
``spec.json`` beside ``result.json``, ``resources.json`` and the state file.

The same specification may still be given as arguments (``--image <uuid> --flavor
m1.small --network <net> ...``); that is what the ``local`` smoke target and the tests
use. The two are never mixed: with a ``spec.json`` present, any argument about the VM
is refused, because two sources for one specification is a silent way to build the
wrong one. A spec is translated into those arguments and checked exactly the same way,
so it can never reach further than an operator with a shell could.

What the predecessor did and this does not (increment 3): there is no http state
backend and no call back into the MQ server. The state is a file on the mounted
``/state`` volume, the enrolment token arrives in ``MIG_TOKEN`` instead of being issued
over the internal API, and the result is left in ``/state/result.json`` +
``/state/resources.json`` for rest-api to read once the container exits.

``/state`` is **the state of one VM**, not of one request: the destroy or update of a
VM mounts the same directory the create used. Two containers on one ``/state`` would
corrupt it, so the run takes an exclusive lock on ``/state/.prov.lock`` first and exits
4 if another one holds it.

Exit codes
==========
0  done
2  usage / environment / template / credential problem - nothing was run
3  the requested update would destroy or replace the VM (``unsafe_change``, decision 70)
4  the state is locked by another run (``state_locked``)
5  OpenTofu failed (``tofu_<step>_failed``)
6  the cloud API refused or could not be reached (``cloud_api_error``) - a *hint* on top
   of 5, see :func:`classify`; retrying may help, where a 5 usually needs a fix

Every exit writes ``/state/result.json``. Secrets are masked everywhere: the enrolment
token and the cloud credential never appear in the result, in a log file or in an error
detail. Standard library only - the image installs no Python package at all.
"""

from __future__ import annotations

import argparse
import base64
import errno
import fcntl
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

from . import cloud, preflight

SCHEMA = "mig.prov.v1"
TEMPLATE_SCHEMA = 1
TEMPLATE_FILE = "template.json"
TFVARS_FILE = "mig.auto.tfvars.json"
LOCK_TIMEOUT = "-lock-timeout=60s"
STDERR_TAIL_LINES = 40
ERROR_DETAIL_MAX = 4096

EXIT_OK = 0
EXIT_USAGE = 2
EXIT_UNSAFE = 3
EXIT_LOCKED = 4
EXIT_TOFU = 5
EXIT_CLOUD = 6

OPS = ("create", "destroy", "update")

#: written by rest-api on the container
REQUIRED_ENV = ("MIG_REQUEST", "MIG_SEQ", "MIG_OP", "MIG_CLOUD_TYPE")
#: written by the image; a caller may override them, but it never has to
DEFAULT_STATE_DIR = "/state"

STATE_FILE = "terraform.tfstate"
RESULT_FILE = "result.json"
RESOURCES_FILE = "resources.json"
#: Mode of the two files rest-api reads back (``result.json`` · ``resources.json``).
#:
#: **Group-readable, not world-readable.** This container runs as uid 10001 while rest-api
#: runs as a different uid, so 0600 meant rest-api got EACCES -- and because it read the
#: failure as "the container wrote nothing", a *successful* provisioning left no row in
#: ``vm_prov_run``/``vm_prov_resource``. Without those rows there is nothing to destroy
#: later, so the VM and its volumes become orphans (measured 2026-09-29).
#:
#: 0644 would work without the reader joining a group, but then anyone on the host reads
#: the new VM's internal IP and instance id. That undoes the masking this program does
#: everywhere else. rest-api joins gid 10001 instead (``group_add`` in compose.yaml).
#:
#: The state directory itself is 2770 owned ``<rest-api uid>:10001`` with setgid, so files
#: created here inherit gid 10001 and this mode makes them readable to that group.
RESULT_MODE = 0o640

#: Mode for the ``logs/`` directory. Same reasoning as ``RESULT_MODE`` one level up: rest-api
#: has to list and open what is inside, and it reaches it through gid 10001, so the group needs
#: ``r-x``. The directory keeps setgid from its parent, so files created in it inherit gid 10001.
LOG_DIR_MODE = 0o750
LOCK_NAME = ".prov.lock"
WORK_NAME = "tf"
LOG_NAME = "logs"

#: Password planted on every provisioned VM so an operator can log in over SSH (사용자 지시
#: 2026-09-29). **This is a deliberately weak, well known password.** It is here because the
#: first real provisioning run produced a VM nobody could get into -- no key pair was in the
#: spec, so the one log that would have explained why the agent never registered
#: (/var/log/cloud-init-output.log) was out of reach.
#:
#: What it costs: anyone who can reach port 22 of a provisioned VM can log in as root. These VMs
#: sit on the platform's own network, so that is everyone on it. If that stops being acceptable,
#: this becomes a spec field and the password comes from the request -- the rendering below reads
#: this constant in exactly one place.
CONSOLE_PASSWORD = "1234"
#: Accounts to try. root always exists; the rest are the default cloud user of the images we
#: support, and only the ones that exist get a password (a missing account is skipped, not an
#: error -- cloud-init's own chpasswd module fails the whole module on an unknown user).
CONSOLE_ACCOUNTS = ("root", "ubuntu", "centos", "rocky", "cloud-user", "admin", "ec2-user")

#: Packages the vendor programs need to mount a **remote** repository themselves
#: (`repository_mount_path`). 저장소는 설계상 client VM **밖**에 있고(구성도 (4) Repository),
#: 벤더 프로그램이 직접 마운트하는데 **클라우드 이미지에는 클라이언트가 없다** — 2026-09-29 실측:
#: 두 VM 모두 `mount.nfs`·`mount.cifs`·`showmount` 가 없고 `/proc/filesystems` 에 nfs 0건.
#:
#: 즉 **별도 저장소 설계가 client VM 에 이 패키지를 요구하는데 그것을 넣는 주체가 제품에 없었다.**
#: 프로비저닝된 VM 은 사람 손이 닿지 않으므로 여기가 유일한 자리다. 지금까지 이 구멍이 안 보인
#: 이유는 시험이 저장소를 VM 자기 디스크에 두는 지름길을 썼기 때문이다.
NFS_PACKAGES = {
    "apt-get": ("nfs-common", "cifs-utils"),
    "dnf": ("nfs-utils", "cifs-utils"),
    "yum": ("nfs-utils", "cifs-utils"),
}

AGENT_DIR = "/opt/mig/agent"
ENROLL_TOKEN_PATH = f"{AGENT_DIR}/enroll_token"
PROVISION_JSON_PATH = f"{AGENT_DIR}/provision.json"
AGENT_SERVICE = "mig-agent.service"
#: `install.sh` 가 설치하는 실행 파일. 이것이 있으면 이미 설치된 VM 이다(복원 디스크 포함).
AGENT_BIN = f"{AGENT_DIR}/bin/mig-agent"
#: 번들 해시는 64자 hex 여야 한다 — user_data 에 그대로 들어가므로 형식을 먼저 막는다
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
#: identity a restored disk carries over from the source VM (§3.5 first layer)
STALE_IDENTITY = (f"{AGENT_DIR}/credentials.json", f"{AGENT_DIR}/state")

STATE_RESOURCE_TYPE = "tofu_state"

#: rest-api writes the VM specification here before it starts the container (decision: spec file
#: over a call back to rest-api - the container talks to nobody, and the request that produced a
#: VM stays next to result.json/resources.json/tfstate in one directory).
#:
#: **The state directory is shared between two uids, and the traffic goes both ways.** rest-api
#: writes as its own uid and this container runs as 10001, so *every* file either side has to
#: read needs the group bit -- not just the ones this program writes (``RESULT_MODE``):
#:
#:     rest-api writes -> this container reads :  spec.json          (0640, writer's job)
#:     this container writes -> rest-api reads :  result.json        (RESULT_MODE, below)
#:                                               resources.json
#:
#: Both directions were wrong once, hours apart (2026-09-29): first the result files at 0600, then
#: ``spec.json`` at 0600. Fixing the directory to 2770 setgid is **not enough** -- a directory mode
#: says who may enter and create, never who may read what is already inside. And the failures look
#: nothing alike: an unreadable result file is silent (rest-api reads it as "the container wrote
#: nothing" and a *successful* run records no resources), while an unreadable spec.json stops this
#: program before it parses anything, with ``spec.json cannot be read: Permission denied``.
#:
#: If you are here because of that message: look at the **file** mode, not the directory. And note
#: that a mode passed to open()/writeFile() is masked by umask, so it has to be chmod'ed to be sure.
SPEC_FILE = "spec.json"
SPEC_SCHEMA = "mig.prov.spec.v1"
#: the only flags that may still be given on the command line when a spec file is present:
#: they are about this run, not about the VM
SPEC_ARGV_ALLOWED = {"--target", "--local-out"}
#: every key a spec may carry. An unknown key is a typo, and a typo that is ignored silently
#: builds the wrong VM, so it is refused instead.
SPEC_KEYS_COMMON = {"schema", "target", "op", "timeouts"}
SPEC_KEYS = {
    "create": {"name", "image_id", "image_name", "flavor_id", "flavor_name", "networks",
               "security_groups", "key_pair", "availability_zone", "config_drive",
               "boot_volume_gb", "boot_volume_precreate", "boot_volume_type", "data_volumes",
               "floating_ip_pool", "metadata", "tags", "organization", "agent"},
    # decision 70: an update may only carry what the provider changes in place
    "update": {"name", "flavor_id", "flavor_name", "security_groups", "tags", "metadata",
               "unset_metadata"},
}
TIMEOUT_FIELDS = ("create", "update", "delete", "volume_create")
_TIMEOUT_RE = re.compile(r"^[0-9]{1,3}m$")
#: How many extra disks one VM may ask for. The migration flow needs one per source disk plus
#: the recovery disk, and a request that asks for dozens is a mistake, not a plan.
MAX_DATA_VOLUMES = 16

_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")
_REF_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/ :-]{0,126}$")
_UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
_META_KEY_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]{0,62}$")
_TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,62}$")
_URL_RE = re.compile(r"^https?://[^\s/]+(/[^\s]*)?$")
_ORG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_REQUEST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_SEQ_RE = re.compile(r"^[0-9]{1,9}$")
_TOKEN_RE = re.compile(r"^[!-~]{8,512}$")


class ProvError(Exception):
    """Anything that ends the run with a code and a machine readable reason."""

    def __init__(self, code: str, detail: str = "", exit_code: int = EXIT_USAGE):
        self.code = code
        self.detail = detail
        self.exit_code = exit_code
        super().__init__(f"{code}: {detail}" if detail else code)


# ---------------------------------------------------------------------------
# masking
# ---------------------------------------------------------------------------


class Masker:
    """Replaces every known secret with ``***`` in anything that leaves this process."""

    def __init__(self) -> None:
        self._secrets: list[str] = []

    def add(self, *values: str | None) -> None:
        for value in values:
            if value and len(value) >= 8:
                self._secrets.append(value)

    def __call__(self, text: str) -> str:
        for secret in self._secrets:
            text = text.replace(secret, "***")
        return text


MASK = Masker()


def now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def tail(text: str) -> str:
    lines = [line for line in (text or "").splitlines() if line.strip()]
    return "\n".join(lines[-STDERR_TAIL_LINES:])[-ERROR_DETAIL_MAX:]


def container_name(request: str, seq: str) -> str:
    """The name rest-api gives the container: ``prov-<request 8>-<seq 2>`` (TOFU_PROV.md)."""
    return f"prov-{request[:8]}-{int(seq):02d}"


# ---------------------------------------------------------------------------
# classifying an OpenTofu failure
# ---------------------------------------------------------------------------

#: A locked state says so in plain words, whatever the provider is.
_LOCK_MARKERS = ("error acquiring the state lock", "state blob is already locked",
                 "lock file", "state lock")

#: Conservative markers of "the cloud said no / the cloud was not there". They only
#: pick exit 6 instead of 5; both mean the apply failed, and nothing else changes.
#: A wrong flavor name or a missing network is *not* here - that is a 5, retrying it
#: forever would be wrong.
_CLOUD_MARKERS = ("authentication failed", "unauthorized", "forbidden",
                  "invalid credentials", "could not find versioned identity endpoints",
                  "no suitable endpoint", "endpointnotfound", "quota exceeded",
                  "over quota", "too many requests", "service unavailable",
                  "connection refused", "no route to host", "i/o timeout",
                  "context deadline exceeded", "dial tcp", "tls handshake timeout",
                  "certificate signed by unknown authority")
#: HTTP statuses the cloud API answers with when the answer is about the cloud, not the plan
_CLOUD_STATUS_RE = re.compile(r"\b(401|403|429|500|502|503|504)\b")


def classify(step: str, text: str) -> tuple[str, int]:
    """``(code, exit code)`` for a failed ``tofu`` step, from its output.

    The state lock is recognised first: it is the one failure that is entirely about
    another run and not about the request. Then the cloud-API markers, which are a hint
    for rest-api's retry decision - when in doubt the answer is the plain ``5``.
    """
    low = (text or "").lower()
    if any(marker in low for marker in _LOCK_MARKERS):
        return "state_locked", EXIT_LOCKED
    if any(marker in low for marker in _CLOUD_MARKERS) or _CLOUD_STATUS_RE.search(low):
        return "cloud_api_error", EXIT_CLOUD
    return f"tofu_{step}_failed", EXIT_TOFU


RETRYABLE = ("state_locked", "cloud_api_error")


# ---------------------------------------------------------------------------
# OpenTofu
# ---------------------------------------------------------------------------


class Tofu:
    """Runs ``tofu`` in ``<state>/tf`` against the local backend at ``<state>/terraform.tfstate``."""

    def __init__(self, binary: str, state_dir: str, provider_env: dict[str, str]):
        self.binary = binary
        self.state_dir = state_dir
        self.tf_dir = os.path.join(state_dir, WORK_NAME)
        self.state_path = os.path.join(state_dir, STATE_FILE)
        self.log_dir = os.path.join(state_dir, LOG_NAME)
        env = {
            "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
            "HOME": state_dir,
            "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
            "TF_IN_AUTOMATION": "1",
            "CHECKPOINT_DISABLE": "1",
            "TF_INPUT": "0",
            "TF_DATA_DIR": os.path.join(self.tf_dir, ".terraform"),
        }
        for name in ("TF_CLI_CONFIG_FILE", "LANG", "LC_ALL", "TZ"):
            if os.environ.get(name):
                env[name] = os.environ[name]
        env.update(provider_env)
        self.env = env

    def run(self, step: str, *args: str, check: bool = True) -> subprocess.CompletedProcess:
        """``tofu -chdir=<state>/tf <args>``; output goes to a log file, never to a stream."""
        argv = [self.binary, f"-chdir={self.tf_dir}", *args]
        try:
            proc = subprocess.run(argv, env=self.env, stdin=subprocess.DEVNULL, capture_output=True,
                                  text=True, cwd=self.state_dir)
        except OSError as exc:
            raise ProvError(f"tofu_{step}_failed", f"cannot run {self.binary}: {type(exc).__name__}",
                            EXIT_TOFU) from None
        # The log directory and the log files are group-readable for the same reason
        # ``result.json`` is (see ``RESULT_MODE``): rest-api runs as a different uid and joins
        # gid 10001. Measured 2026-10-06: without these two chmods the directory came out
        # ``drwx--S---`` and the files ``0600``, and rest-api got ``Permission denied`` on both --
        # so the tofu logs of a failed provisioning were unreachable to the only process that
        # reports failures. ``os.makedirs`` does not apply ``mode`` to an existing directory and
        # ``open`` honours the umask, so both modes are set explicitly after the fact.
        #
        # 0750/0640 and not 0755/0644: these logs carry the new VM's internal IP, instance id
        # and the rendered user_data path. ``MASK`` removes secrets, not topology. Opening them
        # to every uid on the host undoes what the masking is for.
        os.makedirs(self.log_dir, exist_ok=True)
        os.chmod(self.log_dir, LOG_DIR_MODE)
        log_path = os.path.join(self.log_dir, f"tofu-{step}.log")
        with open(log_path, "w") as fh:
            fh.write(MASK(proc.stdout))
            fh.write(MASK(proc.stderr))
        os.chmod(log_path, RESULT_MODE)
        if check and proc.returncode != 0:
            raise self.failure(step, proc)
        return proc

    def failure(self, step: str, proc: subprocess.CompletedProcess) -> ProvError:
        detail = tail(MASK(proc.stderr or proc.stdout))
        code, exit_code = classify(step, proc.stderr or proc.stdout)
        return ProvError(code, detail, exit_code)

    def init(self) -> None:
        """``tofu init`` with the local backend pointed at this VM's state file."""
        self.run("init", "init", "-input=false", "-no-color", f"-backend-config=path={self.state_path}")

    def outputs(self) -> dict:
        proc = self.run("output", "output", "-json", "-no-color")
        try:
            data = json.loads(proc.stdout or "{}")
        except ValueError:
            raise ProvError("tofu_output_failed", "tofu output -json did not return JSON", EXIT_TOFU) from None
        return {key: value.get("value") for key, value in data.items() if isinstance(value, dict)}

    def has_state(self) -> bool:
        try:
            with open(self.state_path) as fh:
                body = json.load(fh)
        except (OSError, ValueError):
            return False
        return bool(body.get("resources"))


def copy_template(source: str, destination: str) -> None:
    """The templates are baked into the image read-only; the working copy must be writable."""
    shutil.rmtree(destination, ignore_errors=True)
    shutil.copytree(source, destination)
    os.chmod(destination, 0o700)
    for root, dirs, files in os.walk(destination):
        for name in dirs:
            os.chmod(os.path.join(root, name), 0o700)
        for name in files:
            os.chmod(os.path.join(root, name), 0o600)


def write_tfvars(tf_dir: str, values: dict) -> None:
    path = os.path.join(tf_dir, TFVARS_FILE)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(values, fh, ensure_ascii=False, sort_keys=True)


def write_json(path: str, body: dict) -> None:
    """Atomic-enough: write beside the target and rename, so a reader never sees half a file.

    The finished file is group-readable (``RESULT_MODE``) because **rest-api runs as a
    different uid** and has to read it -- see that constant for why 0600 broke and why
    0644 is not the answer.
    """
    tmp = f"{path}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(body, fh, ensure_ascii=False, sort_keys=True, indent=2)
        fh.write("\n")
    # chmod, not the open() mode: the mode passed to open() is masked by umask, so asking
    # for 0640 there can silently yield 0600 and the group bit disappears. chmod is not
    # masked. Do it before the rename so the file is never visible at the wrong mode.
    os.chmod(tmp, RESULT_MODE)
    os.replace(tmp, path)


# ---------------------------------------------------------------------------
# cloud-init payload (decision 73)
# ---------------------------------------------------------------------------


def render_user_data(enroll_token: str, provision: dict, agent: dict | None = None,
                     report_url: str = "") -> str:
    """``#cloud-config`` that plants the token and clears a restored disk's identity (§3.5).

    Every value is base64 (``encoding: b64``), so no input can break out of the YAML and
    PyYAML is not needed to write it. It is idempotent: the first boot of a fresh VM and
    the first boot after a restore run exactly the same steps.
    """
    def b64(text: str) -> str:
        return base64.b64encode(text.encode()).decode("ascii")

    removals = " ".join(shlex.quote(path) for path in STALE_IDENTITY)

    steps = []
    # **비밀번호를 가장 먼저 건다.** 뒤의 단계(번들 내려받기·설치)가 실패해도 사람이 들어가
    # 원인을 볼 수 있어야 한다 — 그것을 못 해서 이 요구가 생겼다.
    #
    # cloud-init 의 chpasswd 모듈을 쓰지 않는다: 없는 계정이 목록에 있으면 모듈 전체가 실패하고,
    # 스키마가 버전마다 갈린다(`list` 는 신 버전에서 deprecated, `users` 는 구 버전에 없다 —
    # 지원 하한이 CentOS 7 이라 둘 다 만난다). `id` 로 있는 계정만 골라 chpasswd 에 넘긴다.
    accounts = " ".join(shlex.quote(name) for name in CONSOLE_ACCOUNTS)
    steps.append(
        f"for u in {accounts}; do "
        f"if id \"$u\" >/dev/null 2>&1; then "
        f"printf '%s:%s\\n' \"$u\" {shlex.quote(CONSOLE_PASSWORD)} | chpasswd; "
        f"fi; done")

    # 백그라운드 패키지 작업을 멈춘다 — **암호 다음, 번들 설치보다 앞**이다(우리 apt-get 이
    # 돌기 전에 꺼 둬야 잠금 경합이 준다). recoveryready 가 이 디스크의 `/` 를 복사하는 도중
    # unattended-upgrades 가 커널을 깔면 depmod 임시파일이 복사 중에 사라져 벤더 cp 가
    # `cp: cannot stat ... No such file` → 1 로 죽는다(2026-10-18 실측: migration 2,
    # target 192.168.3.137 — `cp exit code:1` 이 6.8.0-147 설치와 초 단위로 겹쳤다). 레이스라
    # 비결정적이다: 같은 이미지로 다시 걸면 타이밍이 어긋나 통과하기도 한다(같은 날 t4 통과).
    #
    # **맨 OS(갓 띄운 scratch)에서만 끈다 — 복원된 원본에는 손대지 않는다.** 복원 디스크에는
    # 원본의 agent 가 이미 있어(`test -x AGENT_BIN`) 이 단계가 건너뛰어진다. scratch 는
    # 복사되어 스테이징 rescue 가 된 뒤 recovery 로 덮이는 일회용이라 여기서 mask 해도 남는
    # 것이 없지만, 복원된 워크로드의 보안 업데이트 정책까지 끄면 사용자가 요청하지 않은 변경이
    # 된다 — 그래서 agent-install 과 같은 gate 를 쓴다.
    #
    # **mask 를 먼저, stop 은 `--no-block` 으로 한다.** 이 runcmd 는 cloud-final 안에서 도는데
    # (restart 단계 주석의 그 교착과 같은 자리), `systemctl stop unattended-upgrades.service` 는
    # 그 unit 이 멈추기를 기다린다 — 기본 `TimeoutStopSec` 90초이고, **하필 노리는 상황이
    # 「지금 커널을 깔고 있는 중」**이라 그 90초가 cloud-final 안에서 통째로 소모돼 agent 기동이
    # 밀린다(rest-api 2026-10-18 지적). 그래서 ①먼저 mask 로 재발화를 막고, ②stop 은 `--no-block`
    # 으로 큐에만 넣고 즉시 돌아온다 — restart 단계에서 `--no-block` 을 쓴 이유와 같은 성질이다.
    #
    # 보통은 멈출 in-flight 자체가 없다: apt-daily 타이머는 부팅 뒤 무작위 지연으로 뜨고(실측
    # migration 2 는 부팅 ~18분 뒤) 이 단계는 cloud-init 이른 시점에 도므로, mask 가 타이머를
    # 먼저 잠근다. 드물게 타이머가 이미 떠 설치 중이면 `--no-block` stop 이 그것까지 비동기로
    # 거둔다 — scratch 디스크는 복구가 덮어쓰는 일회용이라 dpkg 가 반쯤 끊겨도 남는 피해가 없다.
    #
    # systemd + apt 환경에만 해당한다 — **CLAUDE.md §8: systemctl 유무가 아니라
    # `/run/systemd/system` 디렉토리로 가린다**(systemd 가 PID 1 이 아니면 systemctl 이 D-Bus
    # 오류로 죽는다). 다른 배포판엔 이 unit 들이 없어 mask/stop 이 조용히 실패한다(2>/dev/null).
    # CentOS 6(SysV)엔 unattended-upgrades 가 없다.
    #
    # **끝의 `|| true` 는 방어적이다 — 이 단계는 best-effort 이므로 종료가 0 이어야 한다.** 못
    # 꺼도 레이스 가능성이 돌아올 뿐 VM 이 깨지진 않는다(치명인 agent 기동은 별도 단계다).
    # 실제로 위 순서에서는 `|| true` 없이도 0 이 난다: `mask` 가 `/dev/null` 심볼릭 링크를 만들어
    # 그 unit 이 「masked 로 로드된」 상태가 되므로, 뒤의 `stop` 은 없는 unit 이어도 0 을 낸다
    # (rest-api 2026-10-18 측정: systemd 255, root — bare `stop 없는유닛`=5, 그러나
    # `mask` 뒤 `stop`=0). **`mask` 를 먼저 두는 이유가 이것이기도 하다.** `|| true` 는 그래도
    # 남는 가장자리(systemd 판이 다르거나 `mask` 자체가 실패하는 경우)에서 cloud-init 로그에
    # 「apt 끄기 실패」로 오인되지 않게 상태만 0 으로 못박는다 — 메시지는 `2>/dev/null` 과 별개다.
    steps.append(
        f"test -x {shlex.quote(AGENT_BIN)} || {{ "
        f"if [ -d /run/systemd/system ] && command -v apt-get >/dev/null 2>&1; then "
        f"for u in apt-daily.timer apt-daily-upgrade.timer apt-daily.service "
        f"apt-daily-upgrade.service unattended-upgrades.service; do "
        f"systemctl mask \"$u\" 2>/dev/null; systemctl stop --no-block \"$u\" 2>/dev/null; "
        f"done; fi; }} || true")

    # 원격 저장소 마운트 도구. **암호 다음, 번들 설치보다 앞이다** — agent 가 먼저 뜨고 나중에 복구
    # 명령이 올 때 마운트가 안 되면 원인이 "복구 실패" 로만 보인다. 여기서 깔면 실패가
    # cloud-init 로그에 남는다. **암호보다는 뒤다** — 이 단계가 네트워크를 기다리며 멎을 수
    # 있고, 그때 들어가 볼 수 없으면 진단이 막힌다(암호를 맨 앞에 둔 이유가 그것이다).
    #
    # **실패를 치명으로 다루지 않는다.** 패키지 저장소에 못 나가는 폐쇄망도 있고, 저장소가
    # local 이면 이 도구가 필요 없다 — 없어서 못 쓰는 것과 있어야 하는데 없는 것은 다르다.
    # 대신 메시지를 크게 남겨 cloud-init 로그에서 눈에 띄게 한다. (agent 재시작 실패와 달리
    # 이것은 "그 기능만 못 쓴다" 이지 "agent 가 안 뜬다" 가 아니다.)
    nfs_branches = "".join(
        f"elif command -v {mgr} >/dev/null 2>&1; then {mgr} install -y {' '.join(pkgs)}; "
        for mgr, pkgs in list(NFS_PACKAGES.items())[1:])
    first_mgr, first_pkgs = next(iter(NFS_PACKAGES.items()))
    steps.append(
        f"if command -v {first_mgr} >/dev/null 2>&1; then "
        f"{first_mgr} update -q || true; {first_mgr} install -y {' '.join(first_pkgs)}; "
        f"{nfs_branches}"
        f"else echo 'mig: no known package manager - remote repository mounts will not work'; fi "
        f"|| echo 'mig: WARNING remote repository client install failed - "
        f"nfs/cifs repositories will not mount'")
    if agent:
        # 맨 OS 에 agent 를 설치한다. 현장 이미지에는 agent 가 없다.
        #
        # `test -x` 게이트로 **복원 디스크와 맨 OS 를 같은 스크립트로** 처리한다(멱등).
        # 복원본에는 원본의 agent 가 이미 있으므로 내려받지 않고, 아래 신원 삭제만 걸린다.
        #
        # 해시 대조는 선택이 아니다 — 번들을 http 로 받을 수도 있어 무결성 장치가 이것뿐이다.
        # `curl` 이 없는 이미지가 있어 `wget` 으로 물러선다(둘 다 없으면 여기서 실패한다).
        url = shlex.quote(agent["bundle_url"])
        digest = shlex.quote(f"{agent['bundle_sha256']}  /tmp/mig-agent.tgz")
        report = shlex.quote(report_url)
        steps.append(
            f"test -x {shlex.quote(AGENT_BIN)} || {{ "
            f"curl -fsSL -o /tmp/mig-agent.tgz {url} || wget -qO /tmp/mig-agent.tgz {url}; "
            f"echo {digest} | sha256sum -c -; "
            f"mkdir -p /tmp/mig-agent && tar xzf /tmp/mig-agent.tgz -C /tmp/mig-agent --strip-components=1; "
            f"sh /tmp/mig-agent/install.sh install --from-metadata --report-url {report}; }}"
        )

    # 복원 디스크가 원본에서 들고 온 신원을 지운다(§3.5 1차 방어). 설치 뒤에 온다 —
    # 새로 설치한 경우에는 지울 것이 없고, 복원본에는 반드시 지워야 할 것이 있다.
    steps.append(f"rm -rf {removals}")

    # 재시작. **`|| true` 를 쓰지 않는다** — 실패를 삼키면 VM 은 정상 생성으로 보고되고
    # agent 만 안 뜨는, 가장 찾기 어려운 형태가 된다.
    #
    # **`--no-block` 은 필수다(2026-09-29 실측).** `mig-agent.service` 는
    # `After=network-online.target cloud-final.service` 인데 이 줄은 cloud-init 의 runcmd,
    # 즉 **cloud-final 안에서** 돈다. 그래서 동기로 부르면 교착이다:
    #
    #   systemctl restart  -> systemd 가 job 을 cloud-final 뒤로 큐잉
    #   systemctl          -> 그 job 을 기다린다
    #   cloud-final        -> 이 runcmd 를 기다린다
    #
    # 실사용 VM 에서 `systemctl list-jobs` 가 `cloud-final running` / `mig-agent waiting` 으로,
    # `journalctl -u mig-agent` 가 `-- No entries --` 로 잡혔다. 증상이 "enabled 인데 inactive,
    # 로그가 아예 없음" 이라 설치 실패처럼 보이지만 설치는 다 끝난 뒤였다.
    #
    # `--no-block` 이 `|| true` 와 다른 점: **큐잉 자체가 실패하면 여전히 0 이 아닌 값을 낸다.**
    # 삼켜지는 것은 "기동 후 즉시 죽었다" 하나뿐인데, 이 unit 은 `Restart=always` 라 동기
    # 기동으로도 그것을 잡지 못한다. 큐잉된 job 은 cloud-final 이 끝나는 순간 실행되므로
    # 순서 보장(토큰·conf 가 자리에 있는 시점)도 그대로다.
    #
    # SysV 쪽은 systemd 를 거치지 않으니 동기 그대로 둔다.
    #
    # CentOS 6 에는 systemd 가 없다(upstart/SysV). `install.sh` 는 자기가 init 을 감지해
    # 등록하지만, **복원 디스크 경로에서는 install.sh 가 돌지 않으므로** 여기서 갈라야 한다.
    # systemd 판정은 **`/run/systemd/system` 디렉토리**로 한다. `command -v systemctl` 은
    # 바이너리 존재만 보므로, systemctl 이 깔려 있지만 systemd 가 PID 1 이 아닌 환경
    # (컨테이너·chroot·복구 부팅)에서 D-Bus 연결 실패로 죽는다(2026-09-28 실측).
    # `install.sh` 도 같은 판정을 쓴다 — 갈리면 "설치는 됐는데 기동이 안 된" 상태가 된다.
    steps.append(
        f"if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then "
        f"systemctl restart --no-block {AGENT_SERVICE}; "
        # SysV 는 init 스크립트를 직접 부른다. `service` 는 래퍼일 뿐이고 최소 설치 이미지에는
        # 없다(centos:6·7 컨테이너 실측). 스크립트도 없으면 설치가 잘못된 것이라 실패가 맞다.
        f"else /etc/init.d/mig-agent restart; fi"
    )

    runcmd = "".join(f"  - ['sh', '-c', {json.dumps(step)}]\n" for step in steps)
    return (
        "#cloud-config\n"
        # 암호 로그인을 켠다. 클라우드 이미지는 PasswordAuthentication no 로 오고, cloud-init 이
        # 배포판별 sshd 설정 자리를 알고 고쳐 준 뒤 재시작까지 한다 — 손으로 sshd_config 를
        # 건드리면 배포판마다 파일이 갈려 조용히 안 먹는다.
        "ssh_pwauth: true\n"
        # root 로도 들어갈 수 있어야 한다. 이미지의 기본 사용자 이름이 배포판마다 다르고
        # (ubuntu·rocky·cloud-user…) 우리는 어느 이미지로 뜰지 모르는데, root 는 항상 있다.
        # cloud-init 기본값이 disable_root: true 라 이것을 끄지 않으면 root 암호를 걸어도
        # SSH 는 막힌다.
        "disable_root: false\n"
        "write_files:\n"
        f"  - path: {ENROLL_TOKEN_PATH}\n"
        "    owner: 'root:root'\n"
        "    permissions: '0600'\n"
        "    encoding: b64\n"
        f"    content: {b64(enroll_token)}\n"
        f"  - path: {PROVISION_JSON_PATH}\n"
        "    owner: 'root:root'\n"
        "    permissions: '0600'\n"
        "    encoding: b64\n"
        f"    content: {b64(json.dumps(provision, ensure_ascii=False, sort_keys=True))}\n"
        "runcmd:\n"
        f"{runcmd}"
    )


def mig_metadata(enroll_token: str, server_url: str, request: str, seq: str,
                 report_url: str = "") -> dict[str, str]:
    """The second path (§3.5): a guest without cloud-init reads these from the metadata service.

    ``mig_report`` matters most on this path. A guest without cloud-init never runs the
    ``--report-url`` argument, so the metadata document is the **only** way it can learn where
    rest-api is; ``install.sh`` reads exactly these two keys (``mig_server`` -> ``command_url``,
    ``mig_report`` -> ``report_url``).
    """
    doc = {"mig_token": enroll_token, "mig_server": server_url,
           "mig_request": str(request), "mig_seq": str(seq)}
    if report_url:
        doc["mig_report"] = report_url
    return doc


# ---------------------------------------------------------------------------
# argument parsing - argv is the VM specification
# ---------------------------------------------------------------------------


def _check(value: str, pattern: re.Pattern, what: str) -> str:
    if not isinstance(value, str) or not pattern.match(value):
        raise ProvError("usage", f"{what} {value!r} is not allowed here")
    return value


def _metadata_pairs(items: list[str], *, allow_mig: bool = False) -> dict[str, str]:
    out: dict[str, str] = {}
    for item in items:
        key, sep, value = item.partition("=")
        if not sep:
            raise ProvError("usage", f"--metadata needs KEY=VALUE, got {item!r}")
        _check(key, _META_KEY_RE, "metadata key")
        if not allow_mig and key.lower().startswith("mig_"):
            raise ProvError("usage", f"metadata key {key!r} is reserved (the mig_* keys are set by "
                                     f"this container)")
        if len(value) > 255 or not value.isprintable():
            raise ProvError("usage", f"metadata value of {key!r} must be printable and <= 255 chars")
        out[key] = value
    return out


def _parser(op: str) -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog=f"tofu-prov {op}", add_help=False)
    p.add_argument("--target")
    if op == "create":
        p.add_argument("--name")
        p.add_argument("--image")
        p.add_argument("--flavor")
        p.add_argument("--network", action="append", default=[])
        p.add_argument("--security-group", action="append", default=[])
        p.add_argument("--tag", action="append", default=[])
        p.add_argument("--metadata", action="append", default=[])
        p.add_argument("--key-pair")
        p.add_argument("--availability-zone")
        p.add_argument("--boot-volume-gb", type=int, default=0)
        p.add_argument("--boot-volume-precreate", action="store_true")
        p.add_argument("--boot-volume-type")
        # SIZE[:TYPE], repeatable. Order is the attach order, so the recovery disk goes last.
        p.add_argument("--data-volume", action="append", default=[])
        p.add_argument("--floating-ip-pool")
        p.add_argument("--agent-bundle-url")
        p.add_argument("--agent-bundle-sha256")
        p.add_argument("--config-drive", action="store_true")
        p.add_argument("--organization")
        p.add_argument("--local-out")
    elif op == "update":
        p.add_argument("--name")
        p.add_argument("--flavor")
        p.add_argument("--metadata", action="append", default=[])
        p.add_argument("--unset-metadata", action="append", default=[])
        p.add_argument("--security-group", action="append", default=[])
        p.add_argument("--tag", action="append", default=[])
    # destroy takes --target and nothing else: there is no force-unlock. A lock dies with the
    # container holding it (decision 72), so an escape hatch here would only be a way to
    # corrupt a state file that another run is legitimately using.
    return p


#: decision 70 - an update may only change what the provider changes in place
UPDATE_REFUSED = ("--image", "--network", "--key-pair", "--boot-volume-gb", "--availability-zone",
                  "--config-drive", "--power-state", "--user-data", "--server-url",
                  # a volume or a floating IP is created and destroyed, never changed in place
                  "--boot-volume-precreate", "--boot-volume-type", "--floating-ip-pool",
                  "--data-volume",
                  # agent 설치는 첫 부팅에만 일어난다. 돌고 있는 VM 에 다시 심을 수 없다
                  "--agent-bundle-url", "--agent-bundle-sha256")


def _spec_str(spec: dict, key: str) -> str:
    value = spec.get(key, "")
    if value is None:
        return ""
    if not isinstance(value, str):
        raise ProvError("usage", f"{SPEC_FILE}: {key} must be a string, got {type(value).__name__}")
    return value


def _spec_list(spec: dict, key: str) -> list[str]:
    value = spec.get(key) or []
    if not isinstance(value, list) or any(not isinstance(v, str) for v in value):
        raise ProvError("usage", f"{SPEC_FILE}: {key} must be a list of strings")
    return value


def _spec_list_of_objects(spec: dict, key: str) -> list[dict]:
    value = spec.get(key) or []
    if not isinstance(value, list) or any(not isinstance(v, dict) for v in value):
        raise ProvError("usage", f"{SPEC_FILE}: {key} must be a list of objects")
    return value


def _data_volumes(items: list[str]) -> list[dict]:
    """``--data-volume SIZE[:TYPE]`` into what the template's ``data_volumes`` expects.

    Order is kept: it is the attach order, and the migration flow puts the recovery disk last so
    the source disks keep the device order they had. Nothing here guesses a size -- a volume that
    is smaller than the source disk it stands in for restores a truncated filesystem, and that
    looks like success until someone reads the data.
    """
    volumes: list[dict] = []
    if len(items) > MAX_DATA_VOLUMES:
        raise ProvError("usage", f"--data-volume is limited to {MAX_DATA_VOLUMES} per VM, "
                                 f"got {len(items)}")
    for raw in items:
        size_text, _, vtype = raw.partition(":")
        if not size_text.isdigit():
            raise ProvError("usage", f"--data-volume takes SIZE[:TYPE] with a whole number of GB, "
                                     f"got {raw!r}")
        size = int(size_text)
        # 0 is not "no volume" here -- the caller asked for a disk, so 0 is a bug upstream.
        if not 1 <= size <= 65536:
            raise ProvError("usage", f"--data-volume size must be 1..65536 GB, got {size}")
        if vtype:
            _check(vtype, _REF_RE, "--data-volume type")
        volumes.append({"size_gb": size, "volume_type": vtype})
    return volumes


def _perm_hint(path: str) -> str:
    """What a reader needs to fix an EACCES here: the file's mode/owner next to our own ids."""
    try:
        st = os.stat(path)
    except OSError:
        return ""
    return (f" (file is mode {oct(st.st_mode & 0o777)} owner {st.st_uid}:{st.st_gid}; "
            f"this container runs as {os.getuid()}:{os.getgid()} -- the writer has to give the "
            f"file the group read bit, e.g. 0640, and chmod it because open() honours umask. "
            f"The directory mode is not the problem: it is 2770 and lets us in, but a directory "
            f"mode never says who may read a file inside it)")


def load_spec(path: str, op: str, cloud_type: str) -> dict:
    """Read and check ``/state/spec.json``. Everything wrong about it is a 2, before anything runs."""
    try:
        with open(path) as fh:
            spec = json.load(fh)
    except json.JSONDecodeError as exc:
        raise ProvError("usage", f"{SPEC_FILE} is not valid JSON: {exc}") from None
    except OSError as exc:
        # Say **why** it cannot be read, not just that it cannot. This failed once for real
        # (2026-09-29) and the mode/owner had to be dug out by hand afterwards; the numbers are
        # right here and they name the fix. EACCES on a shared state directory is almost always
        # the file's group bit, because the directory is 2770 and looks fine.
        raise ProvError("usage", f"{SPEC_FILE} cannot be read: {exc.strerror}"
                                 f"{_perm_hint(path) if exc.errno == errno.EACCES else ''}") from None
    if not isinstance(spec, dict):
        raise ProvError("usage", f"{SPEC_FILE} must contain a JSON object")

    if spec.get("schema") != SPEC_SCHEMA:
        raise ProvError("usage", f"{SPEC_FILE}: schema must be {SPEC_SCHEMA!r}, "
                                 f"got {spec.get('schema')!r}")
    # the two fields that also arrive as environment: they must agree, or rest-api built the
    # directory for one request and started the container for another
    if spec.get("op") != op:
        raise ProvError("usage", f"{SPEC_FILE}: op is {spec.get('op')!r} but MIG_OP={op!r}")
    if spec.get("target") != cloud_type:
        raise ProvError("usage", f"{SPEC_FILE}: target is {spec.get('target')!r} but "
                                 f"MIG_CLOUD_TYPE={cloud_type!r}")

    allowed = SPEC_KEYS_COMMON | SPEC_KEYS[op]
    unknown = sorted(set(spec) - allowed)
    if unknown:
        raise ProvError("usage", f"{SPEC_FILE}: unknown keys {unknown} for op {op!r}; "
                                 f"allowed are {sorted(allowed)}")

    timeouts = spec.get("timeouts") or {}
    if not isinstance(timeouts, dict):
        raise ProvError("usage", f"{SPEC_FILE}: timeouts must be an object")
    for field, value in timeouts.items():
        if field not in TIMEOUT_FIELDS:
            raise ProvError("usage", f"{SPEC_FILE}: timeouts.{field} is not one of {TIMEOUT_FIELDS}")
        if not isinstance(value, str) or not _TIMEOUT_RE.match(value):
            raise ProvError("usage", f"{SPEC_FILE}: timeouts.{field} must look like '45m'")
        if not 10 <= int(value[:-1]) <= 180:
            raise ProvError("usage", f"{SPEC_FILE}: timeouts.{field} must be 10m..180m")
    return spec


def spec_to_argv(spec: dict, op: str) -> list[str]:
    """Turn a spec into the arguments the run already knows how to check.

    Nothing is validated here beyond the shape of the JSON: the values go through exactly the
    same ``parse_args`` / ``do_create`` checks a command line goes through, so a spec can never
    reach further than an operator with a shell could.
    """
    argv: list[str] = []

    def one(flag: str, value: str) -> None:
        if value:
            argv.extend([flag, value])

    one("--name", _spec_str(spec, "name"))

    if op == "create":
        image_id, image_name = _spec_str(spec, "image_id"), _spec_str(spec, "image_name")
        if image_id and image_name:
            raise ProvError("usage", f"{SPEC_FILE}: set image_id or image_name, not both")
        one("--image", image_id or image_name)

    flavor_id, flavor_name = _spec_str(spec, "flavor_id"), _spec_str(spec, "flavor_name")
    if flavor_id and flavor_name:
        raise ProvError("usage", f"{SPEC_FILE}: set flavor_id or flavor_name, not both")
    one("--flavor", flavor_id or flavor_name)

    if op == "create":
        for value in _spec_list(spec, "networks"):
            argv.extend(["--network", value])
        one("--key-pair", _spec_str(spec, "key_pair"))
        one("--availability-zone", _spec_str(spec, "availability_zone"))
        one("--organization", _spec_str(spec, "organization"))
        boot = spec.get("boot_volume_gb", 0)
        if boot:
            if not isinstance(boot, int) or isinstance(boot, bool):
                raise ProvError("usage", f"{SPEC_FILE}: boot_volume_gb must be a whole number")
            argv.extend(["--boot-volume-gb", str(boot)])
        one("--boot-volume-type", _spec_str(spec, "boot_volume_type"))
        for item in _spec_list_of_objects(spec, "data_volumes"):
            unknown = sorted(set(item) - {"size_gb", "volume_type"})
            if unknown:
                raise ProvError("usage", f"{SPEC_FILE}: data_volumes 원소의 모르는 키 {unknown}")
            size = item.get("size_gb")
            if not isinstance(size, int) or isinstance(size, bool):
                raise ProvError("usage", f"{SPEC_FILE}: data_volumes[].size_gb 는 정수여야 한다")
            vtype = _spec_str(item, "volume_type")
            argv.extend(["--data-volume", f"{size}:{vtype}" if vtype else str(size)])
        one("--floating-ip-pool", _spec_str(spec, "floating_ip_pool"))
        agent = spec.get("agent")
        if agent is not None:
            if not isinstance(agent, dict):
                raise ProvError("usage", f"{SPEC_FILE}: agent 는 객체여야 한다")
            unknown = sorted(set(agent) - {"bundle_url", "bundle_sha256"})
            if unknown:
                raise ProvError("usage", f"{SPEC_FILE}: agent 의 모르는 키 {unknown}")
            one("--agent-bundle-url", _spec_str(agent, "bundle_url"))
            one("--agent-bundle-sha256", _spec_str(agent, "bundle_sha256"))
        precreate = spec.get("boot_volume_precreate", False)
        if not isinstance(precreate, bool):
            raise ProvError("usage", f"{SPEC_FILE}: boot_volume_precreate must be true or false")
        if precreate:
            argv.append("--boot-volume-precreate")
        drive = spec.get("config_drive", False)
        if not isinstance(drive, bool):
            raise ProvError("usage", f"{SPEC_FILE}: config_drive must be true or false")
        if drive:
            argv.append("--config-drive")

    for value in _spec_list(spec, "security_groups"):
        argv.extend(["--security-group", value])
    for value in _spec_list(spec, "tags"):
        argv.extend(["--tag", value])

    metadata = spec.get("metadata") or {}
    if not isinstance(metadata, dict):
        raise ProvError("usage", f"{SPEC_FILE}: metadata must be an object")
    for key, value in metadata.items():
        if not isinstance(key, str) or not isinstance(value, str):
            raise ProvError("usage", f"{SPEC_FILE}: metadata keys and values must be strings")
        argv.extend(["--metadata", f"{key}={value}"])

    if op == "update":
        for value in _spec_list(spec, "unset_metadata"):
            argv.extend(["--unset-metadata", value])
    return argv


def parse_args(op: str, argv: list[str]) -> argparse.Namespace:
    if op == "update":
        for name in UPDATE_REFUSED:
            if any(a == name or a.startswith(name + "=") for a in argv):
                raise ProvError("usage", f"{name} is not an in-place change; destroy and provision again "
                                         f"instead of changing it on a running VM (decision 70)")
    parser = _parser(op)
    try:
        args, unknown = parser.parse_known_args(argv)
    except SystemExit:
        raise ProvError("usage", f"could not parse the arguments of MIG_OP={op}") from None
    if unknown:
        raise ProvError("usage", f"unknown arguments {unknown}")
    return args


# ---------------------------------------------------------------------------
# context
# ---------------------------------------------------------------------------


class Context:
    """Everything the run needs, checked. Building one touches nothing outside ``/state``."""

    def __init__(self, env: dict[str, str], argv: list[str]):
        missing = [name for name in REQUIRED_ENV if not env.get(name)]
        if missing:
            raise ProvError("usage", f"rest-api did not set {missing} on the container")
        self.env = env
        self.request = _check(env["MIG_REQUEST"], _REQUEST_RE, "MIG_REQUEST")
        self.seq = _check(env["MIG_SEQ"], _SEQ_RE, "MIG_SEQ")
        self.op = env["MIG_OP"]
        if self.op not in OPS:
            raise ProvError("usage", f"MIG_OP must be one of {list(OPS)}, got {self.op!r}")
        self.container = container_name(self.request, self.seq)

        self.state_dir = env.get("MIG_STATE_DIR") or DEFAULT_STATE_DIR
        self.preflight = preflight.Settings.from_env(env)
        self.tofu_bin = self.preflight.tofu_bin
        self.template_root = self.preflight.template_dir

        # /state/spec.json, when rest-api wrote one, is where the VM specification comes from.
        # It is translated into arguments rather than read straight into values, so it passes
        # through every check a command line passes through (and through UPDATE_REFUSED).
        self.spec_path = os.path.join(self.state_dir, SPEC_FILE)
        self.spec: dict | None = None
        self.timeouts: dict[str, str] = {}
        if self.op in SPEC_KEYS and os.path.isfile(self.spec_path):
            self.spec = load_spec(self.spec_path, self.op, env["MIG_CLOUD_TYPE"])
            self.timeouts = dict(self.spec.get("timeouts") or {})
            # two sources for one specification is a silent way to build the wrong VM
            conflicting = sorted({a.split("=", 1)[0] for a in argv
                                  if a.startswith("--")} - SPEC_ARGV_ALLOWED)
            if conflicting:
                raise ProvError("usage", f"{self.spec_path} already carries the specification; "
                                         f"{conflicting} cannot be given as well (allowed alongside "
                                         f"a spec: {sorted(SPEC_ARGV_ALLOWED)})")
            argv = spec_to_argv(self.spec, self.op) + list(argv)

        self.args = parse_args(self.op, argv)
        self.target = self.args.target or env["MIG_CLOUD_TYPE"]
        _check(self.target, _NAME_RE, "MIG_CLOUD_TYPE / --target")
        if self.args.target and self.args.target != env["MIG_CLOUD_TYPE"]:
            raise ProvError("usage", f"--target {self.args.target!r} contradicts "
                                     f"MIG_CLOUD_TYPE={env['MIG_CLOUD_TYPE']!r}")
        self.template_dir = os.path.join(self.template_root, self.target)
        self.template = self._template()

        self.token = env.get("MIG_TOKEN") or ""
        # **Two URLs, not one.** The agent in the VM talks to two different services on two
        # different ports: it long-polls the MQ server for commands (``command_url``) and it
        # reports registration/progress/completion to rest-api (``report_url``). ``install.sh``
        # has taken them as two values from the start (``--server`` vs ``--report-url``, and
        # ``mig_server`` vs ``mig_report`` in the metadata), but this program used to plant
        # ``MIG_SERVER`` in both -- so whichever port it carried, the other side was wrong
        # (2026-09-29, found by the client session).
        #
        # The failure was asymmetric and that is what made it dangerous: with the rest-api port
        # the VM registers fine -- so provisioning reports success -- and only later does a
        # command never arrive, which looks like "the VM does not pick up its commands".
        self.server_url = (env.get("MIG_SERVER") or "").rstrip("/")
        self.report_url = (env.get("MIG_REPORT") or "").rstrip("/")
        if self.op == "create":
            if not _TOKEN_RE.match(self.token):
                raise ProvError("usage", "MIG_TOKEN must be the enrolment token to plant in the new VM "
                                         "(8..512 printable, non-space characters)")
            if not _URL_RE.match(self.server_url):
                raise ProvError("usage", "MIG_SERVER must be the http(s) URL of the **MQ server** the "
                                         "agent long-polls for commands (command_url)")
            # No fallback to MIG_SERVER. Falling back is exactly the bug this replaced: it
            # plants a wrong port silently, and the VM looks healthy until a command is due.
            if not _URL_RE.match(self.report_url):
                raise ProvError("usage", "MIG_REPORT must be the http(s) URL of **rest-api**, where the "
                                         "agent registers and reports (report_url). It is a different "
                                         "service and port from MIG_SERVER -- do not set them equal")
        MASK.add(self.token, *cloud.secrets(env))

        try:
            self.provider_env = cloud.provider_env(self.target, env)
        except cloud.CredentialError as exc:
            raise ProvError("credential_missing", str(exc)) from None

        self._check_state_dir()

    # -- state directory -------------------------------------------------

    def _check_state_dir(self) -> None:
        if not os.path.isdir(self.state_dir):
            raise ProvError("state_dir_missing", f"{self.state_dir} is not a directory; rest-api must "
                                                 f"mount this VM's state directory there (rw, 0700)")
        if not os.access(self.state_dir, os.W_OK | os.X_OK):
            raise ProvError("state_dir_missing", f"{self.state_dir} is not writable by uid {os.getuid()}; "
                                                 f"check the owner of the mounted directory")

    @property
    def state_path(self) -> str:
        return os.path.join(self.state_dir, STATE_FILE)

    @property
    def result_path(self) -> str:
        return os.path.join(self.state_dir, RESULT_FILE)

    @property
    def resources_path(self) -> str:
        return os.path.join(self.state_dir, RESOURCES_FILE)

    def lock(self):
        """Exclusive, non-blocking: a second container on the same ``/state`` exits 4."""
        path = os.path.join(self.state_dir, LOCK_NAME)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            os.close(fd)
            if exc.errno in (errno.EACCES, errno.EAGAIN):
                raise ProvError("state_locked", f"another container is working on {self.state_dir}",
                                EXIT_LOCKED) from None
            raise ProvError("state_locked", f"cannot lock {path}: {type(exc).__name__}",
                            EXIT_LOCKED) from None
        os.write(fd, f"{self.container} {now()}\n".encode())
        return fd

    # -- template --------------------------------------------------------

    def _template(self) -> dict:
        path = os.path.join(self.template_dir, TEMPLATE_FILE)
        try:
            with open(path) as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            raise ProvError("template_missing", f"no usable OpenTofu template for target {self.target!r} "
                                                f"({path})") from None
        if not isinstance(data, dict) or data.get("schema") != TEMPLATE_SCHEMA:
            raise ProvError("template_missing", f"{path}: schema must be {TEMPLATE_SCHEMA}")
        for key in ("resource_type", "address"):
            if not isinstance(data.get(key), str) or not data[key]:
                raise ProvError("template_missing", f"{path}: {key} is missing")
        return data

    def run_preflight(self) -> None:
        """Decision 69, at the start of every run: lock vs. mirror, then ``tofu init -backend=false``."""
        if not self.preflight.enabled:
            return
        try:
            preflight.run(self.preflight, targets=[self.target])
        except preflight.PreflightError as exc:
            raise ProvError("preflight_failed", str(exc)) from None

    # -- tofu ------------------------------------------------------------

    def tofu(self) -> Tofu:
        return Tofu(self.tofu_bin, self.state_dir, self.provider_env)

    def prepare(self, values: dict) -> Tofu:
        """Copy the template into ``/state/tf``, write the tfvars and ``tofu init``."""
        tofu = self.tofu()
        copy_template(self.template_dir, tofu.tf_dir)
        # prepare() 는 모든 op 가 지나는 자리다 — 여기서 넣으면 create·update·destroy 가
        # 전부 덮인다. destroy·update 는 그 뒤 tfvars 를 다시 쓰므로 거기서도 병합한다.
        write_tfvars(tofu.tf_dir, {**values, **tls_tfvars(self)})
        tofu.init()
        return tofu

    # -- resources.json --------------------------------------------------

    def write_resources(self, rows: list[dict]) -> None:
        write_json(self.resources_path, {"schema": SCHEMA, "request": self.request, "seq": self.seq,
                                         "target": self.target, "updated_at": now(), "resources": rows})

    def read_resources(self) -> list[dict]:
        try:
            with open(self.resources_path) as fh:
                body = json.load(fh)
        except (OSError, ValueError):
            return []
        rows = body.get("resources")
        return [r for r in rows if isinstance(r, dict)] if isinstance(rows, list) else []


# ---------------------------------------------------------------------------
# create
# ---------------------------------------------------------------------------


#: what each dependent output is called in /state/resources.json. rest-api deletes a leaked
#: resource by (resource_type, resource_id), so the type has to be the real provider type even
#: though the template's own contract only names the VM.
DEPENDENT_OUTPUTS = (
    # output name, resource type per target, address
    ("boot_volume_id", {"openstack": "openstack_blockstorage_volume_v3", "local": "terraform_data"},
     "openstack_blockstorage_volume_v3.boot[0]"),
    ("floating_ip_id", {"openstack": "openstack_networking_floatingip_v2", "local": "terraform_data"},
     "openstack_networking_floatingip_v2.vm[0]"),
)


#: Dependent outputs that are a *list*: one resource per element, addressed by index. Kept apart
#: from DEPENDENT_OUTPUTS because a single missing id there means "the feature is off", while here
#: an empty list means the same thing and every element has to become its own row.
DEPENDENT_LIST_OUTPUTS = (
    ("data_volume_ids", {"openstack": "openstack_blockstorage_volume_v3", "local": "terraform_data"},
     "openstack_blockstorage_volume_v3.data[{index}]"),
)


def dependent_rows(ctx: "Context", outputs: dict) -> list[dict]:
    """Rows for the resources the template creates *besides* the VM.

    Without these, a boot volume or a floating IP that outlives a failed run is invisible to
    rest-api: the VM row is gone, nothing names the leftover, and it is paid for forever.
    An output that is empty means the feature was off, so there is nothing to record.
    """
    rows = []
    for name, types, address in DEPENDENT_OUTPUTS:
        resource_id = str(outputs.get(name) or "")
        if not resource_id:
            continue
        attributes = {}
        if name == "floating_ip_id":
            attributes["address"] = str(outputs.get("floating_ip") or "")
        rows.append({"provider": ctx.target,
                     "resource_type": types.get(ctx.target, types["openstack"]),
                     "address": address, "resource_id": resource_id,
                     "status": "active", "attributes": attributes})
    for name, types, address in DEPENDENT_LIST_OUTPUTS:
        values = outputs.get(name) or []
        if not isinstance(values, list):
            continue
        for index, value in enumerate(values):
            resource_id = str(value or "")
            if not resource_id:
                continue
            rows.append({"provider": ctx.target,
                         "resource_type": types.get(ctx.target, types["openstack"]),
                         "address": address.format(index=index), "resource_id": resource_id,
                         "status": "active", "attributes": {"index": index}})
    return rows


def do_create(ctx: Context) -> dict:
    args = ctx.args
    name = args.name or f"mig-{ctx.request}-{ctx.seq}"
    _check(name, _NAME_RE, "--name")
    if not args.image:
        raise ProvError("usage", "--image is required (an image UUID or an image name)")
    if not args.flavor:
        raise ProvError("usage", "--flavor is required")
    if not args.network:
        raise ProvError("usage", "--network is required at least once")
    flavor_is_uuid = bool(_UUID_RE.match(args.flavor))
    if not flavor_is_uuid:
        _check(args.flavor, _REF_RE, "--flavor")
    for value in args.network + args.security_group:
        _check(value, _REF_RE, "network/security group")
    for value in args.tag:
        _check(value, _TAG_RE, "--tag")
    if args.key_pair:
        _check(args.key_pair, _REF_RE, "--key-pair")
    if args.availability_zone:
        _check(args.availability_zone, _REF_RE, "--availability-zone")
    if not 0 <= args.boot_volume_gb <= 65536:
        raise ProvError("usage", "--boot-volume-gb must be 0..65536 (0 = boot from the image)")
    if args.boot_volume_type:
        _check(args.boot_volume_type, _REF_RE, "--boot-volume-type")
    if args.floating_ip_pool:
        _check(args.floating_ip_pool, _REF_RE, "--floating-ip-pool")
    data_volumes = _data_volumes(args.data_volume)
    # agent 번들: 둘 다 있거나 둘 다 없어야 한다. URL 만 주고 해시를 빠뜨리면 무결성 검사 없이
    # 내려받게 되는데, 그것은 "설치했다" 보다 나쁘다 — 무엇을 설치했는지 모른다.
    agent_spec = None
    if args.agent_bundle_url or args.agent_bundle_sha256:
        if not (args.agent_bundle_url and args.agent_bundle_sha256):
            raise ProvError("usage", "--agent-bundle-url 과 --agent-bundle-sha256 은 함께 준다 "
                                     "(해시 없이 받으면 무엇을 설치했는지 알 수 없다)")
        if not _URL_RE.match(args.agent_bundle_url):
            raise ProvError("usage", "--agent-bundle-url 은 http(s) URL 이어야 한다")
        if not _SHA256_RE.match(args.agent_bundle_sha256):
            raise ProvError("usage", "--agent-bundle-sha256 은 소문자 hex 64자여야 한다")
        agent_spec = {"bundle_url": args.agent_bundle_url,
                      "bundle_sha256": args.agent_bundle_sha256}

    if args.boot_volume_precreate and args.boot_volume_gb <= 0:
        raise ProvError("usage", "--boot-volume-precreate needs --boot-volume-gb: there is no boot "
                                 "volume to build in Cinder otherwise")
    image_is_uuid = bool(_UUID_RE.match(args.image))
    if not image_is_uuid:
        _check(args.image, _REF_RE, "--image")
        if args.boot_volume_gb > 0:
            raise ProvError("usage", "--boot-volume-gb needs --image to be an image UUID: the boot "
                                     "volume references the image by id")
    metadata = _metadata_pairs(args.metadata)
    organization = args.organization
    if organization:
        _check(organization, _ORG_RE, "--organization")
    if ctx.tofu().has_state():
        raise ProvError("already_provisioned", f"{ctx.state_path} already holds resources; a create "
                                               f"needs an empty state directory")

    provision = {"schema": SCHEMA, "server_url": ctx.server_url, "report_url": ctx.report_url,
                 "request": ctx.request,
                 "seq": ctx.seq, "name": name, "organization": organization,
                 "enroll_token_file": ENROLL_TOKEN_PATH}
    # report_url 은 MIG_SERVER 다 — agent 가 등록·보고를 보내는 곳이고, 설치 직후의
    # 등록이 곧 "프로비저닝 완료" 신호다(별도 완료 콜을 만들지 않는다).
    user_data = render_user_data(ctx.token, provision, agent=agent_spec, report_url=ctx.report_url)
    meta = mig_metadata(ctx.token, ctx.server_url, ctx.request, ctx.seq, report_url=ctx.report_url)

    values = {
        "name": name,
        "image_id": args.image if image_is_uuid else "",
        "image_name": "" if image_is_uuid else args.image,
        "flavor_id": args.flavor if flavor_is_uuid else "",
        "flavor_name": "" if flavor_is_uuid else args.flavor,
        "networks": list(args.network),
        "security_groups": list(args.security_group),
        "key_pair": args.key_pair or "",
        "availability_zone": args.availability_zone or "",
        "boot_volume_gb": args.boot_volume_gb,
        "boot_volume_precreate": bool(args.boot_volume_precreate),
        "boot_volume_type": args.boot_volume_type or "",
        "data_volumes": data_volumes,
        "floating_ip_pool": args.floating_ip_pool or "",
        "config_drive": bool(args.config_drive),
        "metadata": metadata,
        "tags": list(args.tag),
        "enroll_token": ctx.token,
        "user_data": user_data,
        "mig_server": ctx.server_url,
        # **인스턴스 메타데이터로 나가는 값이다.** meta(mig_metadata)는 --local-out 시험용
        # 파일에만 쓰이고, 실제 VM 의 메타데이터는 템플릿이 이 변수들로 만든다. 2026-09-29
        # 첫 실기동에서 mig_report 가 여기 없어 메타데이터에 그 키가 빠졌다 — cloud-init 이
        # 없는 게스트는 그 키만 보고 report_url 을 정하므로 그 경로가 끊긴다.
        "mig_report": ctx.report_url,
        "mig_request": ctx.request,
        "mig_seq": ctx.seq,
        **{f"{field}_timeout": ctx.timeouts[field]
           for field in TIMEOUT_FIELDS if field in ctx.timeouts},
    }
    if args.local_out:
        # the "local" smoke target creates nothing, so the payload is written out for inspection
        os.makedirs(args.local_out, exist_ok=True)
        with open(os.path.join(args.local_out, "user_data.yaml"), "w") as fh:
            fh.write(user_data)
        with open(os.path.join(args.local_out, "metadata.json"), "w") as fh:
            json.dump(meta, fh, sort_keys=True)

    tofu = ctx.prepare(values)

    # decision 71, without the server: the marker is written *before* apply, so a container
    # that dies half way through still tells rest-api that this /state may hold a VM and has
    # to be destroyed. The state file alone would say the same thing, but only after apply
    # got far enough to write it.
    ctx.write_resources([{"provider": ctx.target, "resource_type": STATE_RESOURCE_TYPE,
                          "address": "", "resource_id": ctx.state_path, "status": "pending",
                          "attributes": {"template": ctx.template.get("target", ctx.target),
                                         "name": name, "container": ctx.container}}])

    tofu.run("apply", "apply", "-auto-approve", "-input=false", "-no-color", LOCK_TIMEOUT)

    outputs = tofu.outputs()
    vm_id = str(outputs.get("vm_id") or "")
    if not vm_id:
        raise ProvError("tofu_output_failed", "the template produced no vm_id", EXIT_TOFU)

    attributes = {"name": outputs.get("vm_name") or name,
                  "access_ip_v4": outputs.get("access_ip_v4") or "",
                  "fixed_ips": outputs.get("fixed_ips") or []}
    ctx.write_resources([
        {"provider": ctx.target, "resource_type": STATE_RESOURCE_TYPE, "address": "",
         "resource_id": ctx.state_path, "status": "active",
         "attributes": {"template": ctx.template.get("target", ctx.target), "name": name,
                        "container": ctx.container}},
        {"provider": ctx.target, "resource_type": ctx.template["resource_type"],
         "address": ctx.template["address"], "resource_id": vm_id, "status": "active",
         "attributes": attributes},
        *dependent_rows(ctx, outputs),
    ])

    return {
        "op": "create",
        "target": ctx.target,
        "state": ctx.state_path,
        "vm": {"id": vm_id, **attributes,
               "floating_ip": str(outputs.get("floating_ip") or "")},
        "organization": organization,
        "spec": outputs.get("mig_spec") or {},
        "template": outputs.get("mig_template"),
    }


# ---------------------------------------------------------------------------
# destroy
# ---------------------------------------------------------------------------


def do_destroy(ctx: Context) -> dict:
    tofu = ctx.tofu()
    if not tofu.has_state():
        # nothing was ever created in this /state: there is nothing to undo. Saying so is a
        # success, so a compensation that runs twice is not an error (idempotent).
        ctx.write_resources([dict(row, status="destroyed") for row in ctx.read_resources()])
        return {"op": "destroy", "target": ctx.target, "state": ctx.state_path,
                "destroyed": [], "note": "no resources in this state directory"}

    tofu = ctx.prepare(placeholder_values(ctx))
    spec = tofu.outputs().get("mig_spec")
    if isinstance(spec, dict) and spec:
        # destroy with what the VM was actually created with (decision 76), not with
        # placeholders: the provider validates variables even on a destroy refresh
        write_tfvars(tofu.tf_dir, {**spec, "enroll_token": "", "user_data": "",
                                   **tls_tfvars(ctx)})
    proc = tofu.run("destroy", "destroy", "-auto-approve", "-input=false", "-no-color", LOCK_TIMEOUT,
                    check=False)
    before = ctx.read_resources()
    if proc.returncode != 0:
        ctx.write_resources([dict(row, status="destroy_failed") for row in before])
        raise tofu.failure("destroy", proc)

    destroyed = [{"resource_type": row.get("resource_type"), "resource_id": row.get("resource_id")}
                 for row in before if row.get("resource_type") != STATE_RESOURCE_TYPE]
    ctx.write_resources([dict(row, status="destroyed") for row in before])
    # decision 29 / §9: the state file outlives the request, for traceability. rest-api
    # decides when the directory is removed (TOFU_PROV.md "retention").
    return {"op": "destroy", "target": ctx.target, "state": ctx.state_path,
            "destroyed": destroyed, "state_kept": True}


def tls_tfvars(ctx: "Context") -> dict:
    """TLS settings for the provider block, taken from the credential environment.

    **These cannot be left to the environment.** The provider reads authentication from ``OS_*``
    but ignores ``OS_INSECURE`` and ``OS_CACERT`` -- measured against 3.4.0 on 2026-09-29: with
    ``OS_INSECURE=true`` set, an apply still died on ``x509: certificate signed by unknown
    authority``; with ``insecure = true`` written into the provider block, the same call reached
    Keystone and returned 401. Every link from the database column to the container environment
    was correct; nothing was reading the value.

    Merged **last** at every ``write_tfvars`` call so it wins over anything restored from
    ``mig_spec``: this is how we talk to the API today, not a property of the VM. A destroy months
    later should use the credential it is given now.
    """
    insecure = (ctx.provider_env.get("OS_INSECURE") or "").strip().lower() in ("1", "true", "yes")
    return {"insecure": insecure, "cacert_file": ctx.provider_env.get("OS_CACERT") or ""}


def placeholder_values(ctx: Context) -> dict:
    """Enough to run ``tofu init`` / ``tofu output``: the variables without a default, nothing more.

    Both ``destroy`` and ``update`` overwrite this with the real spec read from the state
    before they plan or apply anything.
    """
    return {"name": f"mig-{ctx.request}-{ctx.seq}", "flavor_name": "unused", "enroll_token": "",
            "user_data": ""}


# ---------------------------------------------------------------------------
# update
# ---------------------------------------------------------------------------

#: a plan may only contain these actions (decision 70)
SAFE_PLAN_ACTIONS = {"update", "noop", "no-op", "read"}


def plan_is_safe(plan_json_lines: str) -> tuple[bool, list[str]]:
    """``tofu plan -json`` -> ``(safe, [description, ...])``.

    Anything that creates, deletes or replaces a resource means the change is not the
    in-place edit the caller asked for, so it is refused before apply.
    """
    changes: list[str] = []
    unsafe: list[str] = []
    for line in plan_json_lines.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("type") != "planned_change":
            continue
        change = event.get("change") or {}
        action = str(change.get("action") or "")
        addr = str((change.get("resource") or {}).get("addr") or "?")
        changes.append(f"{action} {addr}")
        if action not in SAFE_PLAN_ACTIONS:
            unsafe.append(f"{action} {addr}")
    return (not unsafe), (unsafe or changes)


def do_update(ctx: Context) -> dict:
    args = ctx.args
    if not ctx.tofu().has_state():
        raise ProvError("not_provisioned", f"{ctx.state_path} holds no VM; an update needs the state "
                                           f"directory of the create that made it")

    tofu = ctx.prepare(placeholder_values(ctx))
    before = tofu.outputs()
    spec = before.get("mig_spec")
    if not isinstance(spec, dict) or not spec:
        raise ProvError("not_provisioned", "the state carries no mig_spec output; it was not created "
                                           "from an OpenTofu template of this contract")
    vm_id_before = str(before.get("vm_id") or "")

    changed: list[str] = []
    warnings: list[str] = []
    values = dict(spec)
    for field in TIMEOUT_FIELDS:
        key = f"{field}_timeout"
        if field in ctx.timeouts and ctx.timeouts[field] != spec.get(key):
            values[key] = ctx.timeouts[field]
            changed.append(key)
    if args.name:
        _check(args.name, _NAME_RE, "--name")
        if args.name != spec.get("name"):
            values["name"] = args.name
            changed.append("name")
    if args.flavor:
        flavor_is_uuid = bool(_UUID_RE.match(args.flavor))
        if not flavor_is_uuid:
            _check(args.flavor, _REF_RE, "--flavor")
        # the spec may hold either field; a UUID replaces the name and the other way round,
        # so both are written every time and the unused one is cleared
        field = "flavor_id" if flavor_is_uuid else "flavor_name"
        if args.flavor != spec.get(field):
            values["flavor_id"] = args.flavor if flavor_is_uuid else ""
            values["flavor_name"] = "" if flavor_is_uuid else args.flavor
            changed.append(field)
            warnings.append("a flavor change resizes the instance; the guest is rebooted by the cloud")
    if args.security_group:
        for value in args.security_group:
            _check(value, _REF_RE, "--security-group")
        if list(args.security_group) != list(spec.get("security_groups") or []):
            values["security_groups"] = list(args.security_group)
            changed.append("security_groups")
    if args.tag:
        for value in args.tag:
            _check(value, _TAG_RE, "--tag")
        if list(args.tag) != list(spec.get("tags") or []):
            values["tags"] = list(args.tag)
            changed.append("tags")
    metadata = dict(spec.get("metadata") or {})
    metadata.update(_metadata_pairs(args.metadata))
    for key in args.unset_metadata:
        _check(key, _META_KEY_RE, "--unset-metadata")
        metadata.pop(key, None)
    if metadata != (spec.get("metadata") or {}):
        values["metadata"] = metadata
        changed.append("metadata")
    if not changed:
        return {"op": "update", "target": ctx.target, "state": ctx.state_path, "changed": [],
                "spec": spec, "warnings": ["nothing to change"], "planned": []}

    # the two sensitive variables are never sent again: the template ignores them for an
    # existing VM, and the token of the original create is not this container's to know
    values["enroll_token"] = ""
    values["user_data"] = ""
    write_tfvars(tofu.tf_dir, {**values, **tls_tfvars(ctx)})

    proc = tofu.run("plan", "plan", "-json", "-input=false", "-no-color", "-refresh=true", LOCK_TIMEOUT,
                    check=False)
    if proc.returncode != 0:
        raise tofu.failure("plan", proc)
    safe, planned = plan_is_safe(proc.stdout)
    if not safe:
        raise ProvError("unsafe_change", "this change would not be applied in place: "
                                         + "; ".join(planned), EXIT_UNSAFE)

    # no plan file is written (a saved plan would carry the tfvars, secrets included), so apply
    # re-plans. `plan` released the state lock before `apply` took it, and another container on
    # the same /state could have changed things in between - hence the check after apply below.
    tofu.run("apply", "apply", "-auto-approve", "-input=false", "-no-color", LOCK_TIMEOUT)
    outputs = tofu.outputs()
    vm_id_after = str(outputs.get("vm_id") or "")

    rows = ctx.read_resources()
    attributes = {"name": outputs.get("vm_name") or values.get("name") or "",
                  "access_ip_v4": outputs.get("access_ip_v4") or "",
                  "fixed_ips": outputs.get("fixed_ips") or []}
    replaced = bool(vm_id_before) and bool(vm_id_after) and vm_id_before != vm_id_after
    if replaced:
        # the guard was raced. Record the new VM before failing, or it leaks: nothing else
        # knows it exists.
        kept = [row if row.get("resource_type") == STATE_RESOURCE_TYPE else dict(row, status="destroyed")
                for row in rows]
        kept.append({"provider": ctx.target, "resource_type": ctx.template["resource_type"],
                     "address": ctx.template["address"], "resource_id": vm_id_after,
                     "status": "active", "attributes": {**attributes, "replaced": vm_id_before}})
        # a replaced VM takes its dependent resources with it; record whatever exists now
        kept.extend(dependent_rows(ctx, outputs))
        ctx.write_resources(kept)
        raise ProvError("unsafe_change",
                        f"the VM was replaced during apply ({vm_id_before} -> {vm_id_after}): another "
                        f"run changed the state between plan and apply. The new VM is recorded",
                        EXIT_UNSAFE)
    ctx.write_resources([row if row.get("resource_id") != vm_id_after
                         else dict(row, status="active", attributes=attributes) for row in rows])
    return {"op": "update", "target": ctx.target, "state": ctx.state_path, "changed": sorted(changed),
            "planned": planned, "spec": outputs.get("mig_spec") or values,
            "vm": {"id": vm_id_after, **attributes},
            "warnings": warnings}


# ---------------------------------------------------------------------------
# entry point
# ---------------------------------------------------------------------------


HANDLERS = {"create": do_create, "destroy": do_destroy, "update": do_update}


def _result(ctx: Context | None, env: dict[str, str], op: str, started: str, *,
            body: dict | None = None, error: dict | None = None, exit_code: int = EXIT_OK) -> dict:
    request = (ctx.request if ctx else env.get("MIG_REQUEST") or "")
    seq = (ctx.seq if ctx else env.get("MIG_SEQ") or "")
    out = {"schema": SCHEMA, "request": request, "seq": seq, "op": op,
           "target": ctx.target if ctx else (env.get("MIG_CLOUD_TYPE") or ""),
           "container": container_name(request, seq) if request and seq.isdigit() else "",
           "status": "ok" if error is None else "error",
           "exit_code": exit_code, "started_at": started, "finished_at": now()}
    if body is not None:
        out["result"] = body
    if error is not None:
        out["error"] = error
    return out


def _write_result(path: str | None, body: dict) -> None:
    if not path:
        return
    try:
        write_json(path, body)
    except OSError as exc:
        print(f"tofu-prov: cannot write {path}: {type(exc).__name__}", file=sys.stderr)


def main(argv: list[str] | None = None, env: dict[str, str] | None = None) -> int:
    # everything this run creates under /state is private, including what `tofu` writes
    # itself (the state file carries the whole VM specification)
    os.umask(0o077)
    env = dict(os.environ if env is None else env)
    argv = list(sys.argv[1:] if argv is None else argv)
    started = now()
    op = env.get("MIG_OP") or "unknown"
    state_dir = env.get("MIG_STATE_DIR") or DEFAULT_STATE_DIR
    result_path = os.path.join(state_dir, RESULT_FILE) if os.path.isdir(state_dir) else None
    ctx: Context | None = None
    lock_fd: int | None = None
    try:
        ctx = Context(env, argv)
        op, result_path = ctx.op, ctx.result_path
        lock_fd = ctx.lock()
        ctx.run_preflight()
        body = HANDLERS[ctx.op](ctx)
        _write_result(result_path, _result(ctx, env, op, started, body=body))
        return EXIT_OK
    except ProvError as exc:
        error = {"code": exc.code, "detail": MASK(exc.detail)[:ERROR_DETAIL_MAX],
                 "retryable": exc.code in RETRYABLE}
        _write_result(result_path, _result(ctx, env, op, started, error=error, exit_code=exc.exit_code))
        print(f"tofu-prov {op}: {exc.code}: {MASK(exc.detail)}", file=sys.stderr)
        return exc.exit_code
    except Exception as exc:  # never leak a traceback with a token in it
        detail = MASK(f"{type(exc).__name__}: {exc}")[:ERROR_DETAIL_MAX]
        error = {"code": "internal_error", "detail": detail, "retryable": False}
        _write_result(result_path, _result(ctx, env, op, started, error=error, exit_code=EXIT_TOFU))
        print(f"tofu-prov {op}: internal_error: {detail}", file=sys.stderr)
        return EXIT_TOFU
    finally:
        if lock_fd is not None:
            os.close(lock_fd)


if __name__ == "__main__":
    sys.exit(main())
