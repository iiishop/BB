from bb_auth_contract import ContractError
from bb_auth_contract.announcements import IMAGE_STAGE_PATH, MAX_IMAGE_BASE64
from bb_auth_contract.chat_app import PREFIX as CHAT_APP_PREFIX
from bb_auth_contract.cover import MAX_COVER_BYTES, UPLOAD_PATH
from bb_auth_contract.deletion import SELF_DELETE_PATH
from bb_auth_contract.federation import BODY_LIMIT, PUBLIC_PREFIX
from bb_auth_contract.federation_chat import BODY_LIMIT as CHAT_BODY_LIMIT
from bb_auth_contract.federation_chat import CLIENT as CHAT_CLIENT
from bb_auth_contract.federation_chat import PEER_PREFIX as CHAT_PEER_PREFIX
from bb_auth_contract.federation_directory import CLIENT_PREFIX
from bb_auth_contract.federation_lifecycle import LIFECYCLE_CLIENT
from bb_auth_contract.federation_media import CHUNK_BYTES
from bb_auth_contract.group import REMOTE
from bb_auth_contract.profile import MAX_AVATAR_BYTES
from starlette.responses import JSONResponse

_APP_CHAT_UPLOAD = CHAT_APP_PREFIX + "/media"
_ANNOUNCEMENT_IMAGE_STAGE = CHAT_APP_PREFIX + IMAGE_STAGE_PATH
# Budget the encoded image plus bounded JSON metadata. The media upload still
# enforces the decoded size and validates the image.
_ANNOUNCEMENT_IMAGE_STAGE_BODY = MAX_IMAGE_BASE64 + 64 * 1024
_PEER_MEDIA_STAGE = CHAT_PEER_PREFIX + "/group-media-stage"
_ANNOUNCEMENT_COMMANDS = {
    CHAT_APP_PREFIX + "/groups/announcements",
    CHAT_PEER_PREFIX + "/group-announcements",
}
_PEER_PRESENTATION = {
    CHAT_PEER_PREFIX + "/" + method
    for method in ("group-send", "group-queued-send", "direct-send", "direct-replica")
}
_GROUP_AVATAR_ROUTES = {REMOTE[name][0] for name in ("create_group", "update_group")}
# Allow base64 plus JSON metadata and retain the decoder's 5 MiB binary limit.
_GROUP_AVATAR_BODY = ((MAX_AVATAR_BYTES + 2) // 3) * 4 + 64 * 1024
_FEDERATED_CHAT_PATHS = {
    CLIENT_PREFIX + path for path in CHAT_CLIENT | LIFECYCLE_CLIENT
}


class UploadLimit:
    """Bound upload bytes before Starlette can spool an unbounded request."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if (
            scope["type"] != "http"
            or (
                scope["path"]
                not in ("/me/avatar", "/media", UPLOAD_PATH, SELF_DELETE_PATH)
                and scope["path"] not in _GROUP_AVATAR_ROUTES
                and not scope["path"].startswith((CHAT_APP_PREFIX + "/", "/space/"))
                and not scope["path"].startswith(PUBLIC_PREFIX + "/")
                and not scope["path"].startswith(CLIENT_PREFIX + "/")
            )
            or scope["method"] != "POST"
        ):
            return await self.app(scope, receive, send)
        limit = {
            "/me/avatar": MAX_AVATAR_BYTES,
            UPLOAD_PATH: MAX_COVER_BYTES,
            "/media": 32 * 1024 * 1024,
        }.get(scope["path"], 0) + 64 * 1024  # bounded multipart overhead
        if scope["path"] == SELF_DELETE_PATH:
            limit = 16 * 1024
        elif scope["path"] == _APP_CHAT_UPLOAD:
            limit = 32 * 1024 * 1024 + 64 * 1024
        elif scope["path"] == _ANNOUNCEMENT_IMAGE_STAGE:
            limit = _ANNOUNCEMENT_IMAGE_STAGE_BODY
        elif scope["path"] == _PEER_MEDIA_STAGE:
            limit = ((CHUNK_BYTES + 2) // 3) * 4 + 16 * 1024
        elif scope["path"] in _ANNOUNCEMENT_COMMANDS:
            limit = 128 * 1024
        elif scope["path"] in _PEER_PRESENTATION or scope["path"].startswith(
            CHAT_APP_PREFIX + "/messages"
        ):
            limit = 10 * 1024 * 1024
        elif scope["path"].startswith(CHAT_APP_PREFIX + "/"):
            limit = 64 * 1024
        elif scope["path"] in _GROUP_AVATAR_ROUTES:
            limit = _GROUP_AVATAR_BODY
        elif scope["path"].startswith("/space/"):
            limit = (
                48 * 1024 * 1024 if scope["path"] == "/space/add_image" else 1024 * 1024
            )
        elif scope["path"] in _FEDERATED_CHAT_PATHS or scope["path"].startswith(
            (CHAT_PEER_PREFIX + "/", CLIENT_PREFIX + "/outbox/")
        ):
            limit = CHAT_BODY_LIMIT
        elif scope["path"].startswith((PUBLIC_PREFIX + "/", CLIENT_PREFIX + "/")):
            limit = BODY_LIMIT
        length = dict(scope.get("headers", [])).get(b"content-length")
        if length and length.isdigit() and int(length) > limit:
            error = ContractError(413, "payload_too_large", "上传请求体过大")
            return await JSONResponse(error.body, status_code=413)(scope, receive, send)
        body = bytearray()
        while True:
            message = await receive()
            if message["type"] == "http.disconnect":
                return
            body.extend(message.get("body", b""))
            if len(body) > limit:
                error = ContractError(413, "payload_too_large", "上传请求体过大")
                return await JSONResponse(error.body, status_code=413)(
                    scope, receive, send
                )
            if not message.get("more_body", False):
                break
        delivered = False

        async def limited_receive():
            nonlocal delivered
            if not delivered:
                delivered = True
                return {"type": "http.request", "body": bytes(body), "more_body": False}
            return await receive()

        await self.app(scope, limited_receive, send)
