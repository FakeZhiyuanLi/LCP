"""Share publication: payload uploads, allow-list validation, quota, atomic switches and removal."""

import hashlib
import json
import os
import sqlite3
import stat

import pytest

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
    rpc,
    transcript_payload,
)
from conftest import API, Harness, b64
from lcp_sync import agent_shares, db, ops
from lcp_sync.agent_tokens import authenticate_agent

SENTINEL_CLASS = "5E471E1D-0000-4000-8000-00000000C1A5"
SENTINEL_RECORDING = "5E471E1D-0000-4000-8000-0000000AEC00"
WITHDRAWN = "Quokkazephyr withdrawn sentence about xylophagous anteaters"


def share_files(harness: Harness) -> list:
    root = harness.config.share_root
    return sorted(path for path in root.rglob("*") if path.is_file()) if root.exists() else []


def usage(harness: Harness, account) -> int:
    return harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]


def raw_database_bytes(harness: Harness) -> bytes:
    data = b""
    for suffix in ("", "-wal", "-journal"):
        path = harness.config.database_path.with_name(harness.config.database_path.name + suffix)
        if path.exists():
            data += path.read_bytes()
    return data


@pytest.fixture
def one_class(harness: Harness):
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    lecture = Lecture(new_uuid(), class_id, "intro", "2031-09-02T14:00:00Z", transcript_payload([(0, 2, "Hello cells.")], label="intro"))
    return alice, grant, class_dto(class_id, "BIO-101", "Fictional biology"), lecture


def test_payload_put_verifies_digest_and_keeps_only_cues(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    wrong = put_payload(harness, grant, lecture.payload, digest="0" * 64)
    assert wrong.status_code == 400 and wrong.json()["error"] == "digest_mismatch"
    created = put_payload(harness, grant, lecture.payload)
    assert created.status_code == 201 and created.json() == {"created": True}
    again = put_payload(harness, grant, lecture.payload)
    assert again.status_code == 200 and again.json() == {"created": False}
    # The payload file is not kept; only the digest, cues and timing flag are.
    assert share_files(harness) == []
    assert stat.S_IMODE(harness.config.share_root.stat().st_mode) == 0o700
    document = json.loads(lecture.payload)
    with harness.connect() as conn:
        row = conn.execute("SELECT * FROM agent_payloads WHERE sha256 = ?", (lecture.digest,)).fetchone()
        assert (row["size_bytes"], row["cue_count"], row["uses_recording_timing"]) == (len(lecture.payload), 1, 0)
        dump = "\n".join(conn.iterdump())
    for extra in ("(applause)", document["sha256"], document["filename"]):
        assert extra not in dump, extra
    # Uploading does not charge the quota; publishing does.
    assert usage(harness, alice) == 0


def test_payload_put_rejects_non_transcript_bodies(harness: Harness, one_class) -> None:
    alice, grant, _, _ = one_class
    for body in [b"not json", b"[]", json.dumps({"cues": [{"start": 0, "end": 1}]}).encode(), json.dumps({"cues": "x"}).encode()]:
        response = put_payload(harness, grant, body)
        assert response.status_code == 400 and response.json()["error"] == "invalid_payload", body
    assert share_files(harness) == []


def test_payload_put_size_limits(harness: Harness, one_class) -> None:
    alice, grant, _, _ = one_class
    url = f"{AGENT}/grants/{grant.grant_id}/payloads/{'a' * 64}"
    too_big = harness.client.put(url, headers={**alice.headers, "Content-Length": str(32 * 1024 * 1024 + 1)}, content=b"")
    assert too_big.status_code == 413
    bad_id = harness.client.put(f"{AGENT}/grants/{grant.grant_id}/payloads/XYZ", content=b"{}", headers=alice.headers)
    assert bad_id.status_code == 400


def test_payloads_are_parsed_one_at_a_time(harness: Harness, one_class, monkeypatch) -> None:
    alice, grant, _, lecture = one_class
    monkeypatch.setattr(agent_shares, "PARSE_WAIT_SECONDS", 0.01)
    assert agent_shares.PARSE_SLOT.acquire(timeout=1)
    try:
        response = put_payload(harness, grant, lecture.payload)
    finally:
        agent_shares.PARSE_SLOT.release()
    assert response.status_code == 503 and response.json() == {"error": "busy"} and response.headers["Retry-After"]
    assert share_files(harness) == []
    assert put_payload(harness, grant, lecture.payload).status_code == 201


def test_one_cue_set_per_payload_shared_by_grants(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    klass = class_dto(class_id, "BIO-101", "Fictional biology")
    lecture = Lecture(new_uuid(), class_id, "intro", None, transcript_payload([(0, 1, "One."), (1, 2, "Two.")], label="shared"))
    first = create_grant(harness, alice, [class_id], name="first")
    second = create_grant(harness, alice, [class_id], name="second")
    publish(harness, first, [klass], [lecture])
    publish(harness, second, [klass], [lecture])

    def counts():
        with harness.connect() as conn:
            return tuple(conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in ("agent_payloads", "agent_cues", "agent_grant_payloads"))

    assert counts() == (1, 2, 2)
    harness.client.post(f"{AGENT}/grants/{first.grant_id}/revoke", headers=alice.headers)
    assert counts() == (1, 2, 1)
    assert not call_tool(harness, second, "search_transcripts", {"query": "two"})[0]
    harness.client.post(f"{AGENT}/grants/{second.grant_id}/revoke", headers=alice.headers)
    assert counts() == (0, 0, 0)


def test_cue_index_has_its_own_cap(tmp_path) -> None:
    harness = Harness(tmp_path, agent_index_quota_bytes=2_000)
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    grant = create_grant(harness, alice, [class_id])
    small = transcript_payload([(0, 1, "Short cue.")], label="small")
    big = transcript_payload([(i, i + 1, "A longer cue of index text.") for i in range(40)], label="big")
    assert put_payload(harness, grant, small).status_code == 201
    response = put_payload(harness, grant, big)
    assert response.status_code == 507 and response.json() == {"error": "index_quota_exceeded"}
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_payloads").fetchone()[0] == 1
    assert share_files(harness) == []


def test_generation_publishes_and_records_the_device(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    assert publish(harness, grant, [klass], [lecture]) == 1
    with harness.connect() as conn:
        row = conn.execute("SELECT device_id FROM agent_share_generations WHERE grant_id = ? AND seq = 1", (grant.grant_id,)).fetchone()
    assert row["device_id"] == alice.device_id
    error, value = call_tool(harness, grant, "list_classes")
    assert not error and [entry["id"] for entry in value["classes"]] == [klass["id"]]


def test_allow_list_rejects_sentinel_class_and_recording(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    publish(harness, grant, [klass], [lecture])
    sentinel_payload = transcript_payload([(0, 1, "sentinel-forbidden-text")], label="sentinel")
    assert put_payload(harness, grant, sentinel_payload).status_code == 201
    outside_class = class_dto(SENTINEL_CLASS, "SEN-999", "sentinel-forbidden-title")
    outside_lecture = Lecture(SENTINEL_RECORDING, SENTINEL_CLASS, "sentinel-forbidden-file", None, sentinel_payload)
    inside_on_outside = Lecture(SENTINEL_RECORDING, klass["id"], "sentinel-forbidden-file", None, sentinel_payload)
    bodies = [
        generation_body([klass, outside_class], [lecture], 1),  # a class outside the allow-list
        generation_body([klass], [lecture, outside_lecture], 1),  # a recording whose class is outside it
        {**generation_body([klass], [lecture], 1), "payloads": sorted({lecture.digest, hashlib.sha256(sentinel_payload).hexdigest()})},
    ]
    for body in bodies:
        response = post_share(harness, grant, body)
        assert response.status_code == 400 and response.json()["error"] == "outside_grant", response.text
    # A well-formed recording in an allowed class is accepted, proving the rejections were scope-based.
    assert post_share(harness, grant, generation_body([klass], [lecture, inside_on_outside], 1)).status_code == 201
    post_share(harness, grant, generation_body([klass], [lecture], 2))
    with harness.connect() as conn:
        dump = "\n".join(conn.iterdump())
    assert SENTINEL_CLASS not in dump and "sentinel-forbidden-title" not in dump


def test_generation_rejects_extra_fields_and_free_text(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    put_payload(harness, grant, lecture.payload)
    for mutate in [
        lambda body: body["classes"][0].update(sessionDetails="Room secrets"),
        lambda body: body["classes"][0].update(location="Hall 9"),
        lambda body: body["recordings"][0].update(localAudioPath="/Users/someone/a.m4a"),
        lambda body: body.update(schema_version=2),
        lambda body: body["recordings"][0].update(classID="not-a-uuid"),
        lambda body: body["recordings"][0].pop("retired"),
        lambda body: body["recordings"][0].update(duration=-1),
    ]:
        body = generation_body([klass], [lecture], 0)
        mutate(body)
        assert post_share(harness, grant, body).status_code == 400


def test_generation_requires_payloads_linked_to_this_grant(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    other = create_grant(harness, alice, [klass["id"]], name="other")
    assert put_payload(harness, other, lecture.payload).status_code == 201
    response = post_share(harness, grant, generation_body([klass], [lecture], 0))
    assert response.status_code == 400 and response.json() == {"error": "missing_payloads", "missing": [lecture.digest]}
    # The cues already exist for this student, so linking them to this grant stores nothing new.
    assert put_payload(harness, grant, lecture.payload).json() == {"created": False}
    wrong_size = generation_body([klass], [lecture], 0)
    wrong_size["recordings"][0]["transcript"]["byteCount"] += 1
    assert post_share(harness, grant, wrong_size).json()["error"] == "payload_size_mismatch"
    unlisted = {**generation_body([klass], [lecture], 0), "payloads": []}
    assert post_share(harness, grant, unlisted).status_code == 400


def test_stale_base_is_refused(harness: Harness, one_class) -> None:
    alice, grant, klass, lecture = one_class
    publish(harness, grant, [klass], [lecture])
    stale = post_share(harness, grant, generation_body([klass], [lecture], 0))
    assert stale.status_code == 409 and stale.json() == {"error": "stale_base_seq", "latest_seq": 1}


def test_quota_is_charged_once_per_digest_per_user(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    klass = class_dto(class_id, "BIO-101", "Fictional biology")
    lecture = Lecture(new_uuid(), class_id, "intro", None, transcript_payload([(0, 2, "Shared cue.")], label="shared"))
    size = len(lecture.payload)
    first = create_grant(harness, alice, [class_id], name="first")
    second = create_grant(harness, alice, [class_id], name="second")
    publish(harness, first, [klass], [lecture])
    assert usage(harness, alice) == size
    publish(harness, second, [klass], [lecture])
    assert usage(harness, alice) == size
    publish(harness, first, [klass], [lecture])  # republishing the same content
    assert usage(harness, alice) == size
    newer = Lecture(lecture.recording_id, class_id, "intro", None, transcript_payload([(0, 2, "Revised cue.")], label="revised"))
    publish(harness, first, [klass], [newer])
    assert usage(harness, alice) == size + len(newer.payload)
    harness.client.post(f"{AGENT}/grants/{second.grant_id}/revoke", headers=alice.headers)
    assert usage(harness, alice) == len(newer.payload)
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
    assert usage(harness, alice) == len(newer.payload)


def test_quota_exceeded_at_commit_keeps_the_previous_generation(tmp_path) -> None:
    harness = Harness(tmp_path, quota_bytes=5000)
    alice = harness.register("fictional-alice")
    class_id = new_uuid()
    klass = class_dto(class_id, "BIO-101", "Fictional biology")
    small = Lecture(new_uuid(), class_id, "small", None, transcript_payload([(0, 1, "Short.")], label="s"))
    grant = create_grant(harness, alice, [class_id])
    publish(harness, grant, [klass], [small])
    big = Lecture(new_uuid(), class_id, "big", None, transcript_payload([(0, 1, "Long cue " * 30)], label="b"))
    assert put_payload(harness, grant, big.payload).status_code == 201
    # Meanwhile other uploads used up the account: the charge at commit must fail atomically.
    with harness.connect() as conn:
        conn.execute("UPDATE users SET quota_bytes = ? WHERE user_id = ?", (len(small.payload) + len(big.payload) - 1, alice.user_id))
    response = post_share(harness, grant, generation_body([klass], [small, big], 1))
    assert response.status_code == 507 and response.json()["error"] == "quota_exceeded"
    error, value = call_tool(harness, grant, "list_lectures", {"class_id": class_id})
    assert [entry["id"] for entry in value["lectures"]] == [small.recording_id]
    assert usage(harness, alice) == len(small.payload)
    # The advisory check at upload time counts staged, uncharged payloads too.
    third = transcript_payload([(0, 1, "Another cue " * 40)], label="t")
    assert put_payload(harness, grant, third).status_code == 507


def test_generation_switch_is_atomic_and_drops_unreferenced_cues(harness: Harness, one_class, monkeypatch) -> None:
    alice, grant, klass, lecture = one_class
    publish(harness, grant, [klass], [lecture])
    newer = Lecture(new_uuid(), klass["id"], "second", "2031-09-09T14:00:00Z", transcript_payload([(0, 2, "Mitochondria.")], label="second"))
    assert put_payload(harness, grant, newer.payload).status_code == 201

    def broken(*args):
        raise RuntimeError("simulated failure")

    monkeypatch.setattr(agent_shares, "_release_charges", broken)
    assert post_share(harness, grant, generation_body([klass], [newer], 1)).status_code == 500
    monkeypatch.undo()
    error, value = call_tool(harness, grant, "list_lectures", {"class_id": klass["id"]})
    assert [entry["id"] for entry in value["lectures"]] == [lecture.recording_id]
    assert call_tool(harness, grant, "search_transcripts", {"query": "Hello cells"})[1]["results"]

    response = post_share(harness, grant, generation_body([klass], [newer], 1))
    assert response.status_code == 201 and response.json()["seq"] == 2
    error, value = call_tool(harness, grant, "list_lectures", {"class_id": klass["id"]})
    assert [entry["id"] for entry in value["lectures"]] == [newer.recording_id]
    assert call_tool(harness, grant, "search_transcripts", {"query": "Hello cells"})[1]["results"] == []
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_share_generations WHERE grant_id = ?", (grant.grant_id,)).fetchone()[0] == 1
        assert conn.execute("SELECT COUNT(*) FROM agent_payloads WHERE sha256 = ?", (lecture.digest,)).fetchone()[0] == 0
    assert b"Hello cells" not in raw_database_bytes(harness)


def withdrawn_setup(harness: Harness):
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=True)
    grant = student.grants["y"]
    lecture = Lecture(student.lectures["y"].recording_id, student.classes["y"]["id"], "withdrawn", "2031-09-03T14:00:00Z",
                      transcript_payload([(0, 3, WITHDRAWN)], label="withdrawn"))
    publish(harness, grant, [student.classes["y"]], [lecture])
    assert WITHDRAWN.encode() in raw_database_bytes(harness)
    return student, grant


def test_revoke_removes_rows_and_withdrawn_text_from_database_and_wal(harness: Harness) -> None:
    student, drop = withdrawn_setup(harness)
    keep = student.grants["x"]
    with harness.connect() as conn:
        assert db.fts_secure_delete(conn) is (sqlite3.sqlite_version_info >= db.FTS_SECURE_DELETE_VERSION)
    response = harness.client.post(f"{AGENT}/grants/{drop.grant_id}/revoke", headers=student.account.headers)
    assert response.status_code == 204
    with harness.connect() as conn:
        for table in ("agent_grant_payloads", "agent_classes", "agent_recordings", "agent_share_generations"):
            assert conn.execute(f"SELECT COUNT(*) FROM {table} WHERE grant_id = ?", (drop.grant_id,)).fetchone()[0] == 0, table
        assert conn.execute("SELECT COUNT(*) FROM agent_cues_fts WHERE agent_cues_fts MATCH 'quokkazephyr'").fetchone()[0] == 0
    wal = harness.config.database_path.with_name(harness.config.database_path.name + "-wal")
    assert not wal.exists() or wal.stat().st_size == 0
    raw = raw_database_bytes(harness)
    assert WITHDRAWN.encode() not in raw and b"Quokkazephyr" not in raw
    assert not call_tool(harness, keep, "list_classes")[0]
    assert put_payload(harness, drop, transcript_payload([(0, 1, "late")])).status_code == 404


def test_account_deletion_removes_shares_and_text_and_revokes_tokens(harness: Harness) -> None:
    student, _ = withdrawn_setup(harness)
    bob = fictional_student(harness, "fictional-bob", "bravo", two_grants=False)
    response = harness.client.post(
        f"{API}/account/delete",
        json={"auth_key": b64(student.account.auth_key), "username": student.account.username},
        headers=student.account.headers,
    )
    assert response.status_code == 202
    for grant in student.grants.values():
        assert rpc(harness, grant.token, "ping").json() == {"error": "token_revoked"}
    with harness.connect() as conn:
        for table in ("agent_grants", "agent_payloads", "agent_cues", "agent_share_charges", "agent_grant_payloads"):
            assert conn.execute(f"SELECT COUNT(*) FROM {table} WHERE user_id = ?", (student.account.user_id,)).fetchone()[0] == 0
    assert WITHDRAWN.encode() not in raw_database_bytes(harness)
    assert not (harness.config.share_root / student.account.user_id).exists()
    assert not call_tool(harness, bob.grants["xy"], "list_classes")[0]


def test_gc_collects_staged_payloads_and_stale_upload_files(harness: Harness) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    grant = student.grants["xy"]
    stray = transcript_payload([(0, 1, "never published")], label="stray")
    assert put_payload(harness, grant, stray).status_code == 201
    leftover = harness.config.share_root / student.account.user_id / "incoming" / ".upload-crashed"
    agent_shares.ensure_private_dirs(harness.config.share_root, leftover.parent)
    leftover.write_bytes(b"partial")
    os.utime(leftover, (harness.clock(), harness.clock()))
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
        assert conn.execute("SELECT COUNT(*) FROM agent_payloads").fetchone()[0] == 3  # inside the grace period
    harness.clock.advance(2 * 86_400)
    os.utime(leftover, (harness.clock() - 2 * 86_400, harness.clock() - 2 * 86_400))
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
        assert conn.execute("SELECT COUNT(*) FROM agent_payloads").fetchone()[0] == 2
        assert conn.execute("SELECT COUNT(*) FROM agent_cues WHERE text = 'never published'").fetchone()[0] == 0
    assert not leftover.exists()


def test_backup_snapshot_is_private_until_scrubbed_and_retires_tokens(harness: Harness, tmp_path, monkeypatch) -> None:
    student = fictional_student(harness, "fictional-alice", "alpha", two_grants=False)
    token = student.grants["xy"].token
    destination = tmp_path / "snapshot"
    seen = {}
    real_scrub = ops._scrub_agent_content

    def watching(snapshot, now):
        seen["dir_mode"] = stat.S_IMODE(destination.stat().st_mode)
        seen["files"] = {path.name: stat.S_IMODE(path.stat().st_mode) for path in destination.iterdir()}
        real_scrub(snapshot, now)

    monkeypatch.setattr(ops, "_scrub_agent_content", watching)
    with harness.connect() as conn:
        ops.backup(conn, harness.config, destination, now=harness.clock())
    assert seen["dir_mode"] == 0o700
    assert "lcp-sync.sqlite3" not in seen["files"] and all(mode == 0o600 for mode in seen["files"].values())
    assert stat.S_IMODE(destination.stat().st_mode) == 0o750
    assert stat.S_IMODE((destination / "lcp-sync.sqlite3").stat().st_mode) == 0o640
    assert sorted(path.name for path in destination.iterdir()) == ["COMPLETE", "lcp-sync.sqlite3"]
    snapshot = sqlite3.connect(destination / "lcp-sync.sqlite3")
    snapshot.row_factory = sqlite3.Row
    try:
        for table in db.AGENT_CONTENT_TABLES:
            assert snapshot.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0, table
        assert snapshot.execute("SELECT COUNT(*) FROM agent_grants").fetchone()[0] == 1
        assert snapshot.execute("SELECT COUNT(*) FROM agent_grants WHERE token_hash IS NOT NULL").fetchone()[0] == 0
        # A restore of this snapshot answers the old token with token_revoked, forcing rotation.
        assert authenticate_agent(snapshot, token, int(harness.clock())) == "token_revoked"
    finally:
        snapshot.close()
    snapshot_bytes = (destination / "lcp-sync.sqlite3").read_bytes().lower()
    assert b"photosynthesis" not in snapshot_bytes and b"chlorophyll" not in snapshot_bytes


def test_app_start_migrates_an_existing_database(harness: Harness) -> None:
    from lcp_sync.app import create_app

    with harness.connect() as conn:
        conn.execute("DROP TABLE agent_cues_fts")
        conn.execute("DROP TABLE agent_audit")
    create_app(harness.config, clock=harness.clock, free_fraction=harness.disk)
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM agent_audit").fetchone()[0] == 0
        assert db.fts_secure_delete(conn) is (sqlite3.sqlite_version_info >= db.FTS_SECURE_DELETE_VERSION)


def test_fts_secure_delete_is_skipped_on_older_sqlite(harness: Harness, monkeypatch) -> None:
    monkeypatch.setattr(db, "FTS_SECURE_DELETE_VERSION", (99, 0, 0))
    with harness.connect() as conn:
        assert db.migrate(conn) is False


def test_index_quota_is_configurable() -> None:
    from lcp_sync.config import DEFAULT_AGENT_INDEX_QUOTA_BYTES, ConfigError, parse_config

    assert parse_config({"data_dir": "/data/lcp"}).agent_index_quota_bytes == DEFAULT_AGENT_INDEX_QUOTA_BYTES
    assert parse_config({"data_dir": "/data/lcp", "agent_index_quota_bytes": 1024}).agent_index_quota_bytes == 1024
    with pytest.raises(ConfigError):
        parse_config({"data_dir": "/data/lcp", "agent_index_quota_bytes": 0})
