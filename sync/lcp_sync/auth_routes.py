"""Accounts: prelogin, register, login, logout, reset, password change, deletion and devices."""

import sqlite3

from fastapi import APIRouter, Depends, Request, Response
from pydantic import BaseModel, ConfigDict, Field

from . import agent_grants, db, security, store
from .ids import is_hex_id, is_username
from .store import Principal, UserStore
from .web import (
    PREFIX,
    ApiError,
    auth_key,
    database,
    encode_key,
    hash_key,
    principal,
    require_auth_key,
    salt,
    services,
    spend_hash_budget,
    user_store,
    verify_key,
    wrapped_key,
)

router = APIRouter(prefix=PREFIX)

SECRET = Field(max_length=1024)
CODE = Field(max_length=64)
DEVICE_NAME = Field(default="Mac", min_length=1, max_length=100)


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class PreloginBody(Strict):
    username: str = Field(max_length=64)


class RegisterBody(Strict):
    invite_code: str = CODE
    user_id: str = Field(max_length=64)
    username: str = Field(max_length=64)
    auth_key: str = SECRET
    salt: str = SECRET
    wrapped_key: str = SECRET
    recovery_wrapped_key: str = SECRET
    device_name: str = DEVICE_NAME


class LoginBody(Strict):
    username: str = Field(max_length=64)
    auth_key: str = SECRET
    device_name: str = DEVICE_NAME
    login_marker: str | None = Field(default=None, max_length=128)


class AuthKeyBody(Strict):
    auth_key: str = SECRET


class DeleteAccountBody(Strict):
    auth_key: str = SECRET
    username: str = Field(max_length=64)


class PasswordBody(Strict):
    current_auth_key: str = SECRET
    new_salt: str = SECRET
    new_auth_key: str = SECRET
    new_wrapped_key: str = SECRET


class ResetBody(Strict):
    reset_code: str = CODE
    new_salt: str = SECRET
    new_auth_key: str = SECRET
    new_wrapped_key: str | None = Field(default=None, max_length=1024)  # omitted: recover with the recovery secret


def _username(value: str) -> str:
    if not is_username(value):
        raise ApiError(400, "invalid_request")
    return value


@router.post("/auth/prelogin")
def prelogin(body: PreloginBody, request: Request, conn: sqlite3.Connection = Depends(database)) -> dict:
    svc = services(request)
    username = _username(body.username)
    fake = security.fake_salt(svc.secret, username)  # computed for every request
    real = store.stored_salt(conn, username)
    return {"salt": encode_key(real if real is not None else fake)}


@router.post("/auth/register", status_code=201)
def register(body: RegisterBody, request: Request, conn: sqlite3.Connection = Depends(database)) -> dict:
    svc = services(request)
    if not is_hex_id(body.user_id):
        raise ApiError(400, "invalid_request")
    username = _username(body.username)
    key, user_salt = auth_key(body.auth_key), salt(body.salt)
    wrap, recovery = wrapped_key(body.wrapped_key), wrapped_key(body.recovery_wrapped_key)
    now = svc.now()
    spend_hash_budget(svc, request, conn)
    kind = store.invite_kind(conn, body.invite_code, now)  # cheap checks before hashing
    if kind is None:
        raise ApiError(403, "invalid_invite")
    regular_open = bool(svc.config.privacy_notice_url)
    if kind == "regular" and not regular_open:
        raise ApiError(403, "invites_disabled")
    auth_hash = hash_key(svc, key)
    try:
        issued = store.register_user(
            conn,
            invite_code=body.invite_code,
            regular_invites_open=regular_open,
            user_id=body.user_id,
            username=username,
            salt=user_salt,
            auth_hash=auth_hash,
            wrapped_key=wrap,
            recovery_wrapped_key=recovery,
            quota_bytes=svc.config.quota_bytes,
            device_name=body.device_name,
            now=now,
        )
    except store.InvalidCode:
        raise ApiError(403, "invalid_invite") from None
    except store.Conflict as conflict:
        raise ApiError(403 if conflict.code == "invites_disabled" else 409, conflict.code) from None
    request.state.user_id = body.user_id
    return {
        "token": issued.token,
        "device_id": issued.device_id,
        "user_id": body.user_id,
        "login_marker": store.issue_login_marker(conn, body.user_id, now),
        "server_epoch": db.effective_epoch(conn, body.user_id),
    }


@router.post("/auth/login")
def login(body: LoginBody, request: Request, conn: sqlite3.Connection = Depends(database)) -> dict:
    svc = services(request)
    username = _username(body.username)
    key = auth_key(body.auth_key)
    now = svc.clock()
    # A device that signed in before skips the per-username backoff and may use the
    # reserved hashing slot, so an attack on this username cannot lock its student out.
    trusted = store.login_marker_valid(conn, username, body.login_marker, svc.now())
    pair_key = svc.throttle.key(username, request.client.host if request.client else None)
    account_key = svc.throttle.account_key(username)
    wait = svc.throttle.retry_after(conn, pair_key, now)
    if not trusted:
        wait = max(wait, svc.throttle.retry_after(conn, account_key, now))
    if wait:
        raise ApiError(429, "slow_down", headers={"Retry-After": str(wait)})
    spend_hash_budget(svc, request, conn)
    record = store.login_record(conn, username)
    if not verify_key(svc, record["auth_hash"] if record else None, key, trusted=trusted):
        svc.throttle.record_failure(conn, pair_key, now)
        svc.throttle.record_failure(conn, account_key, now)
        raise ApiError(401, "invalid_credentials")
    svc.throttle.clear(conn, pair_key)
    svc.throttle.clear(conn, account_key)
    if record["delete_due_at"] is not None:
        raise ApiError(403, "account_pending_deletion")
    issued = store.issue_login_token(conn, record["user_id"], body.device_name, svc.now())
    request.state.user_id = record["user_id"]
    return {
        "token": issued.token,
        "device_id": issued.device_id,
        "user_id": record["user_id"],
        "wrapped_key": encode_key(record["wrapped_key"]),
        "recovery_wrapped_key": encode_key(record["recovery_wrapped_key"]),
        "login_marker": store.issue_login_marker(conn, record["user_id"], svc.now()),
        "server_epoch": db.effective_epoch(conn, record["user_id"]),
    }


@router.post("/auth/logout", status_code=204)
def logout(who: Principal = Depends(principal), users: UserStore = Depends(user_store)) -> Response:
    users.revoke_device(who.device_id)
    return Response(status_code=204)


@router.post("/auth/reset")
def complete_reset(body: ResetBody, request: Request, conn: sqlite3.Connection = Depends(database)) -> dict:
    svc = services(request)
    key, new_salt = auth_key(body.new_auth_key), salt(body.new_salt)
    wrap = wrapped_key(body.new_wrapped_key) if body.new_wrapped_key is not None else None
    spend_hash_budget(svc, request, conn)
    if not store.reset_is_open(conn, body.reset_code, svc.now()):  # cheap check before hashing
        raise ApiError(403, "invalid_reset_code")
    auth_hash = hash_key(svc, key)
    try:
        result = store.complete_reset(
            conn, code=body.reset_code, salt=new_salt, auth_hash=auth_hash, wrapped_key=wrap, now=svc.now()
        )
    except store.InvalidCode:
        raise ApiError(403, "invalid_reset_code") from None
    except store.Conflict as conflict:
        raise ApiError(403, conflict.code) from None
    request.state.user_id = result.user_id
    return {
        "token": result.issued.token,
        "device_id": result.issued.device_id,
        "user_id": result.user_id,
        "wrapped_key": encode_key(result.wrapped_key),
        "recovery_wrapped_key": encode_key(result.recovery_wrapped_key),
        "login_marker": store.issue_login_marker(conn, result.user_id, svc.now()),
        "server_epoch": db.effective_epoch(conn, result.user_id),
    }


@router.get("/account")
def account(users: UserStore = Depends(user_store)) -> dict:
    return users.account()


@router.post("/account/password")
def change_password(
    body: PasswordBody, request: Request, who: Principal = Depends(principal), users: UserStore = Depends(user_store)
) -> dict:
    svc = services(request)
    credentials = require_auth_key(svc, users, who, body.current_auth_key)
    key, new_salt, wrap = auth_key(body.new_auth_key), salt(body.new_salt), wrapped_key(body.new_wrapped_key)
    auth_hash = hash_key(svc, key, trusted=True)  # the caller holds a token and the current key
    try:
        issued, recovery = users.change_credentials(
            expected_hash=credentials["auth_hash"],
            salt=new_salt,
            auth_hash=auth_hash,
            wrapped_key=wrap,
            device_id=who.device_id,
            now=svc.now(),
        )
    except store.Conflict as conflict:
        raise ApiError(409, conflict.code) from None
    return {
        "token": issued.token,
        "device_id": issued.device_id,
        "wrapped_key": encode_key(wrap),
        "recovery_wrapped_key": encode_key(recovery),
    }


@router.post("/account/delete", status_code=202)
def delete_account(
    body: DeleteAccountBody, request: Request, who: Principal = Depends(principal), users: UserStore = Depends(user_store)
) -> dict:
    svc = services(request)
    credentials = require_auth_key(svc, users, who, body.auth_key)
    if body.username != credentials["username"]:
        raise ApiError(403, "invalid_credentials")
    now = svc.now()
    # Agent grants, tokens and shared cue text go now, not after the 7-day hold.
    remove_agent_access = lambda conn: agent_grants.remove_all(conn, svc.config.share_root, users.user_id, now)  # noqa: E731
    due = users.request_deletion(now, also=remove_agent_access)
    db.checkpoint(users.conn)  # withdrawn share text leaves the WAL too
    return {"delete_due_at": due}


@router.get("/devices")
def devices(who: Principal = Depends(principal), users: UserStore = Depends(user_store)) -> dict:
    return {"devices": users.devices(who.device_id)}


@router.post("/devices/{device_id}/revoke", status_code=204)
def revoke_device(
    device_id: str,
    body: AuthKeyBody,
    request: Request,
    who: Principal = Depends(principal),
    users: UserStore = Depends(user_store),
) -> Response:
    require_auth_key(services(request), users, who, body.auth_key)
    if not is_hex_id(device_id) or not users.revoke_device(device_id):
        raise ApiError(404, "not_found")
    return Response(status_code=204)
