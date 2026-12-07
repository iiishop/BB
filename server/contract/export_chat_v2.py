"""Deterministic exports: uv run --project server --locked python server/contract/export_chat_v2.py."""

import base64
import copy
import hashlib
import json
from pathlib import Path

from bb_auth_contract import chat_v2 as v2
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation import UserRef, signing_bytes
from bb_server.chat_app_ids import user_id
from pydantic import TypeAdapter

ROOT = Path(__file__).parent
AUTH = {"account": "10000001", "auth_generation": "generation-A-1"}
IDENTITY = {**AUTH, "consumer_id": "consumer-A", "binding_revision": 1}
RETIRED_ROUTES = [
    "/chat/list_users",
    "/chat/send_message",
    "/chat/send_attachment",
    "/chat/read_messages",
    "/chat/wait_messages",
    "/chat/ack_messages",
    "/chat/consumption",
    "/chat/confirm_presentation",
    "/operations/get",
    "/downloads/start",
    "/downloads/get",
    "/events/subscribe",
    "/events/read",
    "/events/wait",
    *["/profile/" + name for name in v2.profile.PROFILE_TOOLS],
]


def schema(*, include_groups=True):
    operations = v2.OPERATIONS if include_groups else v2.BOOTSTRAP | v2.BUSINESS
    errors = v2.ERRORS | v2.GROUP_ERRORS if include_groups else v2.ERRORS
    components = {}

    def model(model):
        result = model.model_json_schema(ref_template="#/components/schemas/{model}")
        for name, value in result.pop("$defs", {}).items():
            assert name not in components or components[name] == value, name
            components[name] = value
        name = result["title"]
        # Pydantic generic titles contain brackets; use deterministic operation-specific roots.
        name = name.replace("[", "_").replace("]", "").replace(", ", "_")
        assert name not in components or components[name] == result, name
        components[name] = result
        return {"$ref": f"#/components/schemas/{name}"}

    error = model(v2.ErrorEnvelope)
    def operations_paths(operations, errors):
        paths = {}
        for name, (path, request, response, status, owner) in operations.items():
            paths[path] = {
                "post": {
                    "operationId": name,
                    "security": [{"consumerOwner": []}] if owner else [],
                    "requestBody": {
                        "required": True,
                        "content": {"application/json": {"schema": model(request)}},
                    },
                    "responses": {
                        str(status): {
                            "description": "Success",
                            "content": {"application/json": {"schema": model(response)}},
                        },
                        **{
                            str(code): {
                                "description": "See x-bb-errors; no input or capability echo",
                                "content": {"application/json": {"schema": error}},
                            }
                            for code in sorted({e[0] for e in errors.values()})
                        },
                    },
                }
            }
        return paths

    paths = operations_paths(operations, errors)
    voice_paths = operations_paths(v2.VOICE_BUSINESS, errors | v2.VOICE_ERRORS)
    return {
        "openapi": "3.1.0",
        "info": {"title": "BB local client guarded chat", "version": v2.VERSION},
        "servers": [{"url": "http://127.0.0.1:9187"}],
        "paths": paths,
        "components": {
            "schemas": components,
            "securitySchemes": {
                "consumerOwner": {
                    "type": "apiKey",
                    "in": "header",
                    "name": v2.OWNER_HEADER,
                    "description": "32 random bytes, unpadded base64url, persisted before enrollment; local consumer capability, never a server credential.",
                    "x-value-schema": TypeAdapter(v2.OwnerKey).json_schema(),
                }
            },
        },
        "x-bb-errors": {
            name: {"status": code, "recovery": recovery}
            for name, (code, recovery) in errors.items()
        },
        "x-bb-voice": {
            "protocol": v2.calls.PROTOCOL,
            "paths": voice_paths,
            "errors": {
                name: {"status": code, "recovery": recovery}
                for name, (code, recovery) in v2.VOICE_ERRORS.items()
            },
        },
        "x-bb-contract": "https://multica.ai/deardeer/docs/a7d6102a-46e5-496c-9c95-25c5dc4bbf55",
        "x-bb-server-readiness": {
            "feature": v2.SERVER_READINESS_FEATURE,
            "server": {"method": "GET", "path": v2.SERVER_READINESS_PATH, "auth": "HTTPBearer"},
            "local": {"method": "POST", "path": v2.BOOTSTRAP["status"][0], "request_field": "include_server_readiness", "field": "server_readiness"},
            "bridge_contract_version": v2.BRIDGE_CONTRACT_VERSION,
            "legacy": "Negotiate the feature when supported by the local client. Emit null for a server without the route. The field may be omitted by legacy local clients.",
            "non_ready": "Wait and recheck any non-ready state or incompatible bridge contract version.",
        },
        "x-bb-local-business-policy": "Only protected /v2 business routes; no unguarded fallback or legacy alias migration.",
        "x-bb-auth-bootstrap": ["/auth/register", "/auth/login"],
        "x-bb-retired-local-routes": RETIRED_ROUTES,
    }


def voice_fixtures():
    caller = {"instance_id": "1" * 64, "user_id": "a" * 32}
    callee = {"instance_id": "2" * 64, "user_id": "b" * 32}
    def peer_address(peer, domain):
        return {
            "peer_user_id": user_id(UserRef.model_validate(peer)),
            "peer_origin": {"instance_id": peer["instance_id"], "domain": domain},
        }

    call_target = {"peer": caller, "call_id": "c" * 32}
    call_status = {
        "call_id": call_target["call_id"],
        "caller": caller,
        "callee": callee,
        **peer_address(caller, "remote.example.net"),
        "state": "ringing",
        "state_version": 1,
        "ice_generation": 0,
        "expires_at": 1767225645.0,
        "selected": False,
        "accepted_here": False,
    }
    call_operation = {
        "operation_id": "call-accept-1",
        "collision": False,
        "call": {
            **call_status,
            "state": "connecting",
            "state_version": 2,
            "selected": True,
            "accepted_here": True,
        },
    }

    def incoming(cursor, status, cid, peer_account):
        domain = "home.example.net" if peer_account is not None else "remote.example.net"
        return {
            "cursor": cursor,
            "event": {
                "event_id": f"voice-event-{cursor}",
                "type": "call.incoming",
                "version": 2,
                "origin_identity": IDENTITY,
                "call": {**status, **peer_address(status["caller"], domain)},
                "conversation": {"type": "direct", "id": cid},
                "peer_account": peer_account,
            },
        }

    bob, cathy = "10000002", "10000003"
    bob_incoming = incoming(
        1,
        {
            **call_status,
            "call_id": "d" * 32,
            "caller": {**caller, "instance_id": callee["instance_id"]},
        },
        direct_id(AUTH["account"], bob),
        bob,
    )
    cathy_incoming = incoming(
        2,
        {**call_status, "call_id": "e" * 32, "caller": {**callee, "user_id": "f" * 32}},
        direct_id(AUTH["account"], cathy),
        cathy,
    )
    download = {
        "cursor": 3,
        "event": {
            "version": 2,
            "event_id": "download-event-3",
            "origin_identity": IDENTITY,
            "type": "download.succeeded",
            "task_id": "synthetic-download",
            "operation_id": "download-one",
            "actual_path": "/synthetic/download.bin",
        },
    }
    pair_id = hashlib.sha256(
        signing_bytes("direct-session", {"users": [caller, callee]})
    ).hexdigest()
    remote_incoming = incoming(4, call_status, "dm:" + pair_id, None)
    cross_conversation = remote_incoming["event"]["conversation"]
    inputs = {
        "read_voice_call": call_target,
        "control_voice_call": {
            **call_target,
            "operation_id": call_operation["operation_id"],
            "action": "accept",
            "state_version": 1,
            "ice_generation": 0,
            "expires_at": call_status["expires_at"],
        },
        "read_voice_call_operation": {
            "peer": caller,
            "operation_id": call_operation["operation_id"],
        },
        "voice_events_read": {"include_calls": True, "peer_account": bob},
        "voice_events_wait": {
            "include_calls": True,
            "conversation": cross_conversation,
        },
    }
    results = {
        "read_voice_call": call_status,
        "control_voice_call": call_operation,
        "read_voice_call_operation": call_operation,
        "voice_events_read": {
            "items": [bob_incoming],
            "next_cursor": 1,
            "has_more": False,
        },
        "voice_events_wait": {
            "items": [download, remote_incoming],
            "next_cursor": 4,
            "has_more": False,
            "reason": "events",
        },
    }
    return {
        "peer_selection": {
            "entries": [bob_incoming, cathy_incoming, download, remote_incoming],
            "remote_account_collision": bob,
            "switch_to_cathy": {
                "input": v2.VoiceEventsRead(
                    expected_identity=v2.ExpectedIdentity(**IDENTITY),
                    include_calls=True,
                    peer_account=cathy,
                ).model_dump(),
                "scanned_cursors": [1, 2, 3, 4],
                "returned_cursors": [2, 3],
                "next_cursor": 4,
            },
            "wait_for_cross_server": {
                "scanned_cursors_by_page": [[1, 2], [3, 4]],
                "continue_after_cursor": 2,
            },
        },
        "inputs": {
            name: request.model_validate(
                {**inputs[name], "expected_identity": IDENTITY}
            ).model_dump()
            for name, (_, request, _, _, _) in v2.VOICE_BUSINESS.items()
        },
        "outputs": {
            name: response.model_validate(
                {"identity": IDENTITY, "result": results[name]}
            ).model_dump()
            for name, (_, _, response, _, _) in v2.VOICE_BUSINESS.items()
        },
    }


def fixtures():
    old = json.loads((ROOT / "chat-cases.json").read_text())
    conversation_id = "group:" + "a" * 32
    inputs = {}
    for name in v2.BUSINESS:
        value = copy.deepcopy(
            (
                old["inputs"]
                | old["internal_inputs"]
                | {
                    "view_cover": {},
                    "update_cover": {
                        "base64": old["inputs"]["send_message"]["content"][1]["source"][
                            "base64"
                        ]
                    },
                    "view_avatar": {},
                    "update_avatar": {
                        "base64": old["inputs"]["send_message"]["content"][1]["source"][
                            "base64"
                        ]
                    },
                    "view_nickname": {},
                    "update_nickname": {"value": "Alice"},
                    "view_signature": {},
                    "update_signature": {"value": "synthetic signature"},
                    "get_consumption": {"account": "10000002"},
                    "get_notifications": {},
                    "set_notifications": {"enabled": False},
                    "notification_changes": {},
                    "list_conversations": {"after_account": "", "limit": 50},
                    "list_unread_mention_groups": {},
                    "list_unread_mentions": {
                        "conversation_id": conversation_id,
                        "before_position": 10,
                        "limit": 1,
                    },
                    "send_group_mention": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "operation_id": "example-group-mention",
                        "content": [
                            {"type": "text", "text": "请 "},
                            {"type": "mention", "account": "10000002"},
                            {"type": "text", "text": " 看图，"},
                            {"type": "mention", "account": "10000003"},
                            {"type": "text", "text": " 回一下"},
                        ],
                    },
                    "get_message": {"message_id": "m1"},
                    "recall_message": {
                        "conversation": {"type": "direct", "id": "dm:10000001:10000002"},
                        "message_id": "m1",
                    },
                    "read_group_announcements": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "command": {"action": "list"},
                    },
                    "publish_group_announcement": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "command": {
                            "action": "publish",
                            "operation_id": "example-announcement-publish",
                            "markdown": "## Weekly update",
                        },
                    },
                    "update_group_announcement": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "command": {
                            "action": "update",
                            "announcement_id": "announcement-example",
                            "operation_id": "example-announcement-update",
                            "markdown": "## Weekly update (edited)",
                        },
                    },
                    "delete_group_announcement": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "command": {
                            "action": "delete",
                            "announcement_id": "announcement-example",
                            "operation_id": "example-announcement-delete",
                        },
                    },
                    "stage_group_announcement_image": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "filename": "announcement.png",
                        "mime_type": "image/png",
                        "base64": old["inputs"]["send_message"]["content"][1]["source"]["base64"],
                    },
                    "read_group_announcement_image": {
                        "conversation": {"type": "group", "id": conversation_id},
                        "announcement_id": "announcement-example",
                        "media_id": "announcement-image",
                        "variant": "original",
                    },
                    "get_context": {
                        "message_id": "m1",
                        "before_limit": 10,
                        "after_limit": 10,
                    },
                    "list_unread_replies": {"conversation_id": "dm:10000001:10000002"},
                    "list_direct_replies": {"original_message_id": "m1"},
                    "send_reply": {
                        "conversation": {"type": "direct", "id": "dm:10000001:10000002"},
                        "reply_to_message_id": "m1",
                        "operation_id": "example-reply-1",
                        "content": [{"type": "text", "text": "quoted reply"}],
                    },
                }
            )[name]
        )
        value.pop("consumer_session", None)
        value["expected_identity"] = IDENTITY
        inputs[name] = value
    inputs.update(
        {
            "negotiate": {"supported_versions": [2]},
            "status": {},
            "consumer_create": {"expected_auth": AUTH, "session_id": "session-one"},
            "consumer_get": {"expected_auth": AUTH, "consumer_id": "consumer-A"},
            "consumer_bind": {
                "expected_auth": AUTH,
                "consumer_id": "consumer-A",
                "expected_binding_revision": 1,
                "session_id": "session-two",
            },
        }
    )
    inputs["ack_messages"]["through_position"] = 1
    inputs["wait_messages"]["seen_position"] = 0
    inputs["events_wait"]["after_cursor"] = 0
    inputs["get_download"]["task_id"] = "task-one"
    binding = {
        "identity": IDENTITY,
        "session_id": "session-one",
        "active": True,
    }
    message = old["visible_message"]["message"]
    sent_message = {
        **message,
        "id": "sent-message",
        "sender_account": AUTH["account"],
        "target_account": "10000002",
        "content": [
            {"type": "text", "text": "before"},
            {"type": "image", "media_id": "uploaded-image"},
            {"type": "text", "text": "after"},
        ],
    }
    page = {"items": [old["visible_message"]], "next_position": 1, "has_more": False}
    download = {
        "task_id": "task-one",
        "operation_id": "example-download-1",
        "origin_identity": IDENTITY,
        "status": "pending",
        "planned_path": "/synthetic/pending-file",
        "actual_path": None,
        "error_code": None,
    }
    event = {
        "version": 2,
        "event_id": "event-one",
        "origin_identity": IDENTITY,
        "type": "message.available",
        "conversation": {"type": "direct", "id": "dm:10000001:10000002"},
        "peer_account": "10000002",
        "position": 1,
    }
    event_page = {
        "items": [{"cursor": 1, "event": event}],
        "next_cursor": 1,
        "has_more": False,
    }
    context = {
        "peer_account": "10000002",
        "anchor_message_id": message["id"],
        "range": {
            "start_position": message["position"],
            "end_position": message["position"],
        },
        "before_has_more": False,
        "after_has_more": False,
        "missing_positions": [],
        "missing_truncated": False,
        "reply_relations": "unsupported",
    }
    for name in ["get_message", "get_context"]:
        inputs[name]["message_id"] = message["id"]
    for name, field in [
        ("list_direct_replies", "original_message_id"),
        ("send_reply", "reply_to_message_id"),
    ]:
        inputs[name][field] = message["id"]
    sent_reply = {
        **sent_message,
        "id": "sent-reply",
        "position": message["position"] + 1,
        "content": inputs["send_reply"]["content"],
        "reply_to": {
            "message_id": message["id"],
            "sender_account": message["sender_account"],
            "sender_username": "Bob",
            "preview": "Original message",
        },
    }
    direct_reply = {
        key: value for key, value in sent_reply.items() if key != "target_account"
    } | {"sender_username": "Alice"}
    own_original = {**message, "id": "own-example-message",
                    "sender_account": AUTH["account"], "target_account": "10000002"}
    incoming_reply = {
        **direct_reply,
        "id": "received-reply",
        "sender_account": "10000002",
        "sender_username": "Bob",
        "reply_to": {
            "message_id": own_original["id"],
            "sender_account": AUTH["account"],
            "sender_username": "Alice",
            "preview": own_original["content"][0]["text"],
        },
    }
    cover = {
        "cover_url": f"/covers/{AUTH['account']}",
        "cover_version": "sha256-"
        + hashlib.sha256(
            base64.b64decode(inputs["update_cover"]["base64"], validate=True)
        ).hexdigest(),
    }
    results = {
        "view_cover": {
            **cover,
            "account": AUTH["account"],
            "mime_type": "image/png",
            "data": inputs["update_cover"]["base64"],
            "is_default": False,
        },
        "update_cover": cover,
        "get_notifications": {"enabled": True, "revision": 1, "skip_source_through": 0},
        "set_notifications": {
            "enabled": False,
            "revision": 2,
            "skip_source_through": 0,
        },
        "notification_changes": {
            "deferred": [],
            "settings": {"enabled": True, "revision": 1, "skip_source_through": 0},
            "items": [],
            "next_cursor": 0,
            "through_cursor": 0,
            "has_more": False,
        },
        "view_avatar": {
            "account": AUTH["account"],
            "mime_type": "image/png",
            "data": inputs["update_avatar"]["base64"],
            "avatar_version": "synthetic-1",
        },
        "update_avatar": {
            "avatar_url": "/avatars/10000001.png",
            "avatar_version": "synthetic-1",
        },
        "view_nickname": {"account": AUTH["account"], "username": "Alice"},
        "update_nickname": {"account": AUTH["account"], "username": "Alice"},
        "view_signature": {"account": AUTH["account"], "signature": None},
        "update_signature": {
            "account": AUTH["account"],
            "signature": "synthetic signature",
        },
        "list_conversations": {
            "items": [
                {
                    "peer_account": "10000002",
                    "last_message": message,
                    "last_activity_at": message["created_at"],
                    "latest_position": message["position"],
                    "consumed_through": 0,
                    "unconsumed_positions": message["position"],
                    "conversation": {"type": "direct", "id": "dm:10000001:10000002"},
                    "display_name": "Bob",
                    "incoming_unread": 1,
                    "latest_unread": {
                        "message_id": message["id"],
                        "sender_account": message["sender_account"],
                        "position": message["position"],
                        "created_at": message["created_at"],
                        "text": "preview",
                        "truncated": False,
                    },
                }
            ],
            "next_cursor": None,
        },
        "get_message": {"item": old["visible_message"], "missing_media_ids": []},
        "get_context": {
            **context,
            "items": [old["visible_message"]],
            "missing_media_ids": [],
        },
        "list_users": {"items": [], "next_cursor": None},
        "list_unread_replies": {
            "items": [{"reply": incoming_reply, "original": own_original}],
            "next_cursor": None,
        },
        "list_direct_replies": {"items": [direct_reply], "next_cursor": None},
        "send_reply": sent_reply,
        "send_message": sent_message,
        "send_attachment": {
            **sent_message,
            "id": "sent-attachment",
            "kind": "attachment",
            "content": None,
            "attachment": {
                "media_id": "media-one",
                "media_type": "document",
                "filename": "example.pdf",
                "mime_type": "application/pdf",
                "byte_size": 10,
            },
        },
        "read_messages": page,
        "wait_messages": {**page, "reason": "messages"},
        "ack_messages": {"consumed_through": 1},
        "confirm_presentation": {"confirmed_receipt_ids": ["example-receipt"]},
        "get_consumption": {"consumed_through": 1},
        "start_download": download,
        "get_download": download,
        "get_operation": {
            "operation_id": "example-send-1",
            "kind": "message",
            "status": "succeeded",
            "message": sent_message,
        },
        "events_subscribe": {
            "peer_account": "10000002",
            "conversation": {"type": "direct", "id": "dm:10000001:10000002"},
            "discover": False,
        },
        "events_read": event_page,
        "events_wait": {**event_page, "reason": "events"},
    }
    target = {"conversation": {"type": "group", "id": conversation_id}}
    profile = {
        **target,
        "group_number": "10000002",
        "name": "Synthetic group",
        "description": "",
        "avatar_url": "/avatars/group.png",
        "avatar_version": "v1",
        "status": "active",
    }
    notice = {
        "id": "notice-1",
        "type": "group_invitation",
        "title": "Join group",
        "text": "A synthetic invitation",
        "created_at": "2026-01-01T00:00:00Z",
        "read": False,
        "state": "pending",
        "actions": [{"id": "accept", "label": "Accept", "available": True}],
        "link": {"type": "group", "id": "10000002"},
    }
    group_inputs = {
        "create_group": {"operation_id": "create-example", "name": profile["name"]},
        "find_group": {"group_number": profile["group_number"]},
        "update_group": {**target, "allow_member_invites": True},
        "list_directory": {},
        "list_group_members": target,
        "invite_to_group": {**target, "accounts": ["10000002"]},
        "apply_to_group": target,
        "leave_group": target,
        "remove_group_member": {**target, "account": "10000002"},
        "dissolve_group": target,
        "list_notices": {"filter": "pending"},
        "mark_notice_read": {"notification_id": notice["id"]},
        "execute_notice_action": {"notification_id": notice["id"], "action_id": "accept"},
    }
    inputs.update({name: {**body, "expected_identity": IDENTITY}
                   for name, body in group_inputs.items()})
    results.update({
        "recall_message": {
            "message_id": "m1",
            "recall": {
                "recalled_by": "a" * 64,
                "recalled_by_name": "Example",
                "recalled_at": "2026-01-01T00:00:00Z",
            },
            "reedit_until": "2026-01-01T00:01:00Z",
        },
        "read_group_announcements": {"type": "page", "items": [], "next_cursor": None},
        "stage_group_announcement_image": {
            "media_id": "announcement-image",
            "media_type": "image",
            "filename": "announcement.png",
            "mime_type": "image/png",
            "byte_size": len(base64.b64decode(inputs["stage_group_announcement_image"]["base64"], validate=True)),
            "cover_media_id": None,
        },
        "read_group_announcement_image": {
            "mime_type": "image/png",
            "base64": inputs["stage_group_announcement_image"]["base64"],
        },
        "publish_group_announcement": {
            "type": "announcement",
            "announcement": {
                "id": "announcement-example",
                "markdown": inputs["publish_group_announcement"]["command"]["markdown"],
                "created_at": "2026-01-01T00:00:00Z",
                "updated_at": "2026-01-01T00:00:00Z",
                "images": [],
            },
        },
        "delete_group_announcement": {
            "type": "deleted",
            "announcement_id": "announcement-example",
        },
        "create_group": {**profile, "role": "owner", "can_invite": True},
        "find_group": profile,
        "update_group": {**profile, "allow_member_invites": True},
        "list_directory": {"items": [], "next_cursor": None},
        "list_group_members": {"items": [], "next_cursor": None},
        "invite_to_group": {"request_ids": ["request-1"]},
        "apply_to_group": {"request_ids": ["request-1"]},
        "leave_group": profile,
        "remove_group_member": profile,
        "dissolve_group": {**profile, "status": "dissolved"},
        "list_notices": {"items": [notice], "next_cursor": None, "unread_count": 1,
                         "pending_count": 1},
        "mark_notice_read": {**notice, "read": True},
        "execute_notice_action": {**notice, "state": "processed", "actions": []},
    })
    results["update_group_announcement"] = {
        "type": "announcement",
        "announcement": {
            **results["publish_group_announcement"]["announcement"],
            "markdown": inputs["update_group_announcement"]["command"]["markdown"],
            "updated_at": "2026-01-01T01:00:00Z",
        },
    }
    results["list_unread_mention_groups"] = {
        "items": [
            {"conversation_id": conversation_id, "display_name": profile["name"],
             "unread_mention_count": 2, "unread_reply_count": 1}
        ],
        "next_cursor": None,
    }
    results["list_unread_mentions"] = {
        "items": [{
            "message_id": "mention-message-9",
            "position": 9,
            "sender_account": "10000002",
            "sender_username": "Example",
            "created_at": "2026-01-01T00:00:00Z",
            "content": [{"type": "text", "text": "@ Example"}],
        }],
        "next_cursor": 9,
    }
    results["send_group_mention"] = {
        "id": "example-mention",
        "position": 11,
        "created_at": "2026-01-01T00:00:00Z",
        "conversation": target["conversation"],
        "sender_account": "10000001",
        "sender_username": "Example sender",
        "kind": "body",
        "content": [{"type": "text", "text": "请 @小林 看图，@小陈 回一下"}],
        "attachment": None,
    }
    outputs = {
        name: {"identity": IDENTITY, "result": value} for name, value in results.items()
    }
    outputs.update(
        {
            "negotiate": {
                "selected_version": 2,
                "contract": v2.VERSION,
                "owner_header": v2.OWNER_HEADER,
            },
            "status": {"protocol_version": 2, "auth": AUTH},
            "consumer_create": binding,
            "consumer_get": binding,
            "consumer_bind": {
                **binding,
                "identity": {**IDENTITY, "binding_revision": 2},
                "session_id": "session-two",
            },
        }
    )
    invalid = []
    for name in v2.BUSINESS | v2.GROUP_BUSINESS:
        body = copy.deepcopy(inputs[name])
        body.pop("expected_identity")
        invalid.append(
            {"id": name + "-missing-identity", "operation": name, "input": body}
        )
    for field, value in [
        ("auth_generation", ""),
        ("consumer_id", ""),
        ("binding_revision", 0),
        ("binding_revision", True),
        ("binding_revision", "1"),
        ("account", "10000002x"),
    ]:
        body = copy.deepcopy(inputs["ack_messages"])
        body["expected_identity"][field] = value
        invalid.append(
            {
                "id": "identity-" + field + "-" + str(value),
                "operation": "ack_messages",
                "input": body,
            }
        )
    for extra in ["consumer_session", "token", "expected_account"]:
        body = copy.deepcopy(inputs["send_message"])
        body[extra] = "synthetic-rejected"
        invalid.append(
            {"id": "extra-" + extra, "operation": "send_message", "input": body}
        )
    invalid.extend(
        {
            "id": case,
            "operation": "send_group_mention",
            "input": {**inputs["send_group_mention"], **changes},
        }
        for case, changes in [
            ("mention-needs-account", {"content": [{"type": "text", "text": "@example"}]}),
            ("mention-invalid-account", {"content": [{"type": "mention", "account": "example"}]}),
            ("mention-legacy-form", {
                "mentioned_accounts": ["10000002"],
                "content": [{"type": "text", "text": "@example"}],
            }),
            ("mention-group-only", {"conversation": {"type": "direct", "id": "dm:10000001:10000002"}}),
        ]
    )
    invalid += [
        {
            "id": "history-exclusive-boundaries",
            "operation": "read_messages",
            "input": {
                **inputs["read_messages"],
                "after_position": 0,
                "before_position": 2,
            },
        },
        {
            "id": "context-budget",
            "operation": "get_context",
            "input": {**inputs["get_context"], "before_limit": 50},
        },
        {
            "id": "unsafe-message-id",
            "operation": "get_message",
            "input": {**inputs["get_message"], "message_id": "../other"},
        },
    ]
    for case_id, fields in [
        ("empty", {}),
        ("two-selectors", {"peer_account": "10000002", "discover": True}),
        ("self", {"peer_account": "10000001"}),
        ("group", {"conversation": {"type": "group", "id": "group:test"}}),
        (
            "noncanonical",
            {"conversation": {"type": "direct", "id": "dm:10000002:10000001"}},
        ),
        ("foreign", {"conversation": {"type": "direct", "id": "dm:10000002:10000003"}}),
        ("discover-not-bool", {"discover": 1}),
    ]:
        invalid.append(
            {
                "id": "subscription-" + case_id,
                "operation": "events_subscribe",
                "input": {"expected_identity": IDENTITY, **fields},
            }
        )
    for case_id, fields in [
        ("unknown-order", {"order": "random"}),
        ("null-order", {"order": None}),
        ("null-unread", {"unread_only": None}),
        ("mixed-cursor", {"after_account": "10000002", "order": "recent"}),
    ]:
        invalid.append(
            {
                "id": "conversation-" + case_id,
                "operation": "list_conversations",
                "input": {"expected_identity": IDENTITY, **fields},
            }
        )
    return {
        "query_revision": "dea474-query-v1",
        "multichat_subscriptions": [
            {"peer_account": "10000002"},
            {"conversation": {"type": "direct", "id": "dm:10000001:10000002"}},
            {"discover": True},
        ],
        "query_pagination": [
            {
                "request": {"limit": 2},
                "positions": [1, 2],
                "next_position": 2,
                "has_more": True,
            },
            {
                "request": {"after_position": 2, "limit": 2},
                "positions": [3, 4],
                "next_position": 4,
                "has_more": True,
            },
            {
                "request": {"before_position": 4, "limit": 2},
                "positions": [2, 3],
                "next_position": 2,
                "has_more": True,
            },
            {
                "request": {"before_position": 2, "limit": 2},
                "positions": [1],
                "next_position": 1,
                "has_more": False,
            },
            {
                "request": {"before_position": 1, "limit": 2},
                "positions": [],
                "next_position": 1,
                "has_more": False,
            },
            {
                "request": {"after_position": 6, "limit": 2},
                "positions": [],
                "next_position": 6,
                "has_more": False,
            },
        ],
        "version": v2.VERSION,
        "retired_local_routes": [
            {"path": path, "status": 404} for path in RETIRED_ROUTES
        ],
        "synthetic_only": True,
        "voice": voice_fixtures(),
        "owner_header": {"name": v2.OWNER_HEADER, "value": "A" * 43},
        "inputs": {
            n: v2.OPERATIONS[n][1]
            .model_validate(v)
            .model_dump(
                exclude_unset=n in {"update_avatar", "status"},
                exclude={"conversation"}
                if n
                in {
                    "send_message",
                    "send_attachment",
                    "read_messages",
                    "wait_messages",
                    "ack_messages",
                    "get_consumption",
                }
                else None,
            )
            for n, v in inputs.items()
        },
        "outputs": {
            n: v2.OPERATIONS[n][2]
            .model_validate(v)
            .model_dump(
                exclude_unset=n == "status",
                exclude={"result": {"business_notices"}}
                if n == "notification_changes"
                else None
            )
            for n, v in outputs.items()
        },
        "invalid_inputs": invalid,
        "errors": {
            n: {
                "status": s,
                "body": {
                    "error": {
                        "code": n,
                        "message": "Synthetic contract error",
                        "fields": [],
                    }
                },
            }
            for n, (s, _) in (v2.ERRORS | v2.GROUP_ERRORS).items()
        },
        "semantic_cases": [
            {
                "id": "consumer-isolation",
                "given": "A confirmed and ACKed 2; B has zero receipts",
                "operation": "ack_messages",
                "expect": {"status": 409, "code": "consumption_gap", "b_cursor": 0},
            },
            {
                "id": "aba-auth",
                "given": "A to B to A or same-account login; old identity",
                "operation": "send_message",
                "expect": {"status": 409, "code": "stale_identity", "new_sends": 0},
            },
            {
                "id": "competing-bind",
                "given": "two owner processes bind with revision 1",
                "operation": "consumer_bind",
                "expect": {"successes": 1, "conflicts": 1, "code": "stale_binding"},
            },
            {
                "id": "wrong-owner",
                "given": "known consumer ID with another owner capability",
                "operation": "consumer_get",
                "expect": {
                    "status": 409,
                    "code": "stale_binding",
                    "disclosed_bindings": 0,
                },
            },
            {
                "id": "receipt-loss-restart",
                "given": "successful send; local reply lost; client restarted; explicit rebind",
                "operation": "get_operation",
                "expect": {"status": 200, "same_operation_id": True, "new_sends": 0},
            },
            {
                "id": "no-legacy-receipt-inheritance",
                "given": "synthetic identity-less receipts exist; new consumer has no own confirmations",
                "operation": "ack_messages",
                "expect": {
                    "status": 409,
                    "code": "consumption_gap",
                    "inherited_cursor": False,
                },
            },
        ],
    }


def export():
    for name, value in [
        ("chat-v2-openapi.json", schema()),
        ("chat-v2-group-openapi.json", schema(include_groups=True)),
        ("chat-v2-cases.json", fixtures()),
    ]:
        (ROOT / name).write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    export()
