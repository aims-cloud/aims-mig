"""What a cloud credential on a ``tofu-prov`` container may be (§5.7, decision 67).

The rule moved here from ``core/connectors.py`` when the credential stopped travelling
through a claim response and started arriving as ``OS_*`` on the container.

Since 2026-09-22 a user name and password is accepted too, because the field deployment
has nothing else - but **only when ``OS_AUTH_TYPE=v3password`` says so.** The property
these tests defend is not "no passwords ever"; it is **"a password never works by
accident"**: a stray ``OS_PASSWORD`` in the default mode still fails closed, and the two
modes never half-mix.
"""

from __future__ import annotations

import pytest

from prov import cloud

OS_ENV = {"OS_AUTH_URL": "https://keystone.example:5000/v3",
          "OS_APPLICATION_CREDENTIAL_ID": "ac-id",
          "OS_APPLICATION_CREDENTIAL_SECRET": "dummy-os-secret"}
PEM = "-----BEGIN CERTIFICATE-----\nZHVtbXk=\n-----END CERTIFICATE-----\n"


PW_ENV = {"OS_AUTH_TYPE": "v3password",
          "OS_AUTH_URL": "https://keystone.example:5000",
          "OS_USERNAME": "zconverter", "OS_PASSWORD": "dummy-os-password",
          "OS_USER_DOMAIN_NAME": "Default", "OS_PROJECT_ID": "68b2848a827b4940a409b1b094c7d566"}


def test_openstack_accepts_only_an_application_credential():
    assert cloud.is_cloud("openstack") and not cloud.is_cloud("local")
    got = cloud.check_env("openstack", {**OS_ENV, "OS_AUTH_URL": OS_ENV["OS_AUTH_URL"] + "/",
                                        "OS_REGION_NAME": "RegionOne", "OS_INTERFACE": "internal"})
    assert got == {"OS_AUTH_URL": "https://keystone.example:5000/v3",
                   "OS_AUTH_TYPE": "v3applicationcredential",
                   "OS_APPLICATION_CREDENTIAL_ID": "ac-id",
                   "OS_APPLICATION_CREDENTIAL_SECRET": "dummy-os-secret",
                   "OS_REGION_NAME": "RegionOne", "OS_INTERFACE": "internal"}

    # The default mode is unchanged: anything naming a *user* is refused, and the error
    # says how to ask for password auth on purpose rather than leaving it a mystery.
    for refused in ("OS_PASSWORD", "OS_USERNAME", "OS_USER_NAME", "OS_TOKEN", "OS_PROJECT_ID",
                    "OS_TENANT_NAME", "OS_APPLICATION_CREDENTIAL_NAME", "OS_USER_DOMAIN_NAME"):
        with pytest.raises(cloud.CredentialError, match="application-credential mode"):
            cloud.check_env("openstack", {**OS_ENV, refused: "x"})
    with pytest.raises(cloud.CredentialError, match="v3password"):
        cloud.check_env("openstack", {**OS_ENV, "OS_PASSWORD": "x"})


def test_a_password_works_only_when_it_is_asked_for_by_name():
    """The field openrc (`/root/aims-migration-openrc.sh`) has no application credential."""
    got = cloud.check_env("openstack", {**PW_ENV, "OS_PROJECT_NAME": "aims-migration",
                                        "OS_PROJECT_DOMAIN_ID": "default",
                                        "OS_REGION_NAME": "RegionOne", "OS_INTERFACE": "public",
                                        "OS_IDENTITY_API_VERSION": "3"})
    assert got["OS_AUTH_TYPE"] == "v3password"
    assert got["OS_USERNAME"] == "zconverter" and got["OS_PASSWORD"] == "dummy-os-password"
    assert got["OS_PROJECT_ID"] == "68b2848a827b4940a409b1b094c7d566"
    assert got["OS_PROJECT_NAME"] == "aims-migration" and got["OS_PROJECT_DOMAIN_ID"] == "default"
    assert got["OS_USER_DOMAIN_NAME"] == "Default" and got["OS_IDENTITY_API_VERSION"] == "3"
    # the application credential is not smuggled along
    assert "OS_APPLICATION_CREDENTIAL_ID" not in got

    # the same variables without the auth type are the old refusal — this is the guard
    with pytest.raises(cloud.CredentialError, match="application-credential mode"):
        cloud.check_env("openstack", {k: v for k, v in PW_ENV.items() if k != "OS_AUTH_TYPE"})
    # and the masker must cover the password, or it leaks into result.json
    assert "dummy-os-password" in cloud.secrets(PW_ENV)


def test_the_two_auth_modes_never_half_mix():
    for refused in ("OS_TOKEN", "OS_APPLICATION_CREDENTIAL_ID", "OS_APPLICATION_CREDENTIAL_SECRET",
                    "OS_APPLICATION_CREDENTIAL_NAME", "OS_TENANT_NAME"):
        with pytest.raises(cloud.CredentialError, match="password mode"):
            cloud.check_env("openstack", {**PW_ENV, refused: "x"})
    with pytest.raises(cloud.CredentialError, match="OS_AUTH_TYPE must be one of"):
        cloud.check_env("openstack", {**OS_ENV, "OS_AUTH_TYPE": "v2password"})


def test_a_password_without_a_scope_is_refused():
    """A token with no project scope fails later in a way that reads like a permission bug."""
    for missing in ("OS_USERNAME", "OS_PASSWORD"):
        with pytest.raises(cloud.CredentialError, match="password auth needs"):
            cloud.check_env("openstack", {k: v for k, v in PW_ENV.items() if k != missing})
    # no user domain
    with pytest.raises(cloud.CredentialError, match="OS_USER_DOMAIN_NAME or OS_USER_DOMAIN_ID"):
        cloud.check_env("openstack", {k: v for k, v in PW_ENV.items() if k != "OS_USER_DOMAIN_NAME"})
    # no project at all
    with pytest.raises(cloud.CredentialError, match="needs a project scope"):
        cloud.check_env("openstack", {k: v for k, v in PW_ENV.items() if k != "OS_PROJECT_ID"})
    # a project *name* is only unique inside its domain
    scoped_by_name = {k: v for k, v in PW_ENV.items() if k != "OS_PROJECT_ID"}
    with pytest.raises(cloud.CredentialError, match="only unique inside its domain"):
        cloud.check_env("openstack", {**scoped_by_name, "OS_PROJECT_NAME": "aims-migration"})


def test_a_missing_or_malformed_credential_is_refused():
    for key in cloud.OPENSTACK_REQUIRED:
        # OS_AUTH_URL 은 모드를 가리기 전에 보므로 메시지가 단수형이다 — 둘 다 잡는다.
        with pytest.raises(cloud.CredentialError, match="did not put (it|them)"):
            cloud.check_env("openstack", {k: v for k, v in OS_ENV.items() if k != key})
    for bad in ({"OS_AUTH_URL": "keystone.example"},
                {"OS_AUTH_URL": "https://k/" + "x" * 512},
                {"OS_APPLICATION_CREDENTIAL_ID": "not a valid id"},
                {"OS_APPLICATION_CREDENTIAL_SECRET": "x" * 1025},
                {"OS_AUTH_TYPE": "password"},
                {"OS_IDENTITY_API_VERSION": "2"},
                {"OS_REGION_NAME": "a b"},
                {"OS_INTERFACE": "sideways"},
                {"OS_INSECURE": "maybe"}):
        with pytest.raises(cloud.CredentialError):
            cloud.check_env("openstack", {**OS_ENV, **bad})


def test_the_ca_is_a_mounted_file_not_env_text(tmp_path):
    pem = tmp_path / "os-cacert.pem"
    pem.write_text(PEM)
    got = cloud.check_env("openstack", {**OS_ENV, "OS_CACERT": str(pem)})
    assert got["OS_CACERT"] == str(pem)

    with pytest.raises(cloud.CredentialError, match="absolute path"):
        cloud.check_env("openstack", {**OS_ENV, "OS_CACERT": "os-cacert.pem"})
    with pytest.raises(cloud.CredentialError, match="not readable"):
        cloud.check_env("openstack", {**OS_ENV, "OS_CACERT": str(tmp_path / "nope.pem")})
    junk = tmp_path / "junk.pem"
    junk.write_text("not a pem")
    with pytest.raises(cloud.CredentialError, match="not a PEM"):
        cloud.check_env("openstack", {**OS_ENV, "OS_CACERT": str(junk)})
    big = tmp_path / "big.pem"
    big.write_text(PEM + "A" * (64 * 1024))
    with pytest.raises(cloud.CredentialError, match="bytes"):
        cloud.check_env("openstack", {**OS_ENV, "OS_CACERT": str(big)})


def test_insecure_and_a_ca_contradict_each_other(tmp_path):
    pem = tmp_path / "ca.pem"
    pem.write_text(PEM)
    assert cloud.check_env("openstack", {**OS_ENV, "OS_INSECURE": "true"})["OS_INSECURE"] == "true"
    assert "OS_INSECURE" not in cloud.check_env("openstack", {**OS_ENV, "OS_INSECURE": "0"})
    with pytest.raises(cloud.CredentialError, match="contradict"):
        cloud.check_env("openstack", {**OS_ENV, "OS_INSECURE": "1", "OS_CACERT": str(pem)})


def test_a_credential_less_target_needs_nothing_and_gets_nothing():
    assert cloud.check_env("local", {}) == {}
    # even if the environment happens to carry OS_* (a careless caller), `local` passes none on
    assert cloud.provider_env("local", OS_ENV) == {}


def test_the_masker_gets_both_secret_bearing_variables():
    assert sorted(cloud.secrets(OS_ENV)) == ["ac-id", "dummy-os-secret"]
    assert cloud.secrets({}) == []
