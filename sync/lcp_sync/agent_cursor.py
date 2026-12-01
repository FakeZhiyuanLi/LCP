"""Opaque page cursors, signed and bound to one grant and tool.

An offset cursor carries an offset and is also bound to the share generation and
the query. A position cursor (get_transcript) carries a recording, its transcript
revision, a cue and a character offset; it is bound to the revision instead of the
generation, so republishing other lectures does not interrupt a read and a new
revision of this one is reported as such. The signature binds every cursor to the
grant that issued it, so a cursor from another grant (or one edited to name
another grant's IDs) is refused before any query runs.
"""

import base64
import binascii
import hashlib
import hmac
import json
import struct
import uuid

MAX_CURSOR_LENGTH = 512
MAX_OFFSET = 100_000
MAX_POSITION_CUE = 10_000_000
MAX_POSITION_CHAR = 65_535
POSITION = struct.Struct(">B16s16sIH")  # version, recording, revision, cue, char
POSITION_VERSION = 1


class InvalidCursor(Exception):
    pass


def scope_digest(value: object) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()[:32]


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def _unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def _mac(secret: bytes, body: bytes) -> bytes:
    return hmac.new(secret, b"lcp-agent-cursor\0" + body, hashlib.sha256).digest()[:16]


def encode(secret: bytes, *, grant_id: str, tool: str, seq: int, scope: str, offset: int) -> str:
    body = json.dumps({"g": grant_id, "t": tool, "s": seq, "q": scope, "o": offset}, separators=(",", ":")).encode()
    return f"{_b64(body)}.{_b64(_mac(secret, body))}"


def _split(cursor: object) -> tuple[bytes, bytes]:
    if not isinstance(cursor, str) or len(cursor) > MAX_CURSOR_LENGTH or cursor.count(".") != 1:
        raise InvalidCursor()
    body_text, mac_text = cursor.split(".")
    try:
        body, mac = _unb64(body_text), _unb64(mac_text)
    except (binascii.Error, ValueError):
        raise InvalidCursor() from None
    if _b64(body) != body_text or _b64(mac) != mac_text:
        raise InvalidCursor()  # only the canonical spelling: no unused padding bits or stray characters
    return body, mac


def decode(secret: bytes, cursor: object, *, grant_id: str, tool: str, seq: int, scope: str) -> int:
    """The offset, or InvalidCursor for anything forged, foreign, stale or for another query."""
    body, mac = _split(cursor)
    if not hmac.compare_digest(mac, _mac(secret, body)):
        raise InvalidCursor()
    try:
        fields = json.loads(body)
    except ValueError:
        raise InvalidCursor() from None
    if not isinstance(fields, dict):
        raise InvalidCursor()
    if fields.get("g") != grant_id or fields.get("t") != tool or fields.get("s") != seq or fields.get("q") != scope:
        raise InvalidCursor()
    offset = fields.get("o")
    if not isinstance(offset, int) or isinstance(offset, bool) or not 0 <= offset <= MAX_OFFSET:
        raise InvalidCursor()
    return offset


def _position_mac(secret: bytes, grant_id: str, tool: str, body: bytes) -> bytes:
    """The grant and tool are bound by the signature rather than stored, to keep the cursor short."""
    context = json.dumps([grant_id, tool], separators=(",", ":")).encode()
    return hmac.new(secret, b"lcp-agent-position\0" + context + b"\0" + body, hashlib.sha256).digest()[:16]


def encode_position(secret: bytes, *, grant_id: str, tool: str, recording_id: str, revision_id: str, cue: int, char: int) -> str:
    body = POSITION.pack(POSITION_VERSION, uuid.UUID(recording_id).bytes, uuid.UUID(revision_id).bytes, cue, char)
    return f"{_b64(body)}.{_b64(_position_mac(secret, grant_id, tool, body))}"


def decode_position(secret: bytes, cursor: object, *, grant_id: str, tool: str) -> tuple[str, str, int, int]:
    """(recording ID, revision ID, cue, char) in canonical form, or InvalidCursor."""
    body, mac = _split(cursor)
    if len(body) != POSITION.size or not hmac.compare_digest(mac, _position_mac(secret, grant_id, tool, body)):
        raise InvalidCursor()
    version, recording, revision, cue, char = POSITION.unpack(body)
    if version != POSITION_VERSION or cue > MAX_POSITION_CUE or char > MAX_POSITION_CHAR:
        raise InvalidCursor()
    return str(uuid.UUID(bytes=recording)).upper(), str(uuid.UUID(bytes=revision)).upper(), cue, char
