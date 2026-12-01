"""Citation links compatible with LCP Desktop's CitationLink and SourceCitation.

A link is `lcp://citation/` plus the unpadded base64url of the citation's JSON
with sorted keys, as the desktop encodes it. Citation IDs use the desktop's
derivation (SHA-256 of the identity string, UUID version 5 bits), so the same
passage gets the same ID on both sides.
"""

import base64
import binascii
import hashlib
import json
import uuid

from .agent_dto import canonical_uuid
from .ids import is_blob_id

PREFIX = "lcp://citation/"
MAX_URL_LENGTH = 16_384
MAX_LABEL_BYTES = 4_096
KINDS = ("material", "activity", "transcript")
FIELDS = {"id", "classID", "sourceKind", "sourceID", "revisionID", "payloadSHA256", "locator", "label"}


class InvalidCitation(Exception):
    pass


def _encode(value: object) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def timestamp(seconds: float) -> str:
    if not (seconds >= 0 and seconds < 2**62):
        return "unknown"
    value = int(seconds)
    return f"{value // 60:02d}:{value % 60:02d}"


def timing_label(start: float, end: float, uses_recording_timing: bool) -> str:
    return "Whole recording" if uses_recording_timing else f"{timestamp(start)}–{timestamp(end)}"


def _prefix_utf8(text: str, limit: int) -> str:
    encoded = text.encode()
    if len(encoded) <= limit:
        return text
    return encoded[:limit].decode(errors="ignore")


def transcript_citation(class_id: str, recording_id: str, revision_id: str, digest: str, locator: dict, label: str) -> dict:
    locator_json = json.dumps(locator, sort_keys=True, separators=(",", ":")).encode()
    identity = f"{class_id}|transcript|{recording_id}|{revision_id}|{digest}|" + base64.b64encode(locator_json).decode()
    raw = bytearray(hashlib.sha256(identity.encode()).digest()[:16])
    raw[6] = (raw[6] & 0x0F) | 0x50
    raw[8] = (raw[8] & 0x3F) | 0x80
    return {
        "id": str(uuid.UUID(bytes=bytes(raw))).upper(),
        "classID": class_id,
        "sourceKind": "transcript",
        "sourceID": recording_id,
        "revisionID": revision_id,
        "payloadSHA256": digest,
        "locator": locator,
        "label": _prefix_utf8(label, MAX_LABEL_BYTES),
    }


def cue_locator(start: int, end: int) -> dict:
    return {"cues": {"end": end, "start": start}}


def url(citation: dict) -> str:
    return PREFIX + base64.urlsafe_b64encode(_encode(citation).encode()).decode().rstrip("=")


def decode_url(text: object) -> dict:
    if not isinstance(text, str) or len(text) >= MAX_URL_LENGTH or not text.lower().startswith(PREFIX):
        raise InvalidCitation()
    encoded = text[len(PREFIX):]
    if not encoded or not all(c.isascii() and (c.isalnum() or c in "-_") for c in encoded):
        raise InvalidCitation()
    try:
        document = json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))
    except (binascii.Error, ValueError, UnicodeDecodeError):
        raise InvalidCitation() from None
    return validate(document)


def _locator(value: object) -> dict:
    if value == {"whole": {}}:
        return {"whole": {}}
    if isinstance(value, dict) and set(value) == {"cues"} and isinstance(value["cues"], dict) and set(value["cues"]) == {"start", "end"}:
        start, end = value["cues"]["start"], value["cues"]["end"]
        if all(isinstance(n, int) and not isinstance(n, bool) for n in (start, end)):
            return cue_locator(start, end)
    if isinstance(value, dict) and len(value) == 1 and next(iter(value)) in ("page", "text", "section"):
        return value  # valid desktop locators that never apply to a transcript
    raise InvalidCitation()


def validate(document: object) -> dict:
    """A SourceCitation object, with UUIDs in canonical form. Raises InvalidCitation."""
    if not isinstance(document, dict) or set(document) != FIELDS:
        raise InvalidCitation()
    try:
        ids = {key: canonical_uuid(document[key]) for key in ("id", "classID", "sourceID", "revisionID")}
    except ValueError:
        raise InvalidCitation() from None
    kind, digest, label = document["sourceKind"], document["payloadSHA256"], document["label"]
    if kind not in KINDS or not is_blob_id(digest) or not isinstance(label, str) or len(label.encode()) > MAX_LABEL_BYTES:
        raise InvalidCitation()
    return {**ids, "sourceKind": kind, "payloadSHA256": digest, "locator": _locator(document["locator"]), "label": label}
