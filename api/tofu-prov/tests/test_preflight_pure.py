"""The start-up check: baked lock file vs. mounted provider mirror (decision 69).

The mirror is a host directory and the lock is in the image, so the two cannot be
swapped together on site. This is what notices when they disagree - and it has to
notice *before* anything is applied, which is why a failure here is exit 2.
"""

from __future__ import annotations

import hashlib
import json
import shutil

import pytest

from conftest import PLUGIN_DIR, TOFU_DIR
from prov import preflight

SOURCE = "registry.opentofu.org/terraform-provider-openstack/openstack"


def _fake_target(root, name, source, version, *, packed=True, digest=None, lock_version=None):
    """A template + lock + mirror entry, all fake, to drive check_lock without a real provider."""
    d = root / "templates" / name
    d.mkdir(parents=True)
    (d / "template.json").write_text(json.dumps(
        {"target": name, "schema": 1, "providers": {source: version},
         "resource_type": "x_instance", "address": "x_instance.vm"}))
    host, ns, ptype = source.split("/")
    base = root / "plugins" / host / ns / ptype
    if packed:
        base.mkdir(parents=True)
        blob = base / f"terraform-provider-{ptype}_{version}_linux_amd64.zip"
        blob.write_bytes(b"provider-binary")
        real = hashlib.sha256(blob.read_bytes()).hexdigest()
    else:
        (base / version / "linux_amd64").mkdir(parents=True)
        real = "0" * 64
    (d / ".terraform.lock.hcl").write_text(
        f'provider "{source}" {{\n  version = "{lock_version or version}"\n'
        f'  hashes = [\n    "h1:abc=",\n    "zh:{digest or real}",\n  ]\n}}\n')
    return d


def _settings(tmp_path, **kw):
    s = dict(tofu_bin="/usr/local/bin/tofu", template_dir=str(tmp_path / "templates"),
             plugin_dir=str(tmp_path / "plugins"))
    s.update(kw)
    return preflight.Settings(**s)


def test_check_lock_accepts_a_matching_mirror_and_refuses_everything_else(tmp_path):
    good = _fake_target(tmp_path, "t1", SOURCE, "3.4.0")
    template = preflight.load_template(good)
    [checked] = preflight.check_lock(template, tmp_path / "plugins")
    assert "zip sha256 ok" in checked

    # the mirror was swapped for a different build of the same version
    (tmp_path / "plugins" / "registry.opentofu.org" / "terraform-provider-openstack" / "openstack"
     / "terraform-provider-openstack_3.4.0_linux_amd64.zip").write_bytes(b"tampered")
    with pytest.raises(preflight.PreflightError, match="does not match any zh: hash"):
        preflight.check_lock(template, tmp_path / "plugins")

    # nothing in the mirror at all (the usual "the operator forgot to mount it")
    with pytest.raises(preflight.PreflightError, match="not in the provider mirror"):
        preflight.check_lock(template, tmp_path / "empty-plugins")

    # lock and template.json disagree about the version
    other = tmp_path / "b"
    other.mkdir()
    d = _fake_target(other, "t2", SOURCE, "3.4.0", lock_version="3.3.2")
    with pytest.raises(preflight.PreflightError, match="3.4.0 in template.json but 3.3.2"):
        preflight.check_lock(preflight.load_template(d), other / "plugins")

    # an unpacked mirror has no zip to hash; tofu init checks it against the same lock
    third = tmp_path / "c"
    third.mkdir()
    d = _fake_target(third, "t3", SOURCE, "3.4.0", packed=False)
    [checked] = preflight.check_lock(preflight.load_template(d), third / "plugins")
    assert "unpacked mirror" in checked

    # a template that needs a provider but ships no lock file
    (good / ".terraform.lock.hcl").unlink()
    with pytest.raises(preflight.PreflightError, match="lock.hcl is missing"):
        preflight.check_lock(template, tmp_path / "plugins")


def test_template_json_is_validated(tmp_path):
    d = tmp_path / "templates" / "t"
    d.mkdir(parents=True)

    def write(data):
        (d / "template.json").write_text(json.dumps(data))
        return d

    ok = {"target": "t", "schema": 1, "providers": {}, "resource_type": "x", "address": "x.vm"}
    assert preflight.load_template(write(ok)).target == "t"
    for bad, match in (({**ok, "schema": 2}, "schema must be 1"),
                       ({**ok, "target": "other"}, "!= directory"),
                       ({**ok, "providers": []}, "providers must be"),
                       ({**ok, "resource_type": ""}, "resource_type must be")):
        with pytest.raises(preflight.PreflightError, match=match):
            preflight.load_template(write(bad))
    (d / "template.json").write_text("{not json")
    with pytest.raises(preflight.PreflightError, match="unreadable"):
        preflight.load_template(d)
    with pytest.raises(preflight.PreflightError, match="does not exist"):
        preflight.discover(tmp_path / "nope")
    (d / "template.json").unlink()
    with pytest.raises(preflight.PreflightError, match="no OpenTofu templates"):
        preflight.discover(tmp_path / "templates")


def test_settings_come_from_the_image_environment():
    s = preflight.Settings.from_env({})
    assert (s.tofu_bin, s.template_dir, s.plugin_dir) == (
        "/usr/local/bin/tofu", "/opt/mig/tofu/templates", "/opt/mig/tofu/plugins")
    assert s.enabled is True
    s = preflight.Settings.from_env({"MIG_TOFU_BIN": "/t", "MIG_TOFU_TEMPLATE_DIR": "/tpl",
                                     "MIG_TOFU_PLUGIN_DIR": "/plug", "MIG_PREFLIGHT": "0"})
    assert (s.tofu_bin, s.template_dir, s.plugin_dir) == ("/t", "/tpl", "/plug")
    assert s.enabled is False


def test_preflight_runs_a_real_tofu_init_on_the_local_template(tofu, tmp_path):
    """The provider-less target is exactly what makes this runnable without a mirror."""
    templates = tmp_path / "templates"
    templates.mkdir()
    shutil.copytree(TOFU_DIR / "local", templates / "local")
    settings = _settings(tmp_path, tofu_bin=tofu, template_dir=str(templates))
    lines = preflight.run(settings)
    assert lines[0].startswith("OpenTofu v")
    assert "local: tofu init -backend=false ok" in lines
    assert not list(templates.rglob(".terraform"))       # the template itself is untouched

    # a template that cannot init refuses the start
    (templates / "local" / "broken.tf").write_text('resource "nope_thing" "x" {}\n')
    with pytest.raises(preflight.PreflightError, match="tofu init -backend=false failed"):
        preflight.run(settings)

    settings = _settings(tmp_path, tofu_bin=str(tmp_path / "no-such-tofu"), template_dir=str(templates))
    with pytest.raises(preflight.PreflightError, match="cannot run"):
        preflight.run(settings)


def test_only_the_templates_a_run_needs_are_checked(tofu, tmp_path):
    """A create against `local` must not be blocked by an openstack mirror nobody mounted."""
    settings = _settings(tmp_path, tofu_bin=tofu, template_dir=str(TOFU_DIR))
    assert "local: tofu init -backend=false ok" in preflight.run(settings, targets=["local"])
    with pytest.raises(preflight.PreflightError, match="not in the provider mirror"):
        preflight.run(settings, targets=["openstack"])
    with pytest.raises(preflight.PreflightError, match="no OpenTofu template for"):
        preflight.run(settings, targets=["vsphere"])


def test_the_openstack_template_passes_against_the_mirror_in_this_tree(tofu, tmp_path, monkeypatch):
    """The real thing: the lock baked into the image against ``api/tofu-prov/plugins``."""
    if not (PLUGIN_DIR / "registry.opentofu.org").is_dir():
        pytest.skip(f"no provider mirror in {PLUGIN_DIR}")
    rc = tmp_path / "tofu.rc"
    rc.write_text(f'provider_installation {{\n  filesystem_mirror {{ path = "{PLUGIN_DIR}" }}\n'
                  '  direct { exclude = ["*/*"] }\n}\n')
    monkeypatch.setenv("TF_CLI_CONFIG_FILE", str(rc))
    settings = _settings(tmp_path, tofu_bin=tofu, template_dir=str(TOFU_DIR), plugin_dir=str(PLUGIN_DIR))
    lines = preflight.run(settings, targets=["openstack"])
    assert any("zip sha256 ok" in line for line in lines), lines
    assert "openstack: tofu init -backend=false ok" in lines
