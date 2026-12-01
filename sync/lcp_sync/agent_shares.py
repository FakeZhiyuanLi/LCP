"""Agent share storage: payload uploads, cue sets, and atomic generation switches.

An upload is verified against its digest, parsed, and reduced to what the tools
need: the digest (for citations), the cues and the timing flag. The payload file
is deleted after the commit, so desktop-only fields (audio events, the audio
filename and digest) are never kept. Cues are stored once per (user, digest) and
linked to every grant that uploaded that digest; the last link going removes them.

Every function takes the user_id of a verified device token and filters on it.
Only the grant's publisher device may upload or publish. The main quota is
charged once per digest per user when a generation that references it commits.
Cue text and its search index count against a separate per-user cap at upload.
"""

import secrets
import shutil
import sqlite3
import threading
from dataclasses import dataclass
from pathlib import Path

from .agent_dto import GenerationBody, captured_sort, read_payload
from .db import immediate
from .ids import is_blob_id, user_dir

CHUNK = 500
INCOMING = "incoming"
PARSE_SLOT = threading.BoundedSemaphore(1)  # one payload parse at a time, beside the Argon2 slots
PARSE_WAIT_SECONDS = 30.0
INDEX_BYTES_PER_CUE = 64  # row and index overhead estimate per cue


class GrantUnavailable(Exception):
    """The grant does not belong to this user or has been revoked."""


class ShareRejected(Exception):
    def __init__(self, status: int, code: str, **extra: object) -> None:
        super().__init__(code)
        self.status = status
        self.code = code
        self.extra = extra


@dataclass(frozen=True)
class Published:
    seq: int
    charged_bytes: int
    removed_payloads: int


@dataclass(frozen=True)
class ParsedPayload:
    cues: list[tuple[float, float, str | None, str]]
    uses_recording_timing: bool

    @property
    def index_bytes(self) -> int:
        text = sum(len(text.encode()) + len((speaker or "").encode()) for _, _, speaker, text in self.cues)
        return 2 * text + INDEX_BYTES_PER_CUE * len(self.cues)  # the text plus its FTS5 index, estimated


def incoming_path(root: Path, user_id: str, sha256: str) -> Path:
    """A unique private path for one upload; removed once the cues are committed."""
    if not is_blob_id(sha256):
        raise ValueError("invalid digest")
    return user_dir(root, user_id) / INCOMING / f"{sha256}.{secrets.token_hex(8)}"


def ensure_private_dirs(root: Path, directory: Path) -> None:
    """Create `directory` and every missing parent up to `root` with mode 0700."""
    missing = []
    current = directory
    while not current.exists():
        missing.append(current)
        if current == root:
            break
        current = current.parent
    for path in reversed(missing):
        path.mkdir(mode=0o700, exist_ok=True)
        path.chmod(0o700)


def remove_user_files(root: Path, user_id: str) -> None:
    directory = user_dir(root, user_id)
    if directory.exists():
        shutil.rmtree(directory)


def parse_one(path: Path) -> ParsedPayload:
    """Parse under the single parse slot, so at most one payload is in memory at a time."""
    if not PARSE_SLOT.acquire(timeout=PARSE_WAIT_SECONDS):
        raise ShareRejected(503, "busy")
    try:
        cues, timing = read_payload(path)
    finally:
        PARSE_SLOT.release()
    return ParsedPayload(cues, timing)


# Grants --------------------------------------------------------------------------


def active_grant(conn: sqlite3.Connection, user_id: str, grant_id: str, device_id: str | None = None) -> sqlite3.Row:
    """The grant row; GrantUnavailable if missing or revoked, 403 not_publisher for another device."""
    row = conn.execute(
        "SELECT latest_seq, publisher_device_id, start_at FROM agent_grants WHERE user_id = ? AND grant_id = ? AND revoked_at IS NULL",
        (user_id, grant_id),
    ).fetchone()
    if row is None:
        raise GrantUnavailable()
    if device_id is not None and row["publisher_device_id"] != device_id:
        raise ShareRejected(403, "not_publisher")
    return row


# Payloads ------------------------------------------------------------------------


def link_existing(conn: sqlite3.Connection, user_id: str, grant_id: str, device_id: str, sha256: str, now: int) -> bool:
    """If this student already has the cues for `sha256`, link them to the grant. Returns whether it did."""
    with immediate(conn):
        active_grant(conn, user_id, grant_id, device_id)
        if conn.execute("SELECT 1 FROM agent_payloads WHERE user_id = ? AND sha256 = ?", (user_id, sha256)).fetchone() is None:
            return False
        _link(conn, user_id, grant_id, sha256, now)
    return True


def _link(conn: sqlite3.Connection, user_id: str, grant_id: str, sha256: str, now: int) -> None:
    conn.execute(
        """
        INSERT INTO agent_grant_payloads (user_id, grant_id, sha256, touched_at) VALUES (?, ?, ?, ?)
        ON CONFLICT (user_id, grant_id, sha256) DO UPDATE SET touched_at = excluded.touched_at
        """,
        (user_id, grant_id, sha256, now),
    )


def quota_allows(conn: sqlite3.Connection, user_id: str, size: int) -> bool:
    """Advisory: charged usage plus this user's uncharged staged payloads plus `size`."""
    row = conn.execute(
        """
        SELECT u.bytes_used + COALESCE((
            SELECT SUM(p.size_bytes) FROM agent_payloads p
            WHERE p.user_id = u.user_id AND NOT EXISTS (
                SELECT 1 FROM agent_share_charges c WHERE c.user_id = p.user_id AND c.sha256 = p.sha256
            )
        ), 0) + ? <= u.quota_bytes
        FROM users u WHERE u.user_id = ?
        """,
        (size, user_id),
    ).fetchone()
    return bool(row and row[0])


def commit_payload(
    conn: sqlite3.Connection,
    user_id: str,
    grant_id: str,
    device_id: str,
    sha256: str,
    size: int,
    parsed: ParsedPayload,
    index_quota: int,
    now: int,
) -> bool:
    """Insert the cue set (unless the student has it already) and link it, in one transaction."""
    with immediate(conn):
        active_grant(conn, user_id, grant_id, device_id)
        exists = conn.execute("SELECT 1 FROM agent_payloads WHERE user_id = ? AND sha256 = ?", (user_id, sha256)).fetchone()
        if not exists:
            used = conn.execute("SELECT COALESCE(SUM(index_bytes), 0) FROM agent_payloads WHERE user_id = ?", (user_id,)).fetchone()[0]
            if used + parsed.index_bytes > index_quota:
                raise ShareRejected(507, "index_quota_exceeded")
            conn.execute(
                """
                INSERT INTO agent_payloads (user_id, sha256, size_bytes, cue_count, index_bytes, uses_recording_timing, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (user_id, sha256, size, len(parsed.cues), parsed.index_bytes, int(parsed.uses_recording_timing), now),
            )
            for start in range(0, len(parsed.cues), CHUNK):
                conn.executemany(
                    "INSERT INTO agent_cues (user_id, sha256, cue_index, start_s, end_s, speaker, text) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    [
                        (user_id, sha256, index, cue_start, cue_end, speaker, text)
                        for index, (cue_start, cue_end, speaker, text) in enumerate(parsed.cues[start : start + CHUNK], start)
                    ],
                )
        _link(conn, user_id, grant_id, sha256, now)
    return not exists


def _unlink_payloads(conn: sqlite3.Connection, user_id: str, grant_id: str, digests: list[str]) -> int:
    """Remove this grant's links to `digests`, then any cue set no grant links any more."""
    for sha256 in digests:
        conn.execute("DELETE FROM agent_grant_payloads WHERE user_id = ? AND grant_id = ? AND sha256 = ?", (user_id, grant_id, sha256))
    return delete_orphan_payloads(conn, user_id, digests)


def delete_orphan_payloads(conn: sqlite3.Connection, user_id: str, digests: list[str]) -> int:
    removed = 0
    for sha256 in digests:
        if conn.execute("SELECT 1 FROM agent_grant_payloads WHERE user_id = ? AND sha256 = ? LIMIT 1", (user_id, sha256)).fetchone():
            continue
        conn.execute("DELETE FROM agent_cues WHERE user_id = ? AND sha256 = ?", (user_id, sha256))
        removed += conn.execute("DELETE FROM agent_payloads WHERE user_id = ? AND sha256 = ?", (user_id, sha256)).rowcount
    return removed


def _release_charges(conn: sqlite3.Connection, user_id: str, digests: list[str]) -> None:
    """Refund digests that no current generation of this user references any more."""
    for sha256 in digests:
        if conn.execute(
            "SELECT 1 FROM agent_recordings WHERE user_id = ? AND transcript_sha256 = ? LIMIT 1", (user_id, sha256)
        ).fetchone():
            continue
        row = conn.execute(
            "DELETE FROM agent_share_charges WHERE user_id = ? AND sha256 = ? RETURNING size_bytes", (user_id, sha256)
        ).fetchone()
        if row is not None:
            conn.execute("UPDATE users SET bytes_used = MAX(0, bytes_used - ?) WHERE user_id = ?", (row["size_bytes"], user_id))


def _referenced(conn: sqlite3.Connection, user_id: str, grant_id: str) -> set[str]:
    rows = conn.execute(
        "SELECT DISTINCT transcript_sha256 FROM agent_recordings WHERE user_id = ? AND grant_id = ? AND transcript_sha256 IS NOT NULL",
        (user_id, grant_id),
    ).fetchall()
    return {row[0] for row in rows}


# Generations -------------------------------------------------------------------------


def _check_scope(body: GenerationBody, allowed: set[str], start_at: int | None) -> dict[str, int]:
    """Allow-list, start date and reference checks. Returns the digest -> byteCount map."""
    class_ids = [entry.id for entry in body.classes]
    recording_ids = [entry.id for entry in body.recordings]
    if len(set(class_ids)) != len(class_ids) or len(set(recording_ids)) != len(recording_ids) or len(set(body.payloads)) != len(body.payloads):
        raise ShareRejected(400, "duplicate_ids")
    if not set(class_ids) <= allowed or not all(entry.classID in allowed for entry in body.recordings):
        raise ShareRejected(400, "outside_grant")
    if start_at is not None:
        for entry in body.recordings:
            captured = captured_sort(entry.capturedAt)
            if captured is None or captured < start_at:
                raise ShareRejected(400, "outside_grant")  # before the grant's start date, or undated
    sizes: dict[str, int] = {}
    for entry in body.recordings:
        if entry.classID not in class_ids:
            raise ShareRejected(400, "unknown_class")
        if entry.transcript is not None:
            known = sizes.setdefault(entry.transcript.sha256, entry.transcript.byteCount)
            if known != entry.transcript.byteCount:
                raise ShareRejected(400, "payload_size_mismatch")
    if not set(body.payloads) <= set(sizes):
        raise ShareRejected(400, "outside_grant")  # a payload no allowed recording references
    if set(body.payloads) != set(sizes):
        raise ShareRejected(400, "payloads_mismatch")
    return sizes


def _stored_sizes(conn: sqlite3.Connection, user_id: str, grant_id: str, digests: list[str]) -> dict[str, int]:
    """Sizes of the digests uploaded (linked) to this grant."""
    stored: dict[str, int] = {}
    for start in range(0, len(digests), CHUNK):
        chunk = digests[start : start + CHUNK]
        marks = ",".join("?" * len(chunk))
        rows = conn.execute(
            f"""
            SELECT p.sha256, p.size_bytes FROM agent_grant_payloads l
            JOIN agent_payloads p ON p.user_id = l.user_id AND p.sha256 = l.sha256
            WHERE l.user_id = ? AND l.grant_id = ? AND l.sha256 IN ({marks})
            """,
            (user_id, grant_id, *chunk),
        ).fetchall()
        stored.update((row["sha256"], row["size_bytes"]) for row in rows)
    return stored


def _charge(conn: sqlite3.Connection, user_id: str, sizes: dict[str, int]) -> int:
    new = [
        (sha256, size)
        for sha256, size in sorted(sizes.items())
        if not conn.execute("SELECT 1 FROM agent_share_charges WHERE user_id = ? AND sha256 = ?", (user_id, sha256)).fetchone()
    ]
    total = sum(size for _, size in new)
    if total:
        charged = conn.execute(
            "UPDATE users SET bytes_used = bytes_used + ? WHERE user_id = ? AND bytes_used + ? <= quota_bytes",
            (total, user_id, total),
        ).rowcount == 1
        if not charged:
            raise ShareRejected(507, "quota_exceeded")
    conn.executemany("INSERT INTO agent_share_charges (user_id, sha256, size_bytes) VALUES (?, ?, ?)", [(user_id, *item) for item in new])
    return total


def publish_generation(
    conn: sqlite3.Connection, user_id: str, grant_id: str, device_id: str, body: GenerationBody, now: int
) -> Published:
    """Validate and switch the grant's share in one transaction.

    Only the publisher device may publish. The previous generation's rows go, its
    payloads that the new generation does not reference are unlinked (and their
    cues deleted when no grant links them), their charges are released before new
    digests are charged. Any failure rolls back everything.
    """
    with immediate(conn):
        grant = active_grant(conn, user_id, grant_id, device_id)
        allowed = {row[0] for row in conn.execute(
            "SELECT class_id FROM agent_grant_classes WHERE user_id = ? AND grant_id = ?", (user_id, grant_id)
        )}
        sizes = _check_scope(body, allowed, grant["start_at"])
        if grant["latest_seq"] != body.base_seq:
            raise ShareRejected(409, "stale_base_seq", latest_seq=grant["latest_seq"])
        stored = _stored_sizes(conn, user_id, grant_id, sorted(sizes))
        missing = sorted(set(sizes) - set(stored))
        if missing:
            raise ShareRejected(400, "missing_payloads", missing=missing)
        if any(stored[sha256] != size for sha256, size in sizes.items()):
            raise ShareRejected(400, "payload_size_mismatch")

        previous = _referenced(conn, user_id, grant_id)
        conn.execute("DELETE FROM agent_recordings WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
        conn.execute("DELETE FROM agent_classes WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
        conn.executemany(
            """
            INSERT INTO agent_classes (user_id, grant_id, class_id, course_code, title, term, section, instructor)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [(user_id, grant_id, c.id, c.courseCode, c.title, c.term, c.section, c.instructor) for c in body.classes],
        )
        conn.executemany(
            """
            INSERT INTO agent_recordings (user_id, grant_id, recording_id, class_id, filename, captured_at, captured_sort,
                time_zone_id, duration, retired, revision_id, transcript_sha256, accepted_job_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (user_id, grant_id, r.id, r.classID, r.filename, r.capturedAt, captured_sort(r.capturedAt), r.timeZoneID,
                 r.duration, int(r.retired), r.transcript.revisionID if r.transcript else None,
                 r.transcript.sha256 if r.transcript else None, r.transcript.acceptedJobID if r.transcript else None)
                for r in body.recordings
            ],
        )
        dropped = sorted(previous - set(sizes))
        removed = _unlink_payloads(conn, user_id, grant_id, dropped)
        _release_charges(conn, user_id, dropped)
        charged = _charge(conn, user_id, sizes)
        seq = conn.execute(
            "UPDATE agent_grants SET latest_seq = latest_seq + 1 WHERE user_id = ? AND grant_id = ? RETURNING latest_seq",
            (user_id, grant_id),
        ).fetchone()[0]
        conn.execute("DELETE FROM agent_share_generations WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
        conn.execute(
            """
            INSERT INTO agent_share_generations (user_id, grant_id, seq, device_id, created_at, class_count, recording_count, payload_bytes)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (user_id, grant_id, seq, device_id, now, len(body.classes), len(body.recordings), sum(sizes.values())),
        )
    return Published(seq, charged, removed)


# Removal -------------------------------------------------------------------------------


def remove_grant_content(conn: sqlite3.Connection, user_id: str, grant_id: str) -> None:
    """Delete a grant's share rows and links, cue sets no other grant links, and release charges.

    Runs inside the caller's transaction.
    """
    previous = _referenced(conn, user_id, grant_id)
    linked = [row[0] for row in conn.execute(
        "SELECT sha256 FROM agent_grant_payloads WHERE user_id = ? AND grant_id = ?", (user_id, grant_id)
    )]
    conn.execute("DELETE FROM agent_recordings WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
    conn.execute("DELETE FROM agent_classes WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
    conn.execute("DELETE FROM agent_share_generations WHERE user_id = ? AND grant_id = ?", (user_id, grant_id))
    _unlink_payloads(conn, user_id, grant_id, linked)
    _release_charges(conn, user_id, sorted(previous | set(linked)))
