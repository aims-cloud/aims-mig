"""Pure (no DB) tests for core/auth.py and core/secretbox.py.

``auth.py`` is down to tokens and API keys. The HMAC signing, nonce,
fingerprint and enrollment-token tests that used to live here were removed
with the code; their **expected values are preserved below** so rest-api can
reimplement the scheme and check itself against the same numbers.
"""

from __future__ import annotations

import hashlib
import hmac
import os

import pytest

from mig_mq_server.core import auth
from mig_mq_server.core.secretbox import DecryptError, SecretBox

# --- preserved vectors of the removed agent-identity scheme ------------------
#
# The scheme itself is gone from ``auth.py``. These numbers are kept because a
# port to rest-api has to land on the same bytes, and they are recomputed below
# rather than merely quoted - a stale constant would otherwise sit here unnoticed.
#
# Signing string: six lines joined by "\n", no trailing newline.
#   METHOD \n TARGET \n TS \n NONCE \n hex(sha256(BODY)) \n FINGERPRINT
# An absent fingerprint header is the empty string, so the last line is empty.
# sig = HMAC-SHA256(key=<the zms_ secret as UTF-8>, msg=<that string>), lower hex.
VEC_SECRET = "zms_" + "A" * 43
VEC_AGENT_ID = "2f1d6c1e-0000-4000-8000-000000000001"
VEC_TS = "1800000000"
VEC_NONCE = "nonce-0123456789abcd"
VEC_BODY = b'{"x":1}'
VEC_FINGERPRINT = "smbios_uuid=" + "a" * 64 + ",mac=" + "b" * 64

# component_hash(kind, raw) = sha256("zm-fp-v1:" + kind + ":" + normalize(kind, raw))
FP_SCHEME = "zm-fp-v1"


def _string_to_sign(method: str, target: str, body: bytes, fingerprint: str) -> str:
    return "\n".join(
        [method, target, VEC_TS, VEC_NONCE, hashlib.sha256(body).hexdigest(), fingerprint]
    )


def _sign(method: str, target: str, body: bytes, fingerprint: str) -> str:
    msg = _string_to_sign(method, target, body, fingerprint).encode()
    return hmac.new(VEC_SECRET.encode(), msg, hashlib.sha256).hexdigest()


def _component_hash(kind: str, normalized: str) -> str:
    return hashlib.sha256(f"{FP_SCHEME}:{kind}:{normalized}".encode()).hexdigest()


# --- tokens ------------------------------------------------------------------


def test_token_format_and_hash():
    tok = auth.generate_token(auth.API_KEY_PREFIX)
    assert tok.startswith("mgt_") and auth.is_well_formed_token(tok, "mgt_")
    assert not auth.is_well_formed_token(tok, "mgx_")   # a token is bound to its own prefix
    assert auth.hash_token(tok) == hashlib.sha256(tok.encode()).hexdigest()
    assert auth.generate_token(auth.API_KEY_PREFIX) != tok
    assert auth.token_hint(tok, auth.API_KEY_PREFIX) == tok[:10]


def test_token_body_is_43_url_safe_chars():
    body = auth.generate_token("x_")[2:]
    assert len(body) == 43 and set(body) <= set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")


@pytest.mark.parametrize("value", [
    None, 123, "", "mgt_", "mgt_short", "mgt_" + "A" * 42, "mgt_" + "A" * 44, "mgt_" + "A" * 42 + "!",
])
def test_malformed_tokens_rejected(value):
    assert not auth.is_well_formed_token(value, "mgt_")


def test_only_one_token_prefix_is_left():
    """The enrollment, agent-secret, job-token and runner prefixes died with their features."""
    for gone in ("ENROLL_TOKEN_PREFIX", "AGENT_SECRET_PREFIX", "JOB_TOKEN_PREFIX", "RUNNER_TOKEN_PREFIX"):
        assert not hasattr(auth, gone), gone
    assert auth.API_KEY_PREFIX == "mgt_"


def test_the_hmac_and_fingerprint_scheme_is_gone():
    for gone in ("sign_request", "verify_signature", "string_to_sign", "compute_signature", "parse_authorization",
                 "consume_nonce", "component_hash", "compare_fingerprint", "parse_fingerprint",
                 "issue_agent_secret", "authenticate_agent_request", "consume_enrollment_token"):
        assert not hasattr(auth, gone), gone


def test_request_signature_vectors_for_the_port_to_rest_api():
    """The code is deleted; the numbers must not be."""
    # A - no fingerprint header, so the last line of the signing string is empty
    assert _sign("POST", "/agent/v1/events", VEC_BODY, "") == (
        "3512c80c18f57c8a8ce926abede5f04bafbe40d937e4912f1371d5a2624eb65f"
    )
    # B - same request with the fingerprint header; a relay swapping it breaks the signature
    assert _sign("POST", "/agent/v1/events", VEC_BODY, VEC_FINGERPRINT) == (
        "8909264c9a802f8f0eedf32fd2f3f426a55135a31727701917da7f3daaf5c742"
    )
    # C - GET with a query string and no body; the query is signed, so ?after= cannot be swapped
    assert _sign("GET", "/agent/v1/inbox?after=7&wait=0", b"", VEC_FINGERPRINT) == (
        "68ba7bedc87e09bbd2c190c9b56d4e7ee0ba5dd9e177e6f640d83205685a7c47"
    )
    assert hashlib.sha256(VEC_BODY).hexdigest() == (
        "5041bf1f713df204784353e82f6a4a535931cb64f1f4b4a5aeaffcb720918b22"
    )
    assert hashlib.sha256(b"").hexdigest() == (
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    )
    assert _string_to_sign("POST", "/agent/v1/events", VEC_BODY, "").endswith("\n")
    assert VEC_AGENT_ID.count("-") == 4


def test_machine_fingerprint_component_vectors():
    """Normalisation is per kind; the hash covers the scheme tag and the kind."""
    assert _component_hash("smbios_uuid", "4c4c4544004235108051b7c04f4e3632") == (
        "1bbee9cc6819ec5b129b21a14331b44a9967ccf577f89cba488603fb9bb32014"
    )
    assert _component_hash("mac", "005056aabb01") == (
        "ba2678e201ab87898de04bd80cfeda34da5ed255352db1d8e4351e011697b64f"
    )
    # disk_serial keeps its case; the other two are lowercased
    assert _component_hash("disk_serial", "6000c29aabbccdd") == (
        "aca94a93f4a058c0eab06ab64069590f14b544303d6e812ef7887d0207616291"
    )


# --- time --------------------------------------------------------------------


def test_utc_datetime_is_naive_utc():
    dt = auth.utc_datetime(1_800_000_000)
    assert dt.tzinfo is None and dt.year == 2027 and dt.month == 1


# --- api roles ---------------------------------------------------------------


def test_role_hierarchy():
    assert auth.role_allows("admin", "operator")
    assert auth.role_allows("admin", "readonly")
    assert auth.role_allows("operator", "operator")
    assert auth.role_allows("operator", "readonly")
    assert not auth.role_allows("readonly", "operator")
    assert not auth.role_allows("operator", "admin")
    assert not auth.role_allows("root", "readonly")
    assert not auth.role_allows("admin", "superuser")


def test_issue_api_key_rejects_an_unknown_role():
    with pytest.raises(ValueError):
        auth.issue_api_key(None, name="x", role="root")


def test_api_key_name_pattern():
    for ok in ("a", "ops-admin", "rest_api.1", "a@b", "A" * 128):
        assert auth.API_KEY_NAME_RE.match(ok), ok
    for bad in ("", "-lead", "has space", "A" * 129):
        assert not auth.API_KEY_NAME_RE.match(bad), bad


# --- secretbox ---------------------------------------------------------------


def test_secretbox_rotation_and_tamper():
    old, new = os.urandom(32), os.urandom(32)
    token = SecretBox(old).encrypt(b"payload", b"aad")
    rotated = SecretBox(new, [old])
    assert rotated.decrypt(token, b"aad") == b"payload"
    assert rotated.needs_rotation(token)
    with pytest.raises(DecryptError):
        SecretBox(new).decrypt(token, b"aad")
    body = token.rsplit(".", 1)
    flipped = body[0] + "." + ("A" if body[1][0] != "A" else "B") + body[1][1:]
    with pytest.raises(DecryptError):
        rotated.decrypt(flipped, b"aad")


def test_secretbox_aad_is_binding():
    box = SecretBox(os.urandom(32))
    token = box.encrypt(b"payload", b"context-a")
    assert box.decrypt(token, b"context-a") == b"payload"
    with pytest.raises(DecryptError):
        box.decrypt(token, b"context-b")
