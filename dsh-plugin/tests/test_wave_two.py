"""Wire-level plugin checks against the locked DEA-639 response and request models."""

import base64
import hashlib
import json
from pathlib import Path

import httpx
import pytest
from bb_auth_contract import chat_v2 as v2
from bb_auth_contract import space, space_federation
from guarded_fixture import IDENTITY, OWNER
from pydantic import ValidationError

from bb_dsh_plugin.guarded import GuardedTransport, invoke_guarded
from bb_dsh_plugin.space_tools import invoke_space

CASES = json.loads(
    (Path(__file__).parents[2] / "server/contract/chat-v2-cases.json").read_text()
)
NUMBER = "10000002"
REMOTE = {"instance_id": "b" * 64, "user_id": "2" * 32}
LOCAL = {"instance_id": "a" * 64, "user_id": "2" * 32}
GROUP = {"instance_id": "b" * 64, "group_id": "group:" + "1" * 32}
POST = {"instance_id": "b" * 64, "post_id": "post-1"}
DIRECT = {"type": "direct", "id": "dm:" + "a" * 64}
OPS = v2.BUSINESS | v2.GROUP_BUSINESS


def client(handle):
    return GuardedTransport(
        "http://127.0.0.1", OWNER, IDENTITY, transport=httpx.MockTransport(handle)
    )


def candidate(ref, label, conversation):
    return {
        "ref": ref,
        "number": NUMBER,
        "name": "Candidate",
        "conversation": conversation,
        "origin": {"instance_id": ref["instance_id"], "domain": None},
        "source_label": label,
        "short_instance_id": ref["instance_id"][:4],
        "stale": False,
    }


def request_for(request, name):
    path, model, _, _, _ = OPS[name]
    assert request.url.path == path and request.headers[v2.OWNER_HEADER] == OWNER
    parsed = model.model_validate_json(request.content)
    assert parsed.expected_identity.model_dump() == IDENTITY
    return parsed.model_dump(
        mode="json", exclude_unset=True, exclude={"expected_identity"}
    )


def response(body, status=200, *, identity=IDENTITY):
    return httpx.Response(status, json={"identity": identity, "result": body})


def negotiate(request, features):
    assert v2.OWNER_HEADER not in request.headers
    v2.Negotiate.model_validate_json(request.content)
    return httpx.Response(
        200,
        json={
            "selected_version": 2,
            "contract": v2.VERSION,
            "owner_header": v2.OWNER_HEADER,
            "features": features,
        },
    )


@pytest.mark.parametrize("multiple,incomplete", [(True, False), (False, True)])
async def test_number_collision_or_incomplete_directory_never_dispatches(
    multiple, incomplete
):
    calls = []
    candidates = [candidate(REMOTE, "未命名 bbbb", DIRECT)]
    if multiple:
        candidates.append(candidate(LOCAL, "本服", None))
    directory = {
        "candidates": candidates,
        "multiple": multiple,
        "incomplete": incomplete,
        "unavailable": [{"instance_id": "c" * 64, "domain": None}]
        if incomplete
        else [],
    }

    def handle(request):
        calls.append(request.url.path)
        if request.url.path == "/v2/protocol/negotiate":
            return negotiate(request, ["directory_refs"])
        assert request_for(request, "list_users")["number"] == NUMBER
        return response(directory)

    value = await invoke_guarded(
        client(handle),
        "send_message",
        {
            "target_account": NUMBER,
            "operation_id": "send-1",
            "content": [{"type": "text", "text": "Hello"}],
        },
    )
    assert value.isError and value.structuredContent["status"] == 409
    assert value.structuredContent["error"]["code"] == (
        "ambiguous_number" if multiple else "directory_incomplete"
    )
    assert {key: value.structuredContent[key] for key in directory} == directory
    assert calls == ["/v2/protocol/negotiate", "/v2/chat/list_users"]


@pytest.mark.parametrize("ref", [REMOTE, GROUP], ids=["private", "group"])
async def test_full_ref_routes_inline_image_files_and_video_cover(ref):
    attachment = CASES["inputs"]["send_attachment"]
    send = CASES["inputs"]["send_message"]
    calls = []

    def handle(request):
        operation = request.url.path.rsplit("/", 1)[1]
        calls.append(operation)
        data = request_for(request, operation)
        assert data["target_ref"] == ref
        assert "target_account" not in data and "conversation" not in data
        if operation == "send_message":
            assert [part["type"] for part in data["content"]] == ["text", "image"]
        else:
            assert data["cover"]["mime_type"] == "image/png"
        return response(CASES["outputs"][operation]["result"])

    plugin = client(handle)
    for op, original in [("send_message", send), ("send_attachment", attachment)]:
        args = {
            key: value
            for key, value in original.items()
            if key not in {"target_account", "expected_identity"}
        }
        args["target_ref"] = ref
        if op == "send_message":
            args["content"] = args["content"][:2]
        else:
            args["cover"] = send["content"][1]["source"]
        value = await invoke_guarded(plugin, op, args)
        assert not value.isError, value.structuredContent
    assert calls == ["send_message", "send_attachment"]


async def test_group_resolution_preserves_distinct_server_refs():
    group_a = {**GROUP, "instance_id": LOCAL["instance_id"]}
    conversation = {"type": "group", "id": GROUP["group_id"]}
    directory = {
        "candidates": [
            candidate(GROUP, "伙伴服", conversation),
            candidate(group_a, "本服", conversation),
        ],
        "multiple": True,
        "incomplete": False,
        "unavailable": [],
    }

    def handle(request):
        if request.url.path == "/v2/protocol/negotiate":
            return negotiate(request, ["directory_refs"])
        if request.url.path == "/v2/groups/find":
            assert request_for(request, "find_group") == {
                "group_number": NUMBER,
                "federation": True,
            }
            return response(directory)
        assert request_for(request, "list_group_members") == {
            "group_ref": GROUP,
            "cursor": "next",
            "after_account": "",
            "limit": 50,
        }
        return response({"items": [], "next_cursor": None})

    plugin = client(handle)
    found = await invoke_guarded(plugin, "find_group", {"group_number": NUMBER})
    assert not found.isError and found.structuredContent == directory
    members = await invoke_guarded(
        plugin, "list_group_members", {"group_ref": GROUP, "cursor": "next"}
    )
    assert not members.isError


async def test_source_ref_media_download_reports_cold_device_then_recovery():
    source = {
        "instance_id": REMOTE["instance_id"],
        "conversation": DIRECT,
        "message_id": "video-1",
        "media_id": "cover-1",
    }
    task = CASES["outputs"]["start_download"]["result"] | {
        "source_ref": source,
        "origin_identity": IDENTITY,
    }
    retry = task | {"task_id": "task-retry", "operation_id": "download-retry"}

    def handle(request):
        if request.url.path == "/v2/downloads/start":
            parsed = request_for(request, "start_download")
            assert parsed["source_ref"] == source
            assert parsed["operation_id"] in {
                task["operation_id"],
                retry["operation_id"],
            }
            return response(
                retry if parsed["operation_id"] == retry["operation_id"] else task, 202
            )
        task_id = request_for(request, "get_download")["task_id"]
        if task_id == task["task_id"]:
            return response(
                task | {"status": "failed", "error_code": "sender_server_offline"}
            )
        assert task_id == retry["task_id"]
        return response(
            retry | {"status": "succeeded", "actual_path": "/synthetic/cover.png"}
        )

    plugin = client(handle)
    args = {
        "operation_id": task["operation_id"],
        "media_id": "cover-1",
        "source_ref": source,
    }
    bad = await invoke_guarded(plugin, "start_download", {**args, "media_id": "other"})
    assert bad.isError and bad.structuredContent["status"] == 422
    start = await invoke_guarded(plugin, "start_download", args)
    assert not start.isError and start.structuredContent["source_ref"] == source
    failed = await invoke_guarded(plugin, "get_download", {"task_id": task["task_id"]})
    assert failed.structuredContent["error_code"] == "sender_server_offline"
    assert failed.structuredContent["error_message"] == "暂不可下载（发件服务器离线）"
    restarted = await invoke_guarded(
        plugin,
        "start_download",
        {
            **args,
            "operation_id": retry["operation_id"],
        },
    )
    assert (
        not restarted.isError
        and restarted.structuredContent["task_id"] == retry["task_id"]
    )
    restored = await invoke_guarded(
        plugin, "get_download", {"task_id": retry["task_id"]}
    )
    assert restored.structuredContent["actual_path"] == "/synthetic/cover.png"


async def test_download_wrong_consumer_and_offline_http_error_are_fenced():
    task = CASES["outputs"]["get_download"]["result"]

    def handle(request):
        if request.url.path == "/v2/downloads/get":
            request_for(request, "get_download")
            return response(
                task | {"origin_identity": IDENTITY | {"consumer_id": "other"}}
            )
        request_for(request, "start_download")
        return httpx.Response(
            503,
            json={
                "error": {
                    "code": "sender_server_offline",
                    "message": "private details",
                    "fields": [],
                },
            },
        )

    plugin = client(handle)
    wrong = await invoke_guarded(plugin, "get_download", {"task_id": task["task_id"]})
    assert (
        wrong.isError and wrong.structuredContent["error"]["code"] == "stale_identity"
    )
    offline = await invoke_guarded(
        plugin,
        "start_download",
        {
            "operation_id": task["operation_id"],
            "media_id": "the-cover",
        },
    )
    assert offline.isError and offline.structuredContent["status"] == 503
    assert (
        offline.structuredContent["error"]["message"] == "暂不可下载（发件服务器离线）"
    )
    assert "private details" not in offline.model_dump_json()


async def test_space_refs_lock_projection_and_keep_explicit_owner_bound_mutations():
    author = {"user": REMOTE, "username": "Author"}
    original = {**POST, "post_id": "original"}
    card = {
        "post": POST,
        "author": author,
        "published_at": "2026-12-06",
        "visibility": "public",
        "following": True,
        "version": 1,
        "access": "readable",
        "text": "Visible repost",
        "images": [],
        "liked": False,
        "like_count": 0,
        "reference": original,
    }
    comment = {
        "post": POST,
        "comment": {**POST, "comment_id": "comment-2"},
        "author": author,
        "root_id": "comment-1",
        "reply_to": "comment-1",
        "created_at": "2026-12-06",
        "text": "Reply",
    }
    image = b"\x89PNG\r\n\x1a\nsynthetic-space-image"
    steps = [
        (
            "list_posts",
            {"cursor": "page-1"},
            {
                "items": [
                    {
                        **card,
                        "reference_preview": {
                            "access": "restricted",
                            "message": None,
                            "text": "hidden",
                            "images": [],
                        },
                    },
                    {
                        "post": original,
                        "author": author,
                        "published_at": "2026-12-05",
                        "visibility": "followers",
                        "access": "followers_only",
                        "can_follow": True,
                    },
                ],
                "next_cursor": "page-2",
                "partial": True,
            },
        ),
        (
            "get_post",
            {"post": POST},
            {
                "items": [
                    {
                        **card,
                        "reference_preview": {
                            "access": "readable",
                            "message": None,
                            "text": "restored",
                            "images": [],
                        },
                    }
                ]
            },
        ),
        (
            "get_follow",
            {"author": REMOTE},
            {"author": REMOTE, "following": False, "revision": 3},
        ),
        (
            "set_follow",
            {"author": REMOTE, "operation_id": "follow", "following": True},
            {"author": REMOTE, "following": True, "revision": 4},
        ),
        (
            "set_follow",
            {"author": REMOTE, "operation_id": "unfollow", "following": False},
            {"author": REMOTE, "following": False, "revision": 5},
        ),
        (
            "set_like",
            {"post": POST, "operation_id": "like", "liked": True},
            {"post": POST, "liked": True},
        ),
        (
            "create_comment",
            {"post": POST, "operation_id": "root", "text": "Root"},
            {
                **comment,
                "root_id": "comment-1",
                "comment": {**POST, "comment_id": "comment-1"},
                "reply_to": None,
                "text": "Root",
            },
        ),
        (
            "create_comment",
            {
                "post": POST,
                "operation_id": "reply",
                "reply_to": "comment-1",
                "text": "Reply",
            },
            comment,
        ),
        (
            "list_comments",
            {
                "post": POST,
                "root_id": "comment-1",
                "after": ["2026-12-05", "comment-3"],
            },
            {"items": [comment], "next_cursor": None},
        ),
        (
            "repost",
            {"original": POST, "operation_id": "repost", "visibility": "private"},
            {"original": POST, "post": {**POST, "instance_id": LOCAL["instance_id"]}},
        ),
        (
            "get_image",
            {"post": POST, "image_id": "image-1", "variant": "thumb"},
            {
                "post": POST,
                "image_id": "image-1",
                "variant": "thumb",
                "digest": hashlib.sha256(image).hexdigest(),
                "mime_type": "image/png",
                "base64": base64.b64encode(image).decode(),
            },
        ),
    ]
    expected = iter(steps)

    def handle(request):
        action, args, outcome = next(expected)
        assert request.url.path == "/v2/space/federation/" + action
        assert request.headers[v2.OWNER_HEADER] == OWNER
        body = json.loads(request.content)
        assert body.pop("expected_identity") == IDENTITY
        wire = space_federation.CLIENT[action][0]
        assert (
            wire.model_validate_json(json.dumps(body)).model_dump(
                exclude_unset=True, mode="json"
            )
            == args
        )
        reply = response(outcome)
        try:
            space.LocalResult[space_federation.CLIENT[action][1]].model_validate_json(
                reply.content
            )
        except ValidationError as error:
            raise AssertionError(action) from error
        return reply

    plugin = client(handle)
    for action, args, _ in steps:
        value = await invoke_space(plugin, "space_federated_" + action, args)
        assert not value.isError, (action, value.structuredContent)
        if action == "list_posts":
            assert "hidden" not in value.model_dump_json()
            assert (
                value.structuredContent["items"][0]["reference_preview"]["message"]
                == "原帖收紧了可见范围"
            )
            assert "text" not in value.structuredContent["items"][1]
        elif action == "get_post":
            assert (
                value.structuredContent["items"][0]["reference_preview"]["text"]
                == "restored"
            )
        elif action == "get_image":
            assert value.content[0].type == "image"
    with pytest.raises(StopIteration):
        next(expected)
