"""Forbidden-name scan over the whole ``mq_server/`` tree (no DB, no docker).

Increment 2 renamed every identifier of RESTRUCTURE_PLAN_2026-09-21 §2.1
(``zm_server`` -> ``mig_mq_server``, the ``ZM_`` env prefix -> ``MIG_``, the API
key prefix -> ``mgt_``, ``X-ZM-*`` -> ``X-MIG-*``, ``zm-server`` ->
``mig-mq-server``, and so on).  A bulk substitution is easy to under-apply, and
a single leftover only fails at deploy time, so this test re-scans the tree
instead of trusting the substitution.

:data:`PATTERN` is the expression the plan fixes in §2.2.  :data:`DEAD_PREFIXES`
adds the retired token prefixes, which that expression does not reach (the
letter after ``zm`` is not ``_`` or ``-``).  Anything still matching either is a
miss, or belongs in :data:`ALLOWED` with a reason.
"""

from __future__ import annotations

import re
from pathlib import Path

#: ``mq_server/``.  The repository directory keeps its old name on purpose
#: (plan §0, §2.1: only the *package* was renamed to ``mig_mq_server``).
TREE = Path(__file__).resolve().parents[2]

PATTERN = re.compile(r"zconverter|zdm|\bzm[_-]|ZM_|ZM1|\bdr[_-]manager", re.IGNORECASE)

#: Enrollment / agent-secret / job / runner / API-key token prefixes (plan §2.1).
#: Only ``mgt_`` is left; the other five died with their features.
DEAD_PREFIXES = re.compile(r"\bzm[kesjr]_")

#: Directories the scan does not enter, and why each is out of scope.
SKIPPED_DIRS = {
    # Real secret material, pending rotation and then deletion by the user (plan §1.4).
    # The file *names* were renamed; the contents are none of this test's business.
    "secrets",
    # v1 Kafka/consumer env files, kept only until the user deletes them (plan §1.4).
    # Nothing in the v2 tree reads them.
    "docker",
    # v1 agent binary.  Plan §1.4 moves it out of the tree, to a location the user picks.
    "backup",
    "__pycache__",
    ".git",
    ".pytest_cache",
    ".terraform",
}

SKIPPED_SUFFIXES = {".pyc", ".pyo", ".tar", ".gz", ".zip"}

#: ``(path relative to mq_server/, the exact text that may stay)`` -> reason.
ALLOWED = {
    # The one place that is *supposed* to spell the retired environment prefix:
    # core/config.py refuses every variable still using it and names the current
    # one in the message.  Silently ignoring an old .env was the hole
    # this closes, so the literal has to exist somewhere.
    ("mig_mq_server/core/config.py", "ZM_"),
    # The preserved HMAC/fingerprint vectors are a historical record that
    # must not be rewritten.  The scheme id is part of the
    # vector, so the assertion has to quote the old name.
    ("mig_mq_server/tests/test_auth.py", "zm-fp-v1"),
}

SELF = Path(__file__).resolve()


def _files():
    for path in sorted(TREE.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(TREE)
        if any(part in SKIPPED_DIRS for part in rel.parts):
            continue
        if path.suffix in SKIPPED_SUFFIXES:
            continue
        if path.resolve() == SELF:
            continue        # this file spells the forbidden names out by definition
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue        # binary asset
        yield rel, text


def _is_allowed(rel: Path, line: str, start: int) -> bool:
    for path, token in ALLOWED:
        if rel.as_posix() == path and token in line:
            begin = line.find(token)
            if begin <= start < begin + len(token):
                return True
    return False


def _offences(rel: Path, text: str):
    for lineno, line in enumerate(text.splitlines(), 1):
        for pattern in (PATTERN, DEAD_PREFIXES):
            for match in pattern.finditer(line):
                if _is_allowed(rel, line, match.start()):
                    continue
                yield f"{rel}:{lineno}: {line.strip()[:120]}"


def test_no_old_name_is_left_in_the_tree():
    offenders = [hit for rel, text in _files() for hit in _offences(rel, text)]
    offenders += [f"{rel} (path)" for rel, _ in _files() if PATTERN.search(rel.as_posix())]
    assert offenders == [], "\n".join(sorted(set(offenders)))


def test_the_scan_actually_reaches_the_tree():
    """A typo in TREE or SKIPPED_DIRS would make the test above vacuously pass."""
    seen = {rel.as_posix() for rel, _ in _files()}
    assert {"compose.dev.yaml", "Dockerfile", "env.example"} <= seen
    # `tofu/` left with increment 3 (api/tofu-prov/); what is left is the MQ server alone.
    assert {rel.split("/")[0] for rel in seen} >= {"mig_mq_server", "scripts"}


def test_the_pattern_is_the_one_the_plan_fixes():
    for caught in ("ZM_DB_HOST", "zm_server", "zm-api", "X-ZM-VM-ID",
                   "zconverter_mq_manager", "/var/log/ZConverter", "cloud dr-manager"):
        assert PATTERN.search(caught), caught
    for caught in ("zmk_abc", "zme_abc", "zms_abc", "zmj_abc", "zmr_abc"):
        assert DEAD_PREFIXES.search(caught), caught
    # ``mq_server`` is the repository path and ``cloud_dr_manager`` is rest-api's
    # own database: both must survive the scan untouched (plan §2.2).
    for kept in ("mq_server", "cloud_dr_manager", "mig_mq_server", "MIG_DB_HOST",
                 "mig-mq-api", "mgt_abc", "X-MIG-VM-ID", "mig.command.v1"):
        assert not PATTERN.search(kept) and not DEAD_PREFIXES.search(kept), kept
