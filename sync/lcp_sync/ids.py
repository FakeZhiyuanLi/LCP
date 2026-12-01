"""Identifier validation and the only function that builds a blob path."""

import re
from pathlib import Path

BLOB_ID = re.compile(r"[0-9a-f]{64}")
HEX_ID = re.compile(r"[0-9a-f]{32}")
USERNAME = re.compile(r"[a-z0-9][a-z0-9._-]{2,31}")


def is_blob_id(value: object) -> bool:
    return isinstance(value, str) and BLOB_ID.fullmatch(value) is not None


def is_hex_id(value: object) -> bool:
    """User, library and device IDs: 128 random bits as lowercase hex."""
    return isinstance(value, str) and HEX_ID.fullmatch(value) is not None


def is_username(value: object) -> bool:
    return isinstance(value, str) and USERNAME.fullmatch(value) is not None


def library_dir(root: Path, user_id: str, library_id: str) -> Path:
    if not (is_hex_id(user_id) and is_hex_id(library_id)):
        raise ValueError("invalid user or library ID")
    return root / user_id / library_id


def user_dir(root: Path, user_id: str) -> Path:
    if not is_hex_id(user_id):
        raise ValueError("invalid user ID")
    return root / user_id


def blob_path(root: Path, user_id: str, library_id: str, blob_id: str) -> Path:
    if not is_blob_id(blob_id):
        raise ValueError("invalid blob ID")
    return library_dir(root, user_id, library_id) / blob_id[:2] / blob_id
