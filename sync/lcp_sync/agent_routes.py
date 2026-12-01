"""Student-side agent routes under /api/agent/v1/grants: device tokens (lcps_) only.

Creating a grant, rotating its token and rebinding its publisher device require
the current auth key (the per-user sensitive-action backoff applies). Revoking
needs only the device token. Only the grant's publisher device uploads payloads
and publishes generations.
"""

import sqlite3

from fastapi import APIRouter, Depends, Query, Request, Response
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool
from starlette.requests import ClientDisconnect

from . import agent_grants, agent_shares, blobs, db
from .agent_dto import CAPABILITIES, MAX_SHARE_PAYLOAD_BYTES, AuthKeyBody, GenerationBody, GrantBody, InvalidPayload
from .ids import is_blob_id, is_hex_id
from .store import Principal, UserStore
from .web import ApiError, database, principal, require_auth_key, services

AGENT_PREFIX = "/api/agent/v1"

router = APIRouter(prefix=AGENT_PREFIX)


def _grant(grant_id: str) -> str:
    if not is_hex_id(grant_id):
        raise ApiError(400, "invalid_id")
    return grant_id


def _confirm(request: Request, conn: sqlite3.Connection, who: Principal, auth_key: str) -> None:
    require_auth_key(services(request), UserStore(conn, who.user_id), who, auth_key)


def _rejected(rejected: agent_shares.ShareRejected) -> ApiError:
    headers = {"Retry-After": "1"} if rejected.status == 503 else None
    return ApiError(rejected.status, rejected.code, headers=headers, **rejected.extra)


@router.post("/grants", status_code=201)
def create_grant(
    body: GrantBody, request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)
) -> dict:
    if len(set(body.class_ids)) != len(body.class_ids):
        raise ApiError(400, "duplicate_ids")
    if len(set(body.capabilities)) != len(body.capabilities) or not set(body.capabilities) <= set(CAPABILITIES):
        raise ApiError(400, "unsupported_capability")
    _confirm(request, conn, who, body.auth_key)
    try:
        return agent_grants.create(
            conn, who.user_id, who.device_id, body.name, body.class_ids, body.capabilities, body.start_date, services(request).now()
        )
    except agent_grants.TooManyGrants:
        raise ApiError(409, "too_many_grants") from None


@router.get("/grants")
def list_grants(request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)) -> dict:
    return {"grants": agent_grants.list_grants(conn, who.user_id, services(request).now())}


@router.post("/grants/{grant_id}/rotate")
def rotate_grant(
    grant_id: str, body: AuthKeyBody, request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)
) -> dict:
    _grant(grant_id)
    _confirm(request, conn, who, body.auth_key)
    try:
        rotated = agent_grants.rotate(conn, who.user_id, grant_id, services(request).now())
    except agent_grants.GrantRevoked:
        raise ApiError(409, "grant_revoked") from None
    if rotated is None:
        raise ApiError(404, "not_found")
    return rotated


@router.post("/grants/{grant_id}/publisher")
def rebind_publisher(
    grant_id: str, body: AuthKeyBody, request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)
) -> dict:
    """Make the calling device the grant's only publisher (for example after replacing a Mac)."""
    _grant(grant_id)
    _confirm(request, conn, who, body.auth_key)
    try:
        found = agent_grants.rebind_publisher(conn, who.user_id, grant_id, who.device_id)
    except agent_grants.GrantRevoked:
        raise ApiError(409, "grant_revoked") from None
    if found is None:
        raise ApiError(404, "not_found")
    return {"grant_id": grant_id, "publisher_device_id": who.device_id}


@router.post("/grants/{grant_id}/revoke", status_code=204)
def revoke_grant(
    grant_id: str, request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)
) -> Response:
    if not agent_grants.revoke(conn, who.user_id, _grant(grant_id), services(request).now()):
        raise ApiError(404, "not_found")
    return Response(status_code=204)


@router.get("/grants/{grant_id}/usage")
def grant_usage(
    grant_id: str,
    limit: int = Query(default=50, ge=1, le=200),
    who: Principal = Depends(principal),
    conn: sqlite3.Connection = Depends(database),
) -> dict:
    found = agent_grants.usage(conn, who.user_id, _grant(grant_id), limit)
    if found is None:
        raise ApiError(404, "not_found")
    return found


@router.put("/grants/{grant_id}/payloads/{sha256}")
async def put_payload(
    grant_id: str, sha256: str, request: Request, who: Principal = Depends(principal), conn: sqlite3.Connection = Depends(database)
) -> JSONResponse:
    """Verify the digest, parse the cues (one payload at a time), commit them, delete the upload.

    If the student already has this digest's cues, the grant is linked to them and the
    body is not read. Nothing is charged here; publish_generation charges once per digest.
    """
    if not (is_hex_id(grant_id) and is_blob_id(sha256)):
        raise ApiError(400, "invalid_id")
    svc = services(request)
    user_id, device_id, now = who.user_id, who.device_id, svc.now()
    try:
        if await run_in_threadpool(agent_shares.link_existing, conn, user_id, grant_id, device_id, sha256, now):
            return JSONResponse({"created": False}, status_code=200)
    except agent_shares.GrantUnavailable:
        raise ApiError(404, "not_found") from None
    except agent_shares.ShareRejected as rejected:
        raise _rejected(rejected) from None
    if svc.free_fraction(svc.config.data_dir) < blobs.MIN_FREE_FRACTION:
        raise ApiError(507, "server_storage_low")
    declared = request.headers.get("content-length")
    if declared is None:
        raise ApiError(411, "length_required")
    if not declared.isdigit():
        raise ApiError(400, "invalid_request")
    size = int(declared)
    if size > MAX_SHARE_PAYLOAD_BYTES:
        raise ApiError(413, "body_too_large")
    if not await run_in_threadpool(agent_shares.quota_allows, conn, user_id, size):
        raise ApiError(507, "quota_exceeded")
    root = svc.config.share_root
    target = agent_shares.incoming_path(root, user_id, sha256)
    await run_in_threadpool(agent_shares.ensure_private_dirs, root, target.parent)
    try:
        try:
            await blobs.write_blob(request.stream(), target, sha256, size)
        except blobs.BlobRejected as rejected:
            raise ApiError(rejected.status, rejected.code) from None
        except ClientDisconnect:
            raise ApiError(400, "incomplete_body") from None
        parsed = await run_in_threadpool(agent_shares.parse_one, target)
        created = await run_in_threadpool(
            agent_shares.commit_payload, conn, user_id, grant_id, device_id, sha256, size, parsed, svc.config.agent_index_quota_bytes, now
        )
    except InvalidPayload:
        raise ApiError(400, "invalid_payload") from None
    except agent_shares.GrantUnavailable:
        raise ApiError(404, "not_found") from None
    except agent_shares.ShareRejected as rejected:
        raise _rejected(rejected) from None
    finally:
        target.unlink(missing_ok=True)  # the payload file itself is never kept
    return JSONResponse({"created": created}, status_code=201 if created else 200)


@router.post("/grants/{grant_id}/generations", status_code=201)
def post_generation(
    grant_id: str,
    body: GenerationBody,
    request: Request,
    who: Principal = Depends(principal),
    conn: sqlite3.Connection = Depends(database),
) -> dict:
    svc = services(request)
    try:
        published = agent_shares.publish_generation(conn, who.user_id, _grant(grant_id), who.device_id, body, svc.now())
    except agent_shares.GrantUnavailable:
        raise ApiError(404, "not_found") from None
    except agent_shares.ShareRejected as rejected:
        raise _rejected(rejected) from None
    if published.removed_payloads:
        db.checkpoint(conn)  # withdrawn cue text leaves the WAL too
    return {"seq": published.seq, "charged_bytes": published.charged_bytes}
