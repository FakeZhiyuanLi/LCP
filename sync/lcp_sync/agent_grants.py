"""Agent grants for one user: create, list, rotate, rebind, revoke, usage, audit and account removal.

Every function takes the user_id of a verified device token (or, for the audit,
of a verified agent token) and filters on it. The routes require the auth key
for create, rotate and rebind; revoke needs only the device token.
"""

import secrets
import sqlite3
from pathlib import Path

from . import agent_shares, db
from .agent_dto import parse_start
from .agent_tokens import AGENT_TOKEN_LIFETIME_SECONDS, new_agent_token, retire_token
from .db import immediate
from .security import token_digest

MAX_ACTIVE_GRANTS = 20
AUDIT_RETENTION_SECONDS = 90 * 86_400
AUDIT_ROWS_PER_GRANT = 10_000


class TooManyGrants(Exception):
    pass


class GrantRevoked(Exception):
    pass


def create(
    conn: sqlite3.Connection,
    user_id: str,
    device_id: str,
    name: str,
    class_ids: list[str],
    capabilities: list[str],
    start_date: str | None,
    now: int,
) -> dict:
    """A grant bound to the creating device as its only publisher."""
    token = new_agent_token()
    grant_id = secrets.token_hex(16)
    start_at = parse_start(start_date) if start_date is not None else None
    with immediate(conn):
        active = conn.execute(
            "SELECT COUNT(*) FROM agent_grants WHERE user_id = ? AND revoked_at IS NULL", (user_id,)
        ).fetchone()[0]
        if active >= MAX_ACTIVE_GRANTS:
            raise TooManyGrants()
        conn.execute(
            """
            INSERT INTO agent_grants (user_id, grant_id, name, capabilities, publisher_device_id, start_date, start_at,
                token_hash, token_issued_at, token_expires_at, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (user_id, grant_id, name, ",".join(capabilities), device_id, start_date, start_at, token_digest(token), now,
             now + AGENT_TOKEN_LIFETIME_SECONDS, now),
        )
        conn.executemany(
            "INSERT INTO agent_grant_classes (user_id, grant_id, class_id) VALUES (?, ?, ?)",
            [(user_id, grant_id, class_id) for class_id in class_ids],
        )
    return {
        "grant_id": grant_id,
        "token": token,
        "token_expires_at": now + AGENT_TOKEN_LIFETIME_SECONDS,
        "name": name,
        "class_ids": class_ids,
        "capabilities": capabilities,
        "start_date": start_date,
        "publisher_device_id": device_id,
        "created_at": now,
    }


def _status(row: sqlite3.Row, now: int) -> str:
    if row["revoked_at"] is not None:
        return "revoked"
    if row["token_hash"] is None:
        return "rotation_required"  # retired by a password change, reset or restored snapshot
    return "expired" if now >= row["token_expires_at"] else "active"


def list_grants(conn: sqlite3.Connection, user_id: str, now: int) -> list[dict]:
    rows = conn.execute(
        """
        SELECT g.grant_id, g.name, g.capabilities, g.publisher_device_id, g.start_date, g.created_at, g.token_hash,
            g.token_issued_at, g.token_expires_at, g.revoked_at, g.latest_seq, s.created_at AS published_at,
            s.device_id AS published_by_device_id, s.recording_count,
            (SELECT MAX(at) FROM agent_audit a WHERE a.user_id = g.user_id AND a.grant_id = g.grant_id) AS last_used_at
        FROM agent_grants g
        LEFT JOIN agent_share_generations s ON s.user_id = g.user_id AND s.grant_id = g.grant_id AND s.seq = g.latest_seq
        WHERE g.user_id = ? ORDER BY g.created_at, g.grant_id
        """,
        (user_id,),
    ).fetchall()
    grants = []
    for row in rows:
        classes = [r[0] for r in conn.execute(
            "SELECT class_id FROM agent_grant_classes WHERE user_id = ? AND grant_id = ? ORDER BY class_id", (user_id, row["grant_id"])
        )]
        grants.append({
            "grant_id": row["grant_id"],
            "name": row["name"],
            "class_ids": classes,
            "capabilities": row["capabilities"].split(","),
            "start_date": row["start_date"],
            "status": _status(row, now),
            "created_at": row["created_at"],
            "token_issued_at": row["token_issued_at"],
            "token_expires_at": row["token_expires_at"],
            "revoked_at": row["revoked_at"],
            "publisher_device_id": row["publisher_device_id"],
            "current_seq": row["latest_seq"],
            "published_at": row["published_at"],
            "published_by_device_id": row["published_by_device_id"],
            "recording_count": row["recording_count"],
            "last_used_at": row["last_used_at"],
        })
    return grants


def _owned(conn: sqlite3.Connection, user_id: str, grant_id: str) -> sqlite3.Row | None:
    return conn.execute(
        "SELECT token_hash, revoked_at FROM agent_grants WHERE user_id = ? AND grant_id = ?", (user_id, grant_id)
    ).fetchone()


def rotate(conn: sqlite3.Connection, user_id: str, grant_id: str, now: int) -> dict | None:
    """A new token for the same grant and share; the old one answers token_revoked."""
    token = new_agent_token()
    with immediate(conn):
        row = _owned(conn, user_id, grant_id)
        if row is None:
            return None
        if row["revoked_at"] is not None:
            raise GrantRevoked()
        retire_token(conn, user_id, row["token_hash"], now)
        conn.execute(
            """
            UPDATE agent_grants SET token_hash = ?, token_issued_at = ?, token_expires_at = ?
            WHERE user_id = ? AND grant_id = ?
            """,
            (token_digest(token), now, now + AGENT_TOKEN_LIFETIME_SECONDS, user_id, grant_id),
        )
    return {"grant_id": grant_id, "token": token, "token_expires_at": now + AGENT_TOKEN_LIFETIME_SECONDS}


def rebind_publisher(conn: sqlite3.Connection, user_id: str, grant_id: str, device_id: str) -> bool | None:
    """Make `device_id` the grant's only publisher. None if not found; GrantRevoked if revoked."""
    with immediate(conn):
        row = _owned(conn, user_id, grant_id)
        if row is None:
            return None
        if row["revoked_at"] is not None:
            raise GrantRevoked()
        conn.execute(
            "UPDATE agent_grants SET publisher_device_id = ? WHERE user_id = ? AND grant_id = ?", (device_id, user_id, grant_id)
        )
    return True


def revoke(conn: sqlite3.Connection, user_id: str, grant_id: str, now: int) -> bool:
    """Retire the token and delete the share rows and cues in one transaction, then checkpoint the WAL."""
    with immediate(conn):
        row = _owned(conn, user_id, grant_id)
        if row is None:
            return False
        retire_token(conn, user_id, row["token_hash"], now)
        conn.execute(
            "UPDATE agent_grants SET token_hash = NULL, revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND grant_id = ?",
            (now, user_id, grant_id),
        )
        agent_shares.remove_grant_content(conn, user_id, grant_id)
    db.checkpoint(conn)
    return True


def remove_all(conn: sqlite3.Connection, root: Path, user_id: str, now: int) -> None:
    """Account deletion: retire every agent token and delete every agent row and upload file.

    Runs inside the caller's transaction; the caller checkpoints the WAL after COMMIT.
    """
    for row in conn.execute("SELECT token_hash FROM agent_grants WHERE user_id = ?", (user_id,)).fetchall():
        retire_token(conn, user_id, row["token_hash"], now)
    for table in ("agent_cues", "agent_recordings", "agent_classes", "agent_grant_payloads", "agent_payloads", "agent_audit",
                  "agent_share_generations", "agent_grant_classes", "agent_grants"):
        conn.execute(f"DELETE FROM {table} WHERE user_id = ?", (user_id,))
    refund = conn.execute("DELETE FROM agent_share_charges WHERE user_id = ? RETURNING size_bytes", (user_id,)).fetchall()
    conn.execute(
        "UPDATE users SET bytes_used = MAX(0, bytes_used - ?) WHERE user_id = ?", (sum(r["size_bytes"] for r in refund), user_id)
    )
    agent_shares.remove_user_files(root, user_id)


def usage(conn: sqlite3.Connection, user_id: str, grant_id: str, limit: int) -> dict | None:
    if _owned(conn, user_id, grant_id) is None:
        return None
    calls = conn.execute(
        "SELECT tool, outcome, at FROM agent_audit WHERE user_id = ? AND grant_id = ? ORDER BY at DESC, rowid DESC LIMIT ?",
        (user_id, grant_id, limit),
    ).fetchall()
    publications = conn.execute(
        "SELECT seq, device_id, created_at FROM agent_share_generations WHERE user_id = ? AND grant_id = ? ORDER BY seq DESC",
        (user_id, grant_id),
    ).fetchall()
    return {"usage": [dict(row) for row in calls], "publications": [dict(row) for row in publications]}


def record_audit(conn: sqlite3.Connection, user_id: str, grant_id: str, tool: str, outcome: str, now: int) -> None:
    """Tool name (from a fixed set), outcome and time only: never arguments, queries or results.

    Skipped when the grant no longer exists (an account deletion during the call).
    """
    conn.execute(
        """
        INSERT INTO agent_audit (user_id, grant_id, at, tool, outcome)
        SELECT ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM agent_grants WHERE user_id = ? AND grant_id = ?)
        """,
        (user_id, grant_id, now, tool, outcome, user_id, grant_id),
    )
