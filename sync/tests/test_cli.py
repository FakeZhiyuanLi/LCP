"""Operator CLI: init, invites, resets, deletion, gc, per-user export and import, stats."""

import io
import os
import sqlite3
import json
import stat
import tarfile
from pathlib import Path

import pytest

from conftest import API, DAY, PRIVACY_URL, Harness, b64, new_library_id
from lcp_sync import cli, ops
from lcp_sync.config import ConfigError, load_config


def write_config(path: Path, data_dir: Path, privacy_url: str = PRIVACY_URL) -> Path:
    path.write_text(
        f"""
data_dir = "{data_dir}"
socket_path = "{data_dir.parent / 'sync.sock'}"
host = "127.0.0.1"
port = 8199
server_secret_file = "{data_dir / 'server-secret'}"
quota_bytes = 1000000
privacy_notice_url = "{privacy_url}"

[argon2]
time_cost = 1
memory_cost_kib = 8
parallelism = 1
"""
    )
    return path


@pytest.fixture
def configured(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    config_path = write_config(tmp_path / "config.toml", tmp_path / "data")
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(config_path))
    return tmp_path / "data"


def run(capsys: pytest.CaptureFixture, *argv: str) -> tuple[int, str, str]:
    code = cli.main(list(argv))
    captured = capsys.readouterr()
    return code, captured.out, captured.err


def test_config_requires_environment_and_valid_fields(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("LCP_SYNC_CONFIG", raising=False)
    with pytest.raises(ConfigError):
        load_config()
    bad = tmp_path / "bad.toml"
    bad.write_text('data_dir = "relative/path"\n')
    with pytest.raises(ConfigError):
        load_config(bad)
    good = load_config(write_config(tmp_path / "good.toml", tmp_path / "data"))
    assert good.port == 8199 and good.argon2.memory_cost_kib == 8
    assert good.privacy_notice_url == PRIVACY_URL


def test_config_defaults(tmp_path: Path) -> None:
    path = tmp_path / "minimal.toml"
    path.write_text(f'data_dir = "{tmp_path / "data"}"\n')
    config = load_config(path)
    assert config.host == "127.0.0.1"
    assert config.port is None
    assert config.quota_bytes == 250 * 1024 * 1024
    assert config.privacy_notice_url == ""
    assert (config.argon2.time_cost, config.argon2.memory_cost_kib) == (3, 65536)
    assert config.server_secret_file == tmp_path / "data" / "server-secret"


def test_init_creates_private_database_and_secret(configured: Path, capsys) -> None:
    code, out, _ = run(capsys, "init")
    assert code == 0
    secret = configured / "server-secret"
    database = configured / "lcp-sync.sqlite3"
    assert stat.S_IMODE(secret.stat().st_mode) == 0o600
    assert stat.S_IMODE(database.stat().st_mode) == 0o600
    assert stat.S_IMODE(configured.stat().st_mode) == 0o700
    original = secret.read_bytes()
    assert original.hex() not in out and original.decode(errors="ignore") not in out
    assert run(capsys, "init")[0] == 0
    assert secret.read_bytes() == original


def test_invite_create_prints_the_code_once(configured: Path, capsys) -> None:
    run(capsys, "init")
    code, out, _ = run(capsys, "invite", "create")
    assert code == 0
    invite = out.split("Invite code: ")[1].split()[0]
    assert PRIVACY_URL in out
    assert invite not in (configured / "lcp-sync.sqlite3").read_bytes().decode(errors="ignore")
    assert len(invite) >= 22


def test_invite_create_refuses_without_privacy_notice(tmp_path: Path, monkeypatch, capsys) -> None:
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(write_config(tmp_path / "c.toml", tmp_path / "data", privacy_url="")))
    run(capsys, "init")
    code, out, err = run(capsys, "invite", "create")
    assert code != 0
    assert "privacy" in err.lower()
    assert "Invite code" not in out


def test_reset_cancel_purge_gc_and_stats(tmp_path: Path, monkeypatch, capsys) -> None:
    harness = Harness(tmp_path)
    config_path = write_config(tmp_path / "c.toml", harness.config.data_dir)
    monkeypatch.setenv("LCP_SYNC_CONFIG", str(config_path))
    account = harness.register("fictional-ada")
    harness.backup(account, new_library_id())

    code, out, _ = run(capsys, "reset", "create", "fictional-ada", "--identity-check", "fictional call")
    assert code == 0 and "Reset code: " in out
    assert run(capsys, "reset", "create", "fictional-nobody", "--identity-check", "x")[0] != 0

    harness.client.post(
        f"{API}/account/delete", json={"auth_key": b64(account.auth_key), "username": account.username}, headers=account.headers
    )
    assert run(capsys, "account", "cancel-delete", "fictional-ada")[0] == 0
    assert run(capsys, "account", "cancel-delete", "fictional-ada")[0] != 0
    code, out, _ = run(capsys, "account", "purge-due")
    assert code == 0 and "0 account" in out

    code, out, _ = run(capsys, "gc")
    assert code == 0 and "Removed 0 orphan blob" in out

    code, out, _ = run(capsys, "stats")
    stats = json.loads(out)
    assert stats["users"] == 1 and stats["libraries"] == 1 and stats["generations"] == 1 and stats["blobs"] == 2
    assert "fictional-ada" not in out


def test_gc_skips_while_a_backup_holds_the_maintenance_lock(harness: Harness) -> None:
    with ops.maintenance_lock(harness.config) as held:
        assert held
        with harness.connect() as conn, pytest.raises(ops.OperatorError):
            ops.gc(conn, harness.config, now=harness.clock())


def snapshot(harness: Harness, account) -> dict:
    with harness.connect() as conn:
        tables = {}
        for table in ("libraries", "blobs", "generations", "generation_blobs"):
            rows = conn.execute(f"SELECT * FROM {table} WHERE user_id = ? ORDER BY 2, 3", (account.user_id,)).fetchall()
            tables[table] = [tuple(row) for row in rows]
    files = sorted(
        (str(path.relative_to(harness.config.data_dir)), path.read_bytes())
        for path in (harness.config.data_dir / "blobs" / account.user_id).rglob("*")
        if path.is_file()
    )
    return {"tables": tables, "files": files}


def test_export_and_import_restore_one_user(harness: Harness, tmp_path: Path) -> None:
    alice = harness.register("fictional-alice")
    bob = harness.register("fictional-bob")
    library_id = new_library_id()
    harness.backup(alice, library_id)
    harness.backup(bob, new_library_id())
    archive = tmp_path / "alice.tar"
    before = snapshot(harness, alice)
    bob_before = snapshot(harness, bob)
    with harness.connect() as conn:
        ops.export_user(conn, harness.config, "fictional-alice", archive)
        with pytest.raises(ops.OperatorError):
            ops.import_user(conn, harness.config, archive, replace=False)
        epoch = conn.execute("SELECT value FROM meta WHERE key = 'server_epoch'").fetchone()[0]

    harness.backup(alice, library_id, labels=("manifest-2", "payload-2"), base_seq=1)
    assert snapshot(harness, alice) != before

    with harness.connect() as conn:
        ops.import_user(conn, harness.config, archive, replace=True)
        new_epoch = conn.execute("SELECT value FROM meta WHERE key = 'server_epoch'").fetchone()[0]
    assert snapshot(harness, alice) == before
    assert snapshot(harness, bob) == bob_before
    assert new_epoch == epoch  # only the imported account's epoch moves
    assert harness.client.get(f"{API}/devices", headers=alice.headers).status_code == 401
    assert harness.login(alice).status_code == 200
    assert harness.client.get(f"{API}/devices", headers=bob.headers).status_code == 200


def test_import_refuses_a_tampered_archive_before_changing_state(harness: Harness, tmp_path: Path) -> None:
    alice = harness.register("fictional-alice")
    harness.backup(alice, new_library_id())
    archive = tmp_path / "alice.tar"
    tampered = tmp_path / "tampered.tar"
    with harness.connect() as conn:
        ops.export_user(conn, harness.config, "fictional-alice", archive)
    with tarfile.open(archive) as source, tarfile.open(tampered, "w") as target:
        for member in source.getmembers():
            data = source.extractfile(member).read()
            if member.name.startswith("blobs/"):
                data = b"tampered" + data
                member.size = len(data)
            target.addfile(member, io.BytesIO(data))
    before = snapshot(harness, alice)
    with harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.import_user(conn, harness.config, tampered, replace=True)
    assert snapshot(harness, alice) == before


def test_import_rejects_unsafe_member_names(harness: Harness, tmp_path: Path) -> None:
    alice = harness.register("fictional-alice")
    harness.backup(alice, new_library_id())
    archive = tmp_path / "alice.tar"
    evil = tmp_path / "evil.tar"
    with harness.connect() as conn:
        ops.export_user(conn, harness.config, "fictional-alice", archive)
    with tarfile.open(archive) as source, tarfile.open(evil, "w") as target:
        for member in source.getmembers():
            target.addfile(member, source.extractfile(member))
        extra = tarfile.TarInfo("blobs/../../escape")
        extra.size = 1
        target.addfile(extra, io.BytesIO(b"x"))
    with harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.import_user(conn, harness.config, evil, replace=True)
    assert not (tmp_path / "escape").exists()


def test_purge_due_removes_files_and_frees_username(harness: Harness) -> None:
    alice = harness.register("fictional-alice")
    harness.backup(alice, new_library_id())
    harness.client.post(
        f"{API}/account/delete", json={"auth_key": b64(alice.auth_key), "username": alice.username}, headers=alice.headers
    )
    with harness.connect() as conn:
        assert ops.purge_due(conn, harness.config, now=harness.clock() + 7 * DAY) == ["fictional-alice"]
    harness.register("fictional-alice")


def test_backup_writes_database_and_linked_blobs(harness: Harness, tmp_path: Path) -> None:
    alice = harness.register("fictional-alice")
    ids = harness.backup(alice, new_library_id())
    destination = tmp_path / "snapshots" / "one"
    with harness.connect() as conn:
        assert ops.backup(conn, harness.config, destination) == len(ids)
        with pytest.raises(ops.OperatorError):
            ops.backup(conn, harness.config, destination)
    assert (destination / "COMPLETE").exists()
    assert stat.S_IMODE((destination / "lcp-sync.sqlite3").stat().st_mode) == 0o640
    assert stat.S_IMODE(destination.stat().st_mode) == 0o750
    assert all(stat.S_IMODE(p.stat().st_mode) in (0o640, 0o750) for p in (destination / "blobs").rglob("*"))
    assert stat.S_IMODE((harness.config.data_dir / "blobs").stat().st_mode) == 0o700
    copied = sqlite3.connect(destination / "lcp-sync.sqlite3")
    assert copied.execute("SELECT COUNT(*) FROM blobs").fetchone()[0] == len(ids)
    copied.close()
    linked = sorted(path.name for path in (destination / "blobs").rglob("*") if path.is_file())
    assert linked == sorted(ids)


def test_backup_modes_ignore_a_restrictive_umask(harness: Harness, tmp_path: Path) -> None:
    # The maintenance unit runs with UMask=0077; a pull account in the service group
    # must still read every snapshot file, COMPLETE included.
    alice = harness.register("fictional-alice")
    assert harness.backup(alice, new_library_id())
    destination = tmp_path / "snapshots" / "umask"
    previous = os.umask(0o077)
    try:
        with harness.connect() as conn:
            assert ops.backup(conn, harness.config, destination) > 0
    finally:
        os.umask(previous)
    modes = {p: stat.S_IMODE(p.stat().st_mode) for p in [destination, *destination.rglob("*")]}
    assert destination / "COMPLETE" in modes
    wrong = {
        str(p.relative_to(destination)): oct(mode)
        for p, mode in modes.items()
        if mode != (0o750 if p.is_dir() else 0o640)
    }
    assert wrong == {}


def test_backup_refuses_while_the_lock_is_held(harness: Harness, tmp_path: Path) -> None:
    with ops.maintenance_lock(harness.config), harness.connect() as conn, pytest.raises(ops.OperatorError):
        ops.backup(conn, harness.config, tmp_path / "snap")
    assert not (tmp_path / "snap").exists()


def test_app_factory_reads_the_configured_file(configured: Path, capsys) -> None:
    run(capsys, "init")
    from fastapi.testclient import TestClient

    from lcp_sync.app import create_app

    client = TestClient(create_app())
    assert client.get(f"{API}/health").json() == {"ok": True}
    assert client.get("/docs").status_code == 404
    assert client.get(f"{API}/openapi.json").status_code == 404
