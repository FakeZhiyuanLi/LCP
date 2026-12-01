"""Backoff and hashing budgets, applied before any Argon2id work.

- Login backoff per (account, client IP or IPv6 /64) and per account alone, both capped
  at 60 seconds, no lockout. A device with a recent login marker skips the per-account
  backoff, so an attack on a username cannot lock its student out.
- Sensitive-action backoff per user (token holders guessing the auth key), with the
  calling token revoked after SENSITIVE_REVOKE_AFTER consecutive failures.
- Budgets of hashing requests (login, register, reset) per client IP or IPv6 /64 and
  per IPv6 /48, ignoring the username, so one network cannot keep the hashing slots busy.

The client address comes from the ASGI scope. In production the app listens on a
Unix socket and takes the address from X-Forwarded-For, which nginx overwrites
with $remote_addr; over TCP (tests only) forwarded headers are ignored.
"""

import hashlib
import hmac
import ipaddress
import math
import sqlite3

FREE_FAILURES = 3
MAX_DELAY_SECONDS = 60
RESET_AFTER_SECONDS = 3600
SENSITIVE_REVOKE_AFTER = 10
PREFIX_BUDGET = 30
PREFIX48_BUDGET = 60
PREFIX_WINDOW_SECONDS = 60


def client_prefix(host: str | None) -> str:
    if not host:
        return "unknown"
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return "unknown"
    if isinstance(address, ipaddress.IPv6Address):
        if address.ipv4_mapped is not None:
            return str(address.ipv4_mapped)
        return str(ipaddress.ip_network(f"{address}/64", strict=False))
    return str(address)


def client_prefix48(host: str | None) -> str | None:
    """The IPv6 /48 of a client, or None for IPv4 and unknown clients."""
    try:
        address = ipaddress.ip_address(host or "")
    except ValueError:
        return None
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is None:
        return str(ipaddress.ip_network(f"{address}/48", strict=False))
    return None


def delay_for(failures: int) -> int:
    if failures < FREE_FAILURES:
        return 0
    return min(MAX_DELAY_SECONDS, 2 ** (failures - FREE_FAILURES))


class Throttle:
    def __init__(self, secret: bytes) -> None:
        self._secret = secret

    def _digest(self, label: bytes, material: str) -> str:
        return hmac.new(self._secret, label + b"\0" + material.encode(), hashlib.sha256).hexdigest()

    def key(self, username: str, host: str | None) -> str:
        return self._digest(b"throttle", f"{username}\0{client_prefix(host)}")

    def user_key(self, user_id: str) -> str:
        return self._digest(b"sensitive", user_id)

    def account_key(self, username: str) -> str:
        """Login failures for a username, whatever address they come from."""
        return self._digest(b"account", username)

    def spend(self, conn: sqlite3.Connection, host: str | None, now: float) -> int:
        """Count one hashing request for the client's /64 (or IPv4 address) and IPv6 /48.

        Returns the seconds to wait, or 0 when both budgets allow it.
        """
        wait = self._spend(conn, self._digest(b"prefix", client_prefix(host)), PREFIX_BUDGET, now)
        wide = client_prefix48(host)
        if wide is not None:
            wait = max(wait, self._spend(conn, self._digest(b"prefix48", wide), PREFIX48_BUDGET, now))
        return wait

    def _spend(self, conn: sqlite3.Connection, key: str, budget: int, now: float) -> int:
        row = conn.execute(
            """
            INSERT INTO prefix_budget (prefix_key, window_start, attempts) VALUES (?, ?, 1)
            ON CONFLICT (prefix_key) DO UPDATE SET
                attempts = CASE WHEN ? - window_start >= ? THEN 1 ELSE attempts + 1 END,
                window_start = CASE WHEN ? - window_start >= ? THEN ? ELSE window_start END
            RETURNING attempts, window_start
            """,
            (key, now, now, PREFIX_WINDOW_SECONDS, now, PREFIX_WINDOW_SECONDS, now),
        ).fetchone()
        if row["attempts"] <= budget:
            return 0
        return max(1, math.ceil(row["window_start"] + PREFIX_WINDOW_SECONDS - now))

    def retry_after(self, conn: sqlite3.Connection, key: str, now: float) -> int:
        row = conn.execute("SELECT failures, last_failure_at FROM auth_throttle WHERE throttle_key = ?", (key,)).fetchone()
        if row is None or now - row["last_failure_at"] > RESET_AFTER_SECONDS:
            return 0
        remaining = row["last_failure_at"] + delay_for(row["failures"]) - now
        return math.ceil(remaining) if remaining > 0 else 0

    def record_failure(self, conn: sqlite3.Connection, key: str, now: float) -> int:
        """Record a failure and return the consecutive failure count."""
        return conn.execute(
            """
            INSERT INTO auth_throttle (throttle_key, failures, last_failure_at) VALUES (?, 1, ?)
            ON CONFLICT (throttle_key) DO UPDATE SET
                failures = CASE WHEN ? - last_failure_at > ? THEN 1 ELSE failures + 1 END,
                last_failure_at = excluded.last_failure_at
            RETURNING failures
            """,
            (key, now, now, RESET_AFTER_SECONDS),
        ).fetchone()["failures"]

    def clear(self, conn: sqlite3.Connection, key: str) -> None:
        conn.execute("DELETE FROM auth_throttle WHERE throttle_key = ?", (key,))


def prune(conn: sqlite3.Connection, now: float) -> None:
    conn.execute("DELETE FROM auth_throttle WHERE last_failure_at < ?", (now - RESET_AFTER_SECONDS,))
    conn.execute("DELETE FROM prefix_budget WHERE window_start < ?", (now - PREFIX_WINDOW_SECONDS,))
