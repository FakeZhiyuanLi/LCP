"""SQLite schema, connections and transactions.

Every primary and foreign key of user-owned data includes user_id. The invite
and throttle tables are not owned by any user, and meta holds server_epoch.
The agent_* tables hold agent grants and their server-readable shares.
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

# Agent access. token_hash is NULL once a grant's token is revoked or retired (a password
# change, an operator reset or a backup snapshot); the student rotates to get a new one.
# A grant's share is its current generation's classes and recordings. Transcript cues
# are stored once per (user, payload digest) and linked to each grant that uploaded it;
# the payload file itself is not kept.
AGENT_SCHEMA = """
CREATE TABLE IF NOT EXISTS agent_grants (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    grant_id TEXT NOT NULL,
    name TEXT NOT NULL,
    capabilities TEXT NOT NULL,
    publisher_device_id TEXT NOT NULL,
    start_date TEXT,
    start_at INTEGER,
    token_hash BLOB UNIQUE,
    token_issued_at INTEGER,
    token_expires_at INTEGER,
    created_at INTEGER NOT NULL,
    revoked_at INTEGER,
    latest_seq INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (user_id, grant_id)
);
CREATE TABLE IF NOT EXISTS agent_grant_classes (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    class_id TEXT NOT NULL,
    PRIMARY KEY (user_id, grant_id, class_id),
    FOREIGN KEY (user_id, grant_id) REFERENCES agent_grants (user_id, grant_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS agent_retired_tokens (
    token_hash BLOB PRIMARY KEY,
    user_id TEXT NOT NULL,
    retired_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS agent_share_generations (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    device_id TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    class_count INTEGER NOT NULL,
    recording_count INTEGER NOT NULL,
    payload_bytes INTEGER NOT NULL,
    PRIMARY KEY (user_id, grant_id, seq),
    FOREIGN KEY (user_id, grant_id) REFERENCES agent_grants (user_id, grant_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS agent_payloads (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL CHECK (size_bytes >= 0),
    cue_count INTEGER NOT NULL,
    index_bytes INTEGER NOT NULL CHECK (index_bytes >= 0),
    uses_recording_timing INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, sha256)
);
CREATE TABLE IF NOT EXISTS agent_grant_payloads (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    touched_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, grant_id, sha256),
    FOREIGN KEY (user_id, grant_id) REFERENCES agent_grants (user_id, grant_id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, sha256) REFERENCES agent_payloads (user_id, sha256)
);
CREATE INDEX IF NOT EXISTS agent_grant_payloads_by_payload ON agent_grant_payloads (user_id, sha256);
CREATE TABLE IF NOT EXISTS agent_share_charges (
    user_id TEXT NOT NULL REFERENCES users (user_id) ON DELETE CASCADE,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL CHECK (size_bytes >= 0),
    PRIMARY KEY (user_id, sha256)
);
CREATE TABLE IF NOT EXISTS agent_classes (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    class_id TEXT NOT NULL,
    course_code TEXT NOT NULL,
    title TEXT NOT NULL,
    term TEXT,
    section TEXT NOT NULL,
    instructor TEXT NOT NULL,
    PRIMARY KEY (user_id, grant_id, class_id),
    FOREIGN KEY (user_id, grant_id) REFERENCES agent_grants (user_id, grant_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS agent_recordings (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    recording_id TEXT NOT NULL,
    class_id TEXT NOT NULL,
    filename TEXT NOT NULL,
    captured_at TEXT,
    captured_sort REAL,
    time_zone_id TEXT,
    duration REAL,
    retired INTEGER NOT NULL DEFAULT 0,
    revision_id TEXT,
    transcript_sha256 TEXT,
    accepted_job_id TEXT,
    PRIMARY KEY (user_id, grant_id, recording_id),
    FOREIGN KEY (user_id, grant_id, class_id) REFERENCES agent_classes (user_id, grant_id, class_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS agent_recordings_by_class ON agent_recordings (user_id, grant_id, class_id, captured_sort);
CREATE INDEX IF NOT EXISTS agent_recordings_by_payload ON agent_recordings (user_id, transcript_sha256);
CREATE TABLE IF NOT EXISTS agent_cues (
    cue_id INTEGER PRIMARY KEY,
    user_id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    cue_index INTEGER NOT NULL,
    start_s REAL NOT NULL,
    end_s REAL NOT NULL,
    speaker TEXT,
    text TEXT NOT NULL,
    UNIQUE (user_id, sha256, cue_index)
);
CREATE VIRTUAL TABLE IF NOT EXISTS agent_cues_fts USING fts5(
    text, content='agent_cues', content_rowid='cue_id', tokenize='unicode61 remove_diacritics 2'
);
CREATE TRIGGER IF NOT EXISTS agent_cues_ai AFTER INSERT ON agent_cues BEGIN
    INSERT INTO agent_cues_fts (rowid, text) VALUES (new.cue_id, new.text);
END;
CREATE TRIGGER IF NOT EXISTS agent_cues_ad AFTER DELETE ON agent_cues BEGIN
    INSERT INTO agent_cues_fts (agent_cues_fts, rowid, text) VALUES ('delete', old.cue_id, old.text);
END;
CREATE TABLE IF NOT EXISTS agent_audit (
    user_id TEXT NOT NULL,
    grant_id TEXT NOT NULL,
    at INTEGER NOT NULL,
    tool TEXT NOT NULL,
    outcome TEXT NOT NULL,
    FOREIGN KEY (user_id, grant_id) REFERENCES agent_grants (user_id, grant_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS agent_audit_by_grant ON agent_audit (user_id, grant_id, at);
"""

# FTS5 secure-delete (SQLite 3.42.0 or newer) removes deleted terms from the index pages.
FTS_SECURE_DELETE_VERSION = (3, 42, 0)

# Share content that the server can read; dropped from backup snapshots.
AGENT_CONTENT_TABLES = (
    "agent_cues",
    "agent_recordings",
    "agent_classes",
    "agent_grant_payloads",
    "agent_payloads",
    "agent_share_charges",
)
AGENT_TABLES = (
    *AGENT_CONTENT_TABLES,
    "agent_audit",
    "agent_share_generations",
    "agent_grant_classes",
    "agent_retired_tokens",
    "agent_grants",
)

USER_TABLES = (*AGENT_TABLES, "generation_blobs", "generations", "blobs", "libraries", "reset_codes", "login_markers", "devices", "users")


def connect(config: Config) -> sqlite3.Connection:
    """Open the existing database; never create it implicitly."""
    uri = config.database_path.as_uri() + "?mode=rw"
    conn = sqlite3.connect(uri, uri=True, isolation_level=None, check_same_thread=False, timeout=5)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 5000")
    conn.execute("PRAGMA foreign_keys = ON")
    # Deleted rows (revoked shares) are overwritten in the file, not left in free pages.
    conn.execute("PRAGMA secure_delete = ON")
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
    for private in (config.blob_root, config.share_root):
        if not private.exists():
            private.mkdir(mode=0o700)
            os.chmod(private, 0o700)
    _create_private_file(config.server_secret_file, secrets.token_hex(32).encode())
    _create_private_file(config.database_path, b"")
    conn = connect(config)
    try:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.executescript(SCHEMA)
        migrate(conn)
        conn.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('schema_version', ?)", (SCHEMA_VERSION,))
        conn.execute("INSERT OR IGNORE INTO meta (key, value) VALUES ('server_epoch', ?)", (new_epoch(),))
    finally:
        conn.close()


def migrate(conn: sqlite3.Connection) -> bool:
    """Idempotent: create the agent tables and turn on FTS5 secure-delete where supported.

    Runs at `lcp-sync init` and at app start. Returns whether FTS5 secure-delete is on.
    """
    conn.executescript(AGENT_SCHEMA)
    if sqlite3.sqlite_version_info < FTS_SECURE_DELETE_VERSION:
        return False
    conn.execute("INSERT INTO agent_cues_fts (agent_cues_fts, rank) VALUES ('secure-delete', 1)")
    return True


def fts_secure_delete(conn: sqlite3.Connection) -> bool:
    row = conn.execute("SELECT v FROM agent_cues_fts_config WHERE k = 'secure-delete'").fetchone()
    return bool(row and row[0])


def checkpoint(conn: sqlite3.Connection) -> None:
    """Copy the WAL into the database and truncate it, so withdrawn rows leave the WAL.

    A reader holding an old snapshot can keep pages in the WAL; the next checkpoint
    (every later write, and gc) then completes it.
    """
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()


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
