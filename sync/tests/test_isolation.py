"""User B can never read, list, overwrite, delete or learn about user A's data, on any endpoint."""

import base64
import hashlib
import os

import pytest

from conftest import API, Account, Harness, b64, blob_bytes, new_library_id
from lcp_sync import ops
from lcp_sync.store import UserStore


@pytest.fixture
def two_users(harness: Harness):
    alice = harness.register("fictional-alice")
    bob = harness.register("fictional-bob")
    library_id = new_library_id()
    ids = harness.backup(alice, library_id)
    return harness, alice, bob, library_id, ids


def alice_state(harness: Harness, alice: Account, library_id: str) -> dict:
    headers = alice.headers
    return {
        "libraries": harness.client.get(f"{API}/libraries", headers=headers).json()["libraries"],
        "generations": harness.client.get(f"{API}/libraries/{library_id}/generations", headers=headers).json()["generations"],
        "devices": harness.client.get(f"{API}/devices", headers=headers).json()["devices"],
        "account": harness.client.get(f"{API}/account", headers=headers).json(),
    }


def test_store_queries_are_scoped_to_the_token_user(two_users) -> None:
    harness, alice, bob, library_id, ids = two_users
    with harness.connect() as conn:
        store = UserStore(conn, bob.user_id)
        assert store.blob_size(library_id, ids[0]) is None
        assert store.libraries() == []
        assert store.generations(library_id, limit=10, before_seq=None) is None
        assert [device["device_id"] for device in store.devices(bob.device_id)] == [bob.device_id]
        assert store.missing(library_id, ids, now=0) == ids


def test_isolation_on_every_endpoint(two_users) -> None:
    harness, alice, bob, library_id, ids = two_users
    before = alice_state(harness, alice, library_id)
    manifest, payload = ids
    client, headers = harness.client, bob.headers

    # libraries list
    assert client.get(f"{API}/libraries", headers=headers).json()["libraries"] == []
    # generations list
    assert client.get(f"{API}/libraries/{library_id}/generations", headers=headers).status_code == 404
    # blob GET and HEAD
    for method in ("GET", "HEAD"):
        assert client.request(method, f"{API}/libraries/{library_id}/blobs/{manifest}", headers=headers).status_code == 404
    # missing reveals nothing about Alice's blobs
    missing = client.post(f"{API}/libraries/{library_id}/blobs/missing", json={"ids": ids}, headers=headers)
    assert missing.json() == {"missing": ids}
    # generation post cannot reference Alice's blobs
    response = harness.post_generation(bob, library_id, manifest, ids, base_seq=0)
    assert response.status_code == 400
    # library delete cannot touch Alice's library
    deleted = client.post(f"{API}/libraries/{library_id}/delete", json={"auth_key": b64(bob.auth_key)}, headers=headers)
    assert deleted.status_code == 404
    # generation expiry cannot touch Alice's library
    expired = client.post(
        f"{API}/libraries/{library_id}/generations/expire",
        json={"auth_key": b64(bob.auth_key), "before_seq": 2, "include_latest": True},
        headers=headers,
    )
    assert expired.status_code == 404
    # device revoke cannot touch Alice's device
    revoke = client.post(f"{API}/devices/{alice.device_id}/revoke", json={"auth_key": b64(bob.auth_key)}, headers=headers)
    assert revoke.status_code == 404
    # devices list shows only Bob's device
    assert [d["device_id"] for d in client.get(f"{API}/devices", headers=headers).json()["devices"]] == [bob.device_id]
    # account shows only Bob
    assert client.get(f"{API}/account", headers=headers).json()["user_id"] == bob.user_id
    # account delete with Alice's username is refused
    refused = client.post(f"{API}/account/delete", json={"auth_key": b64(bob.auth_key), "username": alice.username}, headers=headers)
    assert refused.status_code == 403
    # login as Alice with Bob's key fails
    assert harness.login(alice, auth_key=bob.auth_key).status_code == 401
    # Bob writing the same bytes into the same library ID gets his own copy, never Alice's
    _, manifest_body = blob_bytes(f"{alice.username}-{library_id}-manifest")
    assert harness.put_blob(bob, library_id, manifest_body).status_code == 201
    alice_file = harness.config.data_dir / "blobs" / alice.user_id / library_id / manifest[:2] / manifest
    bob_file = harness.config.data_dir / "blobs" / bob.user_id / library_id / manifest[:2] / manifest
    assert alice_file.exists() and bob_file.exists() and alice_file != bob_file
    # ... and his generation in that library ID gets his own seq lineage
    own = harness.post_generation(bob, library_id, manifest, [manifest], base_seq=0)
    assert own.status_code == 201 and own.json()["seq"] == 1
    bob_generations = client.get(f"{API}/libraries/{library_id}/generations", headers=headers).json()["generations"]
    assert [g["blob_count"] for g in bob_generations] == [1]
    # Bob's library delete removes only his copy
    assert client.post(f"{API}/libraries/{library_id}/delete", json={"auth_key": b64(bob.auth_key)}, headers=headers).status_code == 204
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
    assert alice_file.exists() and not bob_file.exists()
    # Bob's password change and logout leave Alice signed in
    change = {
        "current_auth_key": b64(bob.auth_key),
        "new_salt": b64(os.urandom(16)),
        "new_auth_key": b64(os.urandom(32)),
        "new_wrapped_key": b64(os.urandom(60)),
    }
    new_token = client.post(f"{API}/account/password", json=change, headers=headers).json()["token"]
    assert client.post(f"{API}/auth/logout", headers={"Authorization": f"Bearer {new_token}"}).status_code == 204
    # Bob's account deletion leaves Alice intact
    bob_again = harness.login(bob, auth_key=base64.b64decode(change["new_auth_key"])).json()
    client.post(
        f"{API}/account/delete",
        json={"auth_key": change["new_auth_key"], "username": bob.username},
        headers={"Authorization": f"Bearer {bob_again['token']}"},
    )
    assert alice_state(harness, alice, library_id) == before


def test_blob_rows_cannot_collide_across_users(two_users) -> None:
    harness, alice, bob, library_id, ids = two_users
    with harness.connect() as conn:
        rows = conn.execute("SELECT user_id, library_id, blob_id FROM blobs").fetchall()
    assert {row[0] for row in rows} == {alice.user_id}
    digest = hashlib.sha256(b"bob only").hexdigest()
    with harness.connect() as conn:
        assert UserStore(conn, alice.user_id).blob_size(library_id, digest) is None
