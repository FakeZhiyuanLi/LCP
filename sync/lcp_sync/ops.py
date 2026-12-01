"""Operator actions behind the CLI: codes, deletion, GC, backup, per-user export and import, stats."""

import base64
import fcntl
import hashlib
import io
import json
import os
import shutil
import sqlite3
import tarfile
import tempfile
import time
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

from . import agent_shares, db, throttle
from .agent_tokens import RETIRED_TOKEN_SECONDS
from .agent_grants import AUDIT_RETENTION_SECONDS, AUDIT_ROWS_PER_GRANT
from .blobs import TEMP_PREFIX, disk_free_fraction, exclusive_upload_lock
from .config import Config
from .ids import blob_path, is_blob_id, is_hex_id, is_username, user_dir
from .store import LOGIN_MARKER_SECONDS
from .security import code_hash, new_code  # noqa: F401 - code_hash is part of this module's API

DAY = 86_400
INVITE_SECONDS = 7 * DAY
RESET_SECONDS = DAY
GC_GRACE_SECONDS = DAY
EXPORT_FORMAT = "lcp-sync-user-export-1"
EXPORT_TABLES = ("users", "libraries", "blobs", "generations", "generation_blobs")
MAX_MANIFEST_BYTES = 64 * 1024 * 1024
READ_CHUNK = 1024 * 1024


class OperatorError(Exception):
    """An operator command cannot proceed; the message says why."""


@dataclass(frozen=True)
class GcResult:
    blobs_removed: int
    bytes_freed: int
    temp_files_removed: int
    orphan_files_removed: int


@contextmanager
def maintenance_lock(config: Config) -> Iterator[bool]:
    """Exclusive lock shared by GC, purge, export, import and the backup snapshot."""
    fd = os.open(config.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        yield True
    finally:
        os.close(fd)


@contextmanager
def _locked(config: Config) -> Iterator[None]:
    with maintenance_lock(config) as held:
        if not held:
            raise OperatorError("another maintenance task or backup holds the lock; try again later")
        yield


# Codes and accounts ---------------------------------------------------------------


def create_invite(conn: sqlite3.Connection, config: Config, *, now: float, bootstrap: bool = False) -> str:
    """A regular invite needs a privacy-notice URL. A bootstrap invite, for the operator's
    own first account, is allowed only while no account exists and works only then."""
    with db.immediate(conn):
        if bootstrap:
            if conn.execute("SELECT 1 FROM users LIMIT 1").fetchone():
                raise OperatorError("a bootstrap invite is only for the first account; accounts already exist")
        elif not config.privacy_notice_url:
            raise OperatorError("set privacy_notice_url in the configuration before creating invites")
        code = new_code()
        conn.execute(
            "INSERT INTO invites (code_hash, created_at, expires_at, bootstrap) VALUES (?, ?, ?, ?)",
            (code_hash(code), int(now), int(now) + INVITE_SECONDS, int(bootstrap)),
        )
    return code


def create_reset(conn: sqlite3.Connection, username: str, identity_check: str, *, now: float) -> str:
    note = identity_check.strip()
    if not note or len(note) > 500:
        raise OperatorError("record the identity check you made (1-500 characters)")
    row = conn.execute("SELECT user_id FROM users WHERE username = ?", (username,)).fetchone()
    if row is None:
        raise OperatorError("no such account")
    code = new_code()
    with db.immediate(conn):
        conn.execute(  # at most one open reset code per account
            "UPDATE reset_codes SET used_at = ? WHERE user_id = ? AND used_at IS NULL", (int(now), row["user_id"])
        )
        conn.execute(
            "INSERT INTO reset_codes (user_id, code_hash, identity_check, created_at, expires_at) VALUES (?, ?, ?, ?, ?)",
            (row["user_id"], code_hash(code), note, int(now), int(now) + RESET_SECONDS),
        )
    return code


def cancel_delete(conn: sqlite3.Connection, username: str) -> bool:
    cursor = conn.execute(
        "UPDATE users SET delete_due_at = NULL WHERE username = ? AND delete_due_at IS NOT NULL", (username,)
    )
    return cursor.rowcount == 1


def _delete_user_rows(conn: sqlite3.Connection, user_id: str) -> None:
    for table in db.USER_TABLES:
        conn.execute(f"DELETE FROM {table} WHERE user_id = ?", (user_id,))


def purge_due(conn: sqlite3.Connection, config: Config, *, now: float) -> list[str]:
    """Hard-delete accounts whose 7-day hold has passed, with their blob files."""
    purged = []
    with _locked(config):
        due = conn.execute(
            "SELECT user_id, username FROM users WHERE delete_due_at IS NOT NULL AND delete_due_at <= ? ORDER BY username",
            (int(now),),
        ).fetchall()
        for row in due:
            with db.immediate(conn):
                _delete_user_rows(conn, row["user_id"])
            shutil.rmtree(user_dir(config.blob_root, row["user_id"]), ignore_errors=True)
            shutil.rmtree(user_dir(config.share_root, row["user_id"]), ignore_errors=True)
            purged.append(row["username"])
    return purged


# Garbage collection -----------------------------------------------------------------


def gc(conn: sqlite3.Connection, config: Config, *, now: float) -> GcResult:
    """Collect garbage under the maintenance lock. Never removes generations.

    In one transaction: delete blob rows no generation references and untouched
    for 24 hours, delete agent share payload rows no current share generation
    references and untouched for 24 hours, prune the agent audit, and reconcile every
    user's bytes_used with SUM(blob sizes) plus its agent share charges, which also
    repairs any charge left by a crash. After COMMIT, without holding the
    write lock: remove blob files that have no row and stale temp files, both only
    when older than 24 hours, so a file just renamed by an upload is never taken.
    """
    cutoff = int(now) - GC_GRACE_SECONDS
    with _locked(config):
        with db.immediate(conn):
            removed = conn.execute(
                """
                DELETE FROM blobs AS b
                WHERE b.touched_at < ? AND NOT EXISTS (
                    SELECT 1 FROM generation_blobs g
                    WHERE g.user_id = b.user_id AND g.library_id = b.library_id AND g.blob_id = b.blob_id
                )
                RETURNING size_bytes
                """,
                (cutoff,),
            ).fetchall()
            _collect_staged_payloads(conn, cutoff)
            conn.execute(
                """
                UPDATE users SET bytes_used = (
                    SELECT COALESCE(SUM(size_bytes), 0) FROM blobs b WHERE b.user_id = users.user_id
                ) + (
                    SELECT COALESCE(SUM(size_bytes), 0) FROM agent_share_charges c WHERE c.user_id = users.user_id
                )
                """
            )
            throttle.prune(conn, now)
            conn.execute("DELETE FROM login_markers WHERE created_at < ?", (int(now) - LOGIN_MARKER_SECONDS,))
            conn.execute("DELETE FROM agent_audit WHERE at < ?", (int(now) - AUDIT_RETENTION_SECONDS,))
            conn.execute(
                """
                DELETE FROM agent_audit WHERE rowid IN (
                    SELECT rowid FROM (
                        SELECT rowid, ROW_NUMBER() OVER (PARTITION BY user_id, grant_id ORDER BY at DESC, rowid DESC) AS n
                        FROM agent_audit
                    ) WHERE n > ?
                )
                """,
                (AUDIT_ROWS_PER_GRANT,),
            )
            conn.execute("DELETE FROM agent_retired_tokens WHERE retired_at < ?", (int(now) - RETIRED_TOKEN_SECONDS,))
        try:
            with exclusive_upload_lock(config.upload_lock_path):
                temp_removed, orphan_removed = _sweep_files(conn, config, cutoff)
                temp_removed += _sweep_share_files(config, cutoff)
        except TimeoutError as error:
            raise OperatorError("uploads kept the upload lock busy; run gc again later") from error
        db.checkpoint(conn)
    return GcResult(len(removed), sum(row["size_bytes"] for row in removed), temp_removed, orphan_removed)


def _collect_staged_payloads(conn: sqlite3.Connection, cutoff: int) -> None:
    """Unlink staged payloads that no current generation of their grant references, after
    the grace period, and delete cue sets that no grant links any more."""
    stale = conn.execute(
        """
        SELECT user_id, grant_id, sha256 FROM agent_grant_payloads l
        WHERE l.touched_at < ? AND NOT EXISTS (
            SELECT 1 FROM agent_recordings r
            WHERE r.user_id = l.user_id AND r.grant_id = l.grant_id AND r.transcript_sha256 = l.sha256
        )
        """,
        (cutoff,),
    ).fetchall()
    for row in stale:
        conn.execute(
            "DELETE FROM agent_grant_payloads WHERE user_id = ? AND grant_id = ? AND sha256 = ?",
            (row["user_id"], row["grant_id"], row["sha256"]),
        )
    orphans = conn.execute(
        """
        SELECT user_id, sha256 FROM agent_payloads p WHERE NOT EXISTS (
            SELECT 1 FROM agent_grant_payloads l WHERE l.user_id = p.user_id AND l.sha256 = p.sha256
        )
        """
    ).fetchall()
    for row in orphans:
        agent_shares.delete_orphan_payloads(conn, row["user_id"], [row["sha256"]])


def _sweep_share_files(config: Config, cutoff: int) -> int:
    """Remove upload files left by an interrupted upload (none are kept otherwise), then empty directories."""
    root = config.share_root
    if not root.exists():
        return 0
    removed = 0
    for path in sorted(root.rglob("*")):
        if path.is_file() and path.stat().st_mtime < cutoff:
            path.unlink(missing_ok=True)
            removed += 1
    for directory in sorted((p for p in root.rglob("*") if p.is_dir()), reverse=True):
        if not any(directory.iterdir()):
            directory.rmdir()
    return removed


def _row_exists(conn: sqlite3.Connection, parts: tuple[str, ...]) -> bool:
    user_id, library_id, _, blob_id = parts
    row = conn.execute(
        "SELECT 1 FROM blobs WHERE user_id = ? AND library_id = ? AND blob_id = ?", (user_id, library_id, blob_id)
    ).fetchone()
    return row is not None


def _sweep_files(conn: sqlite3.Connection, config: Config, cutoff: int) -> tuple[int, int]:
    """Remove old temp files and old blob files without a row, then empty directories."""
    if not config.blob_root.exists():
        return 0, 0
    temp_removed = orphan_removed = 0
    for path in sorted(config.blob_root.rglob("*")):
        if not path.is_file() or path.stat().st_mtime >= cutoff:
            continue
        if path.name.startswith(TEMP_PREFIX):
            path.unlink(missing_ok=True)
            temp_removed += 1
            continue
        parts = path.relative_to(config.blob_root).parts
        if len(parts) != 4 or not (is_hex_id(parts[0]) and is_hex_id(parts[1]) and is_blob_id(parts[3])):
            continue  # not laid out by this server; leave it alone
        if not _row_exists(conn, parts):
            path.unlink(missing_ok=True)
            orphan_removed += 1
    for directory in sorted((p for p in config.blob_root.rglob("*") if p.is_dir()), reverse=True):
        if not any(directory.iterdir()):
            directory.rmdir()
    return temp_removed, orphan_removed


# Backup snapshot ---------------------------------------------------------------------


def backup(conn: sqlite3.Connection, config: Config, destination: Path, *, now: float | None = None) -> int:
    """Write a consistent SQLite backup and a hard-linked blob tree into a new directory.

    The database is copied to a private temp file (0600, in a 0700 directory), its
    agent share content is scrubbed and its agent tokens retired, it is compacted
    and verified, and only then given its final mode and name. Blobs are immutable
    once renamed into place, so hard links are a safe snapshot. GC is paused for the
    duration through the maintenance lock. Returns the number of blob files linked.
    """
    if destination.exists():
        raise OperatorError(f"{destination} already exists")
    with _locked(config):
        # Private while it is built; group-readable (0750 dirs, 0640 files) once complete,
        # so a pull account in the service group can read snapshots/ and nothing else.
        destination.mkdir(mode=0o700, parents=True)
        os.chmod(destination, 0o700)
        temp = destination / ".lcp-sync.sqlite3.partial"
        os.close(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
        try:
            target = sqlite3.connect(temp)
            try:
                conn.backup(target)
                target.execute("PRAGMA journal_mode = DELETE")
                target.execute("PRAGMA secure_delete = ON")
                _scrub_agent_content(target, int(time.time() if now is None else now))
                _verify_snapshot(target)
            finally:
                target.close()
            os.chmod(temp, 0o640)
            os.replace(temp, destination / "lcp-sync.sqlite3")
        except BaseException:
            temp.unlink(missing_ok=True)
            raise
        linked = 0
        if config.blob_root.exists():
            for source in sorted(config.blob_root.rglob("*")):
                if source.is_file() and not source.name.startswith(TEMP_PREFIX):
                    link = destination / "blobs" / source.relative_to(config.blob_root)
                    for parent in reversed(link.relative_to(destination).parents[:-1]):
                        (destination / parent).mkdir(mode=0o750, exist_ok=True)
                        os.chmod(destination / parent, 0o750)
                    os.link(source, link)
                    os.chmod(link, 0o640)  # same inode as the live blob, which stays behind 0700 blobs/
                    linked += 1
        os.chmod(destination, 0o750)
        complete = destination / "COMPLETE"
        complete.write_text("lcp-sync backup snapshot\n")
        os.chmod(complete, 0o640)  # not left to the umask (the maintenance unit uses 0077)
    return linked


def _scrub_agent_content(snapshot: sqlite3.Connection, now: int) -> None:
    """Keep snapshots ciphertext-only and force rotation after a restore.

    Drops server-readable share content and its charges, and moves every agent
    token hash to the retired list, so a restored snapshot answers old tokens with
    token_revoked. Grants remain; after a restore each Mac rotates and republishes.
    """
    for table in db.AGENT_CONTENT_TABLES:
        snapshot.execute(f"DELETE FROM {table}")
    snapshot.execute("DELETE FROM agent_share_generations")
    snapshot.execute("INSERT INTO agent_cues_fts (agent_cues_fts) VALUES ('rebuild')")
    snapshot.execute(
        """
        INSERT OR REPLACE INTO agent_retired_tokens (token_hash, user_id, retired_at)
        SELECT token_hash, user_id, ? FROM agent_grants WHERE token_hash IS NOT NULL
        """,
        (now,),
    )
    snapshot.execute("UPDATE agent_grants SET token_hash = NULL")
    snapshot.execute(
        "UPDATE users SET bytes_used = (SELECT COALESCE(SUM(size_bytes), 0) FROM blobs b WHERE b.user_id = users.user_id)"
    )
    snapshot.commit()
    snapshot.execute("VACUUM")


def _verify_snapshot(snapshot: sqlite3.Connection) -> None:
    if snapshot.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
        raise OperatorError("the snapshot database failed its integrity check")
    leftovers = sum(snapshot.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] for table in db.AGENT_CONTENT_TABLES)
    tokens = snapshot.execute("SELECT COUNT(*) FROM agent_grants WHERE token_hash IS NOT NULL").fetchone()[0]
    if leftovers or tokens:
        raise OperatorError("the snapshot still holds agent share content or tokens")


# Per-user export and import -----------------------------------------------------------


def _encode_row(row: sqlite3.Row) -> dict:
    return {key: {"b64": base64.b64encode(row[key]).decode()} if isinstance(row[key], bytes) else row[key] for key in row.keys()}


def _decode_value(value: object) -> object:
    if isinstance(value, dict) and set(value) == {"b64"} and isinstance(value["b64"], str):
        return base64.b64decode(value["b64"], validate=True)
    return value


def export_user(conn: sqlite3.Connection, config: Config, username: str, archive: Path) -> None:
    """Write one user's rows and blob files to a tar archive (mode 600). Tokens are not exported."""
    user = conn.execute("SELECT user_id FROM users WHERE username = ?", (username,)).fetchone()
    if user is None:
        raise OperatorError("no such account")
    user_id = user["user_id"]
    with _locked(config):
        conn.execute("BEGIN")
        try:
            tables = {
                table: [_encode_row(row) for row in conn.execute(f"SELECT * FROM {table} WHERE user_id = ?", (user_id,))]
                for table in EXPORT_TABLES
            }
        finally:
            conn.execute("COMMIT")
        manifest = json.dumps({"format": EXPORT_FORMAT, "tables": tables}).encode()
        fd = os.open(archive, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as handle, tarfile.open(fileobj=handle, mode="w") as tar:
            info = tarfile.TarInfo("user.json")
            info.size = len(manifest)
            tar.addfile(info, io.BytesIO(manifest))
            for row in tables["blobs"]:
                path = blob_path(config.blob_root, user_id, row["library_id"], row["blob_id"])
                tar.add(path, arcname=f"blobs/{row['library_id']}/{row['blob_id']}", recursive=False)


def _columns(conn: sqlite3.Connection, table: str) -> set[str]:
    return {row["name"] for row in conn.execute(f"PRAGMA table_info({table})")}


def _validate_export(conn: sqlite3.Connection, document: object) -> tuple[str, str, dict[str, list[dict]]]:
    if not isinstance(document, dict) or document.get("format") != EXPORT_FORMAT:
        raise OperatorError("not an lcp-sync user export")
    raw_tables = document.get("tables")
    if not isinstance(raw_tables, dict) or set(raw_tables) != set(EXPORT_TABLES):
        raise OperatorError("export is missing tables")
    tables: dict[str, list[dict]] = {}
    for table in EXPORT_TABLES:
        columns = _columns(conn, table)
        rows = raw_tables[table]
        if not isinstance(rows, list) or not all(isinstance(row, dict) and set(row) == columns for row in rows):
            raise OperatorError(f"export rows for {table} do not match this server's schema")
        tables[table] = [{key: _decode_value(value) for key, value in row.items()} for row in rows]
    if len(tables["users"]) != 1:
        raise OperatorError("export must contain exactly one user")
    user = tables["users"][0]
    user_id, username = user["user_id"], user["username"]
    if not is_hex_id(user_id) or not is_username(username):
        raise OperatorError("export has an invalid user ID or username")
    for table in EXPORT_TABLES:
        if any(row["user_id"] != user_id for row in tables[table]):
            raise OperatorError("export mixes rows from several users")
    libraries = {row["library_id"] for row in tables["libraries"]}
    blob_keys = {(row["library_id"], row["blob_id"]) for row in tables["blobs"]}
    generation_keys = {(row["library_id"], row["seq"]) for row in tables["generations"]}
    if not all(is_hex_id(library) for library in libraries):
        raise OperatorError("export has an invalid library ID")
    if not all(library in libraries and is_blob_id(blob) for library, blob in blob_keys):
        raise OperatorError("export has an invalid blob row")
    if not all((row["library_id"], row["manifest_blob_id"]) in blob_keys for row in tables["generations"]):
        raise OperatorError("export has a generation without its manifest")
    for row in tables["generation_blobs"]:
        if (row["library_id"], row["seq"]) not in generation_keys or (row["library_id"], row["blob_id"]) not in blob_keys:
            raise OperatorError("export has a dangling generation reference")
    return user_id, username, tables


def _read_member(tar: tarfile.TarFile, member: tarfile.TarInfo) -> Iterator[bytes]:
    handle = tar.extractfile(member)
    if handle is None:
        raise OperatorError("archive member is not a file")
    while chunk := handle.read(READ_CHUNK):
        yield chunk


def import_user(conn: sqlite3.Connection, config: Config, archive: Path, *, replace: bool) -> str:
    """Restore one user from an export, validating the whole archive before changing anything.

    Gives the account a new per-user epoch, so only its clients re-upload a complete
    generation. Returns the username.
    """
    with _locked(config), tarfile.open(archive, mode="r:") as tar:
        members = {}
        for member in tar.getmembers():
            if member.name in members or not member.isreg():
                raise OperatorError("archive has a duplicate or non-file member")
            members[member.name] = member
        manifest = members.get("user.json")
        if manifest is None or manifest.size > MAX_MANIFEST_BYTES:
            raise OperatorError("archive has no usable user.json")
        try:
            document = json.loads(b"".join(_read_member(tar, manifest)))
        except (ValueError, UnicodeDecodeError) as error:
            raise OperatorError("user.json is not valid JSON") from error
        user_id, username, tables = _validate_export(conn, document)

        expected = {f"blobs/{row['library_id']}/{row['blob_id']}": row for row in tables["blobs"]}
        if set(members) != set(expected) | {"user.json"}:
            raise OperatorError("archive members do not match the exported blob rows")
        for name, row in expected.items():
            digest = hashlib.sha256()
            for chunk in _read_member(tar, members[name]):
                digest.update(chunk)
            if digest.hexdigest() != row["blob_id"] or members[name].size != row["size_bytes"]:
                raise OperatorError("a blob in the archive does not match its ID or size")

        existing = conn.execute(
            "SELECT user_id, username FROM users WHERE user_id = ? OR username = ?", (user_id, username)
        ).fetchall()
        if existing and not replace:
            raise OperatorError("the account exists; pass --replace to restore it from the archive")
        if any(row["user_id"] != user_id or row["username"] != username for row in existing):
            raise OperatorError("the username or user ID belongs to a different account")

        for name, row in expected.items():
            target = blob_path(config.blob_root, user_id, row["library_id"], row["blob_id"])
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd, temp = tempfile.mkstemp(prefix=TEMP_PREFIX, dir=target.parent)
            with os.fdopen(fd, "wb") as handle:
                for chunk in _read_member(tar, members[name]):
                    handle.write(chunk)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temp, target)

        with db.immediate(conn):
            _delete_user_rows(conn, user_id)
            for table in EXPORT_TABLES:
                for row in tables[table]:
                    columns = list(row)  # validated against PRAGMA table_info above
                    conn.execute(
                        f"INSERT INTO {table} ({', '.join(columns)}) VALUES ({', '.join('?' * len(columns))})",
                        [row[column] for column in columns],
                    )
            conn.execute("UPDATE users SET epoch = ? WHERE user_id = ?", (db.new_epoch(), user_id))
            # The exported usage may include agent share charges, which are not exported.
            conn.execute(
                "UPDATE users SET bytes_used = (SELECT COALESCE(SUM(size_bytes), 0) FROM blobs WHERE user_id = ?) WHERE user_id = ?",
                (user_id, user_id),
            )

        # Agent grants are not exported; _delete_user_rows removed them, so their files go too.
        agent_shares.remove_user_files(config.share_root, user_id)
        keep = {blob_path(config.blob_root, user_id, row["library_id"], row["blob_id"]) for row in tables["blobs"]}
        root = user_dir(config.blob_root, user_id)
        for path in sorted(root.rglob("*"), reverse=True):
            if path.is_file() and path not in keep:
                path.unlink()
            elif path.is_dir() and not any(path.iterdir()):
                path.rmdir()
    return username


# Stats --------------------------------------------------------------------------------


def stats(conn: sqlite3.Connection, config: Config) -> dict:
    def count(sql: str) -> int:
        return conn.execute(sql).fetchone()[0]

    return {
        "users": count("SELECT COUNT(*) FROM users"),
        "pending_deletions": count("SELECT COUNT(*) FROM users WHERE delete_due_at IS NOT NULL"),
        "devices": count("SELECT COUNT(*) FROM devices"),
        "libraries": count("SELECT COUNT(*) FROM libraries"),
        "generations": count("SELECT COUNT(*) FROM generations"),
        "blobs": count("SELECT COUNT(*) FROM blobs"),
        "stored_bytes": count("SELECT COALESCE(SUM(size_bytes), 0) FROM blobs"),
        "free_disk_fraction": round(disk_free_fraction(config.data_dir), 4),
    }
