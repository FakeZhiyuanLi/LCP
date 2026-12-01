"""Tokens, one-time codes, fake prelogin salts and bounded Argon2id hashing."""

import hashlib
import hmac
import os
import secrets
import threading
from collections.abc import Iterator
from contextlib import contextmanager

from argon2 import PasswordHasher, Type
from argon2.exceptions import InvalidHashError, VerificationError, VerifyMismatchError

from .config import Argon2Params

TOKEN_PREFIX = "lcps_"
SALT_BYTES = 16
AUTH_KEY_BYTES = 32
MAX_WRAPPED_KEY_BYTES = 256
LOGIN_MARKER_PREFIX = "lcpm_"


class HasherBusy(Exception):
    """No hashing slot this request may use is free."""


def new_token() -> str:
    return TOKEN_PREFIX + secrets.token_urlsafe(32)


def token_digest(token: str) -> bytes:
    return hashlib.sha256(token.encode()).digest()


def new_code() -> str:
    return secrets.token_urlsafe(16)


def code_hash(code: str) -> bytes:
    return hashlib.sha256(code.encode()).digest()


def new_login_marker() -> str:
    return LOGIN_MARKER_PREFIX + secrets.token_urlsafe(32)


def new_device_id() -> str:
    return secrets.token_hex(16)


def fake_salt(server_secret: bytes, username: str) -> bytes:
    return hmac.new(server_secret, username.encode(), hashlib.sha256).digest()[:SALT_BYTES]


class Hasher:
    """Argon2id over received auth keys, at most two at a time across the process.

    One slot is general. The other is reserved for trusted requests (a token holder
    confirming a sensitive action, or a login with a recent login marker), so a flood
    of anonymous requests cannot keep a returning student from signing in.
    """

    def __init__(self, params: Argon2Params) -> None:
        self._hasher = PasswordHasher(
            time_cost=params.time_cost,
            memory_cost=params.memory_cost_kib,
            parallelism=params.parallelism,
            hash_len=32,
            salt_len=16,
            type=Type.ID,
        )
        self.general = threading.BoundedSemaphore(1)
        self.reserved = threading.BoundedSemaphore(1)
        self._dummy = self._hasher.hash(os.urandom(AUTH_KEY_BYTES))

    def hash(self, auth_key: bytes, *, trusted: bool = False) -> str:
        with self._slot(trusted):
            return self._hasher.hash(auth_key)

    def verify(self, stored: str | None, auth_key: bytes, *, trusted: bool = False) -> bool:
        """Verify against the stored hash, or a dummy hash so unknown users cost the same."""
        with self._slot(trusted):
            try:
                matched = self._hasher.verify(stored or self._dummy, auth_key)
            except (VerifyMismatchError, VerificationError, InvalidHashError):
                return False
            return matched and stored is not None

    @contextmanager
    def _slot(self, trusted: bool) -> Iterator[None]:
        candidates = (self.general, self.reserved) if trusted else (self.general,)
        for semaphore in candidates:
            if semaphore.acquire(blocking=False):
                try:
                    yield
                finally:
                    semaphore.release()
                return
        raise HasherBusy()
