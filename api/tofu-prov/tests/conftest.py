"""Shared fixtures for the ``tofu-prov`` tests.

Run them from ``api/tofu-prov``::

    MIG_TEST_REQUIRE_TOFU=1 MIG_TEST_TOFU_BIN=/path/to/tofu python -m pytest -q tests

The tests that actually drive OpenTofu need the binary. ``MIG_TEST_TOFU_BIN`` points at
it (the CI host has no system-wide ``tofu``); ``MIG_TEST_REQUIRE_TOFU=1`` turns "no
binary" from a skip into a failure, so a run that was meant to exercise OpenTofu cannot
quietly pass without it.
"""

from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

TOFU_DIR = ROOT / "tofu"
PLUGIN_DIR = ROOT / "plugins"
TARGETS = ("local", "openstack")


def tofu_bin() -> str:
    """The OpenTofu binary, or skip / fail per ``MIG_TEST_REQUIRE_TOFU``."""
    path = os.environ.get("MIG_TEST_TOFU_BIN") or shutil.which("tofu") or ""
    if path and os.access(path, os.X_OK):
        return path
    message = ("no OpenTofu binary: set MIG_TEST_TOFU_BIN to one "
               "(MIG_TEST_REQUIRE_TOFU=1 makes this a failure)")
    if os.environ.get("MIG_TEST_REQUIRE_TOFU"):
        pytest.fail(message)
    pytest.skip(message)


@pytest.fixture(scope="session")
def tofu() -> str:
    return tofu_bin()


@pytest.fixture
def state_dir(tmp_path) -> Path:
    """What rest-api mounts at /state: one VM's directory, 0700."""
    d = tmp_path / "state"
    d.mkdir(mode=0o700)
    return d
