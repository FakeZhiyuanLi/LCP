"""Streaming blob writes: temp file in the target directory, hash, fsync, rename, fsync dir."""

import fcntl
import hashlib
import os
import shutil
import tempfile
import time
from collections.abc import AsyncIterator, Iterator
from contextlib import contextmanager
from pathlib import Path

from starlette.concurrency import run_in_threadpool

MAX_BLOB_BYTES = 32 * 1024 * 1024 + 4096
MIN_FREE_FRACTION = 0.15
TEMP_PREFIX = ".upload-"


class BlobRejected(Exception):
    def __init__(self, status: int, code: str) -> None:
        super().__init__(code)
        self.status = status
        self.code = code


def disk_free_fraction(path: Path) -> float:
    usage = shutil.disk_usage(path)
    return usage.free / usage.total if usage.total else 0.0


def acquire_upload_lock(path: Path) -> int:
    """Take the upload lock shared (blocking); return the fd to close when done."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH)
    except BaseException:
        os.close(fd)
        raise
    return fd


@contextmanager
def exclusive_upload_lock(path: Path, timeout: float = 60.0) -> Iterator[None]:
    """Wait (polling, up to `timeout`) until no upload is between its file write and row commit."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError("uploads kept the upload lock busy") from None
                time.sleep(0.05)
        yield
    finally:
        os.close(fd)


def _fsync_dir(directory: Path) -> None:
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


async def write_blob(chunks: AsyncIterator[bytes], target: Path, blob_id: str, declared_size: int) -> None:
    """Write the body to `target` only if it is exactly `declared_size` bytes hashing to `blob_id`.

    On any failure, including a client disconnect, the temp file is removed and
    nothing is visible at `target`.
    """
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        fd, temp_name = tempfile.mkstemp(prefix=TEMP_PREFIX, dir=target.parent)
    except FileNotFoundError:
        # A concurrent cleanup removed the empty directory between mkdir and mkstemp.
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd, temp_name = tempfile.mkstemp(prefix=TEMP_PREFIX, dir=target.parent)
    temp = Path(temp_name)
    try:
        digest = hashlib.sha256()
        received = 0
        with os.fdopen(fd, "wb") as handle:
            async for chunk in chunks:
                received += len(chunk)
                if received > declared_size:
                    raise BlobRejected(413, "body_too_large")
                digest.update(chunk)
                handle.write(chunk)
            if received != declared_size:
                raise BlobRejected(400, "incomplete_body")
            if digest.hexdigest() != blob_id:
                raise BlobRejected(400, "digest_mismatch")
            handle.flush()
            await run_in_threadpool(os.fsync, handle.fileno())
        os.replace(temp, target)
        await run_in_threadpool(_fsync_dir, target.parent)
    except BaseException:
        temp.unlink(missing_ok=True)
        raise
