"""SQLite schema, connections and transactions.

Every primary and foreign key of user-owned data includes user_id. The invite
and throttle tables are not owned by any user, and meta holds server_epoch.
"""

import os
import secrets
import sqlite3
import time
from collections.abc import Iterator
from contextlib import contextmanager

from .config import Config

SCHEMA_VERSION = "1"

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS users (
    user_id TEXT PRIMARY KEY,
    username TEXT NOT NULL UNIQUE,
    salt BLOB NOT NULL,
    auth_hash TEXT NOT NULL,
    wrapped_key BLOB NOT NULL,
    recovery_wrapped_key BLOB NOT NULL,
    bytes_used INTEGER NOT NULL DEFAULT 0 CHECK (bytes_used >= 0),
    quota_bytes INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    delete_due_at INTEGER,
    epoch TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS devices (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    token_hash BLOB NOT NULL UNIQUE,
    name TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, device_id)
);
CREATE TABLE IF NOT EXISTS libraries (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    library_id TEXT NOT NULL,
    latest_seq INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, library_id)
);
CREATE TABLE IF NOT EXISTS blobs (
    user_id TEXT NOT NULL,
    library_id TEXT NOT NULL,
    blob_id TEXT NOT NULL,
    size_bytes INTEGER NOT NULL CHECK (size_bytes >= 0),
    created_at INTEGER NOT NULL,
    touched_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, library_id, blob_id),
    FOREIGN KEY (user_id, library_id) REFERENCES libraries (user_id, library_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS generations (
    user_id TEXT NOT NULL,
    library_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    manifest_blob_id TEXT NOT NULL,
    blob_count INTEGER NOT NULL,
    total_bytes INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, library_id, seq),
    FOREIGN KEY (user_id, library_id) REFERENCES libraries (user_id, library_id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, library_id, manifest_blob_id) REFERENCES blobs (user_id, library_id, blob_id)
);
CREATE TABLE IF NOT EXISTS generation_blobs (
    user_id TEXT NOT NULL,
    library_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    blob_id TEXT NOT NULL,
    PRIMARY KEY (user_id, library_id, seq, blob_id),
    FOREIGN KEY (user_id, library_id, seq) REFERENCES generations (user_id, library_id, seq) ON DELETE CASCADE,
    FOREIGN KEY (user_id, library_id, blob_id) REFERENCES blobs (user_id, library_id, blob_id)
);
CREATE INDEX IF NOT EXISTS generation_blobs_by_blob ON generation_blobs (user_id, library_id, blob_id);
CREATE TABLE IF NOT EXISTS login_markers (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    marker_hash BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, marker_hash)
);
CREATE TABLE IF NOT EXISTS reset_codes (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    code_hash BLOB NOT NULL UNIQUE,
    identity_check TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    used_at INTEGER,
    PRIMARY KEY (user_id, code_hash)
);
CREATE TABLE IF NOT EXISTS invites (
    code_hash BLOB PRIMARY KEY,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    used_at INTEGER,
    bootstrap INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS auth_throttle (
    throttle_key TEXT PRIMARY KEY,
    failures INTEGER NOT NULL,
    last_failure_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS prefix_budget (
    prefix_key TEXT PRIMARY KEY,
    window_start REAL NOT NULL,
    attempts INTEGER NOT NULL
);
"""

USER_TABLES = ("generation_blobs", "generations", "blobs", "libraries", "reset_codes", "login_markers", "devices", "users")


def connect(config: Config) -> sqlite3.Connection:
    """Open the existing database; never create it implicitly."""
    uri = config.database_path.as_uri() + "?mode=rw"
    conn = sqlite3.connect(uri, uri=True, isolation_level=None, check_same_thread=False, timeout=5)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 5000")
    conn.execute("PRAGMA foreign_keys = ON")
    return conn


@contextmanager
def immediate(conn: sqlite3.Connection) -> Iterator[None]:
    """One write transaction that takes the write lock up front."""
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    conn.execute("COMMIT")


def initialize(config: Config) -> None:
    """Create the data directory, server secret and database with private modes."""
    if not config.data_dir.exists():
        config.data_dir.mkdir(mode=0o700, parents=True)
        os.chmod(config.data_dir, 0o700)
    if not config.blob_root.exists():
        config.blob_root.mkdir(mode=0o700)
        os.chmod(config.blob_root, 0o700)
    _create_private_file(config.server_secret_file, secrets.token_hex(32).encode())
    _create_private_file(config.database_path, b"")
    conn = connect(config)
    try:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.executescript(SCHEMA)
        conn.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('schema_version', ?)", (SCHEMA_VERSION,))
        conn.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('server_epoch', ?)", (new_epoch(),))
    finally:
        conn.close()


def _create_private_file(path, content: bytes) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        return
    with os.fdopen(fd, "wb") as handle:
        handle.write(content)


def read_secret(config: Config) -> bytes:
    secret = config.server_secret_file.read_bytes().strip()
    if len(secret) < 32:
        raise ValueError("server secret file is too short; run lcp-sync init")
    return secret


def server_epoch(conn: sqlite3.Connection) -> str:
    return conn.execute("SELECT value FROM meta WHERE key = 'server_epoch'").fetchone()[0]


def new_epoch() -> str:
    """Epochs sort by creation time, so the newer of the server and user epochs wins."""
    return f"{time.time_ns():020d}-{secrets.token_hex(4)}"


def rotate_epoch(conn: sqlite3.Connection) -> str:
    epoch = new_epoch()
    conn.execute("UPDATE meta SET value = ? WHERE key = 'server_epoch'", (epoch,))
    return epoch


def effective_epoch(conn: sqlite3.Connection, user_id: str) -> str:
    """max(server epoch, user epoch): a per-user import changes only that user's value."""
    row = conn.execute("SELECT epoch FROM users WHERE user_id = ?", (user_id,)).fetchone()
    return max(server_epoch(conn), row["epoch"] if row else "")
