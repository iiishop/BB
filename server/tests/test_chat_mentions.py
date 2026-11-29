import io
import sqlite3

import pytest
import test_chat
from bb_auth_contract.chat_alerts import LIST_PATH, SEEN_PATH, SUMMARY_PATH
from bb_auth_contract.mentions import DETAIL_PATH
from fastapi.testclient import TestClient
from PIL import Image

from bb_server.app import create_app
from bb_server.chat_alerts import record_reply
from bb_server.chat_store import (
    create_group_conversation,
    group_ref,
    set_group_membership,
)
from bb_server.storage import connection

chat = test_chat.chat

NOW = "2026-11-28T12:00:00.000Z"


def make_group(path, owner, number, name, *members):
    with connection(path, write=True) as db:
        group = create_group_conversation(db, owner[0], number, name, "", NOW)
        for member in members:
            set_group_membership(db, group, member[0], True, NOW)
    return group


def test_mentions_scope_paging_exact_clear_and_restart(chat):
    api, path, (owner, recipient, other) = chat
    group = make_group(path, owner, "10000001", "Visible", recipient, other)
    second = make_group(path, owner, "10000002", "Also visible", recipient)
    hidden = make_group(path, other, "10000003", "Hidden", owner)

    def post(route, who, **body):
        response = api.post(route, headers=who[1], json=body)
        assert response.status_code == 200, response.text
        return response.json()

    def send(nonce, conversation_id, *accounts):
        return post(
            "/messages",
            owner,
            conversation=group_ref(conversation_id),
            client_nonce=nonce,
            content=[{"type": "text", "text": "@ same nickname"}],
            mentioned_accounts=list(accounts),
        )

    # Emulate a v11 database with an existing group message and operation digest.
    legacy_request = {
        "conversation": group_ref(group),
        "client_nonce": "historical",
        "content": [{"type": "text", "text": "@ same nickname"}],
    }
    historical = post("/messages", owner, **legacy_request)
    with sqlite3.connect(path) as db:
        db.execute("DROP TABLE chat_replies")
        db.execute("DROP TABLE chat_unread_alerts")
        for table in (
            "chat_app_alerts",
            "chat_app_archive_media",
            "chat_app_group_archive",
            "chat_app_dm_media",
            "chat_app_dm_uploads",
            "chat_app_peer_uploads",
            "chat_app_uploads",
            "chat_app_group_media",
            "chat_app_group_pending",
            "chat_app_enrollment",
            "chat_app_groups",
            "chat_app_people",
            "federation_lifecycle_events",
            "federation_lifecycle_cursors",
            "federation_retired_users",
            "federation_dissolved_groups",
        ):
            db.execute(f"DROP TABLE {table}")
        db.execute("ALTER TABLE chat_group_join_requests DROP COLUMN application_at")
        db.execute("ALTER TABLE chat_groups DROP COLUMN federation_owner_instance")
        db.execute("ALTER TABLE chat_groups DROP COLUMN federation_owner_user_id")
        db.execute("DROP TABLE federation_direct_messages")
        db.execute("DROP TABLE federation_direct_sessions")
        db.execute("DROP TABLE federation_group_cache")
        db.execute("DROP TABLE federation_outbox")
        db.execute("DROP TABLE federation_group_cache_grants")
        db.execute("DROP TABLE federation_group_messages")
        db.execute("DROP TABLE federation_group_members")
        db.execute("DROP TABLE federation_group_requests")
        db.execute("DROP TRIGGER users_create_federation_id")
        db.execute("DROP TRIGGER users_keep_federation_id")
        db.execute("DROP INDEX users_federation_id")
        db.execute("ALTER TABLE users DROP COLUMN federation_id")
        db.execute("DROP INDEX messages_by_sender_time")
        db.execute("DROP INDEX messages_by_conversation_user_time")
        db.execute("DROP INDEX chat_groups_active_owner")
        db.execute("ALTER TABLE chat_groups DROP COLUMN creator")
        db.execute("ALTER TABLE users DROP COLUMN deleted_at")
        db.execute("ALTER TABLE users DROP COLUMN registered_at")
        db.execute("PRAGMA user_version=11")
    with TestClient(create_app(path)) as reopened:
        assert reopened.post(SUMMARY_PATH, headers=recipient[1], json={}).json() == {
            "items": [],
            "next_cursor": None,
        }
        replay = reopened.post("/messages", headers=owner[1], json=legacy_request)
        assert replay.status_code == 200 and replay.json() == historical

    old = send("old", group, recipient[0], other[0], owner[0])
    mid = send("mid", group, recipient[0])
    new = send("new", group, recipient[0])
    send("ordinary", group)
    second_message = send("second", second, recipient[0])
    send("private", hidden, other[0])
    assert post(SUMMARY_PATH, owner) == {"items": [], "next_cursor": None}

    first_page = post(SUMMARY_PATH, recipient, limit=1)
    next_page = post(
        SUMMARY_PATH,
        recipient,
        limit=1,
        after_conversation_id=first_page["next_cursor"],
    )
    assert next_page["next_cursor"] is None
    summary = {
        row["conversation_id"]: (row["display_name"], row["unread_mention_count"])
        for row in first_page["items"] + next_page["items"]
    }
    assert summary == {group: ("Visible", 3), second: ("Also visible", 1)}
    for route, extras in ((DETAIL_PATH, {}), (SEEN_PATH, {"message_ids": [old["id"]]})):
        assert (
            api.post(
                route, headers=recipient[1], json={"conversation_id": hidden, **extras}
            ).status_code
            == 404
        )
        assert (
            api.post(route, json={"conversation_id": group, **extras}).status_code
            == 401
        )
    assert [
        item["message_id"]
        for item in post(DETAIL_PATH, other, conversation_id=group)["items"]
    ] == [old["id"]]
    assert post(
        SEEN_PATH,
        recipient,
        conversation_id=group,
        message_ids=[mid["id"], second_message["id"]],
    ) == {"unread_mention_count": 2, "unread_reply_count": 0}
    assert send("mid", group, recipient[0]) == mid
    assert send("old", group, owner[0], other[0], recipient[0]) == old
    with TestClient(create_app(path)) as reopened:
        reply = reopened.post(
            DETAIL_PATH,
            headers=recipient[1],
            json={"conversation_id": group, "limit": 1},
        ).json()
        assert [item["message_id"] for item in reply["items"]] == [new["id"]]
        earlier = reopened.post(
            DETAIL_PATH,
            headers=recipient[1],
            json={"conversation_id": group, "before_position": reply["next_cursor"]},
        ).json()
        assert [item["message_id"] for item in earlier["items"]] == [old["id"]]
    assert post(
        SEEN_PATH, recipient, conversation_id=group, message_ids=[new["id"], old["id"]]
    ) == {"unread_mention_count": 0, "unread_reply_count": 0}
    assert post(SUMMARY_PATH, recipient)["items"] == [
        {
            "conversation_id": second,
            "display_name": "Also visible",
            "unread_mention_count": 1,
            "unread_reply_count": 0,
            "latest_alert": {
                "message_id": second_message["id"],
                "mention": True,
                "reply": False,
                "position": second_message["position"],
            },
        }
    ]
    assert send("old", group, other[0], recipient[0], owner[0]) == old
    assert post(DETAIL_PATH, recipient, conversation_id=group)["items"] == []
    assert len(post(DETAIL_PATH, other, conversation_id=group)["items"]) == 1


@pytest.mark.parametrize("shape", ["legacy", "mcp", "composer"])
def test_mention_send_and_unread_state_commit_together(chat, shape):
    api, path, (owner, recipient, outsider) = chat
    group = make_group(path, owner, "10000001", "Atomic", recipient)
    body = {
        "conversation": group_ref(group),
        "client_nonce": "atomic",
        "content": [{"type": "text", "text": "@ recipient"}],
    }

    def send(*accounts):
        request = {**body, "mentioned_accounts": list(accounts)}
        if shape == "mcp":
            request = {
                **body,
                "content": [
                    *body["content"],
                    *({"type": "mention", "account": account} for account in accounts),
                ],
            }
        if shape == "composer":
            request = {
                **body,
                "content": [
                    {
                        "type": "text",
                        "text": "@ recipient",
                        "mentions": [{"start": 0, "end": 11, "account": account}],
                    }
                    for account in accounts
                ]
                or body["content"],
            }
        return api.post(
            "/messages",
            headers=owner[1],
            json=request,
        )

    assert send(outsider[0]).status_code == 422
    with sqlite3.connect(path) as db:
        db.execute(
            """CREATE TRIGGER fail_mentions BEFORE INSERT ON chat_unread_alerts
            BEGIN SELECT RAISE(ABORT,'injected'); END"""
        )
    assert send(recipient[0]).status_code == 503
    with sqlite3.connect(path) as db:
        for table in ("messages", "operations", "chat_unread_alerts"):
            assert db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0
        assert (
            db.execute(
                "SELECT COUNT(*) FROM events WHERE message_id IS NOT NULL"
            ).fetchone()[0]
            == 0
        )
        db.execute("DROP TRIGGER fail_mentions")
    assert send(recipient[0]).json()["position"] == 1
    assert send().status_code == 409
    assert (
        api.post(
            "/messages",
            headers=owner[1],
            json={
                "target_account": recipient[0],
                "client_nonce": "direct",
                "content": body["content"],
                "mentioned_accounts": [recipient[0]],
            },
        ).status_code
        == 422
    )


def test_inline_mentions_keep_committed_display_when_member_is_renamed(chat):
    api, path, (owner, recipient, bystander) = chat
    group = make_group(path, owner, "10000001", "Inline", recipient, bystander)
    for account in (recipient, bystander):
        assert (
            api.patch(
                "/me/profile", headers=account[1], json={"username": "Same"}
            ).status_code
            == 200
        )

    text = "a" * 20000
    mention = {"type": "mention", "account": recipient[0]}
    body = {
        "conversation": group_ref(group),
        "client_nonce": "inline",
        "content": [mention, {"type": "text", "text": text}, mention],
    }

    def submit(request):
        return api.post("/messages", headers=owner[1], json=request)

    assert submit({**body, "mentioned_accounts": [bystander[0]]}).status_code == 422
    assert (
        submit(
            {
                "target_account": recipient[0],
                "client_nonce": "direct",
                "content": body["content"],
            }
        ).status_code
        == 422
    )
    sent = submit(body)
    assert sent.status_code == 200
    message = sent.json()
    assert message["content"] == [{"type": "text", "text": f"@Same{text}@Same"}]

    assert (
        api.patch(
            "/me/profile", headers=recipient[1], json={"username": "Renamed"}
        ).status_code
        == 200
    )
    with TestClient(create_app(path)) as reopened:
        replay = reopened.post("/messages", headers=owner[1], json=body)
        assert replay.status_code == 200 and replay.json() == message
        detail = reopened.post(
            DETAIL_PATH, headers=recipient[1], json={"conversation_id": group}
        ).json()["items"]
        assert [(row["message_id"], row["content"]) for row in detail] == [
            (message["id"], message["content"])
        ]
        assert (
            reopened.post(
                DETAIL_PATH, headers=bystander[1], json={"conversation_id": group}
            ).json()["items"]
            == []
        )
    assert (
        submit(
            {
                **body,
                "content": [*body["content"][:2], {**mention, "account": bystander[0]}],
            }
        ).status_code
        == 409
    )


def test_markdown_ordered_snapshots_mentions_and_source_survive_reopen(chat):
    api, path, (owner, recipient, outsider) = chat
    group = make_group(path, owner, "10000001", "Markdown", recipient)
    history_url = f"/chat/conversations/{group}/messages"

    legacy_body = {
        "conversation": group_ref(group),
        "client_nonce": "plain-history",
        "content": [{"type": "text", "text": "# Literal *heading*"}],
    }
    legacy = api.post("/messages", json=legacy_body, headers=owner[1]).json()
    assert "body_format" not in legacy

    def image(color, source=None):
        png = io.BytesIO()
        Image.new("RGB", (4, 3), color).save(png, format="PNG")
        upload = api.post(
            "/media",
            headers=owner[1],
            data={"conversation_id": group},
            files={"file": ("snapshot.png", png.getvalue(), "image/png")},
        )
        assert upload.status_code == 200, upload.text
        part = {"type": "image", "media_id": upload.json()["media_id"]}
        if source is not None:
            part["markdown_source"] = source
        return part, png.getvalue()

    ordinary, ordinary_bytes = image("red")
    external, external_bytes = image(
        "blue", "![original](https://images.invalid/a.png)"
    )
    diagram_src = "```mermaid\nflowchart LR\nA --> B\n```"
    diagram, diagram_bytes = image("green", diagram_src)
    malformed = "\n```mermaid\nnot valid\n```\n"
    fallback = "[slow](https://images.invalid/slow.png)"
    mention = {"type": "mention", "account": recipient[0]}
    parts = [
        {"type": "text", "text": "# **Summary**\n"},
        mention,
        ordinary,
        external,
        {"type": "text", "text": fallback},
        diagram,
        {"type": "text", "text": malformed + "`@Carol`"},
    ]
    request = {
        **legacy_body,
        "client_nonce": "markdown-history",
        "body_format": "markdown",
        "content": parts,
    }
    assert api.get(history_url, headers=recipient[1]).json()["items"] == [legacy]
    for part in (ordinary, external, diagram):
        assert (
            api.get("/media/" + part["media_id"], headers=recipient[1]).status_code
            == 404
        )
    missing = [*parts, {"type": "image", "media_id": "not-uploaded"}]
    assert (
        api.post(
            "/messages", json={**request, "content": missing}, headers=owner[1]
        ).status_code
        == 404
    )
    assert api.get(history_url, headers=recipient[1]).json()["items"] == [legacy]
    assert api.get("/operations/markdown-history", headers=owner[1]).status_code == 404

    submitted = api.post("/messages", json=request, headers=owner[1])
    assert submitted.status_code == 200, submitted.text
    sent = submitted.json()
    expected = list(parts)
    expected[1] = {**mention, "text": "@Bob"}
    assert sent["content"] == expected
    assert sent["body_format"] == "markdown"
    assert (
        api.post(
            "/messages",
            json={**request, "content": [parts[1], parts[0], *parts[2:]]},
            headers=owner[1],
        ).status_code
        == 409
    )
    with connection(path, write=True) as db:
        db.execute(
            "UPDATE users SET username=? WHERE account=?", ("Renamed", recipient[0])
        )
    with TestClient(create_app(path)) as reopened:
        assert reopened.get(history_url, headers=recipient[1]).json()["items"] == [
            legacy,
            sent,
        ]
        assert (
            reopened.get("/operations/markdown-history", headers=owner[1]).json()[
                "message"
            ]
            == sent
        )
        assert reopened.post("/messages", json=request, headers=owner[1]).json() == sent
        assert (
            reopened.get(f"/messages/{sent['id']}", headers=outsider[1]).status_code
            == 404
        )
        details = reopened.post(
            DETAIL_PATH, json={"conversation_id": group}, headers=recipient[1]
        ).json()
        assert len(details["items"]) == 1
        assert details["items"][0]["body_format"] == "markdown"
        assert details["items"][0]["content"] == expected
        for part, data in (
            (ordinary, ordinary_bytes),
            (external, external_bytes),
            (diagram, diagram_bytes),
        ):
            route = "/media/" + part["media_id"]
            assert reopened.get(route, headers=recipient[1]).content == data
            assert reopened.get(route, headers=outsider[1]).status_code == 404
        reply = reopened.post(
            "/messages",
            json={
                **legacy_body,
                "client_nonce": "quote-markdown",
                "reply_to_message_id": sent["id"],
            },
            headers=recipient[1],
        ).json()
        assert reply["reply_to"]["preview"].startswith("Summary @Bob [图片]")
        assert reopened.get(history_url, headers=recipient[1]).json()["items"] == [
            legacy,
            sent,
            reply,
        ]


@pytest.mark.parametrize("composer", [False, True], ids=["mcp", "composer"])
def test_same_name_mentions_keep_each_utf16_range_on_every_read(chat, composer):
    api, path, (owner, first, second) = chat
    group = make_group(path, owner, "10000001", "Inline", first, second)
    for member in first, second:
        assert (
            api.patch(
                "/me/profile", headers=member[1], json={"username": "Same"}
            ).status_code
            == 200
        )

    def text(value):
        return {"type": "text", "text": value}

    def send(client, nonce, content):
        result = client.post(
            "/messages",
            headers=owner[1],
            json={
                "conversation": group_ref(group),
                "client_nonce": nonce,
                "content": content,
            },
        )
        assert result.status_code == 200, result.text
        return result.json()

    sent = []
    for index, (left, right) in enumerate(((first, second), (second, first))):
        nonce = f"ordered-{index}"
        expected_ranges = [
            {"start": 3, "end": 8, "account": left[0]},
            {"start": 11, "end": 16, "account": right[0]},
        ]
        if composer:
            content = [
                {**text("🙂 @Stal / @Stal / @Same"), "mentions": expected_ranges},
            ]
        else:
            content = [
                text("🙂 "),
                {"type": "mention", "account": left[0]},
                text(" / "),
                {"type": "mention", "account": right[0]},
                text(" / @Same"),
            ]
        receipt = send(api, nonce, content)
        assert receipt["content"] == [text("🙂 @Same / @Same / @Same")]
        assert receipt["mention_spans"] == [
            {"part_index": 0, **item} for item in expected_ranges
        ]
        sent.append((nonce, content, receipt))

    plain = send(api, "plain", [text("🙂 @Same / @Same / @Same")])
    assert "mention_spans" not in plain
    assert (
        api.patch(
            "/me/profile", headers=first[1], json={"username": "Renamed"}
        ).status_code
        == 200
    )

    with TestClient(create_app(path)) as restarted:
        history = restarted.get(
            f"/chat/conversations/{group}/messages", headers=first[1]
        )
        assert history.status_code == 200
        assert history.json()["items"] == [item[2] for item in sent] + [plain]
        detail = restarted.post(
            DETAIL_PATH, headers=first[1], json={"conversation_id": group}
        )
        assert detail.status_code == 200
        assert [item["mention_spans"] for item in detail.json()["items"]] == [
            item[2]["mention_spans"] for item in reversed(sent)
        ]
        for nonce, content, receipt in sent:
            assert send(restarted, nonce, content) == receipt
            operation = restarted.get(f"/operations/{nonce}", headers=owner[1])
            assert (
                operation.status_code == 200 and operation.json()["message"] == receipt
            )
            message_path = f"/messages/{receipt['id']}"
            message = restarted.get(message_path, headers=first[1])
            assert message.status_code == 200 and message.json() == receipt
            context = restarted.get(f"{message_path}/context", headers=first[1])
            assert context.status_code == 200 and receipt in context.json()["items"]


@pytest.mark.parametrize("start,end", [(1, 7), (2, 7), (2, 9), (2, 3), (5, 7)])
def test_composer_rejects_invalid_utf16_mention_ranges(chat, start, end):
    api, path, (owner, recipient, _) = chat
    group = make_group(path, owner, "10000001", "Inline", recipient)
    response = api.post(
        "/messages",
        headers=owner[1],
        json={
            "conversation": group_ref(group),
            "client_nonce": "invalid-range",
            "content": [
                {
                    "type": "text",
                    "text": "🙂@A🙂🙂",
                    "mentions": [{"start": start, "end": end, "account": recipient[0]}],
                }
            ],
        },
    )
    assert response.status_code == 422


def test_shared_alerts_deduplicate_mixed_message_and_include_reply_only_direct(chat):
    api, path, (owner, recipient, outsider) = chat
    group = make_group(path, owner, "10000001", "Mixed", recipient)
    content = [{"type": "text", "text": "Synthetic message"}]
    group_message = api.post(
        "/messages",
        headers=owner[1],
        json={
            "conversation": group_ref(group),
            "content": content,
            "client_nonce": "mixed",
            "mentioned_accounts": [recipient[0]],
        },
    ).json()
    direct_message = test_chat.send(api, owner, recipient, "direct-reply").json()
    direct = "dm:" + ":".join(sorted((owner[0], recipient[0])))
    with connection(path, write=True) as db:
        for conversation, message in ((group, group_message), (direct, direct_message)):
            record_reply(db, conversation, message["position"], owner[0], recipient[0])
        record_reply(db, direct, direct_message["position"], owner[0], owner[0])

    def post(route, who=recipient, **data):
        response = api.post(route, headers=who[1], json=data)
        assert response.status_code == 200
        return response.json()

    summary = post(SUMMARY_PATH)["items"]
    assert [
        (row["conversation_id"], row["unread_mention_count"], row["unread_reply_count"])
        for row in summary
    ] == [(direct, 0, 1), (group, 1, 1)]
    assert summary[0]["display_name"] == "Alice"
    assert post(SUMMARY_PATH, who=owner)["items"] == []
    assert post(SUMMARY_PATH, who=outsider)["items"] == []
    assert (
        api.post(
            LIST_PATH, headers=outsider[1], json={"conversation_id": direct}
        ).status_code
        == 404
    )
    mixed = {
        "message_id": group_message["id"],
        "position": group_message["position"],
        "mention": True,
        "reply": True,
    }
    assert summary[1]["latest_alert"] == mixed
    assert post(LIST_PATH, conversation_id=group) == {
        "items": [mixed],
        "next_cursor": None,
    }
    assert post(SUMMARY_PATH)["items"] == summary
    assert post(
        SEEN_PATH, conversation_id=group, message_ids=[group_message["id"]]
    ) == {"unread_mention_count": 0, "unread_reply_count": 0}
    assert post(LIST_PATH, conversation_id=group)["items"] == []
    assert post(SUMMARY_PATH)["items"] == summary[:1]
    with connection(path, write=True) as db:
        set_group_membership(db, group, recipient[0], False, NOW)
    after_leave = api.post(
        "/messages",
        headers=owner[1],
        json={
            "conversation": group_ref(group),
            "content": content,
            "client_nonce": "after-leave",
        },
    )
    assert after_leave.status_code == 200
    with connection(path, write=True) as db:
        record_reply(db, group, after_leave.json()["position"], owner[0], recipient[0])
        set_group_membership(db, group, recipient[0], True, NOW)
    assert post(LIST_PATH, conversation_id=group)["items"] == []
