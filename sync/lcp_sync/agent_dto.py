"""The agent share DTOs: a small allow-listed schema, not the backup projection.

A share generation carries class identity, recording metadata and the current
transcript payload digests only. There is no sessionDetails, location or other
free text, and unknown fields are refused. Payload uploads are the desktop's exact
transcript payload bytes; the server keeps only their digest, cues and timing flag.
"""

import json
import math
import re
from datetime import date, datetime, time, timezone
from pathlib import Path
from typing import Annotated, Literal

from pydantic import AfterValidator, BaseModel, ConfigDict, Field, StrictBool, StrictFloat, StrictInt, StrictStr

from .ids import is_blob_id

MAX_CLASSES = 64
MAX_RECORDINGS = 2000
MAX_CUES = 200_000
MAX_CUE_TEXT_BYTES = 16 * 1024
MAX_SPEAKER_BYTES = 256
MAX_SHARE_PAYLOAD_BYTES = 32 * 1024 * 1024
CAPABILITIES = ("read_context",)


class InvalidPayload(Exception):
    """A share payload is not a transcript payload this server can index."""


UUID_TEXT = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def canonical_uuid(value: object) -> str:
    """UUIDs in the desktop's JSONEncoder form: 8-4-4-4-12, uppercase. Either case is accepted."""
    if not isinstance(value, str) or UUID_TEXT.fullmatch(value) is None:
        raise ValueError("invalid UUID")
    return value.upper()


def captured_sort(value: str | None) -> float | None:
    if value is None:
        return None
    return parse_instant(value).timestamp()


def parse_instant(value: str) -> datetime:
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        raise ValueError("capturedAt needs a time zone")
    return parsed


def _instant(value: str) -> str:
    parse_instant(value)
    return value


def parse_start(value: object) -> int:
    """A start date: an ISO 8601 instant with a time zone, or a date (00:00 UTC). Unix seconds."""
    if not isinstance(value, str) or len(value) > 64:
        raise ValueError("invalid date")
    if len(value) == 10:
        return int(datetime.combine(date.fromisoformat(value), time(), timezone.utc).timestamp())
    return int(parse_instant(value).timestamp())


def _start(value: str) -> str:
    parse_start(value)
    return value


def _digest(value: str) -> str:
    if not is_blob_id(value):
        raise ValueError("invalid digest")
    return value


Uuid = Annotated[StrictStr, AfterValidator(canonical_uuid)]
Digest = Annotated[StrictStr, AfterValidator(_digest)]
Text = Annotated[StrictStr, Field(max_length=256)]
Short = Annotated[StrictStr, Field(max_length=64)]


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class ClassDTO(Strict):
    id: Uuid
    courseCode: Short
    title: Text
    term: Annotated[StrictStr, Field(max_length=128)] | None
    section: Short
    instructor: Text


class TranscriptDTO(Strict):
    revisionID: Uuid
    sha256: Digest
    byteCount: Annotated[StrictInt, Field(ge=0, le=MAX_SHARE_PAYLOAD_BYTES)]
    acceptedJobID: Annotated[StrictStr, Field(max_length=200)]


class RecordingDTO(Strict):
    id: Uuid
    classID: Uuid
    filename: Annotated[StrictStr, Field(min_length=1, max_length=255)]
    capturedAt: Annotated[StrictStr, Field(max_length=64), AfterValidator(_instant)] | None
    timeZoneID: Short | None
    duration: Annotated[StrictFloat | StrictInt, Field(ge=0, le=10**7)] | None
    retired: StrictBool
    transcript: TranscriptDTO | None


class GenerationBody(Strict):
    schema_version: Literal[1]
    base_seq: Annotated[StrictInt, Field(ge=0)]
    classes: list[ClassDTO] = Field(max_length=MAX_CLASSES)
    recordings: list[RecordingDTO] = Field(max_length=MAX_RECORDINGS)
    payloads: list[Digest] = Field(max_length=MAX_RECORDINGS)


AuthKey = Annotated[StrictStr, Field(max_length=1024)]


class GrantBody(Strict):
    auth_key: AuthKey
    name: Annotated[StrictStr, Field(min_length=1, max_length=100)]
    class_ids: list[Uuid] = Field(min_length=1, max_length=MAX_CLASSES)
    capabilities: list[StrictStr] = Field(min_length=1, max_length=len(CAPABILITIES))
    start_date: Annotated[StrictStr, AfterValidator(_start)] | None = None


class AuthKeyBody(Strict):
    auth_key: AuthKey


# Payload files ---------------------------------------------------------------------


def _number(value: object) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise InvalidPayload()
    return float(value)


def _bounded_text(value: object, limit: int) -> str:
    if not isinstance(value, str) or len(value.encode("utf-8", "surrogatepass")) > limit:
        raise InvalidPayload()
    return value


def read_payload(path: Path) -> tuple[list[tuple[float, float, str | None, str]], bool]:
    """Parse a stored payload into (start, end, speaker, text) cues and the timing flag."""
    try:
        with path.open("rb") as handle:
            document = json.load(handle)
    except (ValueError, UnicodeDecodeError, RecursionError):
        raise InvalidPayload() from None
    if not isinstance(document, dict) or document.get("schema_version", 1) != 1:
        raise InvalidPayload()
    raw_cues = document.get("cues")
    if not isinstance(raw_cues, list) or len(raw_cues) > MAX_CUES:
        raise InvalidPayload()
    timing = document.get("uses_recording_timing", False)
    if not isinstance(timing, bool):
        raise InvalidPayload()
    cues = []
    for cue in raw_cues:
        if not isinstance(cue, dict) or "text" not in cue:
            raise InvalidPayload()
        speaker = cue.get("speaker")
        cues.append(
            (
                _number(cue.get("start")),
                _number(cue.get("end")),
                None if speaker is None else _bounded_text(speaker, MAX_SPEAKER_BYTES),
                _bounded_text(cue["text"], MAX_CUE_TEXT_BYTES),
            )
        )
    return cues, timing
