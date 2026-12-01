"""Opaque page cursors, signed and bound to one grant, tool, share generation and query.

A cursor carries only an offset; the signature binds it to the grant that issued
it, so a cursor from another grant (or one edited to name another grant's IDs)
is refused before any query runs.
"""

import base64
import binascii
import hashlib
import hmac
import json

MAX_CURSOR_LENGTH = 512
MAX_OFFSET = 100_000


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


def decode(secret: bytes, cursor: object, *, grant_id: str, tool: str, seq: int, scope: str) -> int:
    """The offset, or InvalidCursor for anything forged, foreign, stale or for another query."""
    if not isinstance(cursor, str) or len(cursor) > MAX_CURSOR_LENGTH or cursor.count(".") != 1:
        raise InvalidCursor()
    body_text, mac_text = cursor.split(".")
    try:
        body, mac = _unb64(body_text), _unb64(mac_text)
    except (binascii.Error, ValueError):
        raise InvalidCursor() from None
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
