"""Generations, libraries, retention and orphan garbage collection."""

import hashlib
import os
import threading
from pathlib import Path

from conftest import API, DAY, Harness, b64, blob_bytes, new_library_id
from lcp_sync import ops


def upload(harness: Harness, account, library_id: str, *labels: str) -> list[str]:
    ids = []
    for label in labels:
        blob_id, body = blob_bytes(label)
        assert harness.put_blob(account, library_id, body).status_code in (200, 201)
        ids.append(blob_id)
    return ids


def test_generation_records_seq_and_epoch(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    manifest, payload = upload(harness, account, library_id, "manifest-1", "payload-1")
    response = harness.post_generation(account, library_id, manifest, [manifest, payload], base_seq=0)
    assert response.status_code == 201
    data = response.json()
    assert data["seq"] == 1
    with harness.connect() as conn:
        epoch = conn.execute("SELECT value FROM meta WHERE key = 'server_epoch'").fetchone()[0]
    assert data["server_epoch"] == epoch
    listing = harness.client.get(f"{API}/libraries/{library_id}/generations", headers=account.headers).json()
    assert listing["latest_seq"] == 1
    assert listing["server_epoch"] == epoch
    [generation] = listing["generations"]
    assert generation["seq"] == 1
    assert generation["manifest_blob_id"] == manifest
    assert generation["blob_count"] == 2


def test_manifest_must_be_in_the_referenced_set(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    manifest, payload = upload(harness, account, library_id, "manifest", "payload")
    response = harness.post_generation(account, library_id, manifest, [payload], base_seq=0)
    assert response.status_code == 400
    assert response.json() == {"error": "manifest_not_referenced"}


def test_referenced_blobs_must_exist_in_the_library(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    [manifest] = upload(harness, account, library_id, "manifest")
    absent = hashlib.sha256(b"never uploaded").hexdigest()
    response = harness.post_generation(account, library_id, manifest, [manifest, absent], base_seq=0)
    assert response.status_code == 400
    assert response.json() == {"error": "missing_blobs", "missing": [absent]}
    other_library = new_library_id()
    [elsewhere] = upload(harness, account, other_library, "elsewhere")
    response = harness.post_generation(account, library_id, manifest, [manifest, elsewhere], base_seq=0)
    assert response.status_code == 400
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM generations").fetchone()[0] == 0


def test_generation_validates_ids_and_duplicates(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    [manifest] = upload(harness, account, library_id, "manifest")
    assert harness.post_generation(account, library_id, manifest, [manifest, "../x"], 0).status_code == 400
    assert harness.post_generation(account, library_id, manifest, [manifest, manifest], 0).status_code == 400
    assert harness.post_generation(account, library_id, manifest, [manifest], -1).status_code == 400


def test_stale_base_seq_returns_409(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    ids = upload(harness, account, library_id, "manifest", "payload")
    assert harness.post_generation(account, library_id, ids[0], ids, 0).json()["seq"] == 1
    stale = harness.post_generation(account, library_id, ids[0], ids, 0)
    assert stale.status_code == 409
    assert stale.json() == {"error": "stale_base_seq", "latest_seq": 1}
    ahead = harness.post_generation(account, library_id, ids[0], ids, 5)
    assert ahead.status_code == 409
    assert harness.post_generation(account, library_id, ids[0], ids, 1).json()["seq"] == 2


def test_seq_is_monotonic_under_concurrent_posts(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    ids = upload(harness, account, library_id, "manifest", "payload")
    seqs: list[int] = []
    conflicts: list[int] = []
    lock = threading.Lock()

    def poster() -> None:
        client = harness.new_client()
        while True:
            with lock:
                if len(seqs) >= 20:
                    return
            latest = client.get(f"{API}/libraries/{library_id}/generations?limit=1", headers=account.headers).json()["latest_seq"]
            response = harness.post_generation(account, library_id, ids[0], ids, latest, client=client)
            with lock:
                if response.status_code == 201:
                    seqs.append(response.json()["seq"])
                else:
                    assert response.status_code == 409
                    conflicts.append(1)

    threads = [threading.Thread(target=poster) for _ in range(6)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert sorted(seqs) == list(range(1, len(seqs) + 1))
    assert len(set(seqs)) == len(seqs)
    with harness.connect() as conn:
        stored = [row[0] for row in conn.execute("SELECT seq FROM generations ORDER BY seq")]
    assert stored == sorted(seqs)


def test_generation_listing_pages_newest_first(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    ids = upload(harness, account, library_id, "manifest", "payload")
    for seq in range(5):
        harness.post_generation(account, library_id, ids[0], ids, seq)
    url = f"{API}/libraries/{library_id}/generations"
    first = harness.client.get(f"{url}?limit=2", headers=account.headers).json()["generations"]
    assert [item["seq"] for item in first] == [5, 4]
    older = harness.client.get(f"{url}?limit=2&before_seq=4", headers=account.headers).json()["generations"]
    assert [item["seq"] for item in older] == [3, 2]
    assert harness.client.get(f"{url}?limit=0", headers=account.headers).status_code == 400
    assert harness.client.get(f"{API}/libraries/{new_library_id()}/generations", headers=account.headers).status_code == 404


def test_generations_are_never_deleted_automatically(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    seq = 0
    for index in range(15):
        ids = upload(harness, account, library_id, f"manifest-{index}", f"payload-{index}")
        seq = harness.post_generation(account, library_id, ids[0], ids, seq).json()["seq"]
    harness.clock.advance(400 * DAY)
    with harness.connect() as conn:
        result = ops.gc(conn, harness.config, now=harness.clock())
        assert result.blobs_removed == 0
        assert conn.execute("SELECT COUNT(*) FROM generations").fetchone()[0] == 15
        assert conn.execute("SELECT COUNT(*) FROM blobs").fetchone()[0] == 30


def test_gc_removes_only_orphans_past_the_grace_period(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    referenced = harness.backup(account, library_id)
    [old_orphan] = upload(harness, account, library_id, "old orphan")
    harness.clock.advance(20 * 3600)
    [young_orphan] = upload(harness, account, library_id, "young orphan")
    used_before = harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]
    harness.clock.advance(5 * 3600)
    with harness.connect() as conn:
        result = ops.gc(conn, harness.config, now=harness.clock())
        remaining = {row[0] for row in conn.execute("SELECT blob_id FROM blobs")}
    assert result.blobs_removed == 1
    assert remaining == set(referenced) | {young_orphan}
    blob_root = harness.config.data_dir / "blobs" / account.user_id / library_id
    assert not (blob_root / old_orphan[:2] / old_orphan).exists()
    assert (blob_root / young_orphan[:2] / young_orphan).exists()
    used_after = harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]
    assert used_after == used_before - result.bytes_freed


def test_missing_check_refreshes_the_grace_period(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    [orphan] = upload(harness, account, library_id, "pending payload")
    harness.clock.advance(23 * 3600)
    harness.client.post(f"{API}/libraries/{library_id}/blobs/missing", json={"ids": [orphan]}, headers=account.headers)
    harness.clock.advance(23 * 3600)
    with harness.connect() as conn:
        assert ops.gc(conn, harness.config, now=harness.clock()).blobs_removed == 0


def test_gc_removes_stale_temporary_files(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    [blob_id] = upload(harness, account, library_id, "kept")
    leftover = harness.config.data_dir / "blobs" / account.user_id / library_id / blob_id[:2] / ".upload-leftover"
    leftover.write_bytes(b"partial")
    harness.backup(account, library_id, labels=("kept",))
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
    assert not leftover.exists()
    assert (leftover.parent / blob_id).exists()


def test_libraries_list_and_delete(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    first, second = new_library_id(), new_library_id()
    harness.backup(account, first)
    harness.backup(account, second, labels=("manifest-b",))
    libraries = harness.client.get(f"{API}/libraries", headers=account.headers).json()
    assert {item["library_id"] for item in libraries["libraries"]} == {first, second}
    assert libraries["server_epoch"]
    entry = next(item for item in libraries["libraries"] if item["library_id"] == first)
    assert entry["latest_seq"] == 1 and entry["generation_count"] == 1 and entry["blob_count"] == 2
    url = f"{API}/libraries/{first}/delete"
    assert harness.client.post(url, json={}, headers=account.headers).status_code == 400
    assert harness.client.post(url, json={"auth_key": b64(b"\0" * 32)}, headers=account.headers).status_code == 403
    used = harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]
    assert harness.client.post(url, json={"auth_key": b64(account.auth_key)}, headers=account.headers).status_code == 204
    remaining = harness.client.get(f"{API}/libraries", headers=account.headers).json()["libraries"]
    assert [item["library_id"] for item in remaining] == [second]
    # Files leave with the next gc, which runs under the maintenance lock.
    library_dir = harness.config.data_dir / "blobs" / account.user_id / first
    assert library_dir.exists()
    with harness.connect() as conn:
        ops.gc(conn, harness.config, now=harness.clock())
    assert not library_dir.exists()
    assert (harness.config.data_dir / "blobs" / account.user_id / second).exists()
    assert harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"] == used - entry["bytes"]
    assert harness.client.post(url, json={"auth_key": b64(account.auth_key)}, headers=account.headers).status_code == 404


def test_health(harness: Harness) -> None:
    assert harness.client.get(f"{API}/health").json() == {"ok": True}


def test_health_reports_failure_without_detail(tmp_path: Path) -> None:
    harness = Harness(tmp_path)
    (harness.config.data_dir / "lcp-sync.sqlite3").unlink()
    response = harness.client.get(f"{API}/health")
    assert response.status_code == 503
    assert response.json() == {"ok": False}


def expire(harness: Harness, account, library_id: str, **body):
    return harness.client.post(
        f"{API}/libraries/{library_id}/generations/expire",
        json={"auth_key": b64(account.auth_key), **body},
        headers=account.headers,
    )


def three_generations(harness: Harness, account, library_id: str) -> list[list[str]]:
    generations, seq = [], 0
    for index in range(3):
        ids = upload(harness, account, library_id, f"manifest-{index}", f"payload-{index}")
        seq = harness.post_generation(account, library_id, ids[0], ids, seq).json()["seq"]
        generations.append(ids)
    return generations


def test_expire_generations_by_seq_and_gc_frees_their_blobs(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    generations = three_generations(harness, account, library_id)
    used = harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]
    response = expire(harness, account, library_id, seqs=[1, 2])
    assert response.status_code == 200
    assert response.json() == {"expired": [1, 2]}
    listing = harness.client.get(f"{API}/libraries/{library_id}/generations", headers=account.headers).json()
    assert [item["seq"] for item in listing["generations"]] == [3]
    assert listing["latest_seq"] == 3
    with harness.connect() as conn:
        assert conn.execute("SELECT COUNT(*) FROM generation_blobs WHERE seq IN (1, 2)").fetchone()[0] == 0
        result = ops.gc(conn, harness.config, now=harness.clock() + 2 * DAY)
    assert result.blobs_removed == 4
    remaining = harness.client.get(f"{API}/account", headers=account.headers).json()["bytes_used"]
    assert remaining == used - result.bytes_freed
    url = f"{API}/libraries/{library_id}/blobs/missing"
    missing = harness.client.post(url, json={"ids": generations[0] + generations[2]}, headers=account.headers).json()
    assert missing == {"missing": generations[0]}


def test_expire_refuses_the_latest_generation_unless_asked(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    three_generations(harness, account, library_id)
    refused = expire(harness, account, library_id, seqs=[2, 3])
    assert refused.status_code == 409
    assert refused.json() == {"error": "latest_generation", "latest_seq": 3}
    before = expire(harness, account, library_id, before_seq=4)
    assert before.status_code == 409
    allowed = expire(harness, account, library_id, before_seq=4, include_latest=True)
    assert allowed.json() == {"expired": [1, 2, 3]}
    ids = upload(harness, account, library_id, "manifest-new")
    assert harness.post_generation(account, library_id, ids[0], ids, 3).json()["seq"] == 4


def test_expire_validates_its_body_and_needs_the_auth_key(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    three_generations(harness, account, library_id)
    assert expire(harness, account, library_id).status_code == 400
    assert expire(harness, account, library_id, seqs=[1], before_seq=2).status_code == 400
    assert expire(harness, account, library_id, seqs=[]).status_code == 400
    assert expire(harness, account, library_id, seqs=[0]).status_code == 400
    wrong = harness.client.post(
        f"{API}/libraries/{library_id}/generations/expire",
        json={"auth_key": b64(b"\1" * 32), "seqs": [1]},
        headers=account.headers,
    )
    assert wrong.status_code == 403
    assert expire(harness, account, new_library_id(), seqs=[1]).status_code == 404
    assert expire(harness, account, library_id, seqs=[1, 99]).json() == {"expired": [1]}


def test_gc_unlinks_files_after_commit(harness: Harness, monkeypatch) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    upload(harness, account, library_id, "orphan")
    seen = []
    original_unlink = Path.unlink
    with harness.connect() as conn:
        def unlink(path, *args, **kwargs):
            seen.append(conn.in_transaction)
            return original_unlink(path, *args, **kwargs)

        monkeypatch.setattr(Path, "unlink", unlink)
        assert ops.gc(conn, harness.config, now=harness.clock() + 2 * DAY).blobs_removed == 1
    assert seen and not any(seen)


def test_gc_reconciles_quota_and_sweeps_files_without_rows(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    kept = harness.backup(account, library_id)
    stray_old = harness.config.data_dir / "blobs" / account.user_id / library_id / "ab" / ("ab" + "0" * 62)
    stray_young = stray_old.with_name("ab" + "1" * 62)
    for stray in (stray_old, stray_young):
        stray.parent.mkdir(parents=True, exist_ok=True)
        stray.write_bytes(b"crashed before its row")
    now = harness.clock()
    os.utime(stray_old, (now - 2 * DAY, now - 2 * DAY))
    os.utime(stray_young, (now - 3600, now - 3600))
    with harness.connect() as conn:
        conn.execute("UPDATE users SET bytes_used = 999 WHERE user_id = ?", (account.user_id,))
        ops.gc(conn, harness.config, now=now)
        stored = conn.execute("SELECT SUM(size_bytes) FROM blobs").fetchone()[0]
        used = conn.execute("SELECT bytes_used FROM users").fetchone()[0]
    assert used == stored
    assert not stray_old.exists()
    assert stray_young.exists()
    for blob_id in kept:
        assert (harness.config.data_dir / "blobs" / account.user_id / library_id / blob_id[:2] / blob_id).exists()


def test_expire_never_removes_the_last_remaining_generation_without_include_latest(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    three_generations(harness, account, library_id)
    assert expire(harness, account, library_id, seqs=[3], include_latest=True).json() == {"expired": [3]}
    refused = expire(harness, account, library_id, before_seq=10)
    assert refused.status_code == 409
    assert refused.json() == {"error": "latest_generation", "latest_seq": 2}
    assert expire(harness, account, library_id, seqs=[2]).status_code == 409
    assert expire(harness, account, library_id, seqs=[1]).json() == {"expired": [1]}
    listing = harness.client.get(f"{API}/libraries/{library_id}/generations", headers=account.headers).json()
    assert [item["seq"] for item in listing["generations"]] == [2]
