"""Authenticated encryption of secrets at rest (AES-256-GCM).

Used for values the server must be able to read back in plaintext. The
2026-09-18 redesign removed every such column from the MQ (agent secrets,
connector configuration and OpenTofu state all moved to rest-api or to
tofu-prov), so nothing in the current schema is encrypted with this. It is
kept because ``MIG_SECRET_KEY`` is still part of the deployment contract and
the next thing that needs a secret at rest should use this and not invent its
own format.

Token format (ASCII)::

    migenc1.<kid>.<base64url(nonce12 || ciphertext || tag16)>

``kid`` is the first 8 hex chars of ``sha256("mig-secretbox-kid\\0" || key)`` so
rows encrypted under a previous key remain decryptable during rotation
(``MIG_SECRET_KEYS_PREVIOUS``) and can be found with ``needs_rotation``.

The caller passes ``aad`` (associated data) that binds a ciphertext to its row
identity (e.g. the agent id): copying an encrypted value into another row makes
decryption fail.
"""

from __future__ import annotations

import base64
import hashlib
import os

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

VERSION = "migenc1"
NONCE_BYTES = 12
KEY_BYTES = 32


class DecryptError(ValueError):
    """Ciphertext is malformed, was encrypted with an unknown key, or was tampered with."""


def key_id(key: bytes) -> str:
    return hashlib.sha256(b"mig-secretbox-kid\0" + key).hexdigest()[:8]


def _b64e(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64d(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class SecretBox:
    def __init__(self, primary_key: bytes, previous_keys: tuple[bytes, ...] | list[bytes] = ()):
        for key in (primary_key, *previous_keys):
            if len(key) != KEY_BYTES:
                raise ValueError(f"secret keys must be {KEY_BYTES} bytes")
        self._primary_kid = key_id(primary_key)
        self._keys: dict[str, AESGCM] = {self._primary_kid: AESGCM(primary_key)}
        for key in previous_keys:
            self._keys.setdefault(key_id(key), AESGCM(key))

    @property
    def primary_kid(self) -> str:
        return self._primary_kid

    def encrypt(self, plaintext: bytes, aad: bytes) -> str:
        nonce = os.urandom(NONCE_BYTES)
        sealed = self._keys[self._primary_kid].encrypt(nonce, plaintext, aad)
        return f"{VERSION}.{self._primary_kid}.{_b64e(nonce + sealed)}"

    def decrypt(self, token: str, aad: bytes) -> bytes:
        try:
            version, kid, body = token.split(".", 2)
        except (AttributeError, ValueError):
            raise DecryptError("malformed ciphertext") from None
        if version != VERSION:
            raise DecryptError("unsupported ciphertext version")
        aead = self._keys.get(kid)
        if aead is None:
            raise DecryptError("ciphertext encrypted with unknown key")
        try:
            raw = _b64d(body)
        except (ValueError, TypeError):
            raise DecryptError("malformed ciphertext") from None
        if len(raw) < NONCE_BYTES + 16:
            raise DecryptError("malformed ciphertext")
        try:
            return aead.decrypt(raw[:NONCE_BYTES], raw[NONCE_BYTES:], aad)
        except InvalidTag:
            raise DecryptError("ciphertext authentication failed") from None

    def needs_rotation(self, token: str) -> bool:
        parts = token.split(".", 2)
        return len(parts) != 3 or parts[1] != self._primary_kid
