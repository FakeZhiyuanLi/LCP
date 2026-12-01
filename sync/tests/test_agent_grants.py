"""Agent grants and lcpa_ tokens: auth-key-gated create and rotate, publisher binding, revoke,
expiry, credential changes, and separate authenticators."""

import hashlib
import os

from agent_fixtures import (
    AGENT,
    Lecture,
    call_tool,
    class_dto,
    create_grant,
    fictional_student,
    generation_body,
    new_uuid,
    post_share,
    publish,
    put_payload,
    rotate,
    rpc,
    transcript_payload,
)
from conftest import API, DAY, Harness, b64
from lcp_sync import ops

TOKEN_LIFETIME = 180 * DAY


def grant_body(**overrides) -> dict:
    return {"name": "Agent", "class_ids": [new_uuid()], "capabilities": ["read_context"], **overrides}


def test_create_grant_issues_a_hashed_lcpa_token(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    grant = create_grant(harness, alice, [new_uuid()])
    assert grant.token.startswith("lcpa_") and len(grant.token) >= 5 + 43
    with harness.connect() as conn:
        row = conn.execute(
            "SELECT token_hash, token_expires_at, token_issued_at, publisher_device_id FROM agent_grants WHERE grant_id = ?",
            (grant.grant_id,),
        ).fetchone()
        assert row["token_hash"] == hashlib.sha256(grant.token.encode()).digest()
        assert row["token_expires_at"] - row["token_issued_at"] == TOKEN_LIFETIME
        assert row["publisher_device_id"] == alice.device_id
        dump = "\n".join(conn.iterdump())
    assert grant.token not in dump


def test_create_grant_validates_input(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    key = b64(alice.auth_key)
    good = grant_body(auth_key=key)
    cases = [
        {**good, "capabilities": ["propose_note"]},
        {**good, "capabilities": []},
        {**good, "class_ids": []},
        {**good, "class_ids": ["not-a-uuid"]},
        {**good, "class_ids": [good["class_ids"][0], good["class_ids"][0].lower()]},
        {**good, "name": ""},
        {**good, "extra": True},
        {**good, "start_date": "next tuesday"},
    ]
    for body in cases:
        assert harness.client.post(f"{AGENT}/grants", json=body, headers=alice.headers).status_code == 400, body


def test_create_and_rotate_require_the_auth_key_with_backoff(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    missing = harness.client.post(f"{AGENT}/grants", json=grant_body(), headers=alice.headers)
    assert missing.status_code == 400
    wrong = grant_body(auth_key=b64(os.urandom(32)))
    for _ in range(3):
        assert harness.client.post(f"{AGENT}/grants", json=wrong, headers=alice.headers).status_code == 403
    # The shared per-user sensitive-action backoff now applies, even to the right key.
    throttled = harness.client.post(f"{AGENT}/grants", json=grant_body(auth_key=b64(alice.auth_key)), headers=alice.headers)
    assert throttled.status_code == 429 and "Retry-After" in throttled.headers
    harness.clock.advance(3600 + 1)
    grant = create_grant(harness, alice, [new_uuid()])
    assert harness.client.post(f"{AGENT}/grants/{grant.grant_id}/rotate", headers=alice.headers).status_code == 400
    assert rotate(harness, grant, auth_key=os.urandom(32)).status_code == 403
    assert rotate(harness, grant).status_code == 200
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_grants").fetchone()[0] == 1


def test_list_grants_shows_status_scope_and_publication(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    listing = harness.client.get(f"{AGENT}/grants", headers=student.account.headers).json()["grants"]
    assert {grant["grant_id"] for grant in listing} == {grant.grant_id for grant in student.grants.values()}
    entry = next(grant for grant in listing if grant["grant_id"] == student.grants["x"].grant_id)
    assert entry["status"] == "active"
    assert entry["class_ids"] == [student.classes["x"]["id"]]
    assert entry["capabilities"] == ["read_context"]
    assert entry["current_seq"] == 1
    assert entry["published_by_device_id"] == student.account.device_id
    assert entry["publisher_device_id"] == student.account.device_id
    assert entry["start_date"] is None
    assert "token" not in entry and "token_hash" not in entry


def test_rotate_keeps_grant_and_share_and_retires_old_token(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    before = call_tool(harness, grant, "list_classes")[1]["classes"]
    response = rotate(harness, grant)
    assert response.status_code == 200
    data = response.json()
    assert data["grant_id"] == grant.grant_id and data["token"] != grant.token
    old = rpc(harness, grant.token, "ping")
    assert old.status_code == 401 and old.json() == {"error": "token_revoked"}
    grant.token = data["token"]
    assert call_tool(harness, grant, "list_classes")[1]["classes"] == before


def test_expired_token_gets_a_distinct_401_and_rotation_renews(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    harness.clock.advance(TOKEN_LIFETIME - 10)
    assert rpc(harness, grant.token, "ping").status_code == 200
    harness.clock.advance(20)
    expired = rpc(harness, grant.token, "ping")
    assert expired.status_code == 401 and expired.json() == {"error": "token_expired"}
    assert expired.headers["WWW-Authenticate"] == 'Bearer realm="lcp", error="invalid_token", error_description="token_expired"'
    # The device token went idle long ago; the student signs in again.
    login = harness.login(student.account)
    assert login.status_code == 200
    student.account.token = login.json()["token"]
    listing = harness.client.get(f"{AGENT}/grants", headers=student.account.headers).json()["grants"]
    assert listing[0]["status"] == "expired"
    rotated = rotate(harness, grant).json()
    assert rpc(harness, rotated["token"], "ping").status_code == 200
    assert rpc(harness, grant.token, "ping").json() == {"error": "token_revoked"}


def test_revoke_gives_token_revoked_and_unknown_tokens_get_unauthorized(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    response = harness.client.post(f"{AGENT}/grants/{grant.grant_id}/revoke", headers=student.account.headers)
    assert response.status_code == 204
    revoked = rpc(harness, grant.token, "ping")
    assert revoked.status_code == 401 and revoked.json() == {"error": "token_revoked"}
    assert revoked.headers["WWW-Authenticate"] == 'Bearer realm="lcp", error="invalid_token", error_description="token_revoked"'
    unknown = rpc(harness, "lcpa_" + "A" * 43, "ping")
    assert unknown.status_code == 401 and unknown.json() == {"error": "unauthorized"}
    assert unknown.headers["WWW-Authenticate"] == 'Bearer realm="lcp", error="invalid_token"'
    missing = harness.client.post(f"{AGENT}/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "ping"})
    assert missing.status_code == 401 and missing.json() == {"error": "unauthorized"}
    assert missing.headers["WWW-Authenticate"] == 'Bearer realm="lcp"'
    # Revoking again is idempotent; rotating a revoked grant is refused.
    assert harness.client.post(f"{AGENT}/grants/{grant.grant_id}/revoke", headers=student.account.headers).status_code == 204
    assert rotate(harness, grant).status_code == 409


def change_password(harness: Harness, account) -> None:
    new_key = os.urandom(32)
    body = {"current_auth_key": b64(account.auth_key), "new_salt": b64(os.urandom(16)), "new_auth_key": b64(new_key), "new_wrapped_key": b64(os.urandom(60))}
    response = harness.client.post(f"{API}/account/password", json=body, headers=account.headers)
    assert response.status_code == 200, response.text
    account.auth_key, account.token = new_key, response.json()["token"]
    account.device_id = response.json()["device_id"]


def test_password_change_retires_every_agent_token_and_keeps_shares(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    bob = fictional_student(harness, "fictional-bob", "bravo", two_grants=False)
    before = call_tool(harness, student.grants["x"], "list_classes")[1]["classes"]
    change_password(harness, student.account)
    for grant in student.grants.values():
        assert rpc(harness, grant.token, "ping").json() == {"error": "token_revoked"}
    assert rpc(harness, bob.grants["xy"].token, "ping").status_code == 200
    listing = harness.client.get(f"{AGENT}/grants", headers=student.account.headers).json()["grants"]
    assert {entry["status"] for entry in listing} == {"rotation_required"}
    grant = student.grants["x"]
    grant.token = rotate(harness, grant).json()["token"]
    assert call_tool(harness, grant, "list_classes")[1]["classes"] == before


def test_operator_reset_retires_every_agent_token(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    with harness.connect() as conn:
        code = ops.create_reset(conn, student.account.username, "fictional check", now=harness.clock())
    body = {"reset_code": code, "new_salt": b64(os.urandom(16)), "new_auth_key": b64(os.urandom(32))}
    assert harness.client.post(f"{API}/auth/reset", json=body).status_code == 200
    assert rpc(harness, student.grants["xy"].token, "ping").json() == {"error": "token_revoked"}
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_recordings").fetchone()[0] == 2


def second_device(harness: Harness, account):
    response = harness.login(account)
    assert response.status_code == 200
    data = response.json()
    harness.remember(data["token"])
    return {"Authorization": f"Bearer {data['token']}"}, data["device_id"]


def test_only_the_publisher_device_changes_the_share(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    other_headers, other_device = second_device(harness, student.account)
    lecture = Lecture(new_uuid(), student.classes["x"]["id"], "replacement", "2031-09-09T14:00:00Z", transcript_payload([(0, 1, "Replaced.")], label="r"))
    body = generation_body([student.classes["x"]], [lecture], grant.seq)
    url = f"{AGENT}/grants/{grant.grant_id}"
    put = harness.client.put(f"{url}/payloads/{lecture.digest}", content=lecture.payload, headers=other_headers)
    assert put.status_code == 403 and put.json() == {"error": "not_publisher"}
    posted = harness.client.post(f"{url}/generations", json=body, headers=other_headers)
    assert posted.status_code == 403 and posted.json() == {"error": "not_publisher"}
    # Rebinding needs the auth key.
    assert harness.client.post(f"{url}/publisher", json={"auth_key": b64(os.urandom(32))}, headers=other_headers).status_code == 403
    rebind = harness.client.post(f"{url}/publisher", json={"auth_key": b64(student.account.auth_key)}, headers=other_headers)
    assert rebind.status_code == 200 and rebind.json()["publisher_device_id"] == other_device
    assert harness.client.put(f"{url}/payloads/{lecture.digest}", content=lecture.payload, headers=other_headers).status_code == 201
    assert harness.client.post(f"{url}/generations", json=body, headers=other_headers).status_code == 201
    # The original device is now refused.
    assert post_share(harness, grant, generation_body([student.classes["x"]], [lecture], 2)).json() == {"error": "not_publisher"}
    listing = harness.client.get(f"{AGENT}/grants", headers=student.account.headers).json()["grants"]
    assert listing[0]["published_by_device_id"] == other_device


def test_agent_tokens_are_rejected_on_sync_and_grant_routes(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    for method, path in [
        ("GET", f"{API}/account"),
        ("GET", f"{API}/libraries"),
        ("GET", f"{API}/devices"),
        ("POST", f"{API}/auth/logout"),
        ("GET", f"{AGENT}/grants"),
        ("POST", f"{AGENT}/grants/{grant.grant_id}/rotate"),
        ("POST", f"{AGENT}/grants/{grant.grant_id}/revoke"),
        ("POST", f"{AGENT}/grants/{grant.grant_id}/publisher"),
        ("GET", f"{AGENT}/grants/{grant.grant_id}/usage"),
    ]:
        response = harness.client.request(method, path, headers=grant.headers, json={"auth_key": b64(student.account.auth_key)})
        assert response.status_code == 401, (method, path)
    assert rpc(harness, grant.token, "ping").status_code == 200


def test_device_tokens_are_rejected_on_the_mcp_endpoint(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    response = rpc(harness, alice.token, "initialize", {"protocolVersion": "2025-06-18"})
    assert response.status_code == 401 and response.json() == {"error": "unauthorized"}


def test_grant_count_is_bounded(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    for index in range(20):
        create_grant(harness, alice, [new_uuid()], name=f"agent {index}")
    response = harness.client.post(f"{AGENT}/grants", json=grant_body(auth_key=b64(alice.auth_key)), headers=alice.headers)
    assert response.status_code == 409 and response.json()["error"] == "too_many_grants"


def test_usage_lists_recent_calls_and_publishing_device(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    call_tool(harness, grant, "list_classes")
    call_tool(harness, grant, "get_transcript", {"recording_id": new_uuid()})
    usage = harness.client.get(f"{AGENT}/grants/{grant.grant_id}/usage", headers=student.account.headers).json()
    assert [(row["tool"], row["outcome"]) for row in usage["usage"]] == [("get_transcript", "denied"), ("list_classes", "allowed")]
    assert all(set(row) == {"tool", "outcome", "at"} for row in usage["usage"])
    assert usage["publications"][0]["device_id"] == student.account.device_id
    assert usage["publications"][0]["seq"] == 1


def test_list_classes_reports_expiry_and_share_seq(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    error, value = call_tool(harness, student.grants["xy"], "list_classes")
    assert value["token_expires_at"] == int(harness.clock()) + TOKEN_LIFETIME
    assert value["share_seq"] == 1


def test_start_date_limits_what_can_be_shared_and_read(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    klass = class_dto(class_id, "BIO-101", "Fictional biology")
    grant = create_grant(harness, alice, [class_id], start_date="2031-09-01T00:00:00-04:00")
    before = Lecture(new_uuid(), class_id, "before", "2031-08-31T14:00:00-04:00", transcript_payload([(0, 1, "Early.")], label="e"))
    unknown = Lecture(new_uuid(), class_id, "unknown", None, transcript_payload([(0, 1, "Undated.")], label="u"))
    after = Lecture(new_uuid(), class_id, "after", "2031-09-02T14:00:00-04:00", transcript_payload([(0, 1, "Later.")], label="a"))
    for lecture in (before, unknown, after):
        assert put_payload(harness, grant, lecture.payload).status_code == 201
    for rejected in (before, unknown):
        response = post_share(harness, grant, generation_body([klass], [after, rejected], 0))
        assert response.status_code == 400 and response.json()["error"] == "outside_grant"
    publish(harness, grant, [klass], [after])
    listing = harness.client.get(f"{AGENT}/grants", headers=alice.headers).json()["grants"]
    assert listing[0]["start_date"] == "2031-09-01T00:00:00-04:00"
    error, value = call_tool(harness, grant, "list_classes")
    assert value["start_date"] == "2031-09-01T00:00:00-04:00"


def test_hash_of_token_is_what_authenticates(harness: Harness) -> None:
    """A token that differs from a valid one in any byte is unauthorized."""
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    token = student.grants["xy"].token
    tampered = token[:-1] + ("A" if token[-1] != "A" else "B")
    assert rpc(harness, tampered, "ping").json() == {"error": "unauthorized"}
