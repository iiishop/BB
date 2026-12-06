"""Guarded MCP transport. Host owns the persisted local capability and binding.

No account credential, retry, implicit enrollment, rebind or ACK in query calls.
"""

import base64
import hashlib
import json

import httpx
from bb_auth_contract import ContractError, chat_app, space, structural_error
from bb_auth_contract import chat_v2 as v2
from bb_auth_contract.announcements import MAX_BYTES as MAX_ANNOUNCEMENT_IMAGE_BYTES
from bb_auth_contract.cover import MAX_COVER_BYTES, MAX_DISPLAY_BYTES, READ_PATH
from bb_auth_contract.profile import PROFILE_TOOLS, parse_profile_tool
from mcp.types import CallToolResult, ImageContent, TextContent
from pydantic import TypeAdapter, ValidationError, create_model

from .image_sources import CoverImageInput, read_image_source
from .space_tools import FEDERATED_SPACE, SPACE_ERRORS, SPACE_TOOLS

INTERNAL = {
    "notification_changes",
    "ack_messages",
    "confirm_presentation",
    "get_consumption",
    "events_subscribe",
    "events_read",
    "events_wait",
}
VOICE_TOOLS = {
    name: v2.VOICE_BUSINESS[name]
    for name in ("read_voice_call", "control_voice_call", "read_voice_call_operation")
}
GUARDED_OPERATIONS = v2.BUSINESS | v2.GROUP_BUSINESS | VOICE_TOOLS
GUARDED_ERRORS = v2.ERRORS | v2.GROUP_ERRORS | v2.VOICE_ERRORS
BODY_SENDS = {"send_message", "send_reply", "send_group_mention"}
VISIBLE_QUERIES = {"get_message", "get_context", "read_messages", "wait_messages"}
HIDDEN_FIELDS = ("content", "attachment", "reply_to", "body_format", "mention_spans")
# The local sender resolves media (20 s), uploads (120 s) and submits (15 s).
# Allow the local sender to finish evaluating timeouts before we time out its reply.
MARKDOWN_SEND_TIMEOUT = 165
TOOL_MODELS = {
    name: create_model(
        "Tool_" + name,
        __base__=v2.v1.Wire,
        **{
            key: (field.annotation, field)
            for key, field in request.model_fields.items()
            if key != "expected_identity"
        },
    )
    for name, (_, request, _, _, _) in GUARDED_OPERATIONS.items()
    if name not in INTERNAL and name != "update_cover"
}
TOOL_MODELS.update(
    {name: model for name, model in PROFILE_TOOLS.items() if name.startswith("update_")}
)
TOOL_MODELS["update_cover"] = CoverImageInput
DIRECTORY_SELECTORS = {
    "send_message": ("target_account", "target_ref"),
    "send_attachment": ("target_account", "target_ref"),
    "read_messages": ("account", "target_ref"),
    "wait_messages": ("account", "target_ref"),
    **{
        name: ("account", "user_ref")
        for name in TOOL_MODELS
        if name.startswith("view_")
    },
}
DIRECTORY_QUERIES = {"list_users", "find_group", "list_conversations"}


class UnresolvedNumber(ContractError):
    def __init__(self, resolution):
        code = "ambiguous_number" if resolution.multiple else "directory_incomplete"
        super().__init__(
            409, code, "Choose a complete Ref or retry the directory lookup"
        )
        self.resolution = resolution.model_dump(mode="json")


def _project_message(message):
    if not message:
        return
    if (
        message.get("status") == "recalled" or message.get("recall_state") == "pending"
    ) and any(message.get(key) for key in HIDDEN_FIELDS):
        raise ValueError("Hidden message has a content projection")
    quote = message.get("reply_to")
    if quote and quote.get("recalled") is True:
        quote.update(
            sender_account=None, sender_username=None, preview="引用消息已撤回"
        )


def _check_chat_projection(operation, result):
    if operation == "list_conversations":
        for conversation in result["items"]:
            _project_message(conversation["last_message"])
    elif operation in VISIBLE_QUERIES:
        items = [result["item"]] if operation == "get_message" else result["items"]
        for item in items:
            message = item["message"]
            _project_message(message)
            if (
                message.get("status") == "recalled"
                or message.get("recall_state") == "pending"
            ) and item["blocks"]:
                raise ValueError("Hidden message has rendered content")


class AwaitingBinding:
    async def call(self, operation, payload):
        await self.check_binding()

    async def check_binding(self):
        raise ContractError(409, "stale_binding", "Login and bind the BB bridge first")


class GuardedTransport:
    def __init__(
        self,
        base_url,
        owner_key,
        identity,
        *,
        timeout=10,
        transport=None,
        features=None,
    ):
        # Reuse the origin allowlist, not its legacy routing.
        from .plugin import LocalClient

        self.local = LocalClient(base_url, timeout, transport=transport)
        self.features = None if features is None else frozenset(features)
        try:
            self.owner = TypeAdapter(v2.OwnerKey).validate_python(owner_key)
            self.identity = v2.ExpectedIdentity.model_validate(identity).model_dump()
        except ValidationError:
            raise ValueError("Invalid local consumer binding configuration") from None

    async def _post(self, path, body, timeout, *, protected=True):
        try:
            async with httpx.AsyncClient(
                transport=self.local.transport,
                trust_env=False,
                follow_redirects=False,
                timeout=timeout,
            ) as client:
                return await client.post(
                    self.local.base_url + path,
                    json=body,
                    headers={v2.OWNER_HEADER: self.owner} if protected else {},
                )
        except httpx.TimeoutException:
            raise ContractError(504, "upstream_timeout", "客户端请求超时") from None
        except httpx.RequestError:
            raise ContractError(502, "upstream_unavailable", "无法连接客户端") from None

    async def check_binding(self):
        path, request, response_model, status, _ = v2.BOOTSTRAP["consumer_get"]
        body = request(
            expected_auth=v2.AuthIdentity(
                account=self.identity["account"],
                auth_generation=self.identity["auth_generation"],
            ),
            consumer_id=self.identity["consumer_id"],
        ).model_dump()
        response = await self._post(path, body, self.local.timeout)
        try:
            if response.status_code != status:
                error = v2.ErrorEnvelope.model_validate(response.json()).error
                if v2.ERRORS.get(error.code, (None,))[0] == response.status_code:
                    raise ContractError(response.status_code, error.code, error.code)
                raise ValueError("Unexpected binding response status")
            binding = response_model.model_validate(response.json())
        except ValueError:
            raise ContractError(
                502, "upstream_unavailable", "客户端响应格式错误"
            ) from None
        if not binding.active or binding.identity.model_dump() != self.identity:
            raise ContractError(409, "stale_binding", "消费者绑定版本已变化")

    async def directory_refs(self):
        if self.features is None:
            path, _, response_model, _, _ = v2.BOOTSTRAP["negotiate"]
            body = {"supported_versions": [2]}
            response = await self._post(
                path,
                {**body, "want_features": ["directory_refs"]},
                self.local.timeout,
                protected=False,
            )
            if response.status_code == 422:
                # The strict Wave 1 parser rejects the optional feature field.
                response = await self._post(
                    path, body, self.local.timeout, protected=False
                )
            try:
                response.raise_for_status()
                negotiated = response_model.model_validate(response.json())
            except (ValueError, httpx.HTTPStatusError):
                raise ContractError(
                    502, "upstream_unavailable", "无法协商客户端能力"
                ) from None
            self.features = frozenset(negotiated.features or ())
        return "directory_refs" in self.features

    async def call(self, operation, payload):
        if operation not in SPACE_TOOLS and operation not in GUARDED_OPERATIONS:
            raise ContractError(404, "unknown_tool", "Unknown BB tool")
        if operation in FEDERATED_SPACE:
            path, request, response_model = FEDERATED_SPACE[operation]
            status = 200
        elif operation in SPACE_TOOLS:
            action = operation.removeprefix("space_")
            path, request, response_model, status = (
                "/v2/space/" + action,
                space.LOCAL_REQUESTS[action],
                space.LOCAL_RESPONSES[action],
                200,
            )
        else:
            path, request, response_model, status, _ = GUARDED_OPERATIONS[operation]
        try:
            arguments = {**payload, "expected_identity": self.identity}
            validated = (
                request.model_validate_json(json.dumps(arguments))
                if operation in FEDERATED_SPACE
                else request.model_validate(arguments)
            )
            body = validated.model_dump(
                mode="json",
                exclude_none=operation not in PROFILE_TOOLS
                and operation not in SPACE_TOOLS,
                exclude_unset=operation in PROFILE_TOOLS
                or operation in FEDERATED_SPACE,
            )
        except ValidationError as error:
            raise structural_error(error.errors(include_input=False)) from None
        selector = DIRECTORY_SELECTORS.get(operation)
        if (
            selector
            and (number := body.get(selector[0]))
            and await self.directory_refs()
        ):
            resolution = chat_app.DirectoryResolution.model_validate(
                await self.call("list_users", {"number": number, "federation": True})
            )
            if (
                resolution.multiple
                or resolution.incomplete
                or len(resolution.candidates) > 1
            ):
                raise UnresolvedNumber(resolution)
            if not resolution.candidates:
                raise ContractError(404, "not_found", "BB number was not found")
            candidate = resolution.candidates[0]
            if (
                not isinstance(candidate.ref, v2.UserRef)
                or candidate.number != number
                or candidate.stale
            ):
                raise ContractError(
                    502, "upstream_unavailable", "Invalid directory candidate"
                )
            del body[selector[0]]
            body[selector[1]] = candidate.ref.model_dump()
        if (
            operation in DIRECTORY_QUERIES
            and "federation" not in body
            and await self.directory_refs()
        ):
            body["federation"] = True
        if operation == "send_attachment":
            # Canonical nullable field: the local attachment parser requires an
            # explicit null when no cover was provided.
            body.setdefault("cover", None)
        timeout = max(self.local.timeout, payload.get("timeout", 0) + 5)
        if operation == "send_attachment" or (
            operation in BODY_SENDS
            and (body.get("body_format") == "markdown" or body.get("target_ref"))
        ):
            timeout = max(timeout, MARKDOWN_SEND_TIMEOUT)
        response = await self._post(path, body, timeout)
        try:
            if response.status_code == status:
                parsed = response_model.model_validate_json(
                    response.content
                ).model_dump(mode="json")
                if parsed["identity"] != self.identity:
                    raise ContractError(409, "stale_identity", "响应身份已失效")
                result = parsed["result"]
                if operation in VOICE_TOOLS:
                    call = result if operation == "read_voice_call" else result["call"]
                    if (
                        ("operation_id" in body and result["operation_id"] != body["operation_id"])
                        or ("call_id" in body and call["call_id"] != body["call_id"])
                        or body["peer"] not in (call["caller"], call["callee"])
                    ):
                        raise ValueError("Unexpected voice call or operation")
                if operation in {"start_download", "get_download"}:
                    if any(
                        result["origin_identity"][key] != self.identity[key]
                        for key in ("account", "consumer_id")
                    ):
                        raise ContractError(
                            409, "stale_identity", "下载任务不属于当前消费者"
                        )
                    if (
                        body.get("source_ref")
                        and result.get("source_ref") != body["source_ref"]
                    ):
                        raise ValueError("Unexpected download source")
                    if (
                        body.get("operation_id")
                        and result["operation_id"] != body["operation_id"]
                    ):
                        raise ValueError("Unexpected download operation")
                    if body.get("task_id") and result["task_id"] != body["task_id"]:
                        raise ValueError("Unexpected download task")
                if operation in {"view_cover", "update_cover"}:
                    account = payload.get("account") or self.identity["account"]
                    if payload.get("user_ref"):
                        account = result["account"]
                    if (
                        result["cover_url"] != READ_PATH.format(account=account)
                        or result.get("account", account) != account
                    ):
                        raise ValueError("Unexpected cover account")
                _check_chat_projection(operation, result)
                if operation.startswith("view_") and body.get("user_ref"):
                    result["user_ref"] = body["user_ref"]
                if operation in {"read_messages", "wait_messages"} and body.get(
                    "target_ref"
                ):
                    result["target_ref"] = body["target_ref"]
                return result
            error = v2.ErrorEnvelope.model_validate(response.json()).error
            expected_status = (
                SPACE_ERRORS.get(error.code)
                if operation in SPACE_TOOLS
                else GUARDED_ERRORS.get(error.code, (None,))[0]
            )
            if expected_status != response.status_code:
                raise ValueError("unexpected error status")
            # No upstream text/field echo: it may contain local capabilities or credentials.
            message = (
                "暂不可下载（发件服务器离线）"
                if error.code == "sender_server_offline"
                else error.code
            )
            raise ContractError(response.status_code, error.code, message)
        except (ValueError, ValidationError):
            raise ContractError(
                502, "upstream_unavailable", "客户端响应格式错误"
            ) from None


async def invoke_guarded(client, name, arguments):
    from .plugin import result

    try:
        if name not in TOOL_MODELS:
            raise ContractError(404, "unknown_tool", "Unknown BB tool")
        try:
            if name == "update_cover":
                source = CoverImageInput.model_validate(arguments)
                data, _ = await read_image_source(client, source, MAX_COVER_BYTES)
                payload = {"base64": data}
            elif name in PROFILE_TOOLS and "user_ref" not in arguments:
                payload = parse_profile_tool(name, arguments)
            else:
                payload = (
                    TOOL_MODELS[name]
                    .model_validate(arguments)
                    .model_dump(exclude_none=True)
                )
                if name in BODY_SENDS and "body_format" not in arguments:
                    payload.setdefault("body_format", "markdown")
        except ValidationError as error:
            raise structural_error(error.errors(include_input=False)) from None
        body = await client.call(name, payload)
        if name == "read_group_announcement_image":
            mime = body["mime_type"]
            try:
                data = base64.b64decode(body["base64"], validate=True)
                if len(data) > MAX_ANNOUNCEMENT_IMAGE_BYTES or not _image_matches_mime(
                    data, mime
                ):
                    raise ValueError("Image size or MIME mismatch")
            except ValueError:
                raise ContractError(
                    502, "upstream_unavailable", "Invalid announcement image bytes"
                ) from None
            metadata = {
                "announcement_id": payload["announcement_id"],
                "media_id": payload["media_id"],
                "mime_type": mime,
            }
            return CallToolResult(
                isError=False,
                structuredContent=metadata,
                content=[
                    ImageContent(type="image", data=body["base64"], mimeType=mime),
                    TextContent(
                        type="text", text=json.dumps(metadata, ensure_ascii=False)
                    ),
                ],
            )
        if name in {"view_avatar", "view_cover"}:
            try:
                data = base64.b64decode(body["data"], validate=True)
                mime = body["mime_type"]
                if not _image_matches_mime(data, mime):
                    raise ValueError("Image MIME mismatch")
                if name == "view_cover" and (
                    len(data) > MAX_DISPLAY_BYTES
                    or body["cover_version"]
                    != "sha256-" + hashlib.sha256(data).hexdigest()
                ):
                    raise ValueError("Cover size or version mismatch")
            except ValueError:
                raise ContractError(
                    502, "upstream_unavailable", "Invalid image bytes"
                ) from None
            metadata = {key: value for key, value in body.items() if key != "data"}
            return CallToolResult(
                isError=False,
                structuredContent=metadata,
                content=[
                    ImageContent(type="image", data=body["data"], mimeType=mime),
                    TextContent(
                        type="text", text=json.dumps(metadata, ensure_ascii=False)
                    ),
                ],
            )
        items = [body["item"]] if name == "get_message" else body.get("items", [])
        if name not in VISIBLE_QUERIES:
            if (
                name == "get_download"
                and body.get("error_code") == "sender_server_offline"
            ):
                body = {**body, "error_message": "暂不可下载（发件服务器离线）"}
            return result(body)
        blocks = []
        for item in items:
            blocks.append(
                TextContent(
                    type="text", text=json.dumps(item["message"], ensure_ascii=False)
                )
            )
            for block in item["blocks"]:
                if block["type"] == "text":
                    blocks.append(TextContent(type="text", text=block["text"]))
                else:
                    try:
                        raw = base64.b64decode(block["data"], validate=True)
                        if not _image_matches_mime(raw, block["mime_type"]):
                            raise ValueError("invalid image")
                    except ValueError:
                        raise ContractError(
                            502, "upstream_unavailable", "Invalid image bytes"
                        ) from None
                    blocks.append(
                        ImageContent(
                            type="image",
                            data=block["data"],
                            mimeType=block["mime_type"],
                        )
                    )
        # Bridge can collect display receipts, but only its durable turn settlement
        # may confirm/consume them; querying itself must never ACK.
        return CallToolResult(
            isError=False,
            structuredContent=body,
            content=blocks or [TextContent(type="text", text=json.dumps(body))],
        )
    except UnresolvedNumber as error:
        return result(
            {"status": error.status, **error.body, **error.resolution}, error=True
        )
    except ContractError as error:
        return result({"status": error.status, **error.body}, error=True)


def _image_matches_mime(data: bytes, mime: str) -> bool:
    if mime == "image/png":
        return data.startswith(b"\x89PNG\r\n\x1a\n")
    if mime == "image/jpeg":
        return data.startswith(b"\xff\xd8")
    return mime == "image/webp" and data.startswith(b"RIFF") and data[8:12] == b"WEBP"
