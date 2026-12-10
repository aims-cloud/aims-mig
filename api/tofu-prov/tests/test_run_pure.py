"""The container contract, checked without OpenTofu and without a cloud.

Everything here is about what ``run.py`` accepts, refuses and writes: the environment
rest-api sets, the VM specification on argv, the cloud-init payload, the update guard,
the exit codes and the two result files.
"""

from __future__ import annotations

import base64
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from conftest import ROOT, TOFU_DIR
from prov import run

OS_ENV = {"OS_AUTH_URL": "https://keystone.example:5000/v3",
          "OS_APPLICATION_CREDENTIAL_ID": "ac-id",
          "OS_APPLICATION_CREDENTIAL_SECRET": "dummy-os-secret"}
TOKEN = "mig-enrol-" + "T" * 32
SERVER = "https://mq.example:8000"          # MQ — command_url
REPORT = "https://api.example:3000"         # rest-api — report_url (다른 서비스·다른 포트)


def env(state_dir, **extra):
    base = {"MIG_REQUEST": "req-0001", "MIG_SEQ": "1", "MIG_OP": "create", "MIG_CLOUD_TYPE": "local",
            "MIG_TOKEN": TOKEN, "MIG_SERVER": SERVER, "MIG_REPORT": REPORT,
            "MIG_STATE_DIR": str(state_dir),
            "MIG_TOFU_BIN": "/usr/local/bin/tofu", "MIG_TOFU_TEMPLATE_DIR": str(TOFU_DIR),
            "MIG_PREFLIGHT": "0"}
    base.update(extra)
    return {k: v for k, v in base.items() if v is not None}


CREATE_ARGS = ["--image", "img-1", "--flavor", "m1.small", "--network", "net-a"]


# --- the wiring: environment ---------------------------------------------------------------


def test_the_run_refuses_to_start_without_what_rest_api_must_set(state_dir):
    for missing in run.REQUIRED_ENV:
        with pytest.raises(run.ProvError) as ei:
            run.Context(env(state_dir, **{missing: None}), CREATE_ARGS)
        assert ei.value.exit_code == 2 and missing in ei.value.detail

    for bad, match in (({"MIG_OP": "reboot"}, "MIG_OP must be one of"),
                       ({"MIG_REQUEST": "no spaces here"}, "MIG_REQUEST"),
                       ({"MIG_SEQ": "01a"}, "MIG_SEQ"),
                       ({"MIG_CLOUD_TYPE": "../etc"}, "MIG_CLOUD_TYPE"),
                       ({"MIG_CLOUD_TYPE": "nosuch"}, "no usable OpenTofu template")):
        with pytest.raises(run.ProvError, match=match):
            run.Context(env(state_dir, **bad), CREATE_ARGS)


def test_a_create_needs_the_token_and_the_server_url_the_vm_will_use(state_dir):
    for bad in ({"MIG_TOKEN": None}, {"MIG_TOKEN": "short"}, {"MIG_TOKEN": "has space " + "x" * 20}):
        with pytest.raises(run.ProvError, match="MIG_TOKEN"):
            run.Context(env(state_dir, **bad), CREATE_ARGS)
    for bad in ({"MIG_SERVER": None}, {"MIG_SERVER": "mq.example"}):
        with pytest.raises(run.ProvError, match="MIG_SERVER"):
            run.Context(env(state_dir, **bad), CREATE_ARGS)
    # **보고용 URL 은 별개다.** MIG_SERVER 로 물러서지 않는다 — 물러서는 것이 2026-09-29 에
    # 고친 결함 자체다(한쪽 포트를 조용히 심고 VM 은 멀쩡해 보인다).
    for bad in ({"MIG_REPORT": None}, {"MIG_REPORT": "api.example"}):
        with pytest.raises(run.ProvError, match="MIG_REPORT"):
            run.Context(env(state_dir, **bad), CREATE_ARGS)
    # a destroy plants nothing, so it needs neither
    ctx = run.Context(env(state_dir, MIG_OP="destroy", MIG_TOKEN=None, MIG_SERVER=None,
                          MIG_REPORT=None), [])
    assert ctx.op == "destroy" and ctx.target == "local"


def test_openstack_is_refused_without_the_credential_rest_api_should_have_injected(state_dir):
    with pytest.raises(run.ProvError) as ei:
        run.Context(env(state_dir, MIG_CLOUD_TYPE="openstack"), CREATE_ARGS)
    assert ei.value.code == "credential_missing" and ei.value.exit_code == 2
    ctx = run.Context(env(state_dir, MIG_CLOUD_TYPE="openstack", **OS_ENV), CREATE_ARGS)
    assert ctx.template["resource_type"] == "openstack_compute_instance_v2"
    assert ctx.provider_env["OS_AUTH_TYPE"] == "v3applicationcredential"
    # a password never works by accident: the default mode still refuses it (§5.7)
    with pytest.raises(run.ProvError, match="application-credential mode"):
        run.Context(env(state_dir, MIG_CLOUD_TYPE="openstack", OS_PASSWORD="pw", **OS_ENV), CREATE_ARGS)


def test_the_state_directory_must_be_a_writable_mount(tmp_path):
    with pytest.raises(run.ProvError, match="not a directory"):
        run.Context(env(tmp_path / "nope"), CREATE_ARGS)
    if os.getuid() == 0:
        pytest.skip("root ignores the mode of a directory")
    ro = tmp_path / "ro"
    ro.mkdir(mode=0o500)
    with pytest.raises(run.ProvError, match="not writable"):
        run.Context(env(ro), CREATE_ARGS)


def test_only_one_container_may_work_on_one_state_directory(state_dir):
    ctx = run.Context(env(state_dir), CREATE_ARGS)
    fd = ctx.lock()
    try:
        other = subprocess.run(
            [sys.executable, "-c",
             "import sys; sys.path.insert(0, sys.argv[1]);\n"
             "from prov import run;\n"
             "sys.exit(run.main(sys.argv[3:], __import__('json').loads(sys.argv[2])))",
             str(ROOT), json.dumps(env(state_dir, MIG_SEQ="2")), *CREATE_ARGS],
            capture_output=True, text=True, timeout=120)
        assert other.returncode == run.EXIT_LOCKED, other.stdout + other.stderr
        body = json.loads((state_dir / "result.json").read_text())
        assert body["error"]["code"] == "state_locked" and body["error"]["retryable"] is True
    finally:
        os.close(fd)


def test_the_container_name_is_the_one_rest_api_gives_it():
    assert run.container_name("0f1e2d3c4b5a", "7") == "prov-0f1e2d3c-07"
    assert run.container_name("req-1", "12") == "prov-req-1-12"


# --- the specification: argv ---------------------------------------------------------------


def test_update_refuses_everything_that_is_not_an_in_place_change():
    for refused in (["--image", "other"], ["--network", "net-b"], ["--key-pair", "k"],
                    ["--boot-volume-gb", "40"], ["--availability-zone", "az2"], ["--config-drive"],
                    ["--image=other"]):
        with pytest.raises(run.ProvError) as ei:
            run.parse_args("update", refused)
        assert ei.value.code == "usage" and ei.value.exit_code == 2
        assert "decision 70" in ei.value.detail
    args = run.parse_args("update", ["--flavor", "m1.large", "--metadata", "role=db",
                                     "--unset-metadata", "old", "--tag", "t1", "--name", "vm-1"])
    assert args.flavor == "m1.large" and args.metadata == ["role=db"] and args.unset_metadata == ["old"]
    with pytest.raises(run.ProvError, match="unknown arguments"):
        run.parse_args("create", ["--nope"])
    # decision 72 leaves no force-unlock: the lock dies with the container that took it
    with pytest.raises(run.ProvError, match="unknown arguments"):
        run.parse_args("destroy", ["--force-unlock"])
    assert run.parse_args("destroy", ["--target", "local"]).target == "local"


def test_target_on_argv_may_only_agree_with_the_environment(state_dir):
    assert run.Context(env(state_dir), [*CREATE_ARGS, "--target", "local"]).target == "local"
    with pytest.raises(run.ProvError, match="contradicts"):
        run.Context(env(state_dir), [*CREATE_ARGS, "--target", "openstack"])


def test_boot_from_volume_needs_an_image_uuid(state_dir):
    ctx = run.Context(env(state_dir), [*CREATE_ARGS, "--boot-volume-gb", "40"])
    with pytest.raises(run.ProvError) as ei:
        run.do_create(ctx)
    assert ei.value.code == "usage" and "image UUID" in ei.value.detail


def test_a_create_checks_its_specification(state_dir):
    def fails(extra, match):
        ctx = run.Context(env(state_dir), extra)
        with pytest.raises(run.ProvError, match=match):
            run.do_create(ctx)

    fails(["--flavor", "m1.small", "--network", "n"], "--image is required")
    fails(["--image", "i", "--network", "n"], "--flavor is required")
    fails(["--image", "i", "--flavor", "f"], "--network is required")
    fails([*CREATE_ARGS, "--name", "not a name"], "--name")
    fails([*CREATE_ARGS, "--tag", "bad tag"], "--tag")
    fails([*CREATE_ARGS, "--boot-volume-gb", "-1"], "boot-volume-gb")


def test_metadata_keys_are_validated_and_the_mig_namespace_is_reserved():
    assert run._metadata_pairs(["role=db", "tier=1"]) == {"role": "db", "tier": "1"}
    assert run._metadata_pairs(["empty="]) == {"empty": ""}
    for bad in (["role"], ["mig_token=x"], ["MIG_server=x"], ["bad key=1"], [f"k={'x' * 256}"]):
        with pytest.raises(run.ProvError, match="usage|reserved"):
            run._metadata_pairs(bad)
    assert run._metadata_pairs(["mig_x=1"], allow_mig=True) == {"mig_x": "1"}


# --- what the VM is given (decision 73, §3.5) ------------------------------------------------


def test_user_data_carries_the_token_and_clears_a_restored_identity():
    provision = {"schema": "mig.prov.v1", "server_url": SERVER, "request": "req-0001"}
    rendered = run.render_user_data(TOKEN, provision)
    assert rendered.startswith("#cloud-config\n")
    # everything dynamic is base64, so no value can break out of the YAML (no PyYAML here)
    assert TOKEN not in rendered and "mq.example" not in rendered
    blobs = re.findall(r"content: ([A-Za-z0-9+/=]+)", rendered)
    assert len(blobs) == 2
    assert base64.b64decode(blobs[0]).decode() == TOKEN
    assert json.loads(base64.b64decode(blobs[1])) == provision
    assert "/opt/mig/agent/enroll_token" in rendered
    assert "/opt/mig/agent/provision.json" in rendered
    # §3.5 first layer: a disk restored from another VM must not keep its identity
    # 형식(따옴표 유무)이 아니라 동작을 본다 — shlex.quote 는 특수문자가 없으면 그대로 둔다
    rm_step = next(l for l in rendered.splitlines() if "rm -rf" in l)
    assert "/opt/mig/agent/credentials.json" in rm_step and "/opt/mig/agent/state" in rm_step
    # **--no-block 이 필수다.** 이 줄은 cloud-init 의 runcmd(=cloud-final) 안에서 도는데
    # mig-agent.service 가 After=cloud-final.service 라, 동기로 부르면 자기 자신을 기다린다
    # (2026-09-29 실사용 VM 실측: list-jobs 에 cloud-final running / mig-agent waiting).
    # `|| true` 와 다르다 — 큐잉이 실패하면 여전히 0 이 아닌 값을 낸다.
    assert "systemctl restart --no-block mig-agent.service" in rendered
    assert "systemctl restart mig-agent.service" not in rendered
    # SysV 는 systemd 를 안 거치니 동기 그대로다
    assert "/etc/init.d/mig-agent restart" in rendered


def test_the_metadata_second_path_uses_the_mig_keys():
    assert run.mig_metadata(TOKEN, SERVER, "req-1", "2") == {
        "mig_token": TOKEN, "mig_server": SERVER, "mig_request": "req-1", "mig_seq": "2"}


# --- the update guard (decision 70) ----------------------------------------------------------


def test_plan_guard_refuses_anything_that_is_not_an_update():
    def line(action, addr="openstack_compute_instance_v2.vm"):
        return json.dumps({"type": "planned_change",
                           "change": {"action": action, "resource": {"addr": addr}}})

    safe, planned = run.plan_is_safe("\n".join([line("update"), '{"type":"change_summary"}', "noise"]))
    assert safe is True and planned == ["update openstack_compute_instance_v2.vm"]
    assert run.plan_is_safe("") == (True, [])
    for action in ("replace", "delete", "create"):
        safe, planned = run.plan_is_safe("\n".join([line("update"), line(action)]))
        assert safe is False and planned == [f"{action} openstack_compute_instance_v2.vm"]


def test_update_checks_the_vm_id_again_after_apply():
    """The plan guard runs before apply and apply re-plans, so the result is verified too."""
    source = (ROOT / "prov" / "run.py").read_text()
    body = source[source.index("def do_update("):]
    assert "vm_id_before" in body and "vm_id_after" in body
    # a replacement must be recorded before the run fails, or the new VM leaks
    record = body.index("write_resources(kept)")
    fail = body.index('raise ProvError("unsafe_change"', record)
    assert record < fail


# --- failures: exit codes, result file, masking -----------------------------------------------


def test_a_tofu_failure_is_classified_into_the_documented_exit_codes():
    assert run.classify("apply", "Error acquiring the state lock") == ("state_locked", 4)
    for text in ("Authentication failed", "dial tcp 10.0.0.1:5000: connection refused",
                 "Quota exceeded for instances", "Expected HTTP response code [] but got 401"):
        code, exit_code = run.classify("apply", text)
        assert (code, exit_code) == ("cloud_api_error", 6), text
    # a wrong flavor is the caller's mistake, not the cloud's: plain 5, and no retry
    code, exit_code = run.classify("apply", 'Error: Invalid value for "flavor_name"')
    assert (code, exit_code) == ("tofu_apply_failed", 5)
    assert "cloud_api_error" in run.RETRYABLE and "tofu_apply_failed" not in run.RETRYABLE


def test_every_exit_writes_result_json_and_masks_the_secrets(state_dir):
    code = run.main(CREATE_ARGS, env(state_dir, MIG_TOKEN="short"))
    assert code == run.EXIT_USAGE
    body = json.loads((state_dir / "result.json").read_text())
    assert body["schema"] == "mig.prov.v1" and body["status"] == "error"
    assert body["request"] == "req-0001" and body["seq"] == "1" and body["op"] == "create"
    assert body["container"] == "prov-req-0001-01"
    assert body["exit_code"] == 2 and body["error"]["code"] == "usage"
    assert body["error"]["retryable"] is False
    assert body["started_at"].endswith("Z") and body["finished_at"].endswith("Z")

    masker = run.Masker()
    masker.add(TOKEN, "dummy-os-secret", "short", None)
    assert masker(f"token={TOKEN} secret=dummy-os-secret keep=short") == \
        "token=*** secret=*** keep=short"


def test_a_result_file_is_still_written_when_the_state_dir_is_the_only_thing_that_works(state_dir):
    """`MIG_OP` unset: rest-api still gets a readable answer instead of a bare exit code."""
    code = run.main([], {"MIG_STATE_DIR": str(state_dir), "MIG_PREFLIGHT": "0"})
    assert code == run.EXIT_USAGE
    body = json.loads((state_dir / "result.json").read_text())
    assert body["op"] == "unknown" and body["error"]["code"] == "usage"


def test_an_update_without_a_state_says_so_instead_of_creating_anything(state_dir):
    code = run.main([], env(state_dir, MIG_OP="update"))
    assert code == run.EXIT_USAGE
    body = json.loads((state_dir / "result.json").read_text())
    assert body["error"]["code"] == "not_provisioned"
    assert not (state_dir / "terraform.tfstate").exists()


def test_a_destroy_of_nothing_succeeds_so_a_compensation_can_run_twice(state_dir):
    assert run.main([], env(state_dir, MIG_OP="destroy")) == run.EXIT_OK
    body = json.loads((state_dir / "result.json").read_text())
    assert body["status"] == "ok" and body["result"]["destroyed"] == []
    assert "no resources" in body["result"]["note"]


# --- housekeeping ------------------------------------------------------------------------------


def test_the_program_uses_only_the_standard_library():
    for name in ("run.py", "preflight.py", "cloud.py", "__init__.py", "__main__.py"):
        source = (ROOT / "prov" / name).read_text()
        imported = {m.split(".")[0] for m in
                    re.findall(r"^(?:import|from)\s+([A-Za-z_][A-Za-z0-9_.]*)", source, re.M)}
        assert imported <= {"__future__", "argparse", "base64", "dataclasses", "errno", "fcntl",
                            "hashlib", "json", "os", "pathlib", "re", "shutil", "subprocess",
                            "shlex", "sys", "tempfile", "time", "typing"}, (name, imported)


def test_the_tofu_environment_never_enables_logging_and_points_at_the_local_state(state_dir):
    tofu = run.Tofu("/usr/local/bin/tofu", str(state_dir), {"OS_AUTH_URL": "https://k/v3"})
    assert tofu.state_path == str(state_dir / "terraform.tfstate")
    assert tofu.tf_dir == str(state_dir / "tf")
    assert tofu.env["TF_IN_AUTOMATION"] == "1" and tofu.env["TF_INPUT"] == "0"
    assert tofu.env["OS_AUTH_URL"] == "https://k/v3"
    # nothing of the old http backend survives, and no secret of this process leaks in
    assert not [k for k in tofu.env if k.startswith("TF_HTTP_")]
    assert "TF_LOG" not in tofu.env and "MIG_TOKEN" not in tofu.env
    assert run.LOCK_TIMEOUT == "-lock-timeout=60s"


def test_a_read_only_template_is_copied_into_a_writable_working_copy(tmp_path):
    source = tmp_path / "ro"
    shutil.copytree(TOFU_DIR / "local", source)
    for path in source.rglob("*"):
        os.chmod(path, 0o444)
    os.chmod(source, 0o555)
    try:
        run.copy_template(str(source), str(tmp_path / "tf"))
        (tmp_path / "tf" / ".terraform").mkdir()        # what `tofu init` needs to be able to do
        assert (tmp_path / "tf" / "main.tf").read_text()
    finally:
        os.chmod(source, 0o755)
        for path in source.rglob("*"):
            os.chmod(path, 0o644)


def test_the_tfvars_file_is_never_world_readable(tmp_path):
    run.write_tfvars(str(tmp_path), {"enroll_token": TOKEN})
    path = Path(tmp_path) / run.TFVARS_FILE
    assert oct(path.stat().st_mode)[-3:] == "600"
    assert json.loads(path.read_text())["enroll_token"] == TOKEN


# --- the specification rest-api leaves in /state ---------------------------------------------


def _spec(**over):
    base = {"schema": run.SPEC_SCHEMA, "target": "local", "op": "create",
            "image_id": "11111111-2222-3333-4444-555555555555", "flavor_name": "m1.small",
            "networks": ["net-a"]}
    base.update(over)
    return {k: v for k, v in base.items() if v is not None}


def _write_spec(state_dir, spec):
    (state_dir / run.SPEC_FILE).write_text(json.dumps(spec))


def test_a_specification_file_replaces_the_command_line(state_dir):
    _write_spec(state_dir, _spec(name="vm-7", security_groups=["default"], tags=["prod"],
                                metadata={"role": "db"}, boot_volume_gb=40, config_drive=True,
                                timeouts={"create": "90m"}))
    ctx = run.Context(env(state_dir), [])
    assert ctx.spec is not None and ctx.timeouts == {"create": "90m"}
    args = ctx.args
    assert args.name == "vm-7" and args.flavor == "m1.small"
    assert args.image == "11111111-2222-3333-4444-555555555555"
    assert args.network == ["net-a"] and args.security_group == ["default"]
    assert args.tag == ["prod"] and args.metadata == ["role=db"]
    assert args.boot_volume_gb == 40 and args.config_drive is True


def test_a_specification_and_command_line_arguments_are_never_mixed(state_dir):
    """Two sources for one specification is a silent way to build the wrong VM."""
    _write_spec(state_dir, _spec())
    with pytest.raises(run.ProvError, match="cannot be given as well"):
        run.Context(env(state_dir), ["--flavor", "m1.large"])
    # --target and --local-out are about this run, not about the VM, so they still pass
    ctx = run.Context(env(state_dir), ["--target", "local", "--local-out", str(state_dir)])
    assert ctx.args.flavor == "m1.small"


def test_a_specification_that_does_not_match_its_container_is_refused(state_dir):
    for spec, match in (
        (_spec(schema="mig.prov.spec.v2"), "schema must be"),
        (_spec(op="destroy"), "but MIG_OP"),
        (_spec(target="openstack"), "but MIG_CLOUD_TYPE"),
        # a typo that is ignored silently builds the wrong VM
        (_spec(flavour_name="m1.small"), "unknown keys"),
        # data_volumes 는 아는 키가 됐다(2026-09-29) — 대신 모양이 틀리면 막힌다
        (_spec(data_volumes={"size_gb": 100}), "must be a list of objects"),
        (_spec(data_volumes=["100"]), "must be a list of objects"),
        (_spec(data_volumes=[{"size_gb": 100, "type": "ssd"}]), "모르는 키"),
        (_spec(data_volumes=[{"size_gb": "100"}]), "size_gb 는 정수"),
        # 크기 범위는 Context 가 아니라 create 검증에서 본다 —
        # test_data_volume_arguments_are_checked 가 덮는다
        # agent 는 아는 키가 됐다 — 대신 짝이 안 맞으면 막힌다(§증분 D)
        (_spec(agent={"bundle_url": "https://x/y.tgz", "bundle_hash": "x"}), "모르는 키"),
        (_spec(boot_volume_precreate="yes"), "must be true or false"),
        (_spec(image_id="i", image_name="ubuntu"), "not both"),
        (_spec(flavor_id="22222222-3333-4444-5555-666666666666"), "not both"),
        (_spec(networks="net-a"), "must be a list of strings"),
        (_spec(metadata=["role=db"]), "metadata must be an object"),
        (_spec(config_drive="yes"), "must be true or false"),
        (_spec(boot_volume_gb="40"), "must be a whole number"),
        (_spec(timeouts={"reboot": "10m"}), "is not one of"),
        (_spec(timeouts={"create": "90"}), "must look like"),
        (_spec(timeouts={"create": "600m"}), "must be 10m..180m"),
    ):
        _write_spec(state_dir, spec)
        with pytest.raises(run.ProvError, match=match) as ei:
            run.Context(env(state_dir), [])
        assert ei.value.exit_code == 2, spec

    (state_dir / run.SPEC_FILE).write_text("{not json")
    with pytest.raises(run.ProvError, match="not valid JSON"):
        run.Context(env(state_dir), [])


def test_a_specification_goes_through_the_same_checks_a_command_line_does(state_dir):
    """The file is translated into arguments, so it can never reach further than a shell could."""
    _write_spec(state_dir, _spec(name="no spaces allowed"))
    with pytest.raises(run.ProvError, match="--name"):
        run.Context(env(state_dir), []).args and run.do_create(run.Context(env(state_dir), []))

    # decision 70 still applies to an update that arrives as a file
    _write_spec(state_dir, {"schema": run.SPEC_SCHEMA, "target": "local", "op": "update",
                            "flavor_name": "m1.large", "name": "vm-1"})
    ctx = run.Context(env(state_dir, MIG_OP="update", MIG_SEQ="2"), [])
    assert ctx.args.flavor == "m1.large" and ctx.args.name == "vm-1"
    _write_spec(state_dir, {"schema": run.SPEC_SCHEMA, "target": "local", "op": "update",
                            "networks": ["net-b"]})
    with pytest.raises(run.ProvError, match="unknown keys"):
        run.Context(env(state_dir, MIG_OP="update", MIG_SEQ="2"), [])


def test_destroy_ignores_a_leftover_specification(state_dir):
    """destroy takes nothing; a spec file from the create must not change that."""
    _write_spec(state_dir, _spec())
    ctx = run.Context(env(state_dir, MIG_OP="destroy", MIG_SEQ="3", MIG_TOKEN=None), [])
    assert ctx.spec is None and ctx.timeouts == {}


# --- 증분 D: agent 자동 설치 (user_data) ---------------------------------------------------

BUNDLE = {"bundle_url": "https://mgmt.example/download/mig-agent-2.0.0.tgz",
          "bundle_sha256": "a" * 64}


def test_user_data_installs_the_agent_on_a_bare_os_but_not_on_a_restored_disk():
    """현장 이미지는 agent 가 없는 맨 OS 다. 복원 디스크에는 원본의 agent 가 이미 있다.

    같은 스크립트가 둘 다 처리해야 한다 — 프로비저닝은 어느 쪽인지 모른다.
    """
    rendered = run.render_user_data("tok", {"schema": "x"}, agent=BUNDLE,
                                    report_url="https://mgmt.example:3000")

    # 이미 설치돼 있으면 내려받지 않는다(멱등). 이 게이트가 복원 디스크를 지킨다
    assert "test -x /opt/mig/agent/bin/mig-agent ||" in rendered
    assert BUNDLE["bundle_url"] in rendered
    # 해시 대조는 선택이 아니다 — 번들이 http 로 올 수 있고 무결성 장치가 이것뿐이다
    assert f"{BUNDLE['bundle_sha256']}  /tmp/mig-agent.tgz" in rendered
    assert "sha256sum -c -" in rendered
    # curl 이 없는 이미지가 있다
    assert "wget -qO" in rendered
    # 토큰은 인자로 넘기지 않는다 — ps 에 노출된다. agent 가 메타데이터에서 읽는다
    assert "--from-metadata" in rendered and "--token" not in rendered
    assert "--report-url" in rendered and "https://mgmt.example:3000" in rendered

    # 설치 단계가 신원 삭제보다 먼저다: 새로 깐 VM 에는 지울 것이 없고,
    # 복원본에는 반드시 지워야 할 것이 있다
    assert rendered.index("test -x") < rendered.index("rm -rf")


def test_user_data_without_a_bundle_is_what_it_was_before():
    """번들 배포 위치가 아직 미정이다. spec 에 agent 가 없으면 설치 단계가 빠질 뿐이다."""
    rendered = run.render_user_data("tok", {"schema": "x"})
    assert "test -x" not in rendered and "sha256sum" not in rendered
    assert "rm -rf" in rendered and "mig-agent" in rendered


def test_the_restart_does_not_swallow_its_own_failure():
    """CentOS 6 에는 systemd 가 없다. `|| true` 를 쓰면 VM 은 정상으로 보고되고 agent 만 안 뜬다."""
    rendered = run.render_user_data("tok", {"schema": "x"})
    restart = next(l for l in rendered.splitlines() if "restart" in l)
    # systemd 가 **돌고 있는지**를 본다. 바이너리 존재만 보면 컨테이너에서 D-Bus 로 죽는다
    assert "/run/systemd/system" in restart
    assert "command -v systemctl" in restart
    # SysV 는 init 스크립트를 직접 부른다 — `service` 래퍼는 최소 이미지에 없다
    assert "/etc/init.d/mig-agent restart" in restart
    assert "|| true" not in restart                   # 실패를 삼키지 않는다


def test_a_bundle_url_without_its_hash_is_refused(state_dir):
    """해시 없이 받으면 무엇을 설치했는지 알 수 없다 — "설치했다" 보다 나쁘다."""
    base = {"schema": run.SPEC_SCHEMA, "target": "local", "op": "create",
            "image_id": "11111111-2222-3333-4444-555555555555",
            "flavor_name": "m1.small", "networks": ["net-a"]}
    for bad, match in (
        ({"bundle_url": BUNDLE["bundle_url"]}, "함께 준다"),
        ({"bundle_sha256": BUNDLE["bundle_sha256"]}, "함께 준다"),
        ({"bundle_url": "not-a-url", "bundle_sha256": BUNDLE["bundle_sha256"]}, "http\\(s\\) URL"),
        ({"bundle_url": BUNDLE["bundle_url"], "bundle_sha256": "A" * 64}, "hex 64자"),
    ):
        (state_dir / run.SPEC_FILE).write_text(json.dumps({**base, "agent": bad}))
        ctx = run.Context(env(state_dir), [])
        with pytest.raises(run.ProvError, match=match):
            run.do_create(ctx)


def test_the_bundle_cannot_be_planted_on_a_running_vm():
    """설치는 첫 부팅에만 일어난다. update 로 다시 심을 수 없다."""
    for refused in (["--agent-bundle-url", "https://x/y"], ["--agent-bundle-sha256", "b" * 64]):
        with pytest.raises(run.ProvError, match="decision 70"):
            run.parse_args("update", refused)


def test_data_volumes_become_attach_order_and_resource_rows(state_dir):
    """복구용 디스크는 **마지막**이어야 한다 — source 디스크의 장치 순서가 어긋나면 안 된다."""
    _write_spec(state_dir, _spec(data_volumes=[{"size_gb": 50, "volume_type": "ssd"},
                                               {"size_gb": 20}]))
    ctx = run.Context(env(state_dir), [])
    assert ctx.args.data_volume == ["50:ssd", "20"]

    volumes = run._data_volumes(ctx.args.data_volume)
    assert volumes == [{"size_gb": 50, "volume_type": "ssd"}, {"size_gb": 20, "volume_type": ""}]

    # resources.json: 원소마다 한 행. 없으면 destroy 로 지울 근거가 없어 고아 볼륨이 된다.
    rows = run.dependent_rows(ctx, {"data_volume_ids": ["vol-a", "vol-b"]})
    data = [r for r in rows if r["resource_type"].endswith("volume_v3")
            or r["resource_type"] == "terraform_data"]
    assert [r["resource_id"] for r in data] == ["vol-a", "vol-b"]
    assert [r["attributes"]["index"] for r in data] == [0, 1]
    assert data[1]["address"].endswith("[1]")

    # 빈 목록은 "기능을 쓰지 않았다" 다 — 행이 생기지 않는다
    assert run.dependent_rows(ctx, {"data_volume_ids": []}) == []
    assert run.dependent_rows(ctx, {}) == []


def test_data_volume_arguments_are_checked(state_dir):
    for items, match in (
        (["abc"], "SIZE\\[:TYPE\\]"),
        (["-1"], "SIZE\\[:TYPE\\]"),
        (["0"], "must be 1..65536"),
        (["65537"], "must be 1..65536"),
        (["20:bad type!"], "--data-volume type"),
        ([str(i + 1) for i in range(run.MAX_DATA_VOLUMES + 1)], "limited to"),
    ):
        with pytest.raises(run.ProvError, match=match) as ei:
            run._data_volumes(items)
        assert ei.value.exit_code == 2, items


def test_data_volumes_cannot_be_changed_on_a_running_vm():
    """개수를 바꾸면 create/delete 가 계획된다 — plan 단계까지 가기 전에 막는다."""
    assert "--data-volume" in run.UPDATE_REFUSED
    assert "data_volumes" not in run.SPEC_KEYS["update"]


def test_the_two_urls_the_agent_needs_are_kept_apart(state_dir):
    """agent 는 명령을 MQ 에서 받고 보고는 rest-api 로 보낸다 — 서비스도 포트도 다르다.

    2026-09-29 까지 `run.py` 는 `MIG_SERVER` 를 두 자리에 모두 심었다. 어느 포트를 넣어도
    한쪽이 틀리는데, 증상이 비대칭이라 위험했다 — rest-api 포트를 넣으면 **등록이 되어
    프로비저닝이 성공으로 보고되고** 나중에 명령만 영영 안 내려간다.
    """
    ctx = run.Context(env(state_dir), CREATE_ARGS)
    assert ctx.server_url == SERVER and ctx.report_url == REPORT
    assert ctx.server_url != ctx.report_url

    # 메타데이터 문서: cloud-init 이 없는 게스트는 이것만 보고 두 값을 갈라야 한다
    meta = run.mig_metadata(TOKEN, ctx.server_url, ctx.request, ctx.seq, report_url=ctx.report_url)
    assert meta["mig_server"] == SERVER      # install.sh -> command_url
    assert meta["mig_report"] == REPORT      # install.sh -> report_url

    # user_data 의 설치 명령에는 **보고용** 주소가 들어간다
    body = run.render_user_data(TOKEN, {"schema": run.SCHEMA},
                                agent={"bundle_url": "https://x/y.tgz",
                                       "bundle_sha256": "a" * 64},
                                report_url=ctx.report_url)
    assert f"--report-url {REPORT}" in body
    assert f"--report-url {SERVER}" not in body


def test_metadata_omits_the_report_url_when_there_is_none(state_dir):
    """`mig_report` 가 없으면 install.sh 가 report_url 설정을 건너뛴다 — 빈 값을 심지 않는다."""
    meta = run.mig_metadata(TOKEN, SERVER, "req-0001", "1")
    assert "mig_report" not in meta


def test_tls_settings_reach_the_provider_as_tfvars_not_environment(state_dir):
    """공급자는 인증은 OS_* 에서 읽지만 **OS_INSECURE·OS_CACERT 는 읽지 않는다**(3.4.0 실측).

    2026-09-29: `OS_INSECURE=true` 를 환경에 넣고 apply 하면 여전히
    `x509: certificate signed by unknown authority` 로 죽고, provider 블록에
    `insecure = true` 를 쓰면 같은 호출이 Keystone 까지 가서 401 을 받았다. DB 칼럼부터
    컨테이너 환경까지 모든 고리가 정상이었는데 아무도 그 값을 읽지 않았던 것이다.
    """
    ctx = run.Context(env(state_dir), CREATE_ARGS)
    # local 타겟에는 자격증명이 없다 — provider_env 를 직접 세워 변환만 본다
    ctx.provider_env = {"OS_INSECURE": "true"}
    assert run.tls_tfvars(ctx) == {"insecure": True, "cacert_file": ""}

    for raw in ("1", "TRUE", " yes "):
        ctx.provider_env = {"OS_INSECURE": raw}
        assert run.tls_tfvars(ctx)["insecure"] is True, raw
    for raw in ("", "0", "false", "no"):
        ctx.provider_env = {"OS_INSECURE": raw}
        assert run.tls_tfvars(ctx)["insecure"] is False, raw

    ctx.provider_env = {"OS_CACERT": "/etc/mig/ca.pem"}
    assert run.tls_tfvars(ctx) == {"insecure": False, "cacert_file": "/etc/mig/ca.pem"}

    # 아무것도 없으면 검증을 켠 채로 둔다 — 조용히 끄는 것이 최악이다
    ctx.provider_env = {}
    assert run.tls_tfvars(ctx) == {"insecure": False, "cacert_file": ""}


def test_every_provisioned_vm_gets_a_password_login(state_dir):
    """사용자 지시(2026-09-29): 프로비저닝된 VM 은 암호로 접속 가능해야 한다.

    첫 실기동에서 VM 은 떴는데 `key_pair` 가 없어 아무도 들어갈 수 없었고, agent 가 왜 등록을
    못 했는지 설명할 로그(/var/log/cloud-init-output.log)에 닿지 못했다.
    """
    body = run.render_user_data(TOKEN, {"schema": run.SCHEMA})

    # cloud-init 이 배포판별 sshd 설정을 고치고 재시작까지 한다 — 손으로 건드리지 않는다
    assert "\nssh_pwauth: true\n" in body
    # 기본값이 disable_root: true 라 끄지 않으면 root 암호를 걸어도 SSH 가 막힌다
    assert "\ndisable_root: false\n" in body

    steps = [line for line in body.splitlines() if line.startswith("  - ['sh'")]
    # **맨 앞이어야 한다.** 뒤의 단계가 실패해도 사람이 들어가 원인을 볼 수 있어야 한다
    assert "chpasswd" in steps[0], steps[0]
    assert run.CONSOLE_PASSWORD in steps[0]
    for name in run.CONSOLE_ACCOUNTS:
        assert name in steps[0], name
    # 없는 계정은 건너뛴다(cloud-init 의 chpasswd 모듈은 모르는 계정에 모듈 전체가 실패한다)
    assert 'id \\"$u\\"' in steps[0]      # JSON 인용 안에서 이스케이프된 모양
    assert "root" == run.CONSOLE_ACCOUNTS[0], "root 는 항상 있으니 먼저 온다"


def test_user_data_installs_the_remote_repository_client(state_dir):
    """저장소는 설계상 client VM **밖**에 있고 벤더 프로그램이 직접 마운트한다.

    그런데 클라우드 이미지에는 `mount.nfs`·`mount.cifs` 가 없다(2026-09-29 실측). 즉 별도
    저장소 설계가 client VM 에 그 패키지를 요구하는데 넣는 주체가 제품에 없었다 — 시험이
    저장소를 VM 자기 디스크에 두는 지름길을 써서 지금까지 안 보였다.
    """
    body = run.render_user_data(TOKEN, {"schema": run.SCHEMA},
                               agent={"bundle_url": "https://x/y.tgz",
                                      "bundle_sha256": "a" * 64})
    steps = [line for line in body.splitlines() if line.startswith("  - ['sh'")]

    # 암호가 맨 앞, 그다음이 백그라운드 apt 끄기, 그다음이 저장소 클라이언트, 그다음이 번들 설치.
    # **백그라운드 apt 끄기가 저장소 클라이언트(우리 apt-get)보다 앞이다** — unattended-upgrades
    # 가 먼저 꺼져야 우리 apt-get 과 dpkg 잠금 경합이 줄고, recoveryready 가 `/` 를 복사할 때
    # 커널 자동설치가 끼어들어 벤더 cp 를 죽이는 레이스가 없어진다(2026-10-18 실측).
    assert "chpasswd" in steps[0], steps[0]
    assert "apt-daily-upgrade.timer" in steps[1] and "unattended-upgrades" in steps[1], steps[1]
    assert "nfs-common" in steps[2] and "nfs-utils" in steps[2], steps[2]
    assert "install.sh install" in steps[3], steps[3]

    # 백그라운드 apt 끄기는 **맨 OS 에서만** 돈다 — 복원 디스크엔 원본 agent 가 있어 건너뛴다
    assert f"test -x {run.AGENT_BIN}" in steps[1], steps[1]
    # CLAUDE.md §8: systemctl 유무가 아니라 /run/systemd/system 으로 가린다
    assert "[ -d /run/systemd/system ]" in steps[1], steps[1]
    # stop 은 --no-block — cloud-final 안에서 90초(TimeoutStopSec) 멈추지 않게. mask 가 먼저다
    assert "stop --no-block" in steps[1], steps[1]
    assert steps[1].index("mask") < steps[1].index("stop --no-block"), steps[1]
    # 다른 배포판엔 그 unit 들이 없어 조용히 실패한다
    assert "2>/dev/null" in steps[1]
    # best-effort 단계라 종료 0 으로 끝낸다(방어적) — mask 가 먼저라 뒤의 stop 은 이미 0 을
    # 내지만, systemd 판이 다르거나 mask 가 실패하는 가장자리에서 cloud-init 로그에 실패로
    # 오인되지 않게 상태만 0 으로 못박는다
    assert steps[1].rstrip().endswith('|| true"]'), steps[1]

    # 배포판 분기: 세 패키지 관리자 전부
    for mgr in run.NFS_PACKAGES:
        assert f"command -v {mgr}" in steps[2], mgr
    # cifs 도 함께 — center_repository.nType 이 cifs(20·22)와 nfs(21·23)를 모두 받는다
    assert "cifs-utils" in steps[2]

    # **치명으로 다루지 않는다.** 폐쇄망도 있고 저장소가 local 이면 필요 없다 — 대신 경고를 남긴다
    assert "WARNING" in steps[2]
    assert "no known package manager" in steps[2]
