"""Local management ASGI app. Never mount this on the business app."""

import asyncio
import ipaddress
import re
import secrets
import sqlite3
import time
from contextlib import asynccontextmanager, suppress
from pathlib import Path

from bb_auth_contract import ContractError, ErrorResponse, structural_error
from bb_auth_contract.admin import (
    COOKIE,
    PREFIX,
    SESSION_SECONDS,
    AdminLogin,
    AdminSession,
    HomeMetrics,
    PasswordChange,
)
from bb_auth_contract.call_ice import IceProbeResult, IceSettingsView, SaveIceSettings
from fastapi import FastAPI, Request, Response
from fastapi.exceptions import RequestValidationError
from starlette.concurrency import run_in_threadpool
from starlette.datastructures import Headers
from starlette.requests import Request as StarletteRequest
from starlette.responses import JSONResponse

from bb_server import admin_chat_audit, call_ice_probe, call_ice_store
from bb_server.admin_metrics import SAMPLE_INTERVAL_SECONDS, HomeMetricsSampler
from bb_server.admin_profiles import (
    GROUPS,
    USERS,
    AdminProfiles,
    register_profile_routes,
)
from bb_server.admin_storage import AdminStore, unauthenticated
from bb_server.federation import Federation, register_federation_admin
from bb_server.public_routes import register_public_routes
from bb_server.public_store import PublicStore
from bb_server.storage_errors import storage_failure
from bb_server.update_routes import register_update_routes

PROFILE_EDIT_PATH = re.compile(rf"(?:{USERS}|{GROUPS})/[1-9][0-9]{{7}}")


def error_response(error):
    headers = {"Retry-After": "60"} if error.status == 429 else {}
    if error.status == 503:
        headers["Retry-After"] = "1"
    return JSONResponse(error.body, status_code=error.status, headers=headers)


LAN_NETWORKS = (
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("169.254.0.0/16"),
    ipaddress.ip_network("fc00::/7"),
    ipaddress.ip_network("fe80::/10"),
)


def is_lan_address(value):
    """True for loopback plus the private ranges a home or office LAN uses."""
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return False
    return address.is_loopback or any(address in network for network in LAN_NETWORKS)


def parse_lan_hosts(raw, port):
    """Parse BB_ADMIN_LAN_HOSTS ("192.168.0.104:9001,10.0.0.5:9001").

    Empty means the historical loopback-only boundary. Every entry has to be a
    literal loopback or private address on the admin port, so a typo can never
    hand the management surface to a public address.
    """
    hosts = []
    for entry in (part.strip() for part in (raw or "").split(",")):
        if not entry:
            continue
        host, _, host_port = entry.rpartition(":")
        if not host or not host_port.isdigit() or not is_lan_address(host):
            raise ValueError(
                f"BB_ADMIN_LAN_HOSTS entry must be a private host:port, got {entry!r}"
            )
        if int(host_port) != port:
            raise ValueError(
                f"BB_ADMIN_LAN_HOSTS port must match BB_ADMIN_PORT ({port}): {entry!r}"
            )
        hosts.append(f"{ipaddress.ip_address(host).compressed}:{port}")
    return tuple(dict.fromkeys(hosts))


class LocalManagementBoundary:
    def __init__(self, app, store, port, lan_hosts=()):
        self.app, self.store = app, store
        self.port = port
        self.loopback_host = f"127.0.0.1:{port}"
        self.lan_enabled = bool(lan_hosts)
        allowed = {self.loopback_host}
        if self.lan_enabled:
            allowed.update({f"localhost:{port}", *lan_hosts})
        self.hosts = frozenset(allowed)

    def _rejection(self):
        if self.lan_enabled:
            return ContractError(
                403,
                "local_management_only",
                "管理入口仅允许本机与已启用的局域网地址直连",
            )
        return ContractError(403, "local_management_only", "管理入口仅允许本机直连")

    def _peer_is_client(self, peer):
        if not peer:
            return False
        try:
            address = ipaddress.ip_address(peer[0])
        except ValueError:
            return False
        if address.is_loopback:
            return True
        return self.lan_enabled and is_lan_address(address)

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket"):
            return await self.app(scope, receive, send)
        if scope["type"] == "websocket":
            return await send({"type": "websocket.close", "code": 1008})

        async def secure_send(message):
            if message["type"] == "http.response.start":
                message["headers"] = list(message.get("headers", [])) + [
                    (b"cache-control", b"no-store"),
                    (b"pragma", b"no-cache"),
                    (b"x-content-type-options", b"nosniff"),
                    (b"x-frame-options", b"DENY"),
                    (b"referrer-policy", b"no-referrer"),
                    (
                        b"content-security-policy",
                        b"default-src 'self'; frame-ancestors 'none'; base-uri 'none'",
                    ),
                ]
            await send(message)

        try:
            headers = Headers(scope=scope)
            peer = scope.get("client")
            forwarded = any(
                name.lower() == b"forwarded"
                or name.lower().startswith((b"x-forwarded-", b"cf-"))
                for name, _ in scope.get("headers", [])
            )
            host = headers.getlist("host")
            if (
                forwarded
                or not self._peer_is_client(peer)
                or len(host) != 1
                or host[0] not in self.hosts
            ):
                raise self._rejection()
            # Same-origin is decided against the host the browser actually used,
            # so a LAN address works without widening what counts as local.
            origin = f"http://{host[0]}"
            if headers.get("origin") not in (None, origin) or headers.get(
                "sec-fetch-site"
            ) not in (None, "same-origin", "none"):
                raise ContractError(403, "origin_rejected", "不允许跨源管理请求")
            unsafe = scope["method"] not in ("GET", "HEAD", "OPTIONS")
            is_api = scope["path"].startswith(PREFIX)
            is_login = scope["path"] == PREFIX + "/login"
            if is_api and not is_login:
                request = StarletteRequest(scope)
                token = request.cookies.get(COOKIE, "")
                if not token:
                    raise unauthenticated()
                session = await run_in_threadpool(self.store.session, token)
                scope.setdefault("state", {}).update(
                    admin_token=token, admin_session=session
                )
                if unsafe and not secrets.compare_digest(
                    session.csrf_token.encode(),
                    headers.get("x-csrf-token", "").encode(),
                ):
                    raise ContractError(403, "csrf_rejected", "管理请求校验失败")
                if session.must_change_password and scope["path"] not in (
                    PREFIX + "/session",
                    PREFIX + "/password",
                    PREFIX + "/logout",
                ):
                    raise ContractError(
                        403, "password_change_required", "请先修改管理员初始密码"
                    )
            if unsafe and (
                headers.get("origin") != origin or headers.get("x-bb-admin") != "1"
            ):
                raise ContractError(403, "csrf_rejected", "管理请求校验失败")
            if (
                unsafe
                and headers.get("content-type", "").split(";")[0] != "application/json"
            ):
                raise ContractError(415, "json_required", "管理请求必须为 JSON")
            # Bound actual streamed bytes as well as Content-Length, before JSON parsing.
            if unsafe:
                body_limit = 16 * 1024
                if scope["method"] == "PATCH" and PROFILE_EDIT_PATH.fullmatch(
                    scope["path"]
                ):
                    # A 5 MiB image expands to about 6.67 MiB in base64.
                    body_limit = 7 * 1024 * 1024
                body = bytearray()
                while True:
                    message = await receive()
                    if message["type"] == "http.disconnect":
                        return
                    body.extend(message.get("body", b""))
                    if len(body) > body_limit:
                        raise ContractError(413, "payload_too_large", "管理请求体过大")
                    if not message.get("more_body", False):
                        break
                original_receive = receive
                delivered = False

                async def bounded_receive():
                    nonlocal delivered
                    if not delivered:
                        delivered = True
                        return {
                            "type": "http.request",
                            "body": bytes(body),
                            "more_body": False,
                        }
                    return await original_receive()

                receive = bounded_receive
        except ContractError as error:
            return await error_response(error)(scope, receive, secure_send)
        except (sqlite3.Error, OSError) as error:
            code = storage_failure(
                error, method=scope["method"], route="admin_boundary"
            )
            return await error_response(ContractError(503, code, "管理存储暂不可用"))(
                scope, receive, secure_send
            )
        await self.app(scope, receive, secure_send)


def create_admin_app(
    database_path: str | Path,
    *,
    port: int,
    clock=time.time,
    public_runtime=None,
    update_runtime=None,
    ui_directory=None,
    business_database=None,
    business_port=None,
    federation_https=None,
    business_profiles: AdminProfiles | None = None,
    business_database_path: Path | None = None,
    lan_hosts=(),
):
    if not 1 <= port <= 65535:
        raise ValueError("BB_ADMIN_PORT must be between 1 and 65535")
    store = AdminStore(Path(database_path), clock)
    public_store = (
        public_runtime.store
        if public_runtime
        else PublicStore(Path(database_path), clock)
    )
    if public_store.path.resolve() != Path(database_path).resolve():
        raise ValueError("Management runtime database mismatch")

    async def refresh_home_metrics(app, sampler):
        while True:
            await asyncio.sleep(SAMPLE_INTERVAL_SECONDS)
            app.state.home_metrics = await run_in_threadpool(sampler.sample)

    @asynccontextmanager
    async def lifespan(app):
        await run_in_threadpool(store.migrate)
        await run_in_threadpool(public_store.migrate)
        sampler = HomeMetricsSampler(business_database_path or business_database)
        app.state.home_metrics = await run_in_threadpool(sampler.sample)
        if public_runtime:
            await run_in_threadpool(public_runtime.start)
        metrics_task = asyncio.create_task(refresh_home_metrics(app, sampler))
        try:
            if update_runtime:
                await run_in_threadpool(update_runtime.start)
            try:
                yield
            finally:
                if update_runtime:
                    await run_in_threadpool(update_runtime.close)
        finally:
            metrics_task.cancel()
            with suppress(asyncio.CancelledError):
                await metrics_task
            if public_runtime:
                await run_in_threadpool(public_runtime.close)

    app = FastAPI(
        title="BB Local Management",
        version="1.3.0",
        lifespan=lifespan,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        responses={
            code: {"model": ErrorResponse}
            for code in (401, 403, 409, 413, 415, 422, 429, 501, 503)
        },
    )
    app.add_middleware(
        LocalManagementBoundary, store=store, port=port, lan_hosts=tuple(lan_hosts)
    )

    @app.exception_handler(ContractError)
    async def contract_error(request, error):
        return error_response(error)

    @app.exception_handler(RequestValidationError)
    async def validation_error(request, error):
        return error_response(structural_error(error.errors()))

    @app.exception_handler(sqlite3.Error)
    @app.exception_handler(OSError)
    async def storage_error(request, error):
        code = storage_failure(
            error,
            method=request.method,
            route=getattr(request.scope.get("route"), "path", "unmatched"),
        )
        return error_response(ContractError(503, code, "管理存储暂不可用"))

    @app.post(PREFIX + "/login", response_model=AdminSession)
    def login(body: AdminLogin, response: Response):
        token, session = store.login(body.username, body.password.get_secret_value())
        response.set_cookie(
            COOKIE,
            token,
            max_age=SESSION_SECONDS,
            httponly=True,
            samesite="strict",
            path="/admin",
        )
        return session

    @app.get(PREFIX + "/session", response_model=AdminSession)
    def session(request: Request):
        return request.state.admin_session

    @app.get(
        PREFIX + "/home-metrics",
        response_model=HomeMetrics,
        openapi_extra={"x-implementation-stage": "DEA-537"},
        description=(
            "Network rates aggregate the interfaces visible to the local server, "
            "including loopback and virtual interfaces. Storage is for the entire "
            "filesystem containing the configured business database. Metrics without "
            "an available sample carry null values."
        ),
    )
    async def home_metrics():
        return app.state.home_metrics

    @app.get(PREFIX + "/call-ice", response_model=IceSettingsView)
    def call_ice_settings():
        return call_ice_store.load(store.path).view()

    @app.put(PREFIX + "/call-ice", response_model=IceSettingsView)
    def save_call_ice_settings(body: SaveIceSettings, request: Request):
        def authorize(db):
            store.authorize_write(
                db, request.state.admin_token, request.headers.get("x-csrf-token", "")
            )

        return call_ice_store.save(store.path, body, authorize=authorize)

    @app.post(PREFIX + "/call-ice/probe", response_model=IceProbeResult)
    def probe_call_ice(request: Request):
        if request.query_params:
            raise ContractError(422, "invalid_ice_settings", "自检使用已保存的配置")
        return call_ice_probe.probe(call_ice_store.load(store.path), clock)

    @app.post(PREFIX + "/password", status_code=204)
    def password(body: PasswordChange, request: Request, response: Response):
        store.change_password(
            request.state.admin_token,
            request.headers.get("x-csrf-token", ""),
            body.old_password.get_secret_value(),
            body.new_password.get_secret_value(),
        )
        response.delete_cookie(COOKIE, path="/admin", httponly=True, samesite="strict")

    @app.post(PREFIX + "/logout", status_code=204)
    def logout(request: Request, response: Response):
        store.logout(request.state.admin_token, request.headers.get("x-csrf-token", ""))
        response.delete_cookie(COOKIE, path="/admin", httponly=True, samesite="strict")

    business_access = update_runtime.live_business if update_runtime else None
    register_federation_admin(
        app,
        Federation(business_database, clock, federation_https)
        if business_database is not None
        else None,
        business_port,
        business_access=business_access,
    )
    register_update_routes(app, store, update_runtime)
    register_profile_routes(
        app,
        store,
        business_profiles,
        business_access=business_access,
    )
    admin_chat_audit.install(
        app, business_database_path or business_database, business_access
    )
    register_public_routes(
        app,
        store,
        public_store,
        public_runtime,
        ui_directory or Path(__file__).resolve().parents[3] / "admin-ui/dist",
    )

    original_openapi = app.openapi

    def management_schema():
        schema = original_openapi()
        if schema.get("x-bb-admin-contract"):
            return schema
        schema["x-bb-admin-contract"] = app.version
        schema["components"]["securitySchemes"] = {
            "AdminCookie": {"type": "apiKey", "in": "cookie", "name": COOKIE}
        }
        for path, methods in schema["paths"].items():
            for method, operation in methods.items():
                operation["security"] = (
                    [] if path == PREFIX + "/login" else [{"AdminCookie": []}]
                )
                operation.setdefault("x-implementation-stage", "A")
                if method in ("post", "put", "patch", "delete"):
                    operation["parameters"] = operation.get("parameters", []) + [
                        {
                            "name": "Origin",
                            "in": "header",
                            "required": True,
                            "schema": {"type": "string"},
                        },
                        {
                            "name": "X-BB-Admin",
                            "in": "header",
                            "required": True,
                            "schema": {"type": "string", "const": "1"},
                        },
                    ]
                    if path != PREFIX + "/login":
                        operation["parameters"].append(
                            {
                                "name": "X-CSRF-Token",
                                "in": "header",
                                "required": True,
                                "schema": {"type": "string"},
                            }
                        )
        return schema

    app.openapi = management_schema
    return app
