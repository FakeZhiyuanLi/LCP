"""Request plumbing shared by the routers: services, errors, dependencies and decoding."""

import base64
import binascii
import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

from fastapi import Depends, Request

from . import db, security
from .config import Config
from .security import Hasher, HasherBusy
from .store import Principal, UserStore, authenticate_token
from .throttle import SENSITIVE_REVOKE_AFTER, Throttle

PREFIX = "/api/sync/v1"
MAX_TOKEN_LENGTH = 128


class ApiError(Exception):
    def __init__(self, status: int, code: str, headers: dict[str, str] | None = None, **extra: object) -> None:
        super().__init__(code)
        self.status = status
        self.code = code
        self.headers = headers
        self.extra = extra


@dataclass
class Services:
    config: Config
    clock: Callable[[], float]
    free_fraction: Callable[[Path], float]
    hasher: Hasher
    throttle: Throttle
    secret: bytes

    def now(self) -> int:
        return int(self.clock())


def services(request: Request) -> Services:
    return request.app.state.services


def database(request: Request) -> Iterator[sqlite3.Connection]:
    conn = db.connect(services(request).config)
    try:
        yield conn
    finally:
        conn.close()


def principal(request: Request, conn: sqlite3.Connection = Depends(database)) -> Principal:
    scheme, _, token = request.headers.get("authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not token.startswith(security.TOKEN_PREFIX) or len(token) > MAX_TOKEN_LENGTH:
        raise ApiError(401, "unauthorized")
    found = authenticate_token(conn, token, services(request).now())
    if found is None:
        raise ApiError(401, "unauthorized")
    request.state.user_id = found.user_id
    return found


def user_store(who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)) -> UserStore:
    return UserStore(conn, who.user_id)


def decode_key(value: str, *, size: int | None = None, max_size: int | None = None, min_size: int = 1) -> bytes:
    """Strict base64 with an exact size or a size range; never echoes the value."""
    try:
        data = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError):
        raise ApiError(400, "invalid_request") from None
    if size is not None and len(data) != size:
        raise ApiError(400, "invalid_request")
    if max_size is not None and not min_size <= len(data) <= max_size:
        raise ApiError(400, "invalid_request")
    return data


def encode_key(data: bytes) -> str:
    return base64.b64encode(data).decode()


def auth_key(value: str) -> bytes:
    return decode_key(value, size=security.AUTH_KEY_BYTES)


def salt(value: str) -> bytes:
    return decode_key(value, size=security.SALT_BYTES)


def wrapped_key(value: str) -> bytes:
    return decode_key(value, min_size=28, max_size=security.MAX_WRAPPED_KEY_BYTES)


def hash_key(svc: Services, key: bytes, *, trusted: bool = False) -> str:
    try:
        return svc.hasher.hash(key, trusted=trusted)
    except HasherBusy:
        raise ApiError(429, "busy", headers={"Retry-After": "1"}) from None


def verify_key(svc: Services, stored: str | None, key: bytes, *, trusted: bool = False) -> bool:
    try:
        return svc.hasher.verify(stored, key, trusted=trusted)
    except HasherBusy:
        raise ApiError(429, "busy", headers={"Retry-After": "1"}) from None


def spend_hash_budget(svc: Services, request: Request, conn: sqlite3.Connection) -> None:
    """Per-client-prefix budget for requests that hash (login, register, reset)."""
    wait = svc.throttle.spend(conn, request.client.host if request.client else None, svc.clock())
    if wait:
        raise ApiError(429, "slow_down", headers={"Retry-After": str(wait)})


def require_auth_key(svc: Services, store: UserStore, who: Principal, value: str) -> sqlite3.Row:
    """Sensitive actions: verify the current auth key, with backoff per user before hashing.

    A failure is recorded and returns 403; SENSITIVE_REVOKE_AFTER consecutive
    failures also revoke the calling token. Success clears the counter.
    """
    key = auth_key(value)
    throttle_key = svc.throttle.user_key(store.user_id)
    now = svc.clock()
    wait = svc.throttle.retry_after(store.conn, throttle_key, now)
    if wait:
        raise ApiError(429, "slow_down", headers={"Retry-After": str(wait)})
    credentials = store.credentials()
    if not verify_key(svc, credentials["auth_hash"], key, trusted=True):  # a token holder
        failures = svc.throttle.record_failure(store.conn, throttle_key, now)
        if failures >= SENSITIVE_REVOKE_AFTER:
            store.revoke_device(who.device_id)
        raise ApiError(403, "invalid_credentials")
    svc.throttle.clear(store.conn, throttle_key)
    return credentials
