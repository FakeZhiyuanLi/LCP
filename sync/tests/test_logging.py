"""Logs carry route templates, user IDs, status codes and sizes, and never a secret or blob ID."""

import logging
import os

import pytest

from conftest import API, Harness, b64, blob_bytes, new_library_id
from lcp_sync import ops

CLIENT_LOGGERS = ("httpx", "httpcore")


def server_log_text(caplog: pytest.LogCaptureFixture) -> str:
    lines = []
    for record in caplog.records:
        if record.name.startswith(CLIENT_LOGGERS):
            continue
        lines.append(record.getMessage())
        if record.exc_text:
            lines.append(record.exc_text)
    return "\n".join(lines)


def test_full_flow_logs_no_secret_or_blob_id(harness: Harness, caplog: pytest.LogCaptureFixture) -> None:
    caplog.set_level(logging.DEBUG)
    client = harness.client
    alice = harness.register("fictional-alice")
    harness.client.post(f"{API}/auth/prelogin", json={"username": alice.username})
    second = harness.login(alice).json()
    harness.remember(second["token"], second["login_marker"])
    harness.login(alice, auth_key=os.urandom(32))
    library_id = new_library_id()
    ids = harness.backup(alice, library_id)
    client.post(f"{API}/libraries/{library_id}/blobs/missing", json={"ids": ids}, headers=alice.headers)
    client.get(f"{API}/libraries/{library_id}/blobs/{ids[1]}", headers=alice.headers)
    client.head(f"{API}/libraries/{library_id}/blobs/{ids[1]}", headers=alice.headers)
    client.get(f"{API}/libraries/{library_id}/generations", headers=alice.headers)
    client.get(f"{API}/libraries", headers=alice.headers)
    bad_id, bad_body = blob_bytes("mismatch")
    harness.put_blob(alice, library_id, b"different bytes", blob_id=bad_id)
    invalid = harness.register_body("fictional-carol")
    invalid["salt"] = b64(os.urandom(3))
    harness.remember(invalid["auth_key"], invalid["wrapped_key"], invalid["invite_code"])
    client.post(f"{API}/auth/register", json=invalid)
    client.post(f"{API}/devices/{second['device_id']}/revoke", json={"auth_key": b64(alice.auth_key)}, headers=alice.headers)
    new_key = os.urandom(32)
    new_wrap = os.urandom(60)
    harness.remember(new_key, new_wrap)
    changed = client.post(
        f"{API}/account/password",
        json={"current_auth_key": b64(alice.auth_key), "new_salt": b64(os.urandom(16)), "new_auth_key": b64(new_key), "new_wrapped_key": b64(new_wrap)},
        headers=alice.headers,
    ).json()
    harness.remember(changed["token"])
    with harness.connect() as conn:
        reset_code = ops.create_reset(conn, alice.username, "fictional identity check", now=harness.clock())
    harness.remember(reset_code)
    reset_key = os.urandom(32)
    harness.remember(reset_key)
    reset = client.post(
        f"{API}/auth/reset",
        json={"reset_code": reset_code, "new_salt": b64(os.urandom(16)), "new_auth_key": b64(reset_key), "new_wrapped_key": b64(new_wrap)},
    ).json()
    harness.remember(reset["token"])
    reset_headers = {"Authorization": f"Bearer {reset['token']}"}
    client.post(f"{API}/libraries/{library_id}/delete", json={"auth_key": b64(reset_key)}, headers=reset_headers)
    client.post(f"{API}/account/delete", json={"auth_key": b64(reset_key), "username": alice.username}, headers=reset_headers)
    client.get(f"{API}/libraries", headers={"Authorization": "Bearer lcps_forged-token-value"})
    harness.remember("lcps_forged-token-value", bad_id)
    with harness.connect() as conn:
        ops.purge_due(conn, harness.config, now=harness.clock() + 8 * 86_400)
        ops.gc(conn, harness.config, now=harness.clock())

    text = server_log_text(caplog)
    assert "route=/api/sync/v1/libraries/{library_id}/blobs/{blob_id}" in text
    assert f"user={alice.user_id}" in text
    assert "status=201" in text
    for secret in harness.secrets:
        assert secret not in text, "a secret or blob ID reached the server log"
    assert library_id not in text


def test_unexpected_errors_are_logged_without_detail(harness: Harness, caplog: pytest.LogCaptureFixture, monkeypatch) -> None:
    caplog.set_level(logging.DEBUG)
    alice = harness.register("fictional-alice")
    library_id = new_library_id()
    blob_id, body = blob_bytes("boom")
    secret_path_hint = f"/private/{blob_id}"

    def explode(*args, **kwargs):
        raise OSError(f"cannot write {secret_path_hint}")

    monkeypatch.setattr("lcp_sync.blobs.write_blob", explode)
    response = harness.put_blob(alice, library_id, body)
    assert response.status_code == 500
    assert response.json() == {"error": "internal_error"}
    text = server_log_text(caplog)
    assert "OSError" in text
    assert blob_id not in text
