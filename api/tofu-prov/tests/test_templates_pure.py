"""The OpenTofu templates shipped in the image, and how they get there (decisions 64, 68).

Every target obeys one contract - same variables, same outputs, the local backend - so
adding a cloud adds a directory and nothing else (TOFU_PROV.md "새 대상 추가").
"""

from __future__ import annotations

import re

from conftest import ROOT, TARGETS, TOFU_DIR
from prov import preflight

SOURCE = "registry.opentofu.org/terraform-provider-openstack/openstack"
SHARED_VARIABLES = {"name", "image_id", "image_name", "flavor_id", "flavor_name", "networks",
                    "security_groups",
                    "key_pair", "availability_zone", "boot_volume_gb", "config_drive", "metadata",
                    "tags", "enroll_token", "user_data", "mig_server", "mig_request", "mig_seq"}


def test_every_template_directory_is_self_consistent():
    templates = preflight.discover(TOFU_DIR)
    assert sorted(t.target for t in templates) == sorted(TARGETS)
    by_name = {t.target: t for t in templates}

    for t in templates:
        versions = (t.path / "versions.tf").read_text()
        # the state is a file on the mounted /state volume; the http backend is gone
        assert 'backend "local" {}' in versions, t.target
        assert "http" not in versions.lower().replace("https://", ""), t.target
        outputs = (t.path / "outputs.tf").read_text()
        for name in ("vm_id", "vm_name", "access_ip_v4", "fixed_ips", "mig_spec", "mig_template",
                     # every dependent resource rest-api may have to clean up on its own
                     "boot_volume_id", "floating_ip", "floating_ip_id"):
            assert f'output "{name}"' in outputs, (t.target, name)
        assert f'"{t.target}/1"' in outputs, t.target
        names = set(re.findall(r'^variable "([a-z_]+)"', (t.path / "variables.tf").read_text(), re.M))
        assert SHARED_VARIABLES <= names, (t.target, sorted(SHARED_VARIABLES - names))
        # the two sensitive variables are never echoed back out through an output
        assert "var.enroll_token" not in outputs and "var.user_data" not in outputs, t.target
        # no data source anywhere: `tofu destroy` reads them during its refresh, so a lookup
        # would have to keep succeeding just to be able to delete the VM
        assert not re.search(r'^\s*data\s+"', (t.path / "main.tf").read_text(), re.M), t.target

    # local is the provider-less smoke target; openstack pins its provider exactly and locks it
    assert by_name["local"].providers == {}
    assert not by_name["local"].lock_path.exists()
    assert by_name["local"].resource_type == "terraform_data"
    os_t = by_name["openstack"]
    assert os_t.resource_type == "openstack_compute_instance_v2"
    assert os_t.address == "openstack_compute_instance_v2.vm"
    assert os_t.providers == {SOURCE: "3.4.0"}
    versions = (os_t.path / "versions.tf").read_text()
    assert f'source  = "{SOURCE}"' in versions and 'version = "= 3.4.0"' in versions  # exact, never ~>

    locked = preflight.parse_lock(os_t.lock_path.read_text())
    assert set(locked) == {SOURCE}
    lock_version, hashes = locked[SOURCE]
    assert lock_version == "3.4.0" and len(hashes) >= 1
    assert all(len(h) == 64 for h in hashes)

    # the enrolment token must not make a later plan replace a running VM
    main = (os_t.path / "main.tf").read_text()
    assert 'ignore_changes = [user_data, metadata["mig_token"], power_state]' in main
    assert "stop_before_destroy = true" in main
    for key in ("mig_token", "mig_server", "mig_request", "mig_seq"):
        assert key in main, key


def test_an_update_never_powers_a_stopped_vm_back_on():
    """power_state defaults to "active", so leaving it reconciled restarts VMs we shut down.

    An operator (or a migration step) stops a VM outside of us; the next refresh writes
    "shutoff" into the state and the next update plans an in-place change back to "active".
    plan_is_safe() calls an in-place change safe, so it would be applied. The field has to be
    ignored, the way OPENSTACK/modules/instance ignored it.
    """
    main = ((TOFU_DIR / "openstack") / "main.tf").read_text()
    # greedy to the last bracket on the line: metadata["mig_token"] has brackets of its own
    ignore = re.search(r"^\s*ignore_changes\s*=\s*\[(.*)\]\s*$", main, re.M)
    assert ignore and "power_state" in ignore.group(1)
    # nothing else may set the field either - that would defeat the ignore
    assert not re.search(r"^\s*power_state\s*=", main, re.M)


def test_the_instance_carries_field_timeouts_and_stays_deletable():
    main = ((TOFU_DIR / "openstack") / "main.tf").read_text()
    names = set(re.findall(r'^variable "([a-z_]+)"',
                           ((TOFU_DIR / "openstack") / "variables.tf").read_text(), re.M))
    assert {"create_timeout", "update_timeout", "delete_timeout"} <= names
    for field in ("create", "update", "delete"):
        assert f"{field} = var.{field}_timeout" in main, field
    # a hung guest must not make the VM undeletable
    assert "force_delete = true" in main


def test_a_flavor_is_given_either_as_a_uuid_or_as_a_name_but_not_both():
    """Deployments hand out flavor UUIDs; people type flavor names. Both, exactly one set."""
    main = ((TOFU_DIR / "openstack") / "main.tf").read_text()
    assert "flavor_id" in main and "flavor_name" in main
    assert 'precondition' in main
    assert '(var.flavor_id != "") != (var.flavor_name != "")' in main
    # neither may be required, or the other one could never be the one that is used
    variables = ((TOFU_DIR / "openstack") / "variables.tf").read_text()
    for name in ("flavor_id", "flavor_name"):
        block = re.search(r'variable "%s" \{(.*?)\n\}' % name, variables, re.S)
        assert block and "default" in block.group(1), name


def test_templates_and_lock_reach_the_image_but_the_provider_mirror_does_not():
    ignore = (ROOT / ".dockerignore").read_text().splitlines()
    assert "*" in ignore and "!tofu" in ignore and "tofu/**/.terraform" in ignore
    # the mirror is a host directory mounted :ro, never a layer (§5.8)
    assert "!plugins" not in ignore

    dockerfile = (ROOT / "Dockerfile").read_text()
    assert "FROM ${PYTHON_IMAGE}" in dockerfile and "python:3.12-slim" in dockerfile
    # the image stands on its own (increment 3): no mig-mq-server base, no BASE_IMAGE arg
    assert "FROM mig-mq-server" not in dockerfile and "BASE_IMAGE" not in dockerfile
    assert "COPY tofu/ /opt/mig/tofu/templates/" in dockerfile
    assert "COPY prov/ /opt/mig/prov/" in dockerfile
    assert "MIG_TOFU_TEMPLATE_DIR=/opt/mig/tofu/templates" in dockerfile
    assert "MIG_TOFU_PLUGIN_DIR=/opt/mig/tofu/plugins" in dockerfile
    assert "MIG_STATE_DIR=/state" in dockerfile
    assert "com.mig.tf_providers" in dockerfile
    assert 'ENTRYPOINT ["python", "-m", "prov"]' in dockerfile
    # the build refuses a template without its lock file
    assert ".terraform.lock.hcl is missing" in dockerfile
    for target in TARGETS:
        assert (TOFU_DIR / target / "template.json").is_file()


def test_the_cli_configuration_baked_into_the_image_forbids_the_registry():
    rc = (ROOT / "tofu.rc").read_text()
    assert 'path = "/opt/mig/tofu/plugins"' in rc
    assert 'exclude = ["*/*"]' in rc          # 폐쇄망: fail fast instead of a registry timeout


def test_a_floating_ip_is_one_resource_and_not_two():
    """The provider's floating IP takes a port_id, so creating and attaching is one step.

    The two-resource form (a separate ``floatingip_associate_v2``) exists to attach an IP that
    already exists; 고려사항.ini asks for a new one per VM, so it would only add a second place
    to fail and a second thing to order correctly on destroy.
    """
    main = ((TOFU_DIR / "openstack") / "main.tf").read_text()
    assert 'resource "openstack_networking_floatingip_v2" "vm"' in main
    assert "floatingip_associate_v2" not in main
    assert "port_id" in main
    # nothing is created when no pool is given
    assert 'var.floating_ip_pool != "" ? 1 : 0' in main


def test_the_boot_volume_can_be_built_by_cinder_or_by_nova():
    """Nova builds one while it builds the instance; Cinder can build it first for big images.

    The Cinder volume is a resource of ours, so it must not also be Nova's to delete - that
    race leaves the state pointing at a volume that is already gone.
    """
    main = ((TOFU_DIR / "openstack") / "main.tf").read_text()
    assert 'resource "openstack_blockstorage_volume_v3" "boot"' in main
    assert "delete_on_termination = !var.boot_volume_precreate" in main
    assert 'source_type      = var.boot_volume_precreate ? "volume" : "image"' in main
    names = set(re.findall(r'^variable "([a-z_]+)"',
                           ((TOFU_DIR / "openstack") / "variables.tf").read_text(), re.M))
    assert {"boot_volume_precreate", "boot_volume_type", "volume_create_timeout",
            "floating_ip_pool"} <= names
