"""Tokens, devices, password change, operator reset and account deletion."""

import base64
import os

import pytest

from conftest import API, DAY, Harness, b64, new_library_id
from lcp_sync import ops


def new_credentials() -> dict:
    return {
        "new_salt": b64(os.urandom(16)),
        "new_auth_key": b64(os.urandom(32)),
        "new_wrapped_key": b64(os.urandom(60)),
    }


def test_requests_without_a_valid_token_are_refused(harness: Harness) -> None:
    for headers in ({}, {"Authorization": "Bearer lcps_forged"}, {"Authorization": "Basic abc"}):
        response = harness.client.get(f"{API}/libraries", headers=headers)
        assert response.status_code == 401
        assert response.json() == {"error": "unauthorized"}


def test_token_is_stored_only_as_a_digest(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    with harness.connect() as conn:
        dump = "\n".join(conn.iterdump())
    assert account.token not in dump
    assert account.token.removeprefix("lcps_") not in dump


def test_token_idle_expiry(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    harness.clock.advance(89 * DAY)
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200
    harness.clock.advance(89 * DAY)
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200
    harness.clock.advance(90 * DAY + 1)
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401


def test_token_absolute_expiry(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    for _ in range(12):
        harness.clock.advance(30 * DAY)
        assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200
    harness.clock.advance(6 * DAY)
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401


def test_last_used_is_updated_at_most_daily(harness: Harness) -> None:
    account = harness.register("fictional-ada")

    def last_used() -> float:
        with harness.connect() as conn:
            return conn.execute("SELECT last_used_at FROM devices WHERE device_id = ?", (account.device_id,)).fetchone()[0]

    start = last_used()
    harness.clock.advance(3600)
    harness.client.get(f"{API}/devices", headers=account.headers)
    assert last_used() == start
    harness.clock.advance(DAY)
    harness.client.get(f"{API}/devices", headers=account.headers)
    assert last_used() == harness.clock()


def test_logout_revokes_only_the_calling_token(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    second = harness.login(account).json()["token"]
    assert harness.client.post(f"{API}/auth/logout", headers=account.headers).status_code == 204
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401
    devices = harness.client.get(f"{API}/devices", headers={"Authorization": f"Bearer {second}"})
    assert devices.status_code == 200
    assert len(devices.json()["devices"]) == 1


def test_devices_list_marks_the_current_device(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    harness.login(account)
    devices = harness.client.get(f"{API}/devices", headers=account.headers).json()["devices"]
    assert len(devices) == 2
    current = [device for device in devices if device["current"]]
    assert [device["device_id"] for device in current] == [account.device_id]
    assert set(devices[0]) == {"device_id", "name", "created_at", "last_used_at", "current"}


def test_revoking_a_device_needs_the_auth_key(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    other = harness.login(account).json()
    path = f"{API}/devices/{other['device_id']}/revoke"
    assert harness.client.post(path, json={}, headers=account.headers).status_code == 400
    wrong = harness.client.post(path, json={"auth_key": b64(os.urandom(32))}, headers=account.headers)
    assert wrong.status_code == 403
    assert harness.client.get(f"{API}/devices", headers={"Authorization": f"Bearer {other['token']}"}).status_code == 200
    right = harness.client.post(path, json={"auth_key": b64(account.auth_key)}, headers=account.headers)
    assert right.status_code == 204
    assert harness.client.get(f"{API}/devices", headers={"Authorization": f"Bearer {other['token']}"}).status_code == 401


def test_password_change_revokes_every_token_and_issues_a_new_one(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    other = harness.login(account).json()["token"]
    body = {"current_auth_key": b64(account.auth_key), **new_credentials()}
    wrong = harness.client.post(
        f"{API}/account/password", json={**body, "current_auth_key": b64(os.urandom(32))}, headers=account.headers
    )
    assert wrong.status_code == 403
    response = harness.client.post(f"{API}/account/password", json=body, headers=account.headers)
    assert response.status_code == 200
    data = response.json()
    assert base64.b64decode(data["wrapped_key"]) == base64.b64decode(body["new_wrapped_key"])
    assert base64.b64decode(data["recovery_wrapped_key"]) == account.recovery_wrapped_key
    for token in (account.token, other):
        assert harness.client.get(f"{API}/devices", headers={"Authorization": f"Bearer {token}"}).status_code == 401
    fresh = {"Authorization": f"Bearer {data['token']}"}
    assert len(harness.client.get(f"{API}/devices", headers=fresh).json()["devices"]) == 1
    assert harness.login(account).status_code == 401
    salt = harness.client.post(f"{API}/auth/prelogin", json={"username": account.username}).json()["salt"]
    assert salt == body["new_salt"]
    relog = harness.login(account, auth_key=base64.b64decode(body["new_auth_key"]))
    assert relog.status_code == 200


def test_password_change_rejects_unknown_fields(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    body = {"current_auth_key": b64(account.auth_key), **new_credentials(), "recovery_wrapped_key": b64(os.urandom(60))}
    response = harness.client.post(f"{API}/account/password", json=body, headers=account.headers)
    assert response.status_code == 400


def test_operator_reset_completion(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    with harness.connect() as conn:
        code = ops.create_reset(conn, account.username, "fictional check: video call", now=harness.clock())
    harness.remember(code)
    body = {"reset_code": code, **new_credentials()}
    response = harness.client.post(f"{API}/auth/reset", json=body)
    assert response.status_code == 200
    data = response.json()
    assert data["user_id"] == account.user_id
    assert base64.b64decode(data["recovery_wrapped_key"]) == account.recovery_wrapped_key
    assert base64.b64decode(data["wrapped_key"]) == base64.b64decode(body["new_wrapped_key"])
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401
    assert harness.client.post(f"{API}/auth/reset", json={**body, **new_credentials()}).status_code == 403
    assert harness.login(account, auth_key=base64.b64decode(body["new_auth_key"])).status_code == 200


def test_reset_codes_expire_after_a_day(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    with harness.connect() as conn:
        code = ops.create_reset(conn, account.username, "fictional check", now=harness.clock())
    harness.clock.advance(DAY + 1)
    assert harness.client.post(f"{API}/auth/reset", json={"reset_code": code, **new_credentials()}).status_code == 403


def test_reset_create_needs_a_known_user_and_identity_note(harness: Harness) -> None:
    harness.register("fictional-ada")
    with harness.connect() as conn:
        with pytest.raises(ops.OperatorError):
            ops.create_reset(conn, "fictional-nobody", "check", now=harness.clock())
        with pytest.raises(ops.OperatorError):
            ops.create_reset(conn, "fictional-ada", "  ", now=harness.clock())


def test_account_deletion_needs_auth_key_and_username(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    path = f"{API}/account/delete"
    wrong_name = harness.client.post(path, json={"auth_key": b64(account.auth_key), "username": "fictional-bo"}, headers=account.headers)
    wrong_key = harness.client.post(path, json={"auth_key": b64(os.urandom(32)), "username": account.username}, headers=account.headers)
    assert wrong_name.status_code == wrong_key.status_code == 403
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200


def test_account_deletion_hold_cancel_and_purge(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    harness.backup(account, library_id)
    response = harness.client.post(
        f"{API}/account/delete", json={"auth_key": b64(account.auth_key), "username": account.username}, headers=account.headers
    )
    assert response.status_code == 202
    assert response.json()["delete_due_at"] == harness.clock() + 7 * DAY
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 401
    held = harness.login(account)
    assert held.status_code == 403
    assert held.json() == {"error": "account_pending_deletion"}

    with harness.connect() as conn:
        assert ops.cancel_delete(conn, account.username) is True
    assert harness.login(account).status_code == 200

    token = harness.login(account).json()["token"]
    harness.client.post(
        f"{API}/account/delete",
        json={"auth_key": b64(account.auth_key), "username": account.username},
        headers={"Authorization": f"Bearer {token}"},
    )
    with harness.connect() as conn:
        harness.clock.advance(7 * DAY - 1)
        assert ops.purge_due(conn, harness.config, now=harness.clock()) == []
        harness.clock.advance(2)
        assert ops.purge_due(conn, harness.config, now=harness.clock()) == [account.username]
        for table in ("users", "devices", "libraries", "blobs", "generations", "generation_blobs"):
            assert conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0
    assert not (harness.config.data_dir / "blobs" / account.user_id).exists()
    salt = harness.client.post(f"{API}/auth/prelogin", json={"username": account.username}).json()["salt"]
    assert base64.b64decode(salt) != account.salt
