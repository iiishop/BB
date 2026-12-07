import asyncio
import hashlib
import math
import secrets
import sqlite3
import time
from contextlib import asynccontextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated

from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from bb_auth_contract import (
    AccountResponse,
    ContractError,
    ErrorResponse,
    LoginRequest,
    LoginResponse,
    RegisterRequest,
    structural_error,
    validate_rules,
)
from bb_auth_contract.chat_app import PREFIX as CHAT_APP_PREFIX
from bb_auth_contract.chat_app import AppUserProfile, UserId
from bb_auth_contract.cover import (
    DEFAULT_HEADER,
    MAX_COVER_BYTES,
    MIME_TYPES,
    READ_PATH,
    UPLOAD_PATH,
    CoverResponse,
)
from bb_auth_contract.deletion import (
    SELF_DELETE_PATH,
    ConfirmAccountDeletion,
    require_confirmation,
)
from bb_auth_contract.media import MediaVariant
from bb_auth_contract.profile import (
    MAX_AVATAR_BYTES,
    AvatarResponse,
    HeartbeatResponse,
    ProfilePatch,
    ProfileResponse,
    invalid,
    profile_changes,
)
from fastapi import Depends, FastAPI, File, Header, Request, Response, UploadFile
from fastapi import Path as ApiPath
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from starlette.concurrency import run_in_threadpool

from bb_server import (
    chat_alerts,
    chat_app,
    chat_media_gc,
    chat_mentions,
    chat_replies,
    federation_chat,
    federation_directory,
    federation_recall,
    federation_recovery,
    groups,
    space,
    space_federation,
    space_media,
    voice_calls,
)
from bb_server.account_deletion import delete_account
from bb_server.avatars import (
    default_version,
    etag_matches,
    normalize_image,
    read_avatar,
    replace_avatar,
)
from bb_server.chat_app_directory import AppDirectory
from bb_server.chat_app_notices import AppNotices
from bb_server.chat_notification_preferences import NotificationPreferences
from bb_server.covers import Display, read_cover, replace_cover
from bb_server.federation import Federation, register_federation_public
from bb_server.public_challenge import directory_for, install_challenge_route
from bb_server.schema_readiness import install_schema_readiness
from bb_server.storage import (
    cleanup_sessions,
    delete_session,
    find_session,
    find_user,
    get_profile,
    heartbeat,
    insert_session,
    insert_user,
    migrate,
    update_profile,
)
from bb_server.storage_errors import storage_failure
from bb_server.upload_limit import UploadLimit


def create_app(
    database_path: str | Path,
    avatar_directory: str | Path | None = None,
    *,
    media_directory: str | Path | None = None,
    clock=time.time,
    maintenance_interval: float = 5.0,
    federation_https=None,
    admin_database=None,
) -> FastAPI:
    path = Path(database_path)
    federation = Federation(path, clock, federation_https)
    avatars = (
        Path(avatar_directory)
        if avatar_directory is not None
        else path.parent / (path.name + ".avatars")
    )
    if not math.isfinite(maintenance_interval) or maintenance_interval <= 0:
        raise ValueError("Maintenance interval must be positive and finite")
    hasher = PasswordHasher()
    media_root = (
        Path(media_directory)
        if media_directory
        else path.parent / (path.name + ".media")
    )
    # Run the same expensive verification for a nonexistent account.
    dummy_hash = hasher.hash(secrets.token_hex(32))

    @asynccontextmanager
    async def lifespan(app):
        app.state.schema_migrating = True
        try:
            migrate(path)
        finally:
            app.state.schema_migrating = False
        await run_in_threadpool(federation.store.initialize)
        # Retry physical cleanup without undoing committed logical deletion.
        try:
            chat_media_gc.collect(path, media_root)
        except (sqlite3.Error, OSError) as error:
            storage_failure(error, route="chat_media_gc")
        try:
            space_media.collect(path, media_root / "space", scan=True)
        except (sqlite3.Error, OSError) as error:
            storage_failure(error)
        cleanup_sessions(path, clock())
        await run_in_threadpool(calls.maintain, restart=True)
        stop = asyncio.Event()
        federation_admitted = getattr(app.state, "federation_admitted", lambda: True)

        async def maintain():
            while not stop.is_set():
                try:
                    await asyncio.wait_for(stop.wait(), timeout=maintenance_interval)
                except TimeoutError:
                    try:
                        await run_in_threadpool(cleanup_sessions, path, clock())
                        await run_in_threadpool(
                            space_media.collect, path, media_root / "space"
                        )
                    except (sqlite3.Error, OSError) as error:
                        storage_failure(error)
                    try:
                        await run_in_threadpool(chat_media_gc.collect, path, media_root)
                    except (sqlite3.Error, OSError) as error:
                        storage_failure(error, route="chat_media_gc")

        async def announce_bindings():
            while not stop.is_set():
                try:
                    await asyncio.wait_for(stop.wait(), timeout=maintenance_interval)
                except TimeoutError:
                    if not federation_admitted():
                        continue
                    try:
                        await run_in_threadpool(federation.send_pending_revocation)
                        await run_in_threadpool(federation.send_pending_notice)
                    except (sqlite3.Error, OSError) as error:
                        storage_failure(error, route="federation_rebind")

        async def recover_federation(steps, route):
            while not stop.is_set():
                try:
                    await asyncio.wait_for(stop.wait(), timeout=maintenance_interval)
                except TimeoutError:
                    if not federation_admitted():
                        continue
                    for step in steps:
                        try:
                            await run_in_threadpool(step)
                        except (sqlite3.Error, OSError) as error:
                            storage_failure(error, route=route)

        workers = [
            asyncio.create_task(maintain()),
            asyncio.create_task(announce_bindings()),
            asyncio.create_task(
                recover_federation(
                    (
                        recovery.deliver_next,
                        recovery.sync_next,
                        app_notices.sync_next,
                        lambda: federation_recall.deliver_pending(cross_chat),
                        lambda: federation_recall.sync_direct_next(cross_chat),
                    ),
                    "federation_recovery",
                )
            ),
            asyncio.create_task(
                recover_federation(
                    (
                        cross_chat.lifecycle.sync_next,
                        lambda: directory.sync_profiles(federated_space.peers()),
                    ),
                    "federation_lifecycle",
                )
            ),
            asyncio.create_task(
                federated_space.maintain(
                    stop,
                    maintenance_interval,
                    federation_admitted,
                    run_in_threadpool,
                )
            ),
            asyncio.create_task(recover_federation((calls.maintain,), "voice_calls")),
        ]
        try:
            yield
        finally:
            stop.set()
            federated_space.notify_change()
            await asyncio.gather(*workers)

    app = FastAPI(title="BB Auth, Profile & Chat", version="3.0.0", lifespan=lifespan)
    install_challenge_route(app, directory_for(path), clock)
    register_federation_public(app, federation)
    app.add_middleware(UploadLimit)

    @app.exception_handler(ContractError)
    async def contract_error(request: Request, error: ContractError):
        return JSONResponse(status_code=error.status, content=error.body)

    @app.exception_handler(RequestValidationError)
    async def validation_error(request: Request, error: RequestValidationError):
        safe = structural_error(error.errors())
        return JSONResponse(status_code=safe.status, content=safe.body)

    @app.exception_handler(sqlite3.Error)
    @app.exception_handler(OSError)
    async def storage_error(request: Request, error: Exception):
        code = storage_failure(
            error,
            method=request.method,
            route=getattr(request.scope.get("route"), "path", "unmatched"),
        )
        safe = ContractError(503, code, "存储暂不可用，请稍后再试")
        return JSONResponse(
            status_code=safe.status,
            content=safe.body,
            headers={"Retry-After": "1"} if code == "storage_busy" else None,
        )

    responses = {422: {"model": ErrorResponse}, 503: {"model": ErrorResponse}}

    @app.post(
        "/auth/register",
        status_code=201,
        response_model=AccountResponse,
        responses=responses,
    )
    def register(payload: RegisterRequest):
        validate_rules(payload)
        account = insert_user(path, payload.username, hasher.hash(payload.password))
        return AccountResponse(account=account, username=payload.username)

    @app.post(
        "/auth/login",
        response_model=LoginResponse,
        responses={**responses, 401: {"model": ErrorResponse}},
    )
    def login(payload: LoginRequest):
        validate_rules(payload)
        user = find_user(path, payload.account)
        try:
            hasher.verify(user["password"] if user else dummy_hash, payload.password)
        except VerifyMismatchError:
            raise ContractError(401, "invalid_credentials", "账号或密码错误") from None
        if user is None:
            raise ContractError(401, "invalid_credentials", "账号或密码错误")
        token = secrets.token_hex(32)
        if not insert_session(
            path,
            payload.account,
            hashlib.sha256(token.encode("ascii")).hexdigest(),
            clock(),
        ):
            raise ContractError(401, "invalid_credentials", "账号或密码错误")
        return LoginResponse(
            account=user["account"], username=user["username"], token=token
        )

    Credentials = Annotated[
        HTTPAuthorizationCredentials | None, Depends(HTTPBearer(auto_error=False))
    ]

    def verify_session(credentials, *, read_only=False):
        if credentials is not None:
            digest = hashlib.sha256(credentials.credentials.encode("utf-8")).hexdigest()
            user = find_session(path, digest, clock(), read_only=read_only)
            if user is not None:
                return {
                    "account": user["account"],
                    "username": user["username"],
                    "digest": digest,
                }
        raise ContractError(401, "unauthenticated", "请重新登录")

    def current_session(credentials: Credentials):
        return verify_session(credentials)

    def readiness_session(credentials: Credentials):
        return verify_session(credentials, read_only=True)

    install_schema_readiness(app, path, readiness_session)

    Identity = Annotated[dict, Depends(current_session)]
    protected_errors = {code: {"model": ErrorResponse} for code in (401, 404, 422, 503)}

    def no_query(request: Request):
        if request.query_params:
            invalid("body", "extra", "不允许的字段")

    mutations = [Depends(no_query)]

    @app.get(
        "/auth/session", response_model=AccountResponse, responses=protected_errors
    )
    def session(identity: Identity):
        return {"account": identity["account"], "username": identity["username"]}

    @app.post(
        "/auth/logout",
        status_code=204,
        responses=protected_errors,
        dependencies=mutations,
    )
    def logout(identity: Identity):
        delete_session(path, identity["digest"])
        return Response(status_code=204)

    @app.post(
        SELF_DELETE_PATH,
        status_code=204,
        responses={**protected_errors, 413: {"model": ErrorResponse}},
        dependencies=mutations,
    )
    def close_account(body: ConfirmAccountDeletion, identity: Identity):
        account = identity["account"]
        require_confirmation("confirm_account", body.confirm_account, account)
        delete_account(path, avatars, account, clock, session_digest=identity["digest"])
        return Response(status_code=204)

    @app.post(
        "/auth/heartbeat",
        response_model=HeartbeatResponse,
        responses=protected_errors,
        dependencies=mutations,
    )
    def beat(identity: Identity):
        now = clock()
        if not heartbeat(path, identity["digest"], now):
            raise ContractError(401, "unauthenticated", "请重新登录")
        return HeartbeatResponse(
            last_seen_at=datetime.fromtimestamp(now, UTC)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )

    def profile_body(account: str, *, identity_id: str | None = None):
        row = get_profile(path, account, identity_id=identity_id)
        if row is None:
            raise ContractError(404, "not_found", "用户不存在")
        return ProfileResponse(
            account=row["account"],
            username=row["username"],
            signature=row["signature"],
            avatar_url=f"/avatars/{account}.png",
            avatar_version=row["avatar_version"] or default_version(account),
        )

    @app.get(
        "/users/{account}/profile",
        response_model=ProfileResponse,
        responses=protected_errors,
    )
    def profile(account: str, identity: Identity):
        return profile_body(account)

    @app.patch(
        "/me/profile",
        response_model=ProfileResponse,
        responses=protected_errors,
        dependencies=mutations,
    )
    def patch_profile(payload: ProfilePatch, identity: Identity):
        update_profile(path, identity["account"], profile_changes(payload))
        return profile_body(identity["account"])

    @app.post(
        "/me/avatar",
        response_model=AvatarResponse,
        responses={
            **protected_errors,
            413: {"model": ErrorResponse},
            415: {"model": ErrorResponse},
        },
        dependencies=mutations,
    )
    async def upload_avatar(
        request: Request, identity: Identity, file: Annotated[UploadFile, File()]
    ):
        form = await request.form()
        if len(form.multi_items()) != 1 or list(form) != ["file"]:
            invalid("body", "extra", "只允许一个 file 字段")
        data = await file.read(MAX_AVATAR_BYTES + 1)
        png = await run_in_threadpool(normalize_image, data)
        return await run_in_threadpool(
            replace_avatar, path, avatars, identity["account"], png
        )

    @app.delete(
        "/me/avatar",
        response_model=AvatarResponse,
        responses=protected_errors,
        dependencies=mutations,
    )
    def delete_avatar(identity: Identity):
        return replace_avatar(path, avatars, identity["account"], None)

    @app.get(
        "/avatars/{account}.png",
        response_class=Response,
        responses={
            **protected_errors,
            200: {
                "content": {
                    "image/png": {"schema": {"type": "string", "format": "binary"}}
                }
            },
            304: {"description": "ETag matched"},
        },
    )
    def avatar(
        account: str,
        request: Request,
        identity: Identity,
        variant: str = "original",
    ):
        # `variant=thumb` serves the derivative lists and bubbles use; anything
        # else keeps the original so the profile detail stays full resolution.
        data, version, media_type = read_avatar(
            path, avatars, account, "thumb" if variant == "thumb" else "original"
        )
        etag = '"' + version + '"'
        headers = {
            "ETag": etag,
            "Cache-Control": "private, no-cache",
            "Vary": "Authorization",
            "X-Content-Type-Options": "nosniff",
        }
        if etag_matches(request.headers.get("if-none-match"), etag):
            return Response(status_code=304, headers=headers)
        return Response(data, media_type=media_type, headers=headers)

    @app.post(
        UPLOAD_PATH,
        response_model=CoverResponse,
        responses={
            **protected_errors,
            413: {"model": ErrorResponse},
            415: {"model": ErrorResponse},
        },
        dependencies=mutations,
    )
    async def upload_cover(
        request: Request, identity: Identity, file: Annotated[UploadFile, File()]
    ):
        form = await request.form()
        if len(form.multi_items()) != 1 or list(form) != ["file"]:
            invalid("body", "extra", "只允许一个 file 字段")
        raw = await file.read(MAX_COVER_BYTES + 1)
        return await run_in_threadpool(
            replace_cover, path, identity["digest"], raw, clock
        )

    cover_headers = {
        "ETag": {"schema": {"type": "string"}},
        DEFAULT_HEADER: {"schema": {"type": "string", "enum": ["true", "false"]}},
    }
    cover_responses = {
        **protected_errors,
        200: {
            "headers": cover_headers,
            "content": {
                mime: {"schema": {"type": "string", "format": "binary"}}
                for mime in MIME_TYPES
            },
        },
        304: {"description": "ETag matched", "headers": cover_headers},
    }

    @app.get(
        READ_PATH,
        response_class=Response,
        responses=cover_responses,
    )
    def cover(
        account: Annotated[str, ApiPath(pattern=r"^[1-9][0-9]{7}$")],
        identity: Identity,
        if_none_match: Annotated[str | None, Header()] = None,
    ):
        return cover_response(read_cover(path, account), if_none_match)

    def cover_response(display: Display, if_none_match: str | None):
        etag = '"' + display.version + '"'
        headers = {
            "ETag": etag,
            DEFAULT_HEADER: "true" if display.is_default else "false",
            "Cache-Control": "private, no-cache",
            "Vary": "Authorization",
            "X-Content-Type-Options": "nosniff",
        }
        if etag_matches(if_none_match, etag):
            return Response(status_code=304, headers=headers)
        return Response(display.data, media_type=display.mime_type, headers=headers)

    from .chat import install

    directory = federation_directory.Directory(federation, avatars / "groups")
    calls = voice_calls.VoiceCalls(directory, admin_database)
    federated_space = space_federation.FederatedSpace(federation, media_root / "space")
    cross_chat = federation_chat.FederationChat(directory, media_root)
    recovery = federation_recovery.Recovery(cross_chat)
    native_groups = groups.Groups(path, media_root, avatars / "groups", clock)
    app_directory = AppDirectory(cross_chat, recovery, native_groups)
    preferences = NotificationPreferences(app_directory, federated_space.peers)
    native_media = install(
        app,
        path,
        media_root,
        avatars / "groups",
        current_session,
        clock,
        lambda: federation.store.local()[1].instance_id,
        calls,
        federated_space.peers,
        preferences,
    )
    chat_alerts.install(
        app, path, current_session, no_query, chat_mentions.ROUTES | chat_replies.ROUTES
    )
    space.install(
        app,
        path,
        media_root / "space",
        current_session,
        clock,
        federated_space.notify_change,
        lambda: federation.store.local()[1].instance_id,
    )
    voice_calls.install(app, calls, current_session, no_query, app_directory)
    peer_profile_errors = {code: {"model": ErrorResponse} for code in (403, 409, 502)}

    @app.get(
        CHAT_APP_PREFIX + "/users/{user_id}/profile",
        response_model=AppUserProfile,
        responses={
            **protected_errors,
            **peer_profile_errors,
            304: {"description": "ETag matched"},
        },
    )
    def chat_user_profile(
        user_id: UserId,
        identity: Identity,
        response: Response,
        if_none_match: Annotated[str | None, Header()] = None,
    ):
        viewer = app_directory.viewer(identity["account"])
        card = app_directory.selected_user(viewer, user_id)
        if card.user.instance_id == viewer.user.instance_id:
            result = profile_body(card.account, identity_id=card.user.user_id)
        else:
            profile = directory.user_profile(viewer.user, card.user)
            result = AppUserProfile(
                account=profile.account,
                username=profile.username,
                signature=profile.signature,
                avatar_url="",
                avatar_version=default_version(profile.account),
            )
        etag = '"' + hashlib.sha256(result.model_dump_json().encode()).hexdigest() + '"'
        headers = {
            "ETag": etag,
            "Cache-Control": "private, no-cache",
            "Vary": "Authorization",
        }
        if etag_matches(if_none_match, etag):
            return Response(status_code=304, headers=headers)
        response.headers.update(headers)
        return result

    @app.get(
        CHAT_APP_PREFIX + "/users/{user_id}/cover",
        response_class=Response,
        responses={**cover_responses, **peer_profile_errors},
    )
    def chat_user_cover(
        user_id: UserId,
        identity: Identity,
        if_none_match: Annotated[str | None, Header()] = None,
    ):
        viewer = app_directory.viewer(identity["account"])
        card = app_directory.selected_user(viewer, user_id)
        display = (
            read_cover(path, card.account, identity_id=card.user.user_id)
            if card.user.instance_id == viewer.user.instance_id
            else directory.user_cover(viewer.user, card.user)
        )
        return cover_response(display, if_none_match)

    @app.get(
        CHAT_APP_PREFIX + "/users/{user_id}/avatar",
        response_class=Response,
        responses={
            **protected_errors,
            **peer_profile_errors,
            304: {"description": "ETag matched"},
        },
    )
    def chat_user_avatar(
        user_id: UserId,
        identity: Identity,
        variant: MediaVariant = "original",
        if_none_match: Annotated[str | None, Header()] = None,
    ):
        viewer = app_directory.viewer(identity["account"])
        card = app_directory.selected_user(viewer, user_id)
        if card.user.instance_id == viewer.user.instance_id:
            data, _, mime = read_avatar(path, avatars, card.account, variant)
        else:
            data, mime = directory.user_avatar(viewer.user, card.user, variant)
        etag = '"' + hashlib.sha256(data).hexdigest() + '"'
        headers = {
            "ETag": etag,
            "Cache-Control": "private, no-cache",
            "Vary": "Authorization",
            "X-Content-Type-Options": "nosniff",
        }
        if etag_matches(if_none_match, etag):
            return Response(status_code=304, headers=headers)
        return Response(data, media_type=mime, headers=headers)

    app_notices = AppNotices(app_directory)
    space_federation.install(app, federated_space, current_session, no_query)
    groups.install(app, native_groups, current_session, no_query, app_notices)
    federation_directory.install(app, directory, current_session, no_query)
    federation_chat.install(app, cross_chat, current_session, no_query)
    federation_recovery.install(app, recovery, current_session, no_query)
    chat_app.install(
        app,
        current_session,
        no_query,
        app_directory,
        app_notices,
        native_media,
        preferences,
    )
    return app
