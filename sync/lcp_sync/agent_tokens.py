"""Agent tokens (lcpa_), separate from device tokens (lcps_).

An agent token is bound to one user and one grant and reaches only the MCP
endpoint. The server stores its SHA-256. Tokens have a 180-day absolute
lifetime. Rotation, revocation, a password change, an operator reset, account
deletion and backup snapshots retire the hash, so the agent gets a distinct
`token_revoked` instead of a generic `unauthorized`.

This module has no web dependencies, so the account store can retire tokens.
"""

import secrets
import sqlite3
from dataclasses import dataclass

from .security import token_digest

AGENT_TOKEN_PREFIX = "lcpa_"
AGENT_TOKEN_LIFETIME_SECONDS = 180 * 86_400
RETIRED_TOKEN_SECONDS = 180 * 86_400  # how long a retired token keeps answering token_revoked
MAX_TOKEN_LENGTH = 128


@dataclass(frozen=True)
class AgentPrincipal:
    user_id: str
    grant_id: str
    capabilities: tuple[str, ...]
    token_expires_at: int


def new_agent_token() -> str:
    return AGENT_TOKEN_PREFIX + secrets.token_urlsafe(32)


def retire_token(conn: sqlite3.Connection, user_id: str, token_hash: bytes | None, now: int) -> None:
    if token_hash is not None:
        conn.execute(
            "INSERT OR REPLACE INTO agent_retired_tokens (token_hash, user_id, retired_at) VALUES (?, ?, ?)",
            (token_hash, user_id, now),
        )


def retire_all_tokens(conn: sqlite3.Connection, user_id: str, now: int) -> None:
    """A password change or operator reset: every agent token of the user stops working.

    Grants and shares remain; the student rotates each grant to get a new token.
    Runs inside the caller's transaction.
    """
    for row in conn.execute(
        "SELECT token_hash FROM agent_grants WHERE user_id = ? AND token_hash IS NOT NULL", (user_id,)
    ).fetchall():
        retire_token(conn, user_id, row["token_hash"], now)
    conn.execute("UPDATE agent_grants SET token_hash = NULL WHERE user_id = ?", (user_id,))


def authenticate_agent(conn: sqlite3.Connection, token: str, now: int) -> AgentPrincipal | str:
    """The principal, or the 401 error code: unauthorized, token_expired or token_revoked."""
    digest = token_digest(token)
    row = conn.execute(
        """
        SELECT g.user_id, g.grant_id, g.capabilities, g.token_expires_at, u.delete_due_at
        FROM agent_grants g JOIN users u ON u.user_id = g.user_id
        WHERE g.token_hash = ? AND g.revoked_at IS NULL
        """,
        (digest,),
    ).fetchone()
    if row is None:
        retired = conn.execute(
            "SELECT 1 FROM agent_retired_tokens WHERE token_hash = ? AND retired_at > ?", (digest, now - RETIRED_TOKEN_SECONDS)
        ).fetchone()
        return "token_revoked" if retired else "unauthorized"
    if row["delete_due_at"] is not None:
        return "token_revoked"
    if now >= row["token_expires_at"]:
        return "token_expired"
    return AgentPrincipal(row["user_id"], row["grant_id"], tuple(row["capabilities"].split(",")), row["token_expires_at"])
