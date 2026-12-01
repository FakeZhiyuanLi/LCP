"""Read queries for one agent grant. Every query filters by user_id and grant_id and joins
the grant's class allow-list in SQL, so nothing outside the grant can match. Recordings
before the grant's start date are never returned (publication also refuses them).

Search ranks with a function of the matching cue's own text only (FTS5's bm25 uses
table-wide statistics, which would let other students' data shift the order).
"""

import re
import sqlite3
import unicodedata

MAX_QUERY_TOKENS = 16
WORD = re.compile(r"\w+")

ALLOWED_RECORDING = """
    JOIN agent_grants g ON g.user_id = r.user_id AND g.grant_id = r.grant_id AND g.revoked_at IS NULL
    JOIN agent_grant_classes a ON a.user_id = r.user_id AND a.grant_id = r.grant_id AND a.class_id = r.class_id
    JOIN agent_classes k ON k.user_id = r.user_id AND k.grant_id = r.grant_id AND k.class_id = r.class_id
"""

# The grant's start date, and an optional per-call lower bound (the second parameter).
STARTED = """
    AND (g.start_at IS NULL OR r.captured_sort >= g.start_at)
    AND (? IS NULL OR r.captured_sort >= ?)
"""

RECORDING_COLUMNS = """
    r.recording_id, r.class_id, r.filename, r.captured_at, r.time_zone_id, r.duration, r.retired, r.revision_id,
    r.transcript_sha256, r.accepted_job_id, p.cue_count, p.uses_recording_timing
"""

# The cue set must be linked to this grant as well as named by its recording.
PAYLOAD_JOIN = """
    LEFT JOIN agent_grant_payloads l ON l.user_id = r.user_id AND l.grant_id = r.grant_id AND l.sha256 = r.transcript_sha256
    LEFT JOIN agent_payloads p ON p.user_id = l.user_id AND p.sha256 = l.sha256
"""


def normalize(text: str) -> str:
    decomposed = unicodedata.normalize("NFKD", text.casefold())
    return "".join(char for char in decomposed if not unicodedata.combining(char))


def query_tokens(text: str) -> list[str]:
    tokens: list[str] = []
    for token in WORD.findall(normalize(text)):
        token = token.strip("_")
        if token and token not in tokens:
            tokens.append(token)
    return tokens[:MAX_QUERY_TOKENS]


def match_expression(tokens: list[str]) -> str:
    """Every token as a quoted FTS5 string, so no query syntax reaches FTS5."""
    return " OR ".join('"' + token.replace('"', '""') + '"' for token in tokens)


def cue_score(text: str, joined_tokens: str) -> int:
    """Distinct query tokens matched, then total occurrences; this cue's text only."""
    words = WORD.findall(normalize(text))
    tokens = joined_tokens.split(" ")
    distinct = sum(1 for token in tokens if token in words)
    occurrences = sum(words.count(token) for token in tokens)
    return distinct * 10_000 + min(occurrences, 9_999)


class ShareReader:
    def __init__(self, conn: sqlite3.Connection, user_id: str, grant_id: str) -> None:
        self.conn = conn
        self.user_id = user_id
        self.grant_id = grant_id
        self.params = (user_id, grant_id)
        conn.create_function("lcp_cue_score", 2, cue_score, deterministic=True)

    def grant(self) -> sqlite3.Row | None:
        """Current seq, publication time, start date and token expiry; None once revoked."""
        return self.conn.execute(
            """
            SELECT g.latest_seq, s.created_at AS shared_at, g.start_date, g.token_expires_at FROM agent_grants g
            LEFT JOIN agent_share_generations s ON s.user_id = g.user_id AND s.grant_id = g.grant_id AND s.seq = g.latest_seq
            WHERE g.user_id = ? AND g.grant_id = ? AND g.revoked_at IS NULL
            """,
            self.params,
        ).fetchone()

    def generation(self) -> tuple[int, int | None]:
        """(current seq, publication time or None before the first share)."""
        row = self.grant()
        return (row["latest_seq"], row["shared_at"]) if row else (0, None)

    def classes(self) -> list[sqlite3.Row]:
        return self.conn.execute(
            """
            SELECT k.class_id, k.course_code, k.title, k.term, k.section, k.instructor FROM agent_classes k
            JOIN agent_grant_classes a ON a.user_id = k.user_id AND a.grant_id = k.grant_id AND a.class_id = k.class_id
            WHERE k.user_id = ? AND k.grant_id = ? ORDER BY k.course_code, k.class_id
            """,
            self.params,
        ).fetchall()

    def shared_class(self, class_id: str) -> sqlite3.Row | None:
        return next((row for row in self.classes() if row["class_id"] == class_id), None)

    def lectures(self, class_id: str, limit: int, offset: int, since: int | None = None) -> tuple[list[sqlite3.Row], int]:
        """Newest first; unknown capture times last, ordered by recording ID."""
        base = (
            f"FROM agent_recordings r {ALLOWED_RECORDING} {PAYLOAD_JOIN} "
            f"WHERE r.user_id = ? AND r.grant_id = ? AND r.class_id = ? {STARTED}"
        )
        params = (*self.params, class_id, since, since)
        total = self.conn.execute(f"SELECT COUNT(*) {base}", params).fetchone()[0]
        rows = self.conn.execute(
            f"SELECT {RECORDING_COLUMNS} {base} ORDER BY r.captured_sort IS NULL, r.captured_sort DESC, r.recording_id LIMIT ? OFFSET ?",
            (*params, limit, offset),
        ).fetchall()
        return rows, total

    def recording(self, recording_id: str) -> sqlite3.Row | None:
        return self.conn.execute(
            f"SELECT {RECORDING_COLUMNS} FROM agent_recordings r {ALLOWED_RECORDING} {PAYLOAD_JOIN} "
            f"WHERE r.user_id = ? AND r.grant_id = ? AND r.recording_id = ? {STARTED}",
            (*self.params, recording_id, None, None),
        ).fetchone()

    def cues(self, sha256: str, start: int, count: int) -> list[sqlite3.Row]:
        """Cues of a digest linked to this grant (the caller has already matched the recording)."""
        return self.conn.execute(
            """
            SELECT c.cue_index, c.start_s, c.end_s, c.speaker, c.text FROM agent_cues c
            JOIN agent_grant_payloads l ON l.user_id = c.user_id AND l.sha256 = c.sha256 AND l.grant_id = ?
            WHERE c.user_id = ? AND c.sha256 = ? AND c.cue_index >= ? ORDER BY c.cue_index LIMIT ?
            """,
            (self.grant_id, self.user_id, sha256, start, count),
        ).fetchall()

    def search(self, tokens: list[str], class_ids: list[str], limit: int, offset: int, since: int | None = None) -> list[sqlite3.Row]:
        """Matching cues of non-retired recordings in the given classes, ranked by the cue's own text."""
        marks = ",".join("?" * len(class_ids))
        return self.conn.execute(
            f"""
            SELECT c.cue_index, c.start_s, c.end_s, c.speaker, c.text, {RECORDING_COLUMNS},
                lcp_cue_score(c.text, ?) AS score
            FROM agent_cues_fts
            JOIN agent_cues c ON c.cue_id = agent_cues_fts.rowid
            JOIN agent_recordings r ON r.user_id = c.user_id AND r.transcript_sha256 = c.sha256
            {ALLOWED_RECORDING}
            JOIN agent_grant_payloads l ON l.user_id = r.user_id AND l.grant_id = r.grant_id AND l.sha256 = r.transcript_sha256
            JOIN agent_payloads p ON p.user_id = l.user_id AND p.sha256 = l.sha256
            WHERE agent_cues_fts MATCH ? AND c.user_id = ? AND r.user_id = ? AND r.grant_id = ? AND r.retired = 0
                AND r.class_id IN ({marks}) {STARTED}
            ORDER BY score DESC, r.captured_sort IS NULL, r.captured_sort DESC, r.recording_id, c.cue_index
            LIMIT ? OFFSET ?
            """,
            (" ".join(tokens), match_expression(tokens), self.user_id, *self.params, *class_ids, since, since, limit, offset),
        ).fetchall()
