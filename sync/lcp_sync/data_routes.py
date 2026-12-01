"""Libraries, blobs, generations and health. The server treats every blob as opaque bytes."""

import os

from fastapi import APIRouter, Depends, Query, Request, Response
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, ConfigDict, Field
from starlette.concurrency import run_in_threadpool
from starlette.requests import ClientDisconnect

from . import blobs, db, store
from .ids import blob_path, is_blob_id, is_hex_id
from .store import Principal, UserStore
from .web import PREFIX, ApiError, principal, require_auth_key, services, user_store

router = APIRouter(prefix=PREFIX)

MAX_MISSING_IDS = 1000
MAX_REFERENCED_IDS = 15_000  # about 1 MiB of JSON, the nginx limit outside blob uploads
MAX_EXPIRE_SEQS = 10_000


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class MissingBody(Strict):
    ids: list[str] = Field(max_length=MAX_MISSING_IDS)


class GenerationBody(Strict):
    manifest_blob_id: str
    referenced_blob_ids: list[str] = Field(min_length=1, max_length=MAX_REFERENCED_IDS)
    base_seq: int = Field(ge=0)


class AuthKeyBody(Strict):
    auth_key: str = Field(max_length=1024)


class ExpireBody(Strict):
    auth_key: str = Field(max_length=1024)
    seqs: list[int] | None = Field(default=None, min_length=1, max_length=MAX_EXPIRE_SEQS)
    before_seq: int | None = Field(default=None, ge=1)
    include_latest: bool = False


def _library(library_id: str) -> str:
    if not is_hex_id(library_id):
        raise ApiError(400, "invalid_id")
    return library_id


def _blob(library_id: str, blob_id: str) -> tuple[str, str]:
    if not (is_hex_id(library_id) and is_blob_id(blob_id)):
        raise ApiError(400, "invalid_id")
    return library_id, blob_id


@router.get("/health")
def health(request: Request) -> JSONResponse:
    try:
        conn = db.connect(services(request).config)
        try:
            conn.execute("SELECT value FROM meta WHERE key = 'server_epoch'").fetchone()[0]
        finally:
            conn.close()
    except Exception:
        return JSONResponse({"ok": False}, status_code=503)
    return JSONResponse({"ok": True})


@router.get("/libraries")
def libraries(users: UserStore = Depends(user_store)) -> dict:
    return {"libraries": users.libraries(), "server_epoch": db.effective_epoch(users.conn, users.user_id)}


@router.post("/libraries/{library_id}/delete", status_code=204)
def delete_library(
    library_id: str,
    body: AuthKeyBody,
    request: Request,
    who: Principal = Depends(principal),
    users: UserStore = Depends(user_store),
) -> Response:
    require_auth_key(services(request), users, who, body.auth_key)
    _library(library_id)
    # Rows go now and the quota is refunded; files are removed by gc under the maintenance lock.
    if not users.delete_library(library_id):
        raise ApiError(404, "not_found")
    return Response(status_code=204)


@router.put("/libraries/{library_id}/blobs/{blob_id}")
async def put_blob(library_id: str, blob_id: str, request: Request, users: UserStore = Depends(user_store)) -> JSONResponse:
    """Stream, verify and rename the file, then insert the row and charge quota in one transaction.

    Every SQLite call runs in the thread pool so a lock wait never blocks the event loop.
    """
    library_id, blob_id = _blob(library_id, blob_id)
    svc = services(request)
    if svc.free_fraction(svc.config.data_dir) < blobs.MIN_FREE_FRACTION:
        raise ApiError(507, "server_storage_low")
    declared = request.headers.get("content-length")
    if declared is None:
        raise ApiError(411, "length_required")
    if not declared.isdigit():
        raise ApiError(400, "invalid_request")
    size = int(declared)
    if size > blobs.MAX_BLOB_BYTES:
        raise ApiError(413, "body_too_large")
    now = svc.now()
    target = blob_path(svc.config.blob_root, users.user_id, library_id, blob_id)
    has_row = await run_in_threadpool(users.touch_blob, library_id, blob_id, now)
    if has_row and target.exists():
        return JSONResponse({"created": False}, status_code=200)
    if not has_row and not await run_in_threadpool(users.quota_allows, size):
        raise ApiError(507, "quota_exceeded")
    # Hold the upload lock shared from before the file appears until its row commits, so
    # gc's file sweep (exclusive) never sees the new file without its row.
    lock_fd = await run_in_threadpool(blobs.acquire_upload_lock, svc.config.upload_lock_path)
    try:
        try:
            await blobs.write_blob(request.stream(), target, blob_id, size)
        except blobs.BlobRejected as rejected:
            raise ApiError(rejected.status, rejected.code) from None
        except ClientDisconnect:
            raise ApiError(400, "incomplete_body") from None
        try:
            created = await run_in_threadpool(users.commit_blob, library_id, blob_id, size, now)
        except store.QuotaExceeded:
            # Lost the atomic charge to a concurrent upload; remove the file unless a row now owns it.
            if await run_in_threadpool(users.blob_size, library_id, blob_id) is None:
                target.unlink(missing_ok=True)
            raise ApiError(507, "quota_exceeded") from None
    finally:
        os.close(lock_fd)
    return JSONResponse({"created": created}, status_code=201 if created else 200)


@router.head("/libraries/{library_id}/blobs/{blob_id}")
def head_blob(library_id: str, blob_id: str, request: Request, users: UserStore = Depends(user_store)) -> Response:
    library_id, blob_id = _blob(library_id, blob_id)
    size = users.blob_size(library_id, blob_id)
    if size is None or not blob_path(services(request).config.blob_root, users.user_id, library_id, blob_id).exists():
        raise ApiError(404, "not_found")
    return Response(status_code=200, headers={"Content-Length": str(size)}, media_type="application/octet-stream")


@router.get("/libraries/{library_id}/blobs/{blob_id}")
def get_blob(library_id: str, blob_id: str, request: Request, users: UserStore = Depends(user_store)) -> FileResponse:
    library_id, blob_id = _blob(library_id, blob_id)
    path = blob_path(services(request).config.blob_root, users.user_id, library_id, blob_id)
    if users.blob_size(library_id, blob_id) is None or not path.exists():
        raise ApiError(404, "not_found")
    return FileResponse(path, media_type="application/octet-stream")


@router.post("/libraries/{library_id}/blobs/missing")
def missing_blobs(library_id: str, body: MissingBody, request: Request, users: UserStore = Depends(user_store)) -> dict:
    """IDs with no row, plus IDs whose file has vanished (a re-upload repairs those)."""
    _library(library_id)
    if not all(is_blob_id(blob_id) for blob_id in body.ids):
        raise ApiError(400, "invalid_id")
    root = services(request).config.blob_root
    no_row = set(users.missing(library_id, body.ids, services(request).now()))
    return {
        "missing": [
            blob_id
            for blob_id in body.ids
            if blob_id in no_row or not blob_path(root, users.user_id, library_id, blob_id).exists()
        ]
    }


@router.post("/libraries/{library_id}/generations", status_code=201)
def post_generation(library_id: str, body: GenerationBody, request: Request, users: UserStore = Depends(user_store)) -> dict:
    _library(library_id)
    referenced = body.referenced_blob_ids
    if not is_blob_id(body.manifest_blob_id) or not all(is_blob_id(blob_id) for blob_id in referenced):
        raise ApiError(400, "invalid_id")
    if len(set(referenced)) != len(referenced):
        raise ApiError(400, "duplicate_blob_ids")
    if body.manifest_blob_id not in referenced:
        raise ApiError(400, "manifest_not_referenced")
    try:
        seq = users.add_generation(library_id, body.manifest_blob_id, referenced, body.base_seq, services(request).now())
    except store.StaleBase as stale:
        raise ApiError(409, "stale_base_seq", latest_seq=stale.latest_seq) from None
    except store.MissingBlobs as missing:
        raise ApiError(400, "missing_blobs", missing=missing.missing) from None
    return {"seq": seq, "server_epoch": db.effective_epoch(users.conn, users.user_id)}


@router.post("/libraries/{library_id}/generations/expire")
def expire_generations(
    library_id: str,
    body: ExpireBody,
    request: Request,
    who: Principal = Depends(principal),
    users: UserStore = Depends(user_store),
) -> dict:
    """Delete chosen generations (auth key required). Refuses the latest unless include_latest."""
    _library(library_id)
    if (body.seqs is None) == (body.before_seq is None):
        raise ApiError(400, "invalid_request")
    if body.seqs is not None and (min(body.seqs) < 1 or len(set(body.seqs)) != len(body.seqs)):
        raise ApiError(400, "invalid_request")
    require_auth_key(services(request), users, who, body.auth_key)
    try:
        expired = users.expire_generations(
            library_id, seqs=body.seqs, before_seq=body.before_seq, include_latest=body.include_latest
        )
    except store.UnknownLibrary:
        raise ApiError(404, "not_found") from None
    except store.LatestGeneration as latest:
        raise ApiError(409, "latest_generation", latest_seq=latest.latest_seq) from None
    return {"expired": expired}


@router.get("/libraries/{library_id}/generations")
def list_generations(
    library_id: str,
    limit: int = Query(default=50, ge=1, le=500),
    before_seq: int | None = Query(default=None, ge=1),
    users: UserStore = Depends(user_store),
) -> dict:
    _library(library_id)
    listing = users.generations(library_id, limit=limit, before_seq=before_seq)
    if listing is None:
        raise ApiError(404, "not_found")
    return {**listing, "server_epoch": db.effective_epoch(users.conn, users.user_id)}
