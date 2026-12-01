"""Data access. UserStore is the only way handlers reach user-owned rows.

A UserStore is built from the user_id of a verified token, and every query it
runs filters on that user_id. The module-level functions serve the steps that
happen before a token exists (register, login, reset) and token verification.
"""

import sqlite3
from collections.abc import Callable
from dataclasses import dataclass

from . import security
from .agent_tokens import retire_all_tokens
from .db import immediate

DAY = 86_400
TOKEN_IDLE_SECONDS = 90 * DAY
TOKEN_LIFETIME_SECONDS = 365 * DAY
LAST_USED_GRANULARITY = DAY
DELETE_HOLD_SECONDS = 7 * DAY
LOGIN_MARKER_SECONDS = 180 * DAY
LOGIN_MARKERS_PER_USER = 20
EXISTENCE_CHUNK = 500


@dataclass(frozen=True)
class Principal:
    user_id: str
    device_id: str


@dataclass(frozen=True)
class IssuedToken:
    token: str
    device_id: str


@dataclass(frozen=True)
class ResetResult:
    user_id: str
    issued: IssuedToken
    wrapped_key: bytes
    recovery_wrapped_key: bytes


class InvalidCode(Exception):
    """An invite or reset code is unknown, used or expired, or not usable here."""


class Conflict(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


class StaleBase(Exception):
    def __init__(self, latest_seq: int) -> None:
        super().__init__(latest_seq)
        self.latest_seq = latest_seq


class MissingBlobs(Exception):
    """A generation references blobs this user does not have in this library."""

    def __init__(self, missing: list[str]) -> None:
        super().__init__(len(missing))
        self.missing = missing


class QuotaExceeded(Exception):
    """Storing this blob would exceed the account's quota."""


class UnknownLibrary(Exception):
    """The caller has no library with this ID."""


class LatestGeneration(Exception):
    def __init__(self, latest_seq: int) -> None:
        super().__init__(latest_seq)
        self.latest_seq = latest_seq


def _issue_token(conn: sqlite3.Connection, user_id: str, name: str, now: int) -> IssuedToken:
    token = security.new_token()
    device_id = security.new_device_id()
    conn.execute(
        "INSERT INTO devices (user_id, device_id, token_hash, name, created_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?)",
        (user_id, device_id, security.token_digest(token), name, now, now),
    )
    return IssuedToken(token, device_id)


def issue_login_marker(conn: sqlite3.Connection, user_id: str, now: int) -> str:
    """A secret the Mac keeps after a successful sign-in. It grants no access; it only lets
    that device skip the per-username backoff and use the reserved hashing slot."""
    marker = security.new_login_marker()
    conn.execute(
        "INSERT INTO login_markers (user_id, marker_hash, created_at) VALUES (?, ?, ?)",
        (user_id, security.code_hash(marker), now),
    )
    conn.execute(
        """
        DELETE FROM login_markers WHERE user_id = ? AND marker_hash NOT IN (
            SELECT marker_hash FROM login_markers WHERE user_id = ? ORDER BY created_at DESC, rowid DESC LIMIT ?
        )
        """,
        (user_id, user_id, LOGIN_MARKERS_PER_USER),
    )
    return marker


def login_marker_valid(conn: sqlite3.Connection, username: str, marker: str | None, now: int) -> bool:
    if not marker or not marker.startswith(security.LOGIN_MARKER_PREFIX) or len(marker) > 128:
        return False
    row = conn.execute(
        """
        SELECT 1 FROM login_markers m JOIN users u ON u.user_id = m.user_id
        WHERE u.username = ? AND m.marker_hash = ? AND m.created_at > ?
        """,
        (username, security.code_hash(marker), now - LOGIN_MARKER_SECONDS),
    ).fetchone()
    return row is not None


def _void_reset_codes(conn: sqlite3.Connection, user_id: str, now: int) -> None:
    conn.execute("UPDATE reset_codes SET used_at = ? WHERE user_id = ? AND used_at IS NULL", (now, user_id))


# Before a token exists ---------------------------------------------------------


def authenticate_token(conn: sqlite3.Connection, token: str, now: int) -> Principal | None:
    digest = security.token_digest(token)
    row = conn.execute(
        "SELECT user_id, device_id, created_at, last_used_at FROM devices WHERE token_hash = ?", (digest,)
    ).fetchone()
    if row is None:
        return None
    if now - row["last_used_at"] > TOKEN_IDLE_SECONDS or now - row["created_at"] > TOKEN_LIFETIME_SECONDS:
        conn.execute("DELETE FROM devices WHERE user_id = ? AND device_id = ?", (row["user_id"], row["device_id"]))
        return None
    if now - row["last_used_at"] >= LAST_USED_GRANULARITY:
        conn.execute(
            "UPDATE devices SET last_used_at = ? WHERE user_id = ? AND device_id = ?",
            (now, row["user_id"], row["device_id"]),
        )
    return Principal(row["user_id"], row["device_id"])


def stored_salt(conn: sqlite3.Connection, username: str) -> bytes | None:
    row = conn.execute("SELECT salt FROM users WHERE username = ?", (username,)).fetchone()
    return None if row is None else row["salt"]


def login_record(conn: sqlite3.Connection, username: str) -> sqlite3.Row | None:
    return conn.execute(
        "SELECT user_id, auth_hash, wrapped_key, recovery_wrapped_key, delete_due_at FROM users WHERE username = ?",
        (username,),
    ).fetchone()


def issue_login_token(conn: sqlite3.Connection, user_id: str, name: str, now: int) -> IssuedToken:
    return _issue_token(conn, user_id, name, now)


def invite_kind(conn: sqlite3.Connection, code: str, now: int) -> str | None:
    """'bootstrap' or 'regular' for an open invite, None otherwise."""
    row = conn.execute(
        "SELECT bootstrap FROM invites WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?",
        (security.code_hash(code), now),
    ).fetchone()
    if row is None:
        return None
    return "bootstrap" if row["bootstrap"] else "regular"


def reset_is_open(conn: sqlite3.Connection, code: str, now: int) -> bool:
    row = conn.execute(
        "SELECT 1 FROM reset_codes WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?", (security.code_hash(code), now)
    ).fetchone()
    return row is not None


def register_user(
    conn: sqlite3.Connection,
    *,
    invite_code: str,
    regular_invites_open: bool,
    user_id: str,
    username: str,
    salt: bytes,
    auth_hash: str,
    wrapped_key: bytes,
    recovery_wrapped_key: bytes,
    quota_bytes: int,
    device_name: str,
    now: int,
) -> IssuedToken:
    """Consume the invite and create the account in one transaction.

    A bootstrap invite works only while no account exists. A regular invite
    works only while a privacy-notice URL is configured.
    """
    with immediate(conn):
        consumed = conn.execute(
            """
            UPDATE invites SET used_at = ? WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?
            RETURNING bootstrap
            """,
            (now, security.code_hash(invite_code), now),
        ).fetchone()
        if consumed is None:
            raise InvalidCode()
        if consumed["bootstrap"]:
            if conn.execute("SELECT 1 FROM users LIMIT 1").fetchone():
                raise InvalidCode()
            # The first account exists after this commit; no other bootstrap invite may linger.
            conn.execute("UPDATE invites SET used_at = ? WHERE bootstrap = 1 AND used_at IS NULL", (now,))
        elif not regular_invites_open:
            raise Conflict("invites_disabled")
        if conn.execute("SELECT 1 FROM users WHERE username = ?", (username,)).fetchone():
            raise Conflict("username_taken")
        if conn.execute("SELECT 1 FROM users WHERE user_id = ?", (user_id,)).fetchone():
            raise Conflict("user_id_taken")
        conn.execute(
            """
            INSERT INTO users (user_id, username, salt, auth_hash, wrapped_key, recovery_wrapped_key, quota_bytes, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (user_id, username, salt, auth_hash, wrapped_key, recovery_wrapped_key, quota_bytes, now),
        )
        return _issue_token(conn, user_id, device_name, now)


def complete_reset(
    conn: sqlite3.Connection, *, code: str, salt: bytes, auth_hash: str, wrapped_key: bytes | None, now: int
) -> ResetResult:
    """Consume a reset code, replace the login, revoke every token and issue one.

    Every agent token of the user is retired too; grants and shares remain.

    Without a new wrapped key the stored one is kept, so the Mac can recover the
    data key with the recovery secret and then install a new wrap through a
    password change. The recovery wrap is never changed here. Every other open
    reset code of the user is voided in the same transaction.
    """
    with immediate(conn):
        row = conn.execute(
            """
            UPDATE reset_codes SET used_at = ?
            WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?
            RETURNING user_id
            """,
            (now, security.code_hash(code), now),
        ).fetchone()
        if row is None:
            raise InvalidCode()
        user_id = row["user_id"]
        user = conn.execute(
            "SELECT wrapped_key, recovery_wrapped_key, delete_due_at FROM users WHERE user_id = ?", (user_id,)
        ).fetchone()
        if user["delete_due_at"] is not None:
            raise Conflict("account_pending_deletion")
        kept_wrap = wrapped_key if wrapped_key is not None else user["wrapped_key"]
        conn.execute(
            "UPDATE users SET salt = ?, auth_hash = ?, wrapped_key = ? WHERE user_id = ?",
            (salt, auth_hash, kept_wrap, user_id),
        )
        _void_reset_codes(conn, user_id, now)
        conn.execute("DELETE FROM devices WHERE user_id = ?", (user_id,))
        retire_all_tokens(conn, user_id, now)
        issued = _issue_token(conn, user_id, "Reset login", now)
        return ResetResult(user_id, issued, kept_wrap, user["recovery_wrapped_key"])


# After the token is verified ----------------------------------------------------


class UserStore:
    def __init__(self, conn: sqlite3.Connection, user_id: str) -> None:
        self.conn = conn
        self.user_id = user_id

    # Account and devices

    def account(self) -> dict:
        row = self.conn.execute(
            "SELECT user_id, username, bytes_used, quota_bytes, created_at, delete_due_at FROM users WHERE user_id = ?",
            (self.user_id,),
        ).fetchone()
        return dict(row)

    def credentials(self) -> sqlite3.Row:
        return self.conn.execute(
            "SELECT username, auth_hash, wrapped_key, recovery_wrapped_key FROM users WHERE user_id = ?", (self.user_id,)
        ).fetchone()

    def devices(self, current_device_id: str) -> list[dict]:
        rows = self.conn.execute(
            "SELECT device_id, name, created_at, last_used_at FROM devices WHERE user_id = ? ORDER BY created_at, device_id",
            (self.user_id,),
        ).fetchall()
        return [{**dict(row), "current": row["device_id"] == current_device_id} for row in rows]

    def revoke_device(self, device_id: str) -> bool:
        cursor = self.conn.execute("DELETE FROM devices WHERE user_id = ? AND device_id = ?", (self.user_id, device_id))
        return cursor.rowcount == 1

    def change_credentials(
        self, *, expected_hash: str, salt: bytes, auth_hash: str, wrapped_key: bytes, device_id: str, now: int
    ) -> tuple[IssuedToken, bytes]:
        """Replace the login, void reset codes, revoke every device and agent token and issue one, in one transaction."""
        with immediate(self.conn):
            name_row = self.conn.execute(
                "SELECT name FROM devices WHERE user_id = ? AND device_id = ?", (self.user_id, device_id)
            ).fetchone()
            row = self.conn.execute(
                """
                UPDATE users SET salt = ?, auth_hash = ?, wrapped_key = ?
                WHERE user_id = ? AND auth_hash = ?
                RETURNING recovery_wrapped_key
                """,
                (salt, auth_hash, wrapped_key, self.user_id, expected_hash),
            ).fetchone()
            if row is None:
                raise Conflict("credentials_changed")
            _void_reset_codes(self.conn, self.user_id, now)
            self.conn.execute("DELETE FROM devices WHERE user_id = ?", (self.user_id,))
            retire_all_tokens(self.conn, self.user_id, now)
            issued = _issue_token(self.conn, self.user_id, name_row["name"] if name_row else "Mac", now)
            return issued, row["recovery_wrapped_key"]

    def request_deletion(self, now: int, also: Callable[[sqlite3.Connection], None] | None = None) -> int:
        """Hold the account for deletion and revoke its tokens; `also` runs in the same transaction."""
        due = now + DELETE_HOLD_SECONDS
        with immediate(self.conn):
            self.conn.execute("UPDATE users SET delete_due_at = ? WHERE user_id = ?", (due, self.user_id))
            self.conn.execute("DELETE FROM devices WHERE user_id = ?", (self.user_id,))
            if also is not None:
                also(self.conn)
        return due

    # Libraries

    def libraries(self) -> list[dict]:
        rows = self.conn.execute(
            """
            SELECT l.library_id, l.latest_seq, l.created_at,
                (SELECT COUNT(*) FROM generations g WHERE g.user_id = l.user_id AND g.library_id = l.library_id) AS generation_count,
                (SELECT MAX(created_at) FROM generations g WHERE g.user_id = l.user_id AND g.library_id = l.library_id) AS latest_generation_at,
                (SELECT COUNT(*) FROM blobs b WHERE b.user_id = l.user_id AND b.library_id = l.library_id) AS blob_count,
                (SELECT COALESCE(SUM(size_bytes), 0) FROM blobs b WHERE b.user_id = l.user_id AND b.library_id = l.library_id) AS bytes
            FROM libraries l WHERE l.user_id = ? ORDER BY l.created_at, l.library_id
            """,
            (self.user_id,),
        ).fetchall()
        return [dict(row) for row in rows]

    def delete_library(self, library_id: str) -> bool:
        """Delete a library's rows and refund its bytes. Its files leave with the next gc."""
        params = (self.user_id, library_id)
        with immediate(self.conn):
            if not self.conn.execute("SELECT 1 FROM libraries WHERE user_id = ? AND library_id = ?", params).fetchone():
                return False
            freed = self.conn.execute(
                "SELECT COALESCE(SUM(size_bytes), 0) FROM blobs WHERE user_id = ? AND library_id = ?", params
            ).fetchone()[0]
            for table in ("generation_blobs", "generations", "blobs", "libraries"):
                self.conn.execute(f"DELETE FROM {table} WHERE user_id = ? AND library_id = ?", params)
            self.conn.execute("UPDATE users SET bytes_used = bytes_used - ? WHERE user_id = ?", (freed, self.user_id))
        return True

    # Blobs and quota

    def blob_size(self, library_id: str, blob_id: str) -> int | None:
        row = self.conn.execute(
            "SELECT size_bytes FROM blobs WHERE user_id = ? AND library_id = ? AND blob_id = ?",
            (self.user_id, library_id, blob_id),
        ).fetchone()
        return None if row is None else row["size_bytes"]

    def touch_blob(self, library_id: str, blob_id: str, now: int) -> bool:
        """Refresh the GC grace period; False when the blob has no row."""
        cursor = self.conn.execute(
            "UPDATE blobs SET touched_at = ? WHERE user_id = ? AND library_id = ? AND blob_id = ?",
            (now, self.user_id, library_id, blob_id),
        )
        return cursor.rowcount == 1

    def quota_allows(self, size: int) -> bool:
        """Advisory check before writing a body; commit_blob enforces the quota atomically."""
        row = self.conn.execute(
            "SELECT bytes_used + ? <= quota_bytes FROM users WHERE user_id = ?", (size, self.user_id)
        ).fetchone()
        return bool(row and row[0])

    def commit_blob(self, library_id: str, blob_id: str, size: int, now: int) -> bool:
        """After the file is renamed into place: insert the row and charge quota together.

        Returns False when the row already existed (nothing charged). Raises
        QuotaExceeded, rolling back, when the conditional charge fails.
        """
        with immediate(self.conn):
            self.conn.execute(
                "INSERT OR IGNORE INTO libraries (user_id, library_id, created_at) VALUES (?, ?, ?)",
                (self.user_id, library_id, now),
            )
            inserted = self.conn.execute(
                """
                INSERT INTO blobs (user_id, library_id, blob_id, size_bytes, created_at, touched_at)
                VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING
                """,
                (self.user_id, library_id, blob_id, size, now, now),
            ).rowcount == 1
            if not inserted:
                return False
            charged = self.conn.execute(
                "UPDATE users SET bytes_used = bytes_used + ? WHERE user_id = ? AND bytes_used + ? <= quota_bytes",
                (size, self.user_id, size),
            ).rowcount == 1
            if not charged:
                raise QuotaExceeded()
        return True

    def missing(self, library_id: str, blob_ids: list[str], now: int) -> list[str]:
        """Return the IDs with no row, and refresh the GC grace period of those that have one."""
        present = self._present(library_id, blob_ids, touch_at=now)
        return [blob_id for blob_id in blob_ids if blob_id not in present]

    def _present(self, library_id: str, blob_ids: list[str], touch_at: int | None = None) -> set[str]:
        present: set[str] = set()
        for start in range(0, len(blob_ids), EXISTENCE_CHUNK):
            chunk = blob_ids[start : start + EXISTENCE_CHUNK]
            marks = ",".join("?" * len(chunk))
            if touch_at is None:
                sql = f"SELECT blob_id FROM blobs WHERE user_id = ? AND library_id = ? AND blob_id IN ({marks})"
                params = (self.user_id, library_id, *chunk)
            else:
                sql = (
                    f"UPDATE blobs SET touched_at = ? WHERE user_id = ? AND library_id = ? AND blob_id IN ({marks}) "
                    "RETURNING blob_id"
                )
                params = (touch_at, self.user_id, library_id, *chunk)
            present.update(row["blob_id"] for row in self.conn.execute(sql, params).fetchall())
        return present

    # Generations

    def add_generation(self, library_id: str, manifest_blob_id: str, blob_ids: list[str], base_seq: int, now: int) -> int:
        """Record one generation; seq comes from a counter bumped inside this transaction."""
        params = (self.user_id, library_id)
        with immediate(self.conn):
            library = self.conn.execute(
                "SELECT latest_seq FROM libraries WHERE user_id = ? AND library_id = ?", params
            ).fetchone()
            if library is None:
                raise MissingBlobs(list(blob_ids))
            if library["latest_seq"] != base_seq:
                raise StaleBase(library["latest_seq"])
            present = self._present(library_id, blob_ids)
            absent = [blob_id for blob_id in blob_ids if blob_id not in present]
            if absent:
                raise MissingBlobs(absent)
            total = 0
            for start in range(0, len(blob_ids), EXISTENCE_CHUNK):
                chunk = blob_ids[start : start + EXISTENCE_CHUNK]
                marks = ",".join("?" * len(chunk))
                total += self.conn.execute(
                    f"SELECT COALESCE(SUM(size_bytes), 0) FROM blobs WHERE user_id = ? AND library_id = ? AND blob_id IN ({marks})",
                    (*params, *chunk),
                ).fetchone()[0]
            seq = self.conn.execute(
                "UPDATE libraries SET latest_seq = latest_seq + 1 WHERE user_id = ? AND library_id = ? RETURNING latest_seq",
                params,
            ).fetchone()[0]
            self.conn.execute(
                """
                INSERT INTO generations (user_id, library_id, seq, manifest_blob_id, blob_count, total_bytes, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (*params, seq, manifest_blob_id, len(blob_ids), total, now),
            )
            self.conn.executemany(
                "INSERT INTO generation_blobs (user_id, library_id, seq, blob_id) VALUES (?, ?, ?, ?)",
                [(*params, seq, blob_id) for blob_id in blob_ids],
            )
        return seq

    def expire_generations(
        self, library_id: str, *, seqs: list[int] | None, before_seq: int | None, include_latest: bool
    ) -> list[int]:
        """Delete chosen generations of one library. gc later frees blobs nothing references.

        The latest_seq counter is unchanged, so sequence numbers are never reused.
        """
        params = (self.user_id, library_id)
        with immediate(self.conn):
            library = self.conn.execute(
                "SELECT latest_seq FROM libraries WHERE user_id = ? AND library_id = ?", params
            ).fetchone()
            if library is None:
                raise UnknownLibrary()
            if seqs is not None:
                marks = ",".join("?" * len(seqs))
                rows = self.conn.execute(
                    f"SELECT seq FROM generations WHERE user_id = ? AND library_id = ? AND seq IN ({marks}) ORDER BY seq",
                    (*params, *seqs),
                ).fetchall()
            else:
                rows = self.conn.execute(
                    "SELECT seq FROM generations WHERE user_id = ? AND library_id = ? AND seq < ? ORDER BY seq",
                    (*params, before_seq),
                ).fetchall()
            chosen = [row["seq"] for row in rows]
            newest = self.conn.execute(
                "SELECT MAX(seq) FROM generations WHERE user_id = ? AND library_id = ?", params
            ).fetchone()[0]
            if not include_latest:
                # Protect both the counter's latest seq and the newest generation still present.
                for protected in (library["latest_seq"], newest):
                    if protected in chosen:
                        raise LatestGeneration(protected)
            for seq in chosen:
                self.conn.execute(
                    "DELETE FROM generation_blobs WHERE user_id = ? AND library_id = ? AND seq = ?", (*params, seq)
                )
                self.conn.execute("DELETE FROM generations WHERE user_id = ? AND library_id = ? AND seq = ?", (*params, seq))
        return chosen

    def generations(self, library_id: str, *, limit: int, before_seq: int | None) -> dict | None:
        params = (self.user_id, library_id)
        library = self.conn.execute("SELECT latest_seq FROM libraries WHERE user_id = ? AND library_id = ?", params).fetchone()
        if library is None:
            return None
        rows = self.conn.execute(
            """
            SELECT seq, manifest_blob_id, blob_count, total_bytes AS bytes, created_at FROM generations
            WHERE user_id = ? AND library_id = ? AND seq < ? ORDER BY seq DESC LIMIT ?
            """,
            (*params, before_seq if before_seq is not None else 2**62, limit),
        ).fetchall()
        return {"latest_seq": library["latest_seq"], "generations": [dict(row) for row in rows]}
