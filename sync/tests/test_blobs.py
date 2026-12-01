"""Opaque blob storage: digests, identifiers, size limits, quota and the disk guard."""

import asyncio
import hashlib
import sqlite3
import tempfile
import threading
import time
from pathlib import Path

import pytest
from starlette.requests import ClientDisconnect

from conftest import API, Harness, blob_bytes, new_library_id
from lcp_sync import blobs, ops
from lcp_sync.ids import blob_path
from lcp_sync.store import UserStore


def stored_files(harness: Harness) -> list[Path]:
    root = harness.config.data_dir / "blobs"
    return sorted(path for path in root.rglob("*") if path.is_file()) if root.exists() else []


def blob_rows(harness: Harness) -> int:
    with harness.connect() as conn:
        return conn.execute("SELECT COUNT(*) FROM blobs").fetchone()[0]


def bytes_used(harness: Harness, user_id: str) -> int:
    with harness.connect() as conn:
        return conn.execute("SELECT bytes_used FROM users WHERE user_id = ?", (user_id,)).fetchone()[0]


def raw_request(harness: Harness, method: str, path: str, headers: dict[str, str], chunks: list[bytes]) -> tuple[int, int]:
    """Call the ASGI app directly; return the status and how many body chunks it read."""
    reads = 0
    status = 0

    async def receive():
        nonlocal reads
        if reads < len(chunks):
            reads += 1
            return {"type": "http.request", "body": chunks[reads - 1], "more_body": reads < len(chunks)}
        return {"type": "http.disconnect"}

    async def send(message):
        nonlocal status
        if message["type"] == "http.response.start":
            status = message["status"]

    scope = {
        "type": "http",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "method": method,
        "scheme": "http",
        "path": path,
        "raw_path": path.encode(),
        "root_path": "",
        "query_string": b"",
        "headers": [(name.lower().encode(), value.encode()) for name, value in headers.items()],
        "client": ("198.51.100.7", 50000),
        "server": ("testserver", 80),
    }
    asyncio.run(harness.app(scope, receive, send))
    return status, reads


def test_put_get_head_and_idempotent_put(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    blob_id, body = blob_bytes("sealed box", 300)
    first = harness.put_blob(account, library_id, body)
    assert first.status_code == 201
    assert bytes_used(harness, account.user_id) == 300
    again = harness.put_blob(account, library_id, body)
    assert again.status_code == 200
    assert bytes_used(harness, account.user_id) == 300
    url = f"{API}/libraries/{library_id}/blobs/{blob_id}"
    got = harness.client.get(url, headers=account.headers)
    assert got.status_code == 200 and got.content == body
    head = harness.client.head(url, headers=account.headers)
    assert head.status_code == 200 and head.headers["content-length"] == "300"
    other = harness.client.head(f"{API}/libraries/{library_id}/blobs/{'0' * 64}", headers=account.headers)
    assert other.status_code == 404
    assert harness.client.get(url).status_code == 401


def test_blob_is_written_under_user_and_library(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    blob_id, body = blob_bytes("layout")
    harness.put_blob(account, library_id, body)
    expected = harness.config.data_dir / "blobs" / account.user_id / library_id / blob_id[:2] / blob_id
    assert stored_files(harness) == [expected]
    assert expected.read_bytes() == body


def test_digest_must_match(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    _, body = blob_bytes("honest")
    wrong_id = hashlib.sha256(b"something else").hexdigest()
    response = harness.put_blob(account, library_id, body, blob_id=wrong_id)
    assert response.status_code == 400
    assert response.json() == {"error": "digest_mismatch"}
    assert blob_rows(harness) == 0
    assert stored_files(harness) == []
    assert bytes_used(harness, account.user_id) == 0


@pytest.mark.parametrize(
    "blob_id",
    ["A" * 64, "0" * 63, "0" * 65, "g" * 64, "..", "..%2F..%2Fescape", "%2e%2e", "0" * 62 + "%2F"],
)
def test_bad_blob_ids_are_rejected_before_any_path(harness: Harness, blob_id: str) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    for method in ("PUT", "GET", "HEAD"):
        response = harness.client.request(
            method, f"{API}/libraries/{library_id}/blobs/{blob_id}", content=b"x", headers=account.headers
        )
        assert response.status_code in (400, 404, 405)
    assert stored_files(harness) == []
    assert not (harness.config.data_dir / "blobs").exists() or not any((harness.config.data_dir / "blobs").iterdir())
    assert blob_rows(harness) == 0


@pytest.mark.parametrize("library_id", ["short", "Z" * 32, "../" + "0" * 29, "0" * 33])
def test_bad_library_ids_are_rejected(harness: Harness, library_id: str) -> None:
    account = harness.register("fictional-ada")
    blob_id, body = blob_bytes("x")
    response = harness.client.put(f"{API}/libraries/{library_id}/blobs/{blob_id}", content=body, headers=account.headers)
    assert response.status_code in (400, 404)
    assert stored_files(harness) == []


def test_blob_path_refuses_unsafe_components(tmp_path: Path) -> None:
    good_user, good_library, good_blob = "a" * 32, "b" * 32, "c" * 64
    assert blob_path(tmp_path, good_user, good_library, good_blob) == tmp_path / good_user / good_library / "cc" / good_blob
    for user, library, blob in [
        ("../" + "a" * 29, good_library, good_blob),
        (good_user, "/" + "b" * 31, good_blob),
        (good_user, good_library, "../" * 21 + "c"),
        (good_user, good_library, "C" * 64),
    ]:
        with pytest.raises(ValueError):
            blob_path(tmp_path, user, library, blob)


def test_oversize_is_rejected_from_content_length_before_reading(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    blob_id = "1" * 64
    headers = {**account.headers, "content-length": str(blobs.MAX_BLOB_BYTES + 1)}
    status, reads = raw_request(harness, "PUT", f"{API}/libraries/{library_id}/blobs/{blob_id}", headers, [b"x" * 100])
    assert status == 413
    assert reads == 0
    assert stored_files(harness) == [] and blob_rows(harness) == 0


def test_missing_content_length_is_refused(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    status, reads = raw_request(harness, "PUT", f"{API}/libraries/{new_library_id()}/blobs/{'1' * 64}", account.headers, [b"x"])
    assert status == 411
    assert reads == 0


def test_body_longer_than_content_length_is_rejected_while_reading(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    blob_id, body = blob_bytes("too long", 200)
    headers = {**account.headers, "content-length": "100"}
    status, _ = raw_request(harness, "PUT", f"{API}/libraries/{new_library_id()}/blobs/{blob_id}", headers, [body[:100], body[100:]])
    assert status == 413
    assert stored_files(harness) == [] and blob_rows(harness) == 0
    assert bytes_used(harness, account.user_id) == 0


def test_partial_upload_leaves_no_row_and_no_file(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    blob_id, body = blob_bytes("partial", 200)
    headers = {**account.headers, "content-length": "200"}
    status, _ = raw_request(harness, "PUT", f"{API}/libraries/{new_library_id()}/blobs/{blob_id}", headers, [body[:50]])
    assert status in (400, 499)
    assert stored_files(harness) == [] and blob_rows(harness) == 0
    assert bytes_used(harness, account.user_id) == 0


def test_writer_cleans_up_after_a_client_disconnect(tmp_path: Path) -> None:
    blob_id, body = blob_bytes("disconnect", 100)
    target = tmp_path / "aa" / blob_id

    async def chunks():
        yield body[:40]
        raise ClientDisconnect()

    with pytest.raises(ClientDisconnect):
        asyncio.run(blobs.write_blob(chunks(), target, blob_id, len(body)))
    assert [path for path in tmp_path.rglob("*") if path.is_file()] == []


def test_quota_is_enforced_atomically_under_concurrent_uploads(tmp_path: Path) -> None:
    harness = Harness(tmp_path, quota_bytes=10_000)
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    statuses: list[int] = []
    barrier = threading.Barrier(20)

    def upload(index: int) -> None:
        client = harness.new_client()
        _, body = blob_bytes(f"quota-{index:02d}", 1000)
        barrier.wait()
        statuses.append(harness.put_blob(account, library_id, body, client=client).status_code)

    threads = [threading.Thread(target=upload, args=(index,)) for index in range(20)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert statuses.count(201) == 10
    assert statuses.count(507) == 10
    with harness.connect() as conn:
        stored = conn.execute("SELECT COALESCE(SUM(size_bytes), 0) FROM blobs").fetchone()[0]
    assert stored == bytes_used(harness, account.user_id) == 10_000
    assert len(stored_files(harness)) == 10


def test_quota_error_names_the_quota(tmp_path: Path) -> None:
    harness = Harness(tmp_path, quota_bytes=100)
    account = harness.register("fictional-ada")
    _, body = blob_bytes("big", 101)
    response = harness.put_blob(account, new_library_id(), body)
    assert response.status_code == 507
    assert response.json() == {"error": "quota_exceeded"}


def test_disk_guard_returns_507(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    harness.disk.fraction = 0.14
    _, body = blob_bytes("disk")
    response = harness.put_blob(account, new_library_id(), body)
    assert response.status_code == 507
    assert response.json() == {"error": "server_storage_low"}
    assert stored_files(harness) == [] and blob_rows(harness) == 0
    harness.disk.fraction = 0.15
    assert harness.put_blob(account, new_library_id(), body).status_code == 201


def test_missing_reports_only_absent_blobs(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    present, body = blob_bytes("present")
    harness.put_blob(account, library_id, body)
    absent = hashlib.sha256(b"absent").hexdigest()
    url = f"{API}/libraries/{library_id}/blobs/missing"
    response = harness.client.post(url, json={"ids": [present, absent]}, headers=account.headers)
    assert response.status_code == 200
    assert response.json() == {"missing": [absent]}
    unknown_library = harness.client.post(
        f"{API}/libraries/{new_library_id()}/blobs/missing", json={"ids": [present]}, headers=account.headers
    )
    assert unknown_library.json() == {"missing": [present]}


def test_missing_validates_ids_and_batch_size(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    url = f"{API}/libraries/{new_library_id()}/blobs/missing"
    assert harness.client.post(url, json={"ids": ["../x"]}, headers=account.headers).status_code == 400
    too_many = [f"{index:064x}" for index in range(1001)]
    assert harness.client.post(url, json={"ids": too_many}, headers=account.headers).status_code == 400
    assert harness.client.post(url, json={"ids": too_many[:1000]}, headers=account.headers).status_code == 200


def test_put_blob_runs_every_store_call_off_the_event_loop(harness: Harness, monkeypatch) -> None:
    account = harness.register("fictional-ada")
    on_loop = []
    for name in ("touch_blob", "quota_allows", "commit_blob"):
        original = getattr(UserStore, name)

        def wrapper(self, *args, __original=original, **kwargs):
            try:
                asyncio.get_running_loop()
                on_loop.append(True)
            except RuntimeError:
                on_loop.append(False)
            return __original(self, *args, **kwargs)

        monkeypatch.setattr(UserStore, name, wrapper)
    library_id = new_library_id()
    _, body = blob_bytes("off loop")
    assert harness.put_blob(account, library_id, body).status_code == 201
    assert harness.put_blob(account, library_id, body).status_code == 200
    assert on_loop and not any(on_loop)


def test_database_busy_returns_503_with_retry_after(harness: Harness, monkeypatch) -> None:
    account = harness.register("fictional-ada")

    def busy(*args, **kwargs):
        raise sqlite3.OperationalError("database is locked")

    monkeypatch.setattr(UserStore, "commit_blob", busy)
    _, body = blob_bytes("busy")
    response = harness.put_blob(account, new_library_id(), body)
    assert response.status_code == 503
    assert response.headers["Retry-After"] == "1"
    assert response.json() == {"error": "busy"}
    monkeypatch.setattr(UserStore, "libraries", busy)
    listing = harness.client.get(f"{API}/libraries", headers=account.headers)
    assert listing.status_code == 503
    assert blob_rows(harness) == 0 and bytes_used(harness, account.user_id) == 0


def test_quota_is_charged_only_with_the_row(harness: Harness, monkeypatch) -> None:
    account = harness.register("fictional-ada")

    def crash(*args, **kwargs):
        raise RuntimeError("process killed between rename and commit")

    monkeypatch.setattr(UserStore, "commit_blob", crash)
    _, body = blob_bytes("crash", 500)
    assert harness.put_blob(account, new_library_id(), body).status_code == 500
    assert bytes_used(harness, account.user_id) == 0
    assert blob_rows(harness) == 0
    assert len(stored_files(harness)) == 1  # left for gc's 24-hour sweep


def test_a_row_whose_file_vanished_is_reported_missing_and_repaired(harness: Harness) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    blob_id, body = blob_bytes("vanished")
    harness.put_blob(account, library_id, body)
    [path] = stored_files(harness)
    path.unlink()
    url = f"{API}/libraries/{library_id}/blobs/missing"
    assert harness.client.post(url, json={"ids": [blob_id]}, headers=account.headers).json() == {"missing": [blob_id]}
    assert harness.put_blob(account, library_id, body).status_code in (200, 201)
    assert path.read_bytes() == body
    assert bytes_used(harness, account.user_id) == len(body)
    assert harness.client.get(f"{API}/libraries/{library_id}/blobs/{blob_id}", headers=account.headers).content == body


def test_gc_sweep_cannot_delete_a_blob_being_reuploaded(harness: Harness, monkeypatch) -> None:
    account = harness.register("fictional-ada")
    library_id = new_library_id()
    blob_id, body = blob_bytes("reupload", 200)
    target = harness.config.blob_root / account.user_id / library_id / blob_id[:2] / blob_id
    target.parent.mkdir(parents=True)
    target.write_bytes(body)  # left by a crash: a file with no row
    checked = threading.Event()
    original = ops._row_exists

    def slow_row_exists(conn, parts):
        found = original(conn, parts)
        if parts[-1] == blob_id:
            checked.set()
            time.sleep(0.5)  # an upload gets every chance to land here without the lock
        return found

    monkeypatch.setattr(ops, "_row_exists", slow_row_exists)
    results: dict = {}

    def run_gc() -> None:
        with harness.connect() as conn:
            results["gc"] = ops.gc(conn, harness.config, now=harness.clock())

    def upload() -> None:
        results["put"] = harness.put_blob(account, library_id, body, client=harness.new_client()).status_code

    sweeper = threading.Thread(target=run_gc)
    sweeper.start()
    assert checked.wait(5)
    uploader = threading.Thread(target=upload)
    uploader.start()
    sweeper.join(10)
    uploader.join(10)
    assert results["put"] == 201
    assert target.read_bytes() == body
    assert blob_rows(harness) == 1


def test_writer_recreates_a_directory_removed_by_gc(tmp_path: Path, monkeypatch) -> None:
    blob_id, body = blob_bytes("dir race", 100)
    target = tmp_path / "user" / "lib" / blob_id[:2] / blob_id
    original = tempfile.mkstemp
    calls = []

    def racing_mkstemp(*args, **kwargs):
        calls.append(1)
        if len(calls) == 1:
            target.parent.rmdir()  # gc removed the empty directory after our mkdir
        return original(*args, **kwargs)

    monkeypatch.setattr(blobs.tempfile, "mkstemp", racing_mkstemp)

    async def chunks():
        yield body

    asyncio.run(blobs.write_blob(chunks(), target, blob_id, len(body)))
    assert target.read_bytes() == body
    assert len(calls) == 2
