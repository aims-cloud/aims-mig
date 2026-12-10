"""The whole container contract driven by a real OpenTofu against the ``local`` target.

There is no OpenStack here, so everything runs against the provider-less template: it
takes the same variables, produces the same outputs and honours the same in-place /
ForceNew split, which is exactly what makes it a stand-in for a cloud (§5.8).

create -> update -> destroy, plus the three failures rest-api has to tell apart: an
apply that dies half way through (the state may hold a VM), a change that would replace
the VM (refused before apply), and a destroy that runs twice (idempotent).
"""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from conftest import TOFU_DIR
from prov import run

TOKEN = "mig-enrol-" + "T" * 32
SERVER = "https://mq.example:8000"          # MQ — command_url
REPORT = "https://api.example:3000"         # rest-api — report_url


@pytest.fixture
def prov(tofu, state_dir, tmp_path):
    """Calls ``run.main`` the way the container's entry point does, and reads the results."""

    class Prov:
        state = state_dir
        out = tmp_path / "injected"

        def __call__(self, op, *args, seq="1", **overrides):
            env = {"MIG_REQUEST": "req-0001", "MIG_SEQ": seq, "MIG_OP": op,
                   "MIG_CLOUD_TYPE": "local", "MIG_TOKEN": TOKEN, "MIG_SERVER": SERVER,
                   "MIG_REPORT": REPORT,
                   "MIG_STATE_DIR": str(state_dir), "MIG_TOFU_BIN": tofu,
                   "MIG_TOFU_TEMPLATE_DIR": str(TOFU_DIR)}
            env.update({k: v for k, v in overrides.items() if v is not None})
            return run.main(list(args), env)

        def create(self, *args, **kw):
            return self("create", "--image", "img-1", "--flavor", "m1.small", "--network", "net-a",
                        "--security-group", "default", "--local-out", str(self.out), *args, **kw)

        @property
        def result(self):
            return json.loads((self.state / "result.json").read_text())

        @property
        def resources(self):
            return json.loads((self.state / "resources.json").read_text())["resources"]

        @property
        def state_body(self):
            return json.loads((self.state / "terraform.tfstate").read_text())

    return Prov()


def test_create_leaves_a_state_a_result_and_the_resources_rest_api_records(prov):
    assert prov.create() == run.EXIT_OK, prov.result

    body = prov.result
    assert body["schema"] == "mig.prov.v1" and body["status"] == "ok" and body["exit_code"] == 0
    assert body["container"] == "prov-req-0001-01" and body["target"] == "local"
    result = body["result"]
    assert result["op"] == "create" and result["template"] == "local/1"
    assert result["vm"]["id"] and result["vm"]["name"] == "mig-req-0001-1"
    assert result["spec"]["flavor_name"] == "m1.small"
    assert result["spec"]["mig_request"] == "req-0001" and result["spec"]["mig_seq"] == "1"
    # **두 주소가 템플릿까지 갈려서 도착해야 한다.** 인스턴스 메타데이터는 meta(mig_metadata)가
    # 아니라 이 변수들로 만들어진다 — 2026-09-29 첫 실기동에서 mig_report 가 tfvars 에 없어
    # 메타데이터에 그 키가 빠졌고, cloud-init 없는 게스트의 유일한 경로가 끊겼다.
    assert result["spec"]["mig_server"] == SERVER
    assert result["spec"]["mig_report"] == REPORT
    assert result["spec"]["mig_server"] != result["spec"]["mig_report"]

    # the state is a plain file on the mounted volume - no http backend anywhere
    assert (prov.state / "terraform.tfstate").is_file()
    assert prov.state_body["resources"], prov.state_body
    assert not (prov.state / ".terraform").exists()     # tofu's data dir lives under /state/tf

    rows = {r["resource_type"]: r for r in prov.resources}
    assert set(rows) == {"tofu_state", "terraform_data"}
    assert rows["terraform_data"]["status"] == "active"
    assert rows["terraform_data"]["resource_id"] == result["vm"]["id"]
    assert rows["terraform_data"]["address"] == "terraform_data.vm"
    assert rows["tofu_state"]["attributes"]["container"] == "prov-req-0001-01"

    # decision 73: the token is planted through cloud-init and through the metadata service
    user_data = (prov.out / "user_data.yaml").read_text()
    assert user_data.startswith("#cloud-config") and TOKEN not in user_data
    meta = json.loads((prov.out / "metadata.json").read_text())
    # **두 URL 이 갈려 있어야 한다.** cloud-init 이 없는 게스트는 이 문서만 보고
    # command_url(mig_server)과 report_url(mig_report)을 정한다 — 2026-09-29 까지 둘이
    # 같은 값이었다.
    assert meta == {"mig_token": TOKEN, "mig_server": SERVER, "mig_report": REPORT,
                    "mig_request": "req-0001", "mig_seq": "1"}
    assert meta["mig_server"] != meta["mig_report"]
    # and neither the token nor the rendered payload is echoed into anything rest-api reads
    for path in ("result.json", "resources.json", "terraform.tfstate"):
        assert TOKEN not in (prov.state / path).read_text(), path


def test_a_second_create_on_the_same_state_is_refused(prov):
    assert prov.create() == run.EXIT_OK, prov.result
    assert prov.create(seq="2") == run.EXIT_USAGE
    assert prov.result["error"]["code"] == "already_provisioned"


def test_an_update_changes_the_spec_in_place_and_refuses_anything_else(prov):
    assert prov.create() == run.EXIT_OK, prov.result
    vm_id = prov.result["result"]["vm"]["id"]

    assert prov("update", "--flavor", "m1.large", "--tag", "prod", seq="2") == run.EXIT_OK, prov.result
    result = prov.result["result"]
    assert result["changed"] == ["flavor_name", "tags"]
    assert result["spec"]["flavor_name"] == "m1.large" and result["spec"]["tags"] == ["prod"]
    assert result["vm"]["id"] == vm_id           # in place: the same VM
    assert any("resizes the instance" in w for w in result["warnings"])

    # nothing to change is a success with an empty change list, not an error
    assert prov("update", "--flavor", "m1.large", seq="3") == run.EXIT_OK, prov.result
    assert prov.result["result"]["changed"] == []
    assert prov.result["result"]["warnings"] == ["nothing to change"]

    # decision 70: a change the provider can only do by replacing the VM is refused *before*
    # apply, so the running VM is untouched
    assert prov("update", "--metadata", "test_replace=1", seq="4") == run.EXIT_UNSAFE
    body = prov.result
    assert body["error"]["code"] == "unsafe_change" and body["exit_code"] == 3
    assert "replace terraform_data.vm" in body["error"]["detail"]
    assert prov.state_body["resources"], "the state must be untouched"
    rows = {r["resource_type"]: r for r in prov.resources}
    assert rows["terraform_data"]["resource_id"] == vm_id and rows["terraform_data"]["status"] == "active"


def test_destroy_removes_the_vm_and_may_run_twice(prov):
    assert prov.create() == run.EXIT_OK, prov.result
    vm_id = prov.result["result"]["vm"]["id"]

    assert prov("destroy", seq="2") == run.EXIT_OK, prov.result
    result = prov.result["result"]
    assert result["destroyed"] == [{"resource_type": "terraform_data", "resource_id": vm_id}]
    assert result["state_kept"] is True
    assert all(r["status"] == "destroyed" for r in prov.resources)
    # the state file survives for traceability, but holds nothing any more (decision 29 / §9)
    assert (prov.state / "terraform.tfstate").is_file()
    assert prov.state_body["resources"] == []

    # a compensation that runs twice must not be an error
    assert prov("destroy", seq="3") == run.EXIT_OK, prov.result
    assert prov.result["result"]["destroyed"] == []


def test_an_apply_that_dies_half_way_leaves_the_marker_rest_api_compensates_on(prov):
    """Decision 71 without the server: the marker is written before apply, not after."""
    assert prov.create("--metadata", "test_fail_after_create=1") == run.EXIT_TOFU
    body = prov.result
    assert body["status"] == "error" and body["exit_code"] == 5
    assert body["error"]["code"] == "tofu_apply_failed"
    assert body["error"]["retryable"] is False

    [marker] = prov.resources
    assert marker["resource_type"] == "tofu_state" and marker["status"] == "pending"
    assert marker["attributes"]["container"] == "prov-req-0001-01"
    # the VM really is in the state, which is why the marker matters
    assert prov.state_body["resources"], prov.state_body

    # and the compensation cleans it up
    assert prov("destroy", seq="2") == run.EXIT_OK, prov.result
    assert prov.state_body["resources"] == []


def test_the_preflight_runs_before_anything_else_and_refuses_a_missing_mirror(prov, tmp_path):
    """MIG_PREFLIGHT=1 is the default; a target whose provider is not mounted never applies."""
    empty = tmp_path / "no-plugins"
    empty.mkdir()
    assert prov("create", "--image", "i", "--flavor", "f", "--network", "n",
                MIG_CLOUD_TYPE="openstack", MIG_TOFU_PLUGIN_DIR=str(empty),
                OS_AUTH_URL="https://keystone.example:5000/v3",
                OS_APPLICATION_CREDENTIAL_ID="ac-id",
                OS_APPLICATION_CREDENTIAL_SECRET="dummy-os-secret") == run.EXIT_USAGE
    body = prov.result
    assert body["error"]["code"] == "preflight_failed"
    assert "provider mirror" in body["error"]["detail"]
    assert not (prov.state / "terraform.tfstate").exists()


def test_the_logs_of_every_tofu_step_stay_on_the_state_volume(prov):
    assert prov.create() == run.EXIT_OK, prov.result
    logs = sorted(p.name for p in (prov.state / "logs").iterdir())
    assert "tofu-init.log" in logs and "tofu-apply.log" in logs
    for path in (prov.state / "logs").iterdir():
        assert TOKEN not in path.read_text(), path.name


def test_nothing_on_the_state_volume_is_world_readable(prov):
    """The state file carries the whole VM specification, so tofu's own writes matter too.

    **World** bits are what matter: the state directory is shared with rest-api, which runs as a
    different uid and has to read the two result files, so those are group-readable by design
    (``RESULT_MODE``). Nobody else on the host may read any of it.
    """
    assert prov.create() == run.EXIT_OK, prov.result
    for name in ("result.json", "resources.json", "terraform.tfstate"):
        mode = (prov.state / name).stat().st_mode & 0o777
        assert mode & 0o007 == 0, f"{name} is world readable: {oct(mode)}"
    # rest-api reads these two, so the group bit is required, not optional
    for name in ("result.json", "resources.json"):
        assert (prov.state / name).stat().st_mode & 0o777 == run.RESULT_MODE, name
    # tofu's own state is not read by rest-api and carries the whole specification
    assert (prov.state / "terraform.tfstate").stat().st_mode & 0o777 == 0o600


def test_the_module_can_be_run_the_way_the_image_entry_point_does(prov, tofu, monkeypatch):
    """``python -m prov`` with no argument but ``preflight`` is one provisioning run."""
    import subprocess
    import sys

    from conftest import ROOT

    env = dict(os.environ, PYTHONPATH=str(ROOT), PYTHONDONTWRITEBYTECODE="1",
               MIG_TOFU_BIN=tofu, MIG_TOFU_TEMPLATE_DIR=str(TOFU_DIR))
    proc = subprocess.run([sys.executable, "-m", "prov", "preflight"], env=env,
                          capture_output=True, text=True, timeout=300)
    assert proc.returncode == 2, proc.stdout + proc.stderr     # no mirror for openstack here
    assert "preflight refused to start" in proc.stderr

    env["MIG_PREFLIGHT"] = "0"
    proc = subprocess.run([sys.executable, "-m", "prov", "preflight"], env=env,
                          capture_output=True, text=True, timeout=300)
    assert proc.returncode == 0 and "skipped" in proc.stderr

    env.update({"MIG_REQUEST": "req-0002", "MIG_SEQ": "1", "MIG_OP": "destroy",
                "MIG_CLOUD_TYPE": "local", "MIG_STATE_DIR": str(prov.state)})
    proc = subprocess.run([sys.executable, "-m", "prov"], env=env, capture_output=True,
                          text=True, timeout=300)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert Path(prov.state / "result.json").is_file()


def test_a_uuid_flavor_lands_in_flavor_id_and_a_name_lands_in_flavor_name(prov):
    """Deployments hand out flavor UUIDs; people type names. run.py splits on the shape.

    Both fields exist in the spec, exactly one of them filled, because the template's
    precondition rejects a spec that sets neither or both.
    """
    flavor_uuid = "11111111-2222-3333-4444-555555555555"
    assert prov("create", "--image", "img-1", "--flavor", flavor_uuid, "--network", "net-a",
                "--local-out", str(prov.out)) == run.EXIT_OK, prov.result
    spec = prov.result["result"]["spec"]
    assert spec["flavor_id"] == flavor_uuid and spec["flavor_name"] == ""

    # switching to a name clears the id, and it is an in-place change, not a replacement
    assert prov("update", "--flavor", "m1.large", seq="2") == run.EXIT_OK, prov.result
    body = prov.result["result"]
    assert body["changed"] == ["flavor_name"]
    assert body["spec"]["flavor_name"] == "m1.large" and body["spec"]["flavor_id"] == ""


def test_the_openstack_template_still_initialises_against_the_mirror(tofu, tmp_path):
    """The power_state / timeouts / flavor_id additions must not break `tofu init` + validate.

    preflight does this inside the container; here it is the guard that catches a template
    change which only the real provider would reject.
    """
    plugins = Path(__file__).resolve().parents[1] / "plugins"
    if not plugins.is_dir():
        pytest.skip("no provider mirror to validate the openstack template against")
    from prov import preflight
    settings = preflight.Settings(tofu_bin=tofu, template_dir=str(TOFU_DIR),
                                  plugin_dir=str(plugins))
    lines = preflight.run(settings, targets=["openstack"])
    assert any("tofu init -backend=false ok" in line for line in lines), lines


def test_rest_api_drives_a_whole_vm_through_the_specification_file(prov):
    """The way rest-api actually runs this: write /state/spec.json, then start the container.

    Nothing about the VM is on the command line, so nothing about the VM shows up in
    `docker inspect`, and what was asked for stays in the state directory next to what happened.
    """
    spec = {"schema": run.SPEC_SCHEMA, "target": "local", "op": "create", "name": "vm-spec-1",
            "image_id": "11111111-2222-3333-4444-555555555555", "flavor_name": "m1.small",
            "networks": ["net-a"], "security_groups": ["default"], "tags": ["prod"],
            "metadata": {"role": "db"}, "timeouts": {"create": "90m", "delete": "20m"}}
    (prov.state / run.SPEC_FILE).write_text(json.dumps(spec))

    assert prov("create", "--local-out", str(prov.out)) == run.EXIT_OK, prov.result
    result = prov.result["result"]
    assert result["vm"]["name"] == "vm-spec-1"
    recorded = result["spec"]
    assert recorded["flavor_name"] == "m1.small" and recorded["tags"] == ["prod"]
    assert recorded["create_timeout"] == "90m" and recorded["delete_timeout"] == "20m"
    # a field the spec left out keeps the template's default rather than becoming empty
    assert recorded["update_timeout"] == "30m"

    # the same directory, a second spec: an in-place change and nothing else
    (prov.state / run.SPEC_FILE).write_text(json.dumps(
        {"schema": run.SPEC_SCHEMA, "target": "local", "op": "update",
         "flavor_name": "m1.large", "timeouts": {"create": "120m"}}))
    assert prov("update", seq="2") == run.EXIT_OK, prov.result
    body = prov.result["result"]
    assert "flavor_name" in body["changed"] and "create_timeout" in body["changed"]
    assert body["spec"]["flavor_name"] == "m1.large" and body["spec"]["create_timeout"] == "120m"
    assert body["vm"]["id"] == result["vm"]["id"]      # in place: not replaced

    # destroy takes no specification at all; the leftover file must not change what it does
    assert prov("destroy", seq="3") == run.EXIT_OK, prov.result
    assert all(r["status"] == "destroyed" for r in prov.resources)


def test_dependent_resources_are_recorded_so_they_cannot_leak(prov):
    """A boot volume and a floating IP outlive a failed run unless something names them.

    rest-api deletes a leaked resource by (resource_type, resource_id); if only the VM is in
    resources.json, a volume left behind is invisible and paid for forever.
    """
    (prov.state / run.SPEC_FILE).write_text(json.dumps(
        {"schema": run.SPEC_SCHEMA, "target": "local", "op": "create", "name": "vm-dep-1",
         "image_id": "11111111-2222-3333-4444-555555555555", "flavor_name": "m1.small",
         "networks": ["net-a"], "boot_volume_gb": 40, "boot_volume_precreate": True,
         "floating_ip_pool": "public", "timeouts": {"volume_create": "120m"}}))
    assert prov("create") == run.EXIT_OK, prov.result

    by_type = {r["resource_type"]: r for r in prov.resources
               if r["resource_type"] != run.STATE_RESOURCE_TYPE}
    # local stands in for both with terraform_data, so count the addresses instead
    addresses = {r["address"] for r in prov.resources}
    assert "openstack_blockstorage_volume_v3.boot[0]" in addresses
    assert "openstack_networking_floatingip_v2.vm[0]" in addresses
    assert all(r["status"] == "active" for r in prov.resources)
    assert prov.result["result"]["vm"]["floating_ip"] == "198.51.100.10"
    assert prov.result["result"]["spec"]["volume_create_timeout"] == "120m"
    assert by_type  # every dependent row carries a real provider resource type

    # destroy has to mark them all, or rest-api keeps chasing resources that are gone
    assert prov("destroy", seq="9") == run.EXIT_OK, prov.result
    assert all(r["status"] == "destroyed" for r in prov.resources)


def test_a_cinder_boot_volume_needs_a_size(prov):
    (prov.state / run.SPEC_FILE).write_text(json.dumps(
        {"schema": run.SPEC_SCHEMA, "target": "local", "op": "create", "name": "vm-nosize",
         "image_id": "11111111-2222-3333-4444-555555555555", "flavor_name": "m1.small",
         "networks": ["net-a"], "boot_volume_precreate": True}))
    assert prov("create") == run.EXIT_USAGE
    assert "needs --boot-volume-gb" in prov.result["error"]["detail"]


def test_a_volume_or_a_floating_ip_is_never_changed_in_place(prov):
    """They are created and destroyed, never resized or moved (decision 70)."""
    for refused in (["--boot-volume-precreate"], ["--boot-volume-type", "ssd"],
                    ["--floating-ip-pool", "public"]):
        assert prov("update", *refused, seq="4") == run.EXIT_USAGE
        assert "decision 70" in prov.result["error"]["detail"]
