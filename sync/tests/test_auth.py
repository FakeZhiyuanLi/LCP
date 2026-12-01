"""Registration, prelogin, login, backoff and the hashing semaphore."""

import base64
import os
import threading
from pathlib import Path

import pytest

from conftest import API, Harness, b64
from lcp_sync import ops, store
from lcp_sync.throttle import client_prefix


def test_register_requires_a_valid_invite(harness: Harness) -> None:
    body = harness.register_body("fictional-ada", invite_code="not-a-real-code")
    response = harness.client.post(f"{API}/auth/register", json=body)
    assert response.status_code == 403
    assert response.json() == {"error": "invalid_invite"}


def test_register_returns_a_token_and_epoch(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    assert account.token.startswith("lcps_")
    me = harness.client.get(f"{API}/account", headers=account.headers).json()
    assert me["username"] == "fictional-ada"
    assert me["user_id"] == account.user_id
    assert me["bytes_used"] == 0
    assert "wrapped_key" not in me and "recovery_wrapped_key" not in me


def test_invite_create_refuses_without_privacy_notice(tmp_path: Path) -> None:
    harness = Harness(tmp_path, privacy_url="")
    with harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.create_invite(conn, harness.config, now=harness.clock())


def test_register_refuses_when_privacy_notice_is_unset(tmp_path: Path) -> None:
    working = Harness(tmp_path / "a")
    code = working.invite()
    closed = Harness(tmp_path / "b", privacy_url="")
    with closed.connect() as conn:  # copy the invite row into the closed server
        conn.execute(
            "INSERT INTO invites (code_hash, created_at, expires_at) VALUES (?, ?, ?)",
            (ops.code_hash(code), closed.clock(), closed.clock() + 3600),
        )
    response = closed.client.post(f"{API}/auth/register", json=closed.register_body("fictional-ada", code))
    assert response.status_code == 403
    assert response.json() == {"error": "invites_disabled"}


def test_invite_can_be_used_once(harness: Harness) -> None:
    code = harness.invite()
    first = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-ada", code))
    second = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-bo", code))
    assert first.status_code == 201
    assert second.status_code == 403


def test_invite_expires_after_seven_days(harness: Harness) -> None:
    code = harness.invite()
    harness.clock.advance(7 * 86_400 + 1)
    response = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-ada", code))
    assert response.status_code == 403


def test_invite_is_consumed_once_under_a_race(harness: Harness) -> None:
    code = harness.invite()
    statuses: list[int] = []
    barrier = threading.Barrier(8)

    def attempt(index: int) -> None:
        client = harness.new_client()
        body = harness.register_body(f"fictional-racer{index}", code)
        barrier.wait()
        statuses.append(client.post(f"{API}/auth/register", json=body).status_code)

    threads = [threading.Thread(target=attempt, args=(index,)) for index in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    # Racers either lose the atomic consume (403) or are shed by the hashing semaphore (429).
    assert statuses.count(201) == 1
    assert set(statuses) <= {201, 403, 429}
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM users").fetchone()[0] == 1


def test_invite_consumption_is_atomic_across_connections(harness: Harness) -> None:
    code = harness.invite()
    outcomes: list[str] = []
    barrier = threading.Barrier(12)

    def attempt(index: int) -> None:
        with harness.connect() as conn:
            barrier.wait()
            try:
                store.register_user(
                    conn,
                    invite_code=code,
                    regular_invites_open=True,
                    user_id=f"{index:032x}",
                    username=f"fictional-racer{index}",
                    salt=os.urandom(16),
                    auth_hash="unused-in-this-test",
                    wrapped_key=os.urandom(60),
                    recovery_wrapped_key=os.urandom(60),
                    quota_bytes=1000,
                    device_name="racer",
                    now=int(harness.clock()),
                )
                outcomes.append("registered")
            except store.InvalidCode:
                outcomes.append("refused")

    threads = [threading.Thread(target=attempt, args=(index,)) for index in range(12)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert sorted(outcomes) == ["refused"] * 11 + ["registered"]


def test_taken_username_does_not_burn_the_invite(harness: Harness) -> None:
    harness.register("fictional-ada")
    code = harness.invite()
    taken = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-ada", code))
    assert taken.status_code == 409
    assert taken.json() == {"error": "username_taken"}
    retry = harness.client.post(f"{API}/auth/register", json=harness.register_body("fictional-bo", code))
    assert retry.status_code == 201


@pytest.mark.parametrize(
    "field, value",
    [
        ("username", "Has Spaces"),
        ("user_id", "../../etc"),
        ("auth_key", b64(os.urandom(16))),
        ("salt", b64(os.urandom(15))),
        ("wrapped_key", b64(os.urandom(4096))),
        ("recovery_wrapped_key", "not base64!"),
    ],
)
def test_register_validates_fields(harness: Harness, field: str, value: str) -> None:
    body = harness.register_body("fictional-ada")
    body[field] = value
    response = harness.client.post(f"{API}/auth/register", json=body)
    assert response.status_code == 400
    assert value not in response.text


def test_prelogin_salts_have_the_same_length_for_known_and_unknown_users(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    known = harness.client.post(f"{API}/auth/prelogin", json={"username": "fictional-ada"}).json()["salt"]
    unknown = harness.client.post(f"{API}/auth/prelogin", json={"username": "fictional-nobody"}).json()["salt"]
    again = harness.client.post(f"{API}/auth/prelogin", json={"username": "fictional-nobody"}).json()["salt"]
    other = harness.client.post(f"{API}/auth/prelogin", json={"username": "fictional-someone"}).json()["salt"]
    assert base64.b64decode(known) == account.salt
    assert len(base64.b64decode(unknown)) == len(account.salt) == 16
    assert unknown == again
    assert unknown != other


def test_login_returns_the_wrapped_keys(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    response = harness.login(account)
    assert response.status_code == 200
    data = response.json()
    assert base64.b64decode(data["wrapped_key"]) == account.wrapped_key
    assert base64.b64decode(data["recovery_wrapped_key"]) == account.recovery_wrapped_key
    assert data["user_id"] == account.user_id
    assert data["token"].startswith("lcps_") and data["token"] != account.token
    assert data["server_epoch"]


def test_login_with_a_wrong_key_or_unknown_user_fails_identically(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    wrong = harness.login(account, auth_key=os.urandom(32))
    unknown = harness.client.post(
        f"{API}/auth/login", json={"username": "fictional-nobody", "auth_key": b64(os.urandom(32)), "device_name": "x"}
    )
    assert wrong.status_code == unknown.status_code == 401
    assert wrong.json() == unknown.json() == {"error": "invalid_credentials"}


def test_backoff_caps_at_sixty_seconds_without_lockout(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    retry_afters: list[int] = []
    for _ in range(30):
        response = harness.login(account, auth_key=os.urandom(32))
        if response.status_code == 429:
            delay = int(response.headers["Retry-After"])
            retry_afters.append(delay)
            harness.clock.advance(delay)
            response = harness.login(account, auth_key=os.urandom(32))
        assert response.status_code == 401
    assert retry_afters, "backoff never engaged"
    assert max(retry_afters) == 60
    assert retry_afters == sorted(retry_afters)
    harness.clock.advance(60)
    assert harness.login(account).status_code == 200
    assert harness.login(account, auth_key=os.urandom(32)).status_code == 401
    assert harness.login(account).status_code == 200


def test_backoff_is_per_account_and_client_prefix(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    for _ in range(12):
        harness.login(account, auth_key=os.urandom(32))
        harness.clock.advance(0.5)
    assert harness.login(account).status_code == 429
    elsewhere = harness.new_client(host="203.0.113.9")
    # The username itself is now throttled too; a returning device's marker gets past that.
    assert harness.login(account, client=elsewhere).status_code == 429
    assert harness.login(account, client=elsewhere, marker=account.login_marker).status_code == 200
    assert harness.login(account, marker=account.login_marker).status_code == 429


def test_backoff_never_delays_a_request_with_a_valid_token(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    for _ in range(12):
        harness.login(account, auth_key=os.urandom(32))
    assert harness.login(account).status_code == 429
    assert harness.client.get(f"{API}/libraries", headers=account.headers).status_code == 200
    assert harness.client.get(f"{API}/devices", headers=account.headers).status_code == 200


def test_client_prefix_groups_ipv6_by_64() -> None:
    assert client_prefix("2001:db8:1:2:aaaa::1") == client_prefix("2001:db8:1:2:bbbb::9")
    assert client_prefix("2001:db8:1:2::1") != client_prefix("2001:db8:1:3::1")
    assert client_prefix("198.51.100.7") == "198.51.100.7"
    assert client_prefix("::ffff:198.51.100.7") == "198.51.100.7"
    assert client_prefix(None) == "unknown"


def test_full_hashing_semaphore_returns_429(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    hasher = harness.app.state.services.hasher
    assert hasher.general.acquire(blocking=False) and hasher.reserved.acquire(blocking=False)
    try:
        response = harness.login(account)
        assert response.status_code == 429
        assert int(response.headers["Retry-After"]) >= 1
        sensitive = harness.client.post(
            f"{API}/devices/{account.device_id}/revoke", json={"auth_key": b64(account.auth_key)}, headers=account.headers
        )
        assert sensitive.status_code == 429
    finally:
        hasher.general.release()
        hasher.reserved.release()
    assert harness.login(account).status_code == 200

