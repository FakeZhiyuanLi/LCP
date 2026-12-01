"""ASGI app factory. `uvicorn --factory lcp_sync.app:create_app` reads LCP_SYNC_CONFIG."""

import ipaddress
import json
import logging
import sqlite3
import time
from collections.abc import Callable
from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from . import agent_mcp, agent_routes, auth_routes, data_routes, db
from .agent_limits import AgentRateLimiter
from .blobs import disk_free_fraction
from .config import Config, load_config
from .security import Hasher
from .throttle import Throttle
from .web import ApiError, Services

access_log = logging.getLogger("lcp_sync.access")
error_log = logging.getLogger("lcp_sync.error")


def create_app(
    config: Config | None = None,
    *,
    clock: Callable[[], float] = time.time,
    free_fraction: Callable[[Path], float] = disk_free_fraction,
) -> FastAPI:
    config = config or load_config()
    secret = db.read_secret(config)
    conn = db.connect(config)
    try:
        db.migrate(conn)  # an existing database gains the agent tables without a separate step
    finally:
        conn.close()
    app = FastAPI(title="LCP Sync", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.services = Services(
        config=config,
        clock=clock,
        free_fraction=free_fraction,
        hasher=Hasher(config.argon2),
        throttle=Throttle(secret),
        secret=secret,
    )
    app.state.agent_limiter = AgentRateLimiter()
    app.include_router(auth_routes.router)
    app.include_router(data_routes.router)
    app.include_router(agent_routes.router)
    app.include_router(agent_mcp.router)
    app.add_exception_handler(ApiError, _api_error)
    app.add_exception_handler(RequestValidationError, _invalid_request)
    app.add_exception_handler(StarletteHTTPException, _http_error)
    app.add_exception_handler(sqlite3.OperationalError, _database_busy)
    app.add_middleware(ForwardedFromSocket)
    app.add_middleware(AccessLog)
    return app


async def _api_error(request: Request, error: ApiError) -> JSONResponse:
    return JSONResponse({"error": error.code, **error.extra}, status_code=error.status, headers=error.headers)


async def _invalid_request(request: Request, error: RequestValidationError) -> JSONResponse:
    # The default handler echoes the submitted values, which may include keys.
    return JSONResponse({"error": "invalid_request"}, status_code=400)


async def _database_busy(request: Request, error: sqlite3.OperationalError) -> JSONResponse:
    # A lock wait past busy_timeout (for example during gc or a backup): ask the client to retry.
    error_log.warning("database busy route=%s", _route(request.scope))
    return JSONResponse({"error": "busy"}, status_code=503, headers={"Retry-After": "1"})


async def _http_error(request: Request, error: StarletteHTTPException) -> JSONResponse:
    code = {404: "not_found", 405: "method_not_allowed"}.get(error.status_code, "http_error")
    return JSONResponse({"error": code}, status_code=error.status_code)


class ForwardedFromSocket:
    """Take the client address from X-Forwarded-For only for Unix-socket connections.

    In production only nginx can reach the socket (mode 0660, nginx's group), and
    nginx overwrites X-Forwarded-For with $remote_addr. A Unix-socket peer has no
    address (client is None). TCP connections, used only by tests, keep their own
    address and the header is ignored, so a local process cannot spoof a client.
    """

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "http" and scope.get("client") is None:
            values = [value for name, value in scope.get("headers", []) if name == b"x-forwarded-for"]
            if len(values) == 1:
                candidate = values[0].decode("latin-1").split(",")[-1].strip()
                try:
                    scope["client"] = (str(ipaddress.ip_address(candidate)), 0)
                except ValueError:
                    pass
        await self.app(scope, receive, send)


class AccessLog:
    """Log one line per request: method, route template, status, sizes and user ID.

    Paths, headers and bodies are never logged. An unhandled exception is
    logged by type name only and answered with a generic 500.
    """

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        started = time.perf_counter()
        seen = {"status": 0, "in": 0, "out": 0, "started": False}

        async def counting_receive() -> Message:
            message = await receive()
            if message["type"] == "http.request":
                seen["in"] += len(message.get("body", b""))
            return message

        async def tracking_send(message: Message) -> None:
            if message["type"] == "http.response.start":
                seen["status"] = message["status"]
                seen["started"] = True
            elif message["type"] == "http.response.body":
                seen["out"] += len(message.get("body", b""))
            await send(message)

        try:
            await self.app(scope, counting_receive, tracking_send)
        except Exception as error:  # noqa: BLE001 - logged without detail by design
            error_log.error("unhandled %s route=%s", type(error).__name__, _route(scope))
            if not seen["started"]:
                body = json.dumps({"error": "internal_error"}).encode()
                await tracking_send(
                    {"type": "http.response.start", "status": 500, "headers": [(b"content-type", b"application/json"), (b"content-length", str(len(body)).encode())]}
                )
                await tracking_send({"type": "http.response.body", "body": body})
        finally:
            user = scope.get("state", {}).get("user_id", "-")
            access_log.info(
                "method=%s route=%s status=%s user=%s in=%d out=%d ms=%d",
                scope["method"],
                _route(scope),
                seen["status"],
                user,
                seen["in"],
                seen["out"],
                (time.perf_counter() - started) * 1000,
            )


def _route(scope: Scope) -> str:
    route = scope.get("route")
    return getattr(route, "path", "-") if route is not None else "-"
