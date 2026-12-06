"""MCP transport double only; actual client routing is implemented by Muse."""

import copy
import json
from pathlib import Path

import httpx
import pytest
from bb_auth_contract import chat_v2 as v2
from mcp.types import ListToolsRequest

from bb_dsh_plugin.guarded import VOICE_TOOLS, GuardedTransport, invoke_guarded
from bb_dsh_plugin.plugin import LocalClient, create_server

CASES = json.loads(
    (Path(__file__).parents[2] / "server/contract/chat-v2-cases.json").read_text()
)
IDENTITY = CASES["inputs"]["read_messages"]["expected_identity"]
OWNER = "x" * 43


@pytest.mark.parametrize("name", VOICE_TOOLS)
async def test_voice_tools_follow_guarded_contract_samples(name):
    path, request_model, response_model, status, _ = v2.VOICE_BUSINESS[name]
    body = CASES["voice"]["inputs"][name]
    response = CASES["voice"]["outputs"][name]
    response_model.model_validate(response)
    identity = body["expected_identity"]
    calls = []

    def handle(request):
        calls.append(request.url.path)
        assert request.headers[v2.OWNER_HEADER] == OWNER
        assert request_model.model_validate_json(request.content).model_dump() == body
        return httpx.Response(status, json=response)

    client = GuardedTransport(
        "http://127.0.0.1", OWNER, identity, transport=httpx.MockTransport(handle)
    )
    args = {k: v for k, v in body.items() if k != "expected_identity"}
    value = await invoke_guarded(client, name, args)
    assert not value.isError and value.structuredContent == response["result"]
    assert calls == [path]


@pytest.mark.parametrize("action", ["offer", "answer", "candidate", "renew"])
async def test_voice_control_rejects_media_signaling(action):
    body = CASES["voice"]["inputs"]["control_voice_call"]
    args = {k: v for k, v in body.items() if k != "expected_identity"}
    args["action"] = action

    def forbidden(_):
        pytest.fail("media signaling must never reach the local client")

    client = GuardedTransport(
        "http://127.0.0.1", OWNER, body["expected_identity"], transport=httpx.MockTransport(forbidden)
    )
    value = await invoke_guarded(client, "control_voice_call", args)
    assert value.isError and value.structuredContent["error"]["code"] == "validation_error"


@pytest.mark.parametrize("problem", ["stale_binding", "call_stale", "wrong_operation"])
async def test_voice_tool_does_not_return_stale_or_unrelated_results(problem):
    name = "control_voice_call"
    body = CASES["voice"]["inputs"][name]
    response = copy.deepcopy(CASES["voice"]["outputs"][name])
    if problem == "stale_binding":
        response["identity"]["binding_revision"] += 1
        status, expected = 200, "stale_identity"
    elif problem == "call_stale":
        response = {"error": {"code": "call_stale", "message": "private upstream text", "fields": []}}
        status, expected = 409, "call_stale"
    else:
        response["result"]["operation_id"] = "other-operation"
        status, expected = 200, "upstream_unavailable"

    client = GuardedTransport(
        "http://127.0.0.1",
        OWNER,
        body["expected_identity"],
        transport=httpx.MockTransport(lambda _: httpx.Response(status, json=response)),
    )
    value = await invoke_guarded(client, name, {k: v for k, v in body.items() if k != "expected_identity"})
    assert value.isError and value.structuredContent["error"]["code"] == expected
    assert "private upstream text" not in value.model_dump_json()
    assert "call_id" not in value.structuredContent


@pytest.mark.parametrize(
    "name",
    [
        "read_group_announcements",
        "publish_group_announcement",
        "update_group_announcement",
        "delete_group_announcement",
        "stage_group_announcement_image",
        "read_group_announcement_image",
        "recall_message",
    ],
)
async def test_wave_one_tools_use_only_guarded_shared_routes(name):
    path, request_model, response_model, status, _ = v2.BUSINESS[name]
    arguments = copy.deepcopy(CASES["inputs"][name])
    arguments.pop("expected_identity")
    response = copy.deepcopy(CASES["outputs"][name])
    if name == "recall_message":
        arguments["conversation"]["id"] = "dm:" + "a" * 64
        response["result"].update(pending=True, reedit_until=None)
    response_model.model_validate(response)
    calls = []

    def handle(request):
        calls.append(request.url.path)
        assert request.url.path == path
        assert request.headers[v2.OWNER_HEADER] == OWNER
        body = request_model.model_validate_json(request.content)
        assert body == request_model(expected_identity=IDENTITY, **arguments)
        return httpx.Response(status, json=response)

    guarded = GuardedTransport(
        "http://127.0.0.1", OWNER, IDENTITY, transport=httpx.MockTransport(handle)
    )
    value = await invoke_guarded(guarded, name, arguments)
    assert not value.isError
    assert calls == [path]
    if name == "read_group_announcement_image":
        assert value.content[0].type == "image"
        assert value.structuredContent["media_id"] == arguments["media_id"]
        assert "base64" not in value.structuredContent
    else:
        assert value.structuredContent == response["result"]


@pytest.mark.parametrize("state", ["recalled", "pending", "failed"])
async def test_cross_server_history_only_renders_original_after_an_authorized_failure(
    state,
):
    path, request_model, response_model, _, _ = v2.BUSINESS["read_messages"]
    remote = {"type": "direct", "id": "dm:" + "a" * 64}
    response = copy.deepcopy(CASES["outputs"]["read_messages"])
    item = response["result"]["items"][0]
    message = item["message"]
    if state == "recalled":
        message.update(
            status=state, recall=CASES["outputs"]["recall_message"]["result"]["recall"]
        )
    else:
        message["recall_state"] = state
    if state != "failed":
        message["content"] = None
        item["blocks"] = []
        item["presentation"] = None
    else:
        message["recall_error"] = "recall_window_elapsed"
    response_model.model_validate(response)

    def handle(request):
        assert request.url.path == path
        assert (
            request_model.model_validate_json(request.content).conversation.id
            == remote["id"]
        )
        return httpx.Response(200, json=response)

    guarded = GuardedTransport(
        "http://127.0.0.1", OWNER, IDENTITY, transport=httpx.MockTransport(handle)
    )
    result = await invoke_guarded(guarded, "read_messages", {"conversation": remote})
    assert not result.isError
    assert ("hello" in result.model_dump_json()) == (state == "failed")
    if state != "failed":
        item["blocks"] = [{"type": "text", "text": "unredacted text"}]
        response_model.model_validate(response)
        result = await invoke_guarded(
            guarded, "read_messages", {"conversation": remote}
        )
        assert result.isError and "unredacted text" not in result.model_dump_json()


async def test_recalled_quote_does_not_render_old_preview():
    response = copy.deepcopy(CASES["outputs"]["get_message"])
    response["result"]["item"]["message"]["reply_to"] = {
        "message_id": "original",
        "sender_account": "10000002",
        "sender_username": "former sender",
        "preview": "old quoted text",
        "recalled": True,
    }
    client = GuardedTransport(
        "http://127.0.0.1",
        OWNER,
        IDENTITY,
        transport=httpx.MockTransport(lambda _: httpx.Response(200, json=response)),
    )
    result = await invoke_guarded(client, "get_message", {"message_id": "m1"})
    assert not result.isError
    quote = result.structuredContent["item"]["message"]["reply_to"]
    assert quote["preview"] == "引用消息已撤回"
    assert quote["sender_username"] is None
    assert "old quoted text" not in result.model_dump_json()


@pytest.mark.asyncio
async def test_unbound_server_never_falls_back_for_any_business_tool():
    from mcp.types import CallToolRequest, CallToolRequestParams

    from bb_dsh_plugin.guarded import TOOL_MODELS

    def forbidden(_):
        pytest.fail("unbound business must not reach legacy HTTP")

    server = create_server(
        LocalClient("http://127.0.0.1", transport=httpx.MockTransport(forbidden))
    )
    inputs = CASES["inputs"] | CASES["voice"]["inputs"]
    for name in TOOL_MODELS:
        arguments = {
            k: v for k, v in inputs[name].items() if k != "expected_identity"
        }
        reply = await server.request_handlers[CallToolRequest](
            CallToolRequest(
                method="tools/call",
                params=CallToolRequestParams(name=name, arguments=arguments),
            )
        )
        assert reply.root.isError
        assert reply.root.structuredContent["error"]["code"] == "stale_binding", name


@pytest.mark.asyncio
@pytest.mark.parametrize("name", v2.profile.PROFILE_TOOLS)
async def test_profile_stale_response_never_exposes_result_or_falls_back(name):
    calls = []

    def handler(request):
        calls.append(request.url.path)
        assert request.headers[v2.OWNER_HEADER] == OWNER
        assert json.loads(request.content)["expected_identity"] == IDENTITY
        reply = copy.deepcopy(CASES["outputs"][name])
        reply["identity"]["binding_revision"] += 1
        return httpx.Response(200, json=reply)

    client = GuardedTransport(
        "http://127.0.0.1", OWNER, IDENTITY, transport=httpx.MockTransport(handler)
    )
    args = {k: v for k, v in CASES["inputs"][name].items() if k != "expected_identity"}
    reply = await invoke_guarded(client, name, args)
    assert (
        reply.isError and reply.structuredContent["error"]["code"] == "stale_identity"
    )
    assert all(item.type != "image" for item in reply.content)
    assert calls == ["/v2/profile/" + name]


@pytest.mark.asyncio
async def test_query_tools_routes_identity_no_ack_and_ordered_images():
    calls = []

    def handle(request):
        calls.append(request)
        assert request.headers[v2.OWNER_HEADER] == OWNER
        body = json.loads(request.content)
        assert body["expected_identity"] == IDENTITY
        name = next(
            name for name, op in v2.BUSINESS.items() if op[0] == request.url.path
        )
        return httpx.Response(200, json=CASES["outputs"][name])

    transport = httpx.MockTransport(handle)
    guarded = GuardedTransport(
        "http://127.0.0.1:9187", OWNER, IDENTITY, transport=transport, features=()
    )
    for name in ["list_conversations", "get_message", "get_context", "read_messages"]:
        body = {
            k: v for k, v in CASES["inputs"][name].items() if k != "expected_identity"
        }
        result = await invoke_guarded(guarded, name, body)
        assert not result.isError
        assert result.structuredContent == CASES["outputs"][name]["result"]
        assert OWNER not in str(result) and "auth_generation" not in str(result)
        if name != "list_conversations":
            visible = CASES["outputs"][name]["result"].get(
                "items", [CASES["outputs"]["get_message"]["result"]["item"]]
            )
            assert [x.type for x in result.content[1:]] == [
                b["type"] for x in visible for b in x["blocks"]
            ]
    assert len(calls) == 4
    assert not any("ack" in str(x.url) or "confirm" in str(x.url) for x in calls)
    # One invalid request never reaches the client or exposes the capability.
    bad = await invoke_guarded(
        guarded,
        "read_messages",
        {"account": "10000002", "after_position": 0, "before_position": 2},
    )
    assert bad.isError and bad.structuredContent["status"] == 422 and len(calls) == 4


@pytest.mark.asyncio
async def test_stale_reply_no_retry_no_secret_echo():
    calls = []

    def handle(request):
        calls.append(request)
        value = copy.deepcopy(CASES["outputs"]["get_message"])
        value["identity"]["binding_revision"] += 1
        return httpx.Response(200, json=value)

    client = GuardedTransport(
        "http://127.0.0.1:9187", OWNER, IDENTITY, transport=httpx.MockTransport(handle)
    )
    value = await invoke_guarded(client, "get_message", {"message_id": "m1"})
    assert (
        value.isError and value.structuredContent["error"]["code"] == "stale_identity"
    )
    assert len(calls) == 1

    def unavailable(_):
        return httpx.Response(
            409,
            json={"error": {"code": "stale_binding", "message": OWNER, "fields": []}},
        )

    client.local.transport = httpx.MockTransport(unavailable)
    value = await invoke_guarded(client, "get_message", {"message_id": "m1"})
    assert value.structuredContent["error"]["code"] == "stale_binding"
    assert OWNER not in str(value)


@pytest.mark.asyncio
async def test_guarded_tool_inventory_keeps_auth_profile_and_hides_internal_commit():
    client = LocalClient("http://127.0.0.1:9187")
    guarded = GuardedTransport(client.base_url, OWNER, IDENTITY)
    server = create_server(client, guarded)
    listing = await server.request_handlers[ListToolsRequest](
        ListToolsRequest(method="tools/list")
    )
    tools = listing.root.tools
    names = {t.name for t in tools}
    assert {
        "register_account",
        "login_account",
        "view_avatar",
        "update_avatar",
        "view_cover",
        "update_cover",
        "view_nickname",
        "update_nickname",
        "view_signature",
        "update_signature",
        "list_users",
        "list_conversations",
        "get_message",
        "get_context",
        "read_messages",
        "wait_messages",
        "send_message",
        "send_attachment",
        "start_download",
        "get_download",
        "get_operation",
    } <= names
    assert not {"ack_messages", "confirm_presentation", "get_consumption"} & names
    assert all(
        "expected_identity" not in t.inputSchema.get("properties", {}) for t in tools
    )
    assert set(next(t for t in tools if t.name == "update_cover").inputSchema["properties"]) == {
        "base64",
        "path",
        "url",
    }


@pytest.mark.asyncio
async def test_attachment_without_cover_encodes_canonical_null():
    seen = []

    def handle(request):
        body = json.loads(request.content)
        seen.append(body)
        assert "cover" in body and body["cover"] is None
        return httpx.Response(200, json=CASES["outputs"]["send_attachment"])

    client = GuardedTransport(
        "http://127.0.0.1:9187", OWNER, IDENTITY, transport=httpx.MockTransport(handle), features=()
    )
    args = {
        k: v
        for k, v in CASES["inputs"]["send_attachment"].items()
        if k not in {"expected_identity", "cover"}
    }
    reply = await invoke_guarded(client, "send_attachment", args)
    assert not reply.isError
    assert len(seen) == 1
