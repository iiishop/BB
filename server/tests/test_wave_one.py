import base64
import sqlite3

import pytest
from bb_auth_contract.announcements import (
    IMAGE_STAGE_PATH,
    MAX_IMAGE_BASE64,
    AppAnnouncementRequest,
)
from bb_auth_contract.chat import (
    MessageRecallAttemptEvent,
    MessageRecalledEvent,
    RecallReceipt,
)
from bb_auth_contract.chat_app import AppRecallMessage
from bb_auth_contract.chat_v2 import (
    OPERATIONS,
    ErrorEnvelope,
    GroupConversationDiscovery,
)
from bb_auth_contract.federation_media import MAX_BYTES
from fastapi.testclient import TestClient
from space_support import register
from test_chat_app import (
    PREFIX,
    _chat,
    _history,
    _joined,
    _request,
    _send,
    _upload,
    app_nodes,
)
from test_federation import DOMAINS
from test_federation_directory import ACCOUNT, SECOND, _login
from test_federation_recovery import _until
from test_media import picture
from test_space import png

from bb_server.app import create_app
from bb_server.chat_recall_attempts import hidden
from bb_server.storage import connection


def recall(api, auth, conversation, message_id, *, status=200):
    body = AppRecallMessage.model_validate({"conversation": conversation}).model_dump()
    result = _chat(api, auth, f"/messages/{message_id}/recall", body, status=status)
    if status == 200:
        RecallReceipt.model_validate(result)
    return result


def test_native_direct_preview_preserves_recall_time_and_real_tail(tmp_path):
    path = tmp_path / "native.db"
    clock = [1800000000.0]
    with TestClient(create_app(path, clock=lambda: clock[0])) as api:
        alice, bob = [register(api, name) for name in ("Alice", "Bob")]
        source, target = alice[1], bob[1]
        ref = {"type": "direct", "id": "dm:" + ":".join(sorted((alice[0], bob[0])))}
        earlier = _send(api, source, ref, "earlier")
        tail = [_send(api, target, ref, f"tail-{index}") for index in range(3)]
        clock[0] += 20
        for message in reversed(tail):
            applied = recall(api, target, ref, message["id"])
            clock[0] += 1
        row = _chat(api, target, "/conversations")["items"][0]
        assert row["preview_message"]["id"] == earlier["id"]
        assert row["last_activity_at"] == applied["recall"]["recalled_at"]
        assert row["latest_position"] == tail[-1]["position"]
        contact = next(
            item
            for item in _chat(api, target, "/users")["items"]
            if item["conversation"] == ref
        )
        assert contact["last_message"]["preview_body"] == "earlier"
        assert contact["preview_message"]["id"] == earlier["id"]

        cleared = recall(api, source, ref, earlier["id"])
        row = _chat(api, target, "/conversations")["items"][0]
        assert row["preview_message"] is None
        assert row["last_message"]["id"] == tail[-1]["id"]
        assert row["last_activity_at"] == cleared["recall"]["recalled_at"]
        contact = next(
            item
            for item in _chat(api, target, "/users")["items"]
            if item["conversation"] == ref
        )
        assert contact["last_contact_at"] == row["last_activity_at"]
        assert contact["preview_message"] is None
        assert contact["last_message"] is None


def test_native_recall_window_reply_projection_media_and_replay(tmp_path):
    path = tmp_path / "native.db"
    clock = [1800000000.0]
    with TestClient(create_app(path, clock=lambda: clock[0])) as api:
        alice, bob = [register(api, name) for name in ("Alice", "Bob")]
        source, target = alice[1], bob[1]
        ref = {"type": "direct", "id": "dm:" + ":".join(sorted((alice[0], bob[0])))}
        item = _send(api, source, ref, "original-body")
        reply = _send(api, target, ref, "reply-body", reply_to_message_id=item["id"])
        assert reply["reply_to"]["preview"] == "original-body"
        page = _history(api, target, ref, after_position=item["position"], limit=1)
        (entry,) = page["items"]
        assert entry["id"] == reply["id"]
        assert entry["reply_to"]["preview"] == "original-body"
        assert entry["reply_to"]["sender_id"] == item["sender_id"]
        recall(api, target, ref, item["id"], status=403)
        clock[0] += 120
        applied = recall(api, source, ref, item["id"])
        assert applied["reedit_until"]
        assert "original-body" not in str(applied)
        projection = _chat(api, target, f"/messages/{item['id']}")
        assert projection["status"] == "recalled"
        assert projection["content"] is projection["attachment"] is None
        assert _chat(api, target, f"/messages/{reply['id']}")["reply_to"]["recalled"]
        (entry,) = _history(api, target, ref, after_position=item["position"], limit=1)[
            "items"
        ]
        assert entry["id"] == reply["id"]
        assert entry["reply_to"]["recalled"]
        assert "sender_id" not in entry["reply_to"]
        assert "original-body" not in str(
            _chat(api, target, f"/messages/{item['id']}/context")
        )
        assert _send(api, source, ref, "original-body")["status"] == "recalled"
        events = api.get("/events", headers=target).json()["items"]
        (tombstone,) = [e for e in events if e["type"] == "message.recalled"]
        assert MessageRecalledEvent.model_validate(tombstone).message_id == item["id"]
        assert not any(
            e["type"] == "message.available" and e["message_id"] == item["id"]
            for e in events
        )
        clock[0] += 60
        assert recall(api, source, ref, item["id"])["reedit_until"] is None
        recalled_events = [
            e
            for e in api.get("/events", headers=target).json()["items"]
            if e["type"] == "message.recalled"
        ]
        assert recalled_events == [tombstone]
        old = _send(api, source, ref, "past-the-window")
        clock[0] += 120.000001
        assert (
            recall(api, source, ref, old["id"], status=409)["error"]["code"]
            == "recall_window_elapsed"
        )

        upload = _upload(api, source, ref, png(), "native.png", "image/png")
        mid = upload["media_id"]
        with_media = _send(
            api, source, ref, "with-image", content=[{"type": "image", "media_id": mid}]
        )
        media_url = PREFIX + "/media/" + mid
        assert api.get(media_url, headers=target).content == png()
        assert recall(api, source, ref, with_media["id"])["reedit_until"] is None
        assert api.get(media_url, headers=target).status_code == 404
        assert api.get(media_url + "?variant=thumb", headers=source).status_code == 404
        with sqlite3.connect(path) as db:
            assert db.execute(
                "SELECT original_payload FROM chat_recall_audit WHERE message_id=?",
                (with_media["id"],),
            ).fetchone()[0]
            assert not db.execute("SELECT 1 FROM media WHERE id=?", (mid,)).fetchone()
        assert not (tmp_path / "native.db.media" / mid).exists()

    with TestClient(create_app(path, clock=lambda: clock[0])) as restarted:
        assert (
            _chat(restarted, target, f"/messages/{item['id']}")["status"] == "recalled"
        )
        replay = restarted.get(
            "/events",
            headers=target,
            params={"after_event_id": tombstone["event_id"] - 1},
        ).json()
        assert replay["items"][0] == tombstone


def audit(api, node, ref, mid):
    response = api.get(
        f"/admin/api/chat/recalls/{ref['id']}/{mid}", headers=node.headers
    )
    assert response.status_code == 200, response.text
    return response.json()


def test_group_summary_respects_authorized_history_and_sparse_cache(tmp_path):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), _, _, routes, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        older = _send(bp, bh, home, "visible-before-recall")
        tail = _send(bp, bh, home, "recalled-tail")
        assert _history(ap, ah, remote)["items"][-1]["id"] == tail["id"]

        def summary(api, auth, conversation):
            return next(
                row
                for row in _chat(api, auth, "/conversations")["items"]
                if row["conversation"] == conversation
            )

        receipt = recall(bp, bh, home, tail["id"])
        for api, auth, conversation in ((bp, bh, home), (ap, ah, remote)):
            row = _until(
                lambda api=api, auth=auth, conversation=conversation: summary(
                    api, auth, conversation
                ),
                lambda entry: (
                    entry["last_activity_at"] == receipt["recall"]["recalled_at"]
                ),
            )
            assert row["preview_message"]["id"] == older["id"]
            assert row["latest_position"] == tail["position"]

        port = routes.pop(DOMAINS[1])
        try:
            with connection(a.database, write=True) as db:
                db.execute(
                    "DELETE FROM federation_group_cache WHERE position=?",
                    (older["position"],),
                )
                db.execute(
                    "UPDATE federation_group_cache_grants SET sync_after=visible_after, "
                    "summary_complete_through=NULL, retry_at=1e12"
                )
            row = summary(ap, ah, remote)
            assert row["preview_pending"] is True
            assert "preview_message" not in row
            assert row["latest_position"] == tail["position"]
            assert row["last_activity_at"] == receipt["recall"]["recalled_at"]
        finally:
            routes[DOMAINS[1]] = port
        with connection(a.database, write=True) as db:
            db.execute("UPDATE federation_group_cache_grants SET retry_at=0")
        _until(
            lambda: summary(ap, ah, remote),
            lambda row: (row.get("preview_message") or {}).get("id") == older["id"],
        )

        recall(bp, bh, home, older["id"])
        completed = _until(
            lambda: summary(ap, ah, remote),
            lambda row: "preview_message" in row and row["preview_message"] is None,
        )
        assert completed["latest_position"] == tail["position"]


def test_group_recall_syncs_old_positions_and_erases_recipient_media(tmp_path):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), (aa, ba), _, routes, _, _):
        ah, bh, removed = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        _chat(ap, removed, "/groups/apply", {"conversation": remote})
        pending = bp.post("/chat/notices/list", headers=bh, json={"filter": "pending"})
        (application,) = [
            item
            for item in pending.json()["items"]
            if item["type"] == "group_application"
        ]
        approval = bp.post(
            "/chat/notices/execute_action",
            headers=bh,
            json={"notification_id": application["id"], "action_id": "approve"},
        )
        assert approval.status_code == 200
        upload = _upload(bp, bh, home, png(), "group.png", "image/png")
        item = _send(
            bp,
            bh,
            home,
            "group-secret",
            content=[
                {"type": "text", "text": "group secret"},
                {"type": "image", "media_id": upload["media_id"]},
            ],
        )
        visible = _history(ap, ah, remote)["items"][0]
        projected_image = visible["content"][1]["media_id"]
        image_url = PREFIX + "/media/" + projected_image
        assert ap.get(image_url, headers=ah).content == png()
        assert _history(ap, removed, remote)["items"][0]["id"] == item["id"]
        assert ap.get(image_url, headers=removed).content == png()
        _chat(
            bp,
            bh,
            "/groups/remove_member",
            {
                "conversation": home,
                "user_id": _chat(ap, removed, "/me")["user_id"],
            },
        )
        _until(
            lambda: _history(ap, removed, remote),
            lambda page: page["send_capability"]["reason"] == "not_member",
        )
        reply = _send(
            ap, ah, remote, "cross-site-reply", reply_to_message_id=item["id"]
        )
        (entry,) = _history(
            ap, ah, remote, after_position=visible["position"], limit=1
        )["items"]
        assert entry["id"] == reply["id"]
        assert entry["reply_to"]["preview"].startswith("group secret")
        assert entry["reply_to"]["sender_id"] == visible["sender_id"]
        group = next(
            row
            for row in _chat(ap, ah, "/conversations")["items"]
            if row["conversation"] == remote
        )
        group.pop("send_capability")
        group.update(
            consumed_through=entry["position"],
            unconsumed_positions=0,
            incoming_unread=0,
            latest_unread=None,
        )
        discovery = GroupConversationDiscovery.model_validate(group)
        assert discovery.last_message.reply_to.sender_id == visible["sender_id"]
        assert (
            recall(ap, ah, remote, item["id"], status=403)["error"]["code"]
            == "forbidden"
        )

        # Keep the group member's copy readable while the home is unreachable.
        port = routes.pop(DOMAINS[1])
        try:
            with connection(b.database, write=True) as db:
                db.execute(
                    "UPDATE messages SET created_at='2020-01-01T00:00:00Z' WHERE id=?",
                    (item["id"],),
                )
            receipt = recall(bp, bh, home, item["id"])
            assert receipt["reedit_until"] is None
            assert (
                _history(ap, ah, remote)["items"][0]["content"][0]["text"]
                == "group secret"
            )
            assert ap.get(image_url, headers=ah).content == png()
            assert (
                audit(ba, b, home, item["id"])["original"]["content"][0]["text"]
                == "group secret"
            )
        finally:
            routes[DOMAINS[1]] = port

        def recipient_event():
            return ap.get("/events?include_groups=true", headers=ah).json()["items"]

        events = _until(
            recipient_event,
            lambda items: any(e["type"] == "message.recalled" for e in items),
        )
        assert [e["message_id"] for e in events if e["type"] == "message.recalled"] == [
            item["id"]
        ]
        assert ap.get(image_url, headers=ah).status_code == 404
        assert _chat(ap, ah, f"/messages/{item['id']}")["content"] is None
        assert (
            _chat(ap, ah, f"/messages/{reply['id']}")["reply_to"]["preview"]
            == "引用消息已撤回"
        )
        (entry,) = _history(
            ap, ah, remote, after_position=visible["position"], limit=1
        )["items"]
        assert entry["id"] == reply["id"]
        assert entry["reply_to"]["preview"] == "引用消息已撤回"
        assert entry["reply_to"]["recalled"]
        assert "sender_id" not in entry["reply_to"]
        record = audit(aa, a, remote, item["id"])
        assert record["original"] is None and record["status"] == "recalled"
        assert record["recall"] == receipt["recall"]
        listing = aa.get(
            "/admin/api/chat/recalls",
            headers=a.headers,
            params={"conversation_id": remote["id"]},
        ).json()["items"]
        assert [(item["message_id"], item["has_original"]) for item in listing] == [
            (visible["id"], False)
        ]
        assert (
            _history(ap, removed, remote)["items"][0]["content"][0]["text"]
            == "group secret"
        )
        assert ap.get(image_url, headers=removed).content == png()
        with connection(a.database) as db:
            assert not db.execute(
                "SELECT 1 FROM chat_app_group_media WHERE id=?", (projected_image,)
            ).fetchone()
        with connection(a.database, write=True) as db:
            db.execute(
                """DELETE FROM federation_group_cache
                   WHERE json_extract(payload,'$.id')=? AND json_extract(payload,'$.recall') IS NOT NULL""",
                (item["id"],),
            )
        assert _chat(ap, ah, f"/messages/{reply['id']}")["reply_to"]["recalled"] is True

        # A native upload can still back a home-authored federated reply.
        staged = _upload(bp, bh, home, png("blue"), "adapted.png", "image/png")
        source_id = staged["media_id"]
        adapted = _send(
            bp,
            bh,
            home,
            "adapted-home-reply",
            reply_to_message_id=reply["id"],
            content=[{"type": "image", "media_id": source_id}],
        )
        projected = PREFIX + "/media/" + adapted["content"][0]["media_id"]
        assert bp.get(projected, headers=bh).content == png("blue")
        assert (b.root / "media" / source_id).is_file()
        recall(bp, bh, home, adapted["id"])
        assert bp.get(projected, headers=bh).status_code == 404
        assert bp.get("/media/" + source_id, headers=bh).status_code == 404
        assert not (b.root / "media" / source_id).exists()


def test_federated_direct_recall_uses_ordering_clock_and_drains_to_receiver(tmp_path):
    with app_nodes(tmp_path) as (nodes, apis, admins, bindings, routes, _, _):
        authority = min(range(2), key=lambda i: bindings[i]["identity"]["instance_id"])
        replica = 1 - authority
        auth = [_login(api, ACCOUNT) for api in apis]
        ap, bp = apis[authority], apis[replica]
        ah, bh = auth[authority], auth[replica]
        home_node, replica_node = nodes[authority], nodes[replica]
        ref = next(
            item["conversation"]
            for item in _chat(ap, ah, "/users/search", {"query": ACCOUNT})["items"]
            if item["conversation"] is not None
        )
        _send(ap, ah, ref, "establish-session")
        remote_send = _send(bp, bh, ref, "authority-clock")
        with connection(home_node.database, write=True) as db:
            db.execute(
                "UPDATE federation_direct_messages SET payload=json_set(payload,'$.created_at','2020-01-01T00:00:00Z') WHERE id=?",
                (remote_send["id"],),
            )
        assert (
            recall(bp, bh, ref, remote_send["id"], status=409)["error"]["code"]
            == "recall_window_elapsed"
        )
        recent = _send(bp, bh, ref, "remote-sender-audit")
        identity = agent_identity()
        _, request_model, reply_model, _, _ = OPERATIONS["read_messages"]
        request = request_model.model_validate(
            {"expected_identity": identity, "conversation": ref}
        )
        found = next(
            item
            for item in _chat(bp, bh, "/conversations")["items"]
            if item["conversation"] == ref
        )
        discovery_fields = (
            "conversation",
            "display_name",
            "peer_account",
            "peer_user_id",
            "last_message",
            "last_activity_at",
            "latest_position",
        )
        discovered = {key: found[key] for key in discovery_fields}
        discovered.update(
            consumed_through=found["latest_position"],
            unconsumed_positions=0,
            incoming_unread=0,
            latest_unread=None,
        )
        page = OPERATIONS["list_conversations"][2].model_validate(
            {
                "identity": identity,
                "result": {"items": [discovered], "next_cursor": None},
            }
        )
        assert page.result.items[0].conversation == request.conversation
        assert len(request.conversation.id) == 67
        history = _history(bp, bh, request.conversation.model_dump())
        result = reply_model.model_validate(
            {
                "identity": identity,
                "result": {
                    "items": [
                        {"message": row, "blocks": []} for row in history["items"]
                    ],
                    "next_position": history["next_position"],
                    "has_more": history["has_more"],
                },
            }
        )
        assert result.result.items[-1].message.sender_id == recent["sender_id"]
        _, context_request, context_reply, _, _ = OPERATIONS["get_context"]
        anchor = context_request.model_validate(
            {
                "expected_identity": identity,
                "message_id": recent["id"],
                "conversation": ref,
            }
        )
        context_path = f"/messages/{anchor.message_id}/context"
        context = _chat(
            bp, bh, context_path, params={"conversation_id": anchor.conversation.id}
        )
        context["items"] = [{"message": row, "blocks": []} for row in context["items"]]
        local_context = context_reply.model_validate(
            {
                "identity": identity,
                "result": {
                    **context,
                    "missing_media_ids": [],
                },
            }
        )
        assert local_context.result.conversation == anchor.conversation
        _chat(
            bp,
            bh,
            context_path,
            status=404,
            params={"conversation_id": "dm:" + "0" * 64},
        )
        assert recall(bp, bh, ref, recent["id"])["reedit_until"]
        assert (
            audit(admins[replica], replica_node, ref, recent["id"])["original"]["text"]
            == "remote-sender-audit"
        )

        sent = _send(ap, ah, ref, "bilateral-copy")
        _history(bp, bh, ref)
        port = routes.pop(DOMAINS[authority])
        try:
            recall(ap, ah, ref, sent["id"])
            assert (
                _history(bp, bh, ref)["items"][-1]["content"][0]["text"]
                == "bilateral-copy"
            )
        finally:
            routes[DOMAINS[authority]] = port
        _until(
            lambda: _history(bp, bh, ref)["items"][-1],
            lambda row: row.get("status") == "recalled",
        )
        row = next(
            row
            for row in _chat(bp, bh, "/conversations")["items"]
            if row["conversation"] == ref
        )
        assert row["preview_message"]["id"] == remote_send["id"]
        assert row["latest_position"] == sent["position"]
        assert (
            row["last_activity_at"]
            == _history(bp, bh, ref)["items"][-1]["recall"]["recalled_at"]
        )
        contact = next(
            row
            for row in _chat(bp, bh, "/users")["items"]
            if row["conversation"] == ref
        )
        assert contact["preview_message"]["id"] == remote_send["id"]
        assert contact["last_contact_at"] == row["last_activity_at"]
        assert audit(admins[replica], replica_node, ref, sent["id"])["original"] is None
        assert (
            audit(admins[authority], home_node, ref, sent["id"])["original"]["text"]
            == "bilateral-copy"
        )


@pytest.mark.parametrize(
    ("kind", "decision"),
    [
        ("direct", "accept"),
        ("direct", "expired"),
        ("group", "accept"),
        ("group", "expired"),
        ("group", "revision-changed"),
        ("group", "removed"),
    ],
)
def test_offline_sender_recall_reconciles_at_authority(tmp_path, kind, decision):
    with app_nodes(tmp_path) as (nodes, apis, _, bindings, routes, _, business):
        if kind == "direct":
            home = min(range(2), key=lambda i: bindings[i]["identity"]["instance_id"])
        else:
            home = 1
        away = 1 - home
        receiver, sender = apis[home], apis[away]
        rh, sh = _login(receiver, ACCOUNT), _login(sender, ACCOUNT)
        if kind == "group":
            _, remote_ref, own_ref = _joined(*nodes, *apis, sh, rh)
        else:
            own_ref = remote_ref = next(
                item["conversation"]
                for item in _chat(receiver, rh, "/users/search", {"query": ACCOUNT})[
                    "items"
                ]
                if item["conversation"]
            )
            _send(receiver, rh, remote_ref, "start-offline-session")

        upload = _upload(sender, sh, own_ref, png(), "pending.png", "image/png")
        original = _send(
            sender,
            sh,
            own_ref,
            "offline-recall",
            content=[
                {"type": "text", "text": "original text"},
                {"type": "image", "media_id": upload["media_id"]},
            ],
        )
        mid = original["id"]
        reply = _send(sender, sh, own_ref, "quoted", reply_to_message_id=mid)
        original_quote = _chat(sender, sh, f"/messages/{reply['id']}")["reply_to"]
        other = _send(receiver, rh, remote_ref, "other-sender")
        other_copy = next(
            item
            for item in _history(sender, sh, own_ref)["items"]
            if item["id"] == other["id"]
        )
        assert other_copy["content"] == other["content"]
        receiver_copy = _chat(receiver, rh, f"/messages/{mid}")
        source_url = PREFIX + "/media/" + original["content"][1]["media_id"]
        receiver_url = PREFIX + "/media/" + receiver_copy["content"][1]["media_id"]
        assert sender.get(source_url, headers=sh).content == png()
        assert receiver.get(receiver_url, headers=rh).content == png()

        backup = dict(routes)
        routes.clear()
        try:
            assert (
                recall(sender, sh, own_ref, other["id"], status=403)["error"]["code"]
                == "forbidden"
            )
            queued = recall(sender, sh, own_ref, mid)
            assert queued["pending"] is True and queued["reedit_until"] is None
            assert recall(sender, sh, own_ref, mid) == queued
            if kind == "direct" and decision == "accept":
                business[away].close()
                sender = business[away].enter_context(nodes[away].business())

            history = _history(sender, sh, own_ref)["items"]
            hidden = next(item for item in history if item["id"] == mid)
            assert (
                hidden["status"] == "recalled" and hidden["recall_state"] == "pending"
            )
            assert hidden["content"] is hidden["attachment"] is None
            assert _chat(sender, sh, f"/messages/{mid}") == hidden
            context = _chat(sender, sh, f"/messages/{reply['id']}/context")
            assert "original text" not in str(context)
            assert _chat(sender, sh, f"/messages/{reply['id']}")["reply_to"]["recalled"]
            assert (
                sender.get(source_url + "?variant=thumb", headers=sh).status_code == 404
            )
            assert (
                _chat(receiver, rh, f"/messages/{mid}")["content"]
                == receiver_copy["content"]
            )
            assert receiver.get(receiver_url, headers=rh).content == png()

            if decision == "expired":
                table = (
                    "federation_direct_messages"
                    if kind == "direct"
                    else "federation_group_messages"
                )
                with connection(nodes[home].database, write=True) as db:
                    db.execute(
                        f"UPDATE {table} SET payload=json_set(payload,'$.created_at','2020-01-01T00:00:00Z') WHERE id=?",
                        (mid,),
                    )
            elif decision == "removed":
                _chat(
                    receiver,
                    rh,
                    "/groups/remove_member",
                    {
                        "conversation": remote_ref,
                        "user_id": _chat(sender, sh, "/me")["user_id"],
                    },
                )
            elif decision == "revision-changed":
                with connection(nodes[home].database, write=True) as db:
                    updated = db.execute(
                        """UPDATE federation_group_members SET revision=revision+1
                           WHERE group_id=? AND active=1""",
                        (remote_ref["id"],),
                    )
                    assert updated.rowcount == 1
        finally:
            routes.update(backup)

        events = _until(
            lambda: _request(sender, sh, "/events?include_groups=true")["items"],
            lambda items: any(
                event.get("message_id") == mid
                and event["type"]
                == (
                    "message.recalled"
                    if decision == "accept"
                    else "message.recall_failed"
                )
                for event in items
            ),
        )
        message_events = [event for event in events if event.get("message_id") == mid]
        (pending,) = (
            event
            for event in message_events
            if event["type"] == "message.recall_pending"
        )
        assert MessageRecallAttemptEvent.model_validate(pending).error_code is None
        result = _chat(sender, sh, f"/messages/{mid}")
        remote_result = _chat(receiver, rh, f"/messages/{mid}")
        if decision == "accept":
            assert result["status"] == remote_result["status"] == "recalled"
            assert result["content"] is remote_result["content"] is None
            assert "recall_state" not in result
            assert receiver.get(receiver_url, headers=rh).status_code == 404
            assert sender.get(source_url, headers=sh).status_code == 404
            (committed,) = (
                event for event in message_events if event["type"] == "message.recalled"
            )
            assert (
                MessageRecalledEvent.model_validate(committed).event_id
                > pending["event_id"]
            )
            assert "pending" not in recall(sender, sh, own_ref, mid)
        else:
            (failed,) = (
                event
                for event in message_events
                if event["type"] == "message.recall_failed"
            )
            assert (
                MessageRecallAttemptEvent.model_validate(failed).event_id
                > pending["event_id"]
            )
            assert result["recall_state"] == "failed"
            assert remote_result["content"] == receiver_copy["content"]
            if decision in ("expired", "revision-changed"):
                error = (
                    "recall_window_elapsed"
                    if decision == "expired"
                    else "membership_changed"
                )
                assert result["recall_error"] == failed["error_code"] == error
                assert result["content"] == original["content"]
                assert sender.get(source_url, headers=sh).content == png()
                assert (
                    _chat(sender, sh, f"/messages/{reply['id']}")["reply_to"]
                    == original_quote
                )
            else:
                assert result["content"] is None
                assert sender.get(source_url, headers=sh).status_code == 404


def announcement(api, auth, ref, action, *, status=200, **fields):
    return _chat(
        api,
        auth,
        "/groups/announcements",
        {
            "conversation": ref,
            "command": {"action": action, **fields},
        },
        status=status,
    )


def agent_identity(account=ACCOUNT):
    return {
        "account": account,
        "auth_generation": "synthetic-generation",
        "consumer_id": "synthetic-consumer",
        "binding_revision": 1,
    }


def agent_announcement(
    api, auth, ref, action, *, account=ACCOUNT, status=200, **fields
):
    _, request_model, response_model, success_status, _ = OPERATIONS[
        f"{action}_group_announcement"
    ]
    identity = agent_identity(account)
    request = request_model.model_validate(
        {
            "expected_identity": identity,
            "conversation": ref,
            "command": {"action": action, **fields},
        }
    )
    payload = AppAnnouncementRequest(
        conversation=request.conversation, command=request.command
    )
    result = _chat(
        api,
        auth,
        "/groups/announcements",
        payload.model_dump(mode="json"),
        status=status,
    )
    if status == success_status:
        response_model.model_validate({"identity": identity, "result": result})
    else:
        assert ErrorEnvelope.model_validate(result).error.code == "forbidden"
    return result


def agent_announcement_image(
    api, auth, ref, action, *, status=200, account=ACCOUNT, **fields
):
    local_path, request_model, response_model, _, _ = OPERATIONS[
        f"{action}_group_announcement_image"
    ]
    identity = agent_identity(account)
    request = request_model.model_validate(
        {"expected_identity": identity, "conversation": ref, **fields}
    )
    result = _chat(
        api,
        auth,
        local_path.removeprefix("/v2"),
        request.model_dump(exclude={"expected_identity"}),
        status=status,
    )
    if status == 200:
        response_model.model_validate({"identity": identity, "result": result})
    return result


def announcement_upload_fields(content):
    return {
        "filename": "announcement.png",
        "mime_type": "image/png",
        "base64": base64.b64encode(content).decode("ascii"),
    }


def test_federated_announcements_sort_by_publish_time_and_revoke_images(tmp_path):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), _, _, _, _, _):
        ah, bh, other = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        local, home, remote = _joined(a, b, ap, bp, ah, bh)
        article = agent_announcement(
            ap, ah, local, "publish", markdown="local", operation_id="local-publish"
        )["announcement"]
        _chat(ap, other, "/groups/apply", {"conversation": local})
        requests = _request(ap, ah, "/chat/notices/list", {"filter": "pending"})[
            "items"
        ]
        application = next(
            item for item in requests if item["type"] == "group_application"
        )
        _request(
            ap,
            ah,
            "/chat/notices/execute_action",
            {"notification_id": application["id"], "action_id": "approve"},
        )
        assert announcement(ap, other, local, "list")["items"][0]["id"] == article["id"]
        for action, fields in (
            ("publish", {"markdown": "forbidden"}),
            ("update", {"announcement_id": article["id"], "markdown": "forbidden"}),
            ("delete", {"announcement_id": article["id"]}),
        ):
            agent_announcement(
                ap,
                other,
                local,
                action,
                account=SECOND,
                status=403,
                operation_id=f"local-denied-{action}",
                **fields,
            )
        article = agent_announcement(
            ap,
            ah,
            local,
            "update",
            markdown="local edit",
            operation_id="local-edit",
            announcement_id=article["id"],
        )["announcement"]
        assert article["markdown"] == "local edit"
        assert (
            agent_announcement(
                ap,
                ah,
                local,
                "delete",
                operation_id="local-delete",
                announcement_id=article["id"],
            )["announcement_id"]
            == article["id"]
        )
        assert announcement(ap, ah, local, "list")["items"] == []
        assert announcement(ap, ah, remote, "list")["items"] == []
        announcement(ap, other, remote, "list", status=404)
        agent_announcement(
            ap,
            ah,
            remote,
            "publish",
            markdown="forbidden",
            operation_id="denied",
            status=403,
        )
        first = agent_announcement(
            bp, bh, home, "publish", markdown="**first**", operation_id="first"
        )
        image_bytes = picture((160, 160))
        assert len(image_bytes) > 64 * 1024
        upload_fields = announcement_upload_fields(image_bytes)
        agent_announcement_image(ap, ah, remote, "stage", status=403, **upload_fields)
        agent_announcement_image(
            ap, other, remote, "stage", status=404, account=SECOND, **upload_fields
        )
        agent_announcement_image(
            bp, bh, home, "stage", status=415, **announcement_upload_fields(b"bad png")
        )
        upload = agent_announcement_image(bp, bh, home, "stage", **upload_fields)
        _chat(
            bp,
            bh,
            "/groups/announcements/images/stage",
            {
                "conversation": home,
                **upload_fields,
                "base64": "aaaaa",
            },
            status=422,
        )
        mid = upload["media_id"]
        fields = {"markdown": "## latest", "image_ids": [mid], "operation_id": "latest"}
        latest = agent_announcement(bp, bh, home, "publish", **fields)["announcement"]
        assert (
            agent_announcement(bp, bh, home, "publish", **fields)["announcement"]
            == latest
        )
        agent_announcement(
            ap,
            ah,
            remote,
            "update",
            announcement_id=latest["id"],
            markdown="forbidden",
            operation_id="denied-edit",
            status=403,
        )
        agent_announcement(
            ap,
            ah,
            remote,
            "delete",
            announcement_id=latest["id"],
            operation_id="denied-delete",
            status=403,
        )
        assert (
            announcement(ap, ah, remote, "get", announcement_id=latest["id"])[
                "announcement"
            ]
            == latest
        )
        old_id = first["announcement"]["id"]
        agent_announcement(
            bp,
            bh,
            home,
            "update",
            announcement_id=old_id,
            markdown="edited",
            operation_id="edit",
        )
        page = announcement(ap, ah, remote, "list", limit=1)
        assert page["items"] == [latest]
        assert (
            announcement(ap, ah, remote, "list", before=page["next_cursor"])["items"][
                0
            ]["id"]
            == old_id
        )
        notices = [
            m
            for m in _history(ap, ah, remote)["items"]
            if m.get("system", {}).get("type") == "group.announcement_published"
        ]
        assert [m["system"]["announcement_id"] for m in notices] == [
            old_id,
            latest["id"],
        ]
        media = (
            f"{PREFIX}/groups/{remote['id']}/announcements/{latest['id']}/images/{mid}"
        )
        assert ap.get(media, headers=ah).content == image_bytes
        image_ref = {"announcement_id": latest["id"], "media_id": mid}
        assert agent_announcement_image(ap, ah, remote, "read", **image_ref) == {
            "mime_type": "image/png",
            "base64": upload_fields["base64"],
        }
        assert (
            agent_announcement_image(bp, bh, home, "read", **image_ref)["base64"]
            == upload_fields["base64"]
        )
        assert (
            agent_announcement_image(
                ap, ah, remote, "read", variant="thumb", **image_ref
            )["mime_type"]
            == "image/jpeg"
        )
        agent_announcement_image(
            ap, other, remote, "read", status=404, account=SECOND, **image_ref
        )
        agent_announcement_image(
            ap, ah, remote, "read", status=404, announcement_id=old_id, media_id=mid
        )
        _chat(ap, other, "/groups/apply", {"conversation": remote})
        requests = _request(bp, bh, "/chat/notices/list", {"filter": "pending"})[
            "items"
        ]
        application = next(
            item for item in requests if item["type"] == "group_application"
        )
        _request(
            bp,
            bh,
            "/chat/notices/execute_action",
            {
                "notification_id": application["id"],
                "action_id": "approve",
            },
        )
        _until(
            lambda: _chat(ap, other, "/conversations")["items"],
            lambda rows: any(row["conversation"] == remote for row in rows),
        )
        assert (
            agent_announcement_image(
                ap, other, remote, "read", account=SECOND, **image_ref
            )["base64"]
            == upload_fields["base64"]
        )
        _chat(
            bp,
            bh,
            "/groups/remove_member",
            {
                "conversation": home,
                "user_id": _chat(ap, other, "/me")["user_id"],
            },
        )
        agent_announcement_image(
            ap, other, remote, "read", status=404, account=SECOND, **image_ref
        )
        assert ap.get(media, headers=other).status_code == 404
        assert (
            ap.get(media + "?variant=thumb", headers=ah).headers["content-type"]
            == "image/jpeg"
        )
        agent_announcement(
            bp, bh, home, "delete", announcement_id=latest["id"], operation_id="delete"
        )
        assert ap.get(media, headers=ah).status_code == 404
        agent_announcement_image(ap, ah, remote, "read", status=404, **image_ref)
        assert announcement(ap, ah, remote, "list")["items"][0]["id"] == old_id
        _until(
            lambda: ap.get("/events?include_groups=true", headers=ah).json()["items"],
            lambda items: any(
                item["type"] == "group.announcement_changed"
                and item["action"] == "delete"
                and item["announcement_id"] == latest["id"]
                for item in items
            ),
        )


def test_announcement_image_stage_keeps_request_and_decoded_size_limits(tmp_path):
    path = tmp_path / "image-limit.db"
    with TestClient(create_app(path)) as api:
        _, auth = register(api, "Group owner")
        group = _request(
            api,
            auth,
            "/chat/groups/create",
            {
                "name": "Announcement media",
                "operation_id": "image-limit-group",
            },
        )["conversation"]
        route = PREFIX + IMAGE_STAGE_PATH
        request_budget = MAX_IMAGE_BASE64 + 64 * 1024
        oversized_request = api.post(
            route,
            headers={
                **auth,
                "Content-Type": "application/json",
                "Content-Length": str(request_budget + 1),
            },
            content=b"{}",
        )
        assert oversized_request.status_code == 413
        assert oversized_request.json()["error"]["code"] == "payload_too_large"

        oversized_image = announcement_upload_fields(bytes(MAX_BYTES + 1))
        assert len(oversized_image["base64"]) == MAX_IMAGE_BASE64
        body = {"conversation": group, **oversized_image}
        request = api.build_request("POST", route, headers=auth, json=body)
        assert int(request.headers["content-length"]) < request_budget
        response = api.send(request)
        assert response.status_code == 413
        assert response.json()["error"]["code"] == "payload_too_large"
    with connection(path) as db:
        assert db.execute("SELECT count(*) FROM media").fetchone()[0] == 0


def test_federated_owner_can_publish_images_and_moderate_at_group_home(tmp_path):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), (aa, ba), _, _, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        item = _send(bp, bh, home, "before-owner-inheritance")
        _history(ap, ah, remote)
        deleted = bp.post(
            "/me/account/delete", headers=bh, json={"confirm_account": ACCOUNT}
        )
        assert deleted.status_code == 204, deleted.text
        _until(
            lambda: _chat(ap, ah, "/groups/profile", {"conversation": remote}),
            lambda profile: profile.get("role") == "owner",
        )
        with connection(b.database, write=True) as db:
            db.execute(
                "UPDATE messages SET created_at='2020-01-01T00:00:00Z' WHERE id=?",
                (item["id"],),
            )
        assert recall(ap, ah, remote, item["id"])["reedit_until"] is None
        assert (
            audit(aa, a, remote, item["id"])["original"]["content"][0]["text"]
            == "before-owner-inheritance"
        )
        assert audit(ba, b, home, item["id"])["original"] is not None
        assert _history(ap, ah, remote)["items"][0]["status"] == "recalled"
        upload = agent_announcement_image(
            ap, ah, remote, "stage", **announcement_upload_fields(png())
        )
        mid = upload["media_id"]
        fields = {
            "markdown": "Remote owner",
            "image_ids": [mid],
            "operation_id": "remote-owner",
        }
        article = agent_announcement(ap, ah, remote, "publish", **fields)[
            "announcement"
        ]
        assert (
            agent_announcement(ap, ah, remote, "publish", **fields)["announcement"]
            == article
        )
        replacement = agent_announcement_image(
            ap, ah, remote, "stage", **announcement_upload_fields(png("blue"))
        )
        updated = agent_announcement(
            ap,
            ah,
            remote,
            "update",
            announcement_id=article["id"],
            markdown="**Remote owner edited**",
            image_ids=[replacement["media_id"]],
            operation_id="remote-update",
        )["announcement"]
        assert updated["id"] == article["id"]
        assert updated["created_at"] == article["created_at"]
        assert updated["markdown"] == "**Remote owner edited**"
        path = (
            f"{PREFIX}/groups/{remote['id']}/announcements/{article['id']}/images/{mid}"
        )
        assert ap.get(path, headers=ah).status_code == 404
        current_ref = {
            "announcement_id": article["id"],
            "media_id": replacement["media_id"],
        }
        result = agent_announcement_image(ap, ah, remote, "read", **current_ref)
        assert base64.b64decode(result["base64"], validate=True) == png("blue")
        removed = agent_announcement(
            ap,
            ah,
            remote,
            "delete",
            announcement_id=article["id"],
            operation_id="remote-delete",
        )
        assert removed["announcement_id"] == article["id"]
        agent_announcement_image(ap, ah, remote, "read", status=404, **current_ref)
        with connection(b.database) as db:
            assert not db.execute(
                "SELECT 1 FROM chat_announcement_media WHERE media_id=?", (mid,)
            ).fetchone()


@pytest.mark.parametrize("accept", [True, False], ids=["accepted", "rejected"])
def test_origin_group_recall_covers_active_local_readers(tmp_path, accept):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), _, bindings, routes, _, _):
        sender, reader, owner = (
            _login(ap, ACCOUNT),
            _login(ap, SECOND),
            _login(bp, ACCOUNT),
        )
        _, frozen = register(ap, "Frozen reader")
        _, home, remote = _joined(a, b, ap, bp, sender, owner)
        for member in (reader, frozen):
            _chat(ap, member, "/groups/apply", {"conversation": remote})
            requests = _request(bp, owner, "/chat/notices/list", {"filter": "pending"})
            application = next(
                x for x in requests["items"] if x["type"] == "group_application"
            )
            _request(
                bp,
                owner,
                "/chat/notices/execute_action",
                {
                    "notification_id": application["id"],
                    "action_id": "approve",
                },
            )
            _history(ap, member, remote)

        upload = _upload(ap, sender, remote, png(), "origin.png", "image/png")
        item = _send(
            ap,
            sender,
            remote,
            "origin-group",
            content=[
                {"type": "text", "text": "original group body"},
                {"type": "image", "media_id": upload["media_id"]},
            ],
        )
        mid = item["id"]
        reply = _send(ap, sender, remote, "origin-quote", reply_to_message_id=mid)

        def message(api, auth, conversation):
            return next(
                row
                for row in _history(api, auth, conversation)["items"]
                if row["id"] == mid
            )

        def quote(auth):
            return _chat(ap, auth, f"/messages/{reply['id']}")["reply_to"]

        def events(auth):
            return [
                row
                for row in _request(ap, auth, "/events?include_groups=true")["items"]
                if row.get("message_id") == mid
            ]

        saved = message(ap, reader, remote)
        assert saved["content"] == item["content"]
        assert message(ap, frozen, remote)["content"] == saved["content"]
        owner_copy = message(bp, owner, home)
        original_quote = quote(reader)
        image = PREFIX + "/media/" + saved["content"][1]["media_id"]
        for member in (reader, frozen):
            assert ap.get(image, headers=member).content == png()

        _chat(
            bp,
            owner,
            "/groups/remove_member",
            {
                "conversation": home,
                "user_id": _chat(ap, frozen, "/me")["user_id"],
            },
        )
        _until(
            lambda: _history(ap, frozen, remote),
            lambda page: page["send_capability"]["reason"] == "not_member",
        )
        assert message(ap, frozen, remote)["content"] == saved["content"]
        backup = dict(routes)
        routes.clear()
        try:
            assert recall(ap, sender, remote, mid)["pending"]
            with connection(a.database, write=True) as db:
                (attempt,) = db.execute(
                    "SELECT generation,target_instance,target_id,position FROM chat_recall_attempts WHERE message_id=?",
                    (mid,),
                ).fetchall()
                generation = attempt["generation"]
                assert hidden(db, SECOND, remote["id"], mid, generation)
                assert not hidden(db, SECOND, remote["id"], mid, None)
                assert not hidden(db, SECOND, remote["id"], mid, "repaired-generation")
                for field, value in (
                    ("visible_after", attempt["position"]),
                    ("verified_generation", "old-generation"),
                ):
                    db.execute("SAVEPOINT grant_boundary")
                    db.execute(
                        f"""UPDATE federation_group_cache_grants SET {field}=?
                            WHERE (group_instance,group_id)=(?,?)
                            AND viewer_id=(SELECT federation_id FROM users WHERE account=?)""",
                        (
                            value,
                            attempt["target_instance"],
                            attempt["target_id"],
                            SECOND,
                        ),
                    )
                    assert not hidden(db, SECOND, remote["id"], mid, generation)
                    db.execute("ROLLBACK TO grant_boundary")
                    db.execute("RELEASE grant_boundary")
            for member in (sender, reader):
                observed = message(ap, member, remote)
                assert (
                    observed["status"] == "recalled"
                    and observed["recall_state"] == "pending"
                )
                assert observed["content"] is None
                assert (
                    quote(member)["recalled"]
                    and quote(member)["preview"] == "引用消息已撤回"
                )
                assert (
                    ap.get(image + "?variant=thumb", headers=member).status_code == 404
                )
                assert ap.get(image + "/metadata", headers=member).status_code == 404
                assert (
                    sum(
                        row["type"] == "message.recall_pending"
                        for row in events(member)
                    )
                    == 1
                )
            assert message(bp, owner, home)["content"] == owner_copy["content"]
            assert message(ap, frozen, remote)["content"] == saved["content"]
            assert quote(frozen) == original_quote
            assert ap.get(image, headers=frozen).content == png()

            from test_federation_directory import _call

            low_level = _call(
                ap,
                "/groups/cached-history",
                {
                    "group": {
                        "instance_id": bindings[1]["identity"]["instance_id"],
                        "group_id": home["id"],
                    }
                },
                reader,
            )
            assert next(row for row in low_level["items"] if row["id"] == mid)["recall"]

            if not accept:
                with connection(b.database, write=True) as db:
                    db.execute(
                        "UPDATE federation_group_messages SET payload=json_set(payload,'$.created_at','2020-01-01T00:00:00Z') WHERE id=?",
                        (mid,),
                    )
        finally:
            routes.update(backup)

        terminal = "message.recalled" if accept else "message.recall_failed"
        for member in (sender, reader):
            observed_events = _until(
                lambda member=member: events(member),
                lambda rows: any(row["type"] == terminal for row in rows),
            )
            assert sum(row["type"] == terminal for row in observed_events) == 1
        if accept:
            assert message(ap, reader, remote)["content"] is None
            assert quote(reader)["recalled"]
            assert ap.get(image, headers=reader).status_code == 404
            with connection(a.database) as db:
                assert not db.execute(
                    "SELECT 1 FROM chat_app_group_media WHERE id=?",
                    (image.rsplit("/", 1)[1],),
                ).fetchone()
        else:
            assert message(ap, reader, remote) == {
                **saved,
                "created_at": "2020-01-01T00:00:00Z",
            }
            assert quote(reader) == original_quote
            assert ap.get(image, headers=reader).content == png()
            failed = message(ap, sender, remote)
            assert (
                failed["recall_state"] == "failed"
                and failed["content"] == item["content"]
            )
        assert message(ap, frozen, remote)["content"] == saved["content"]
        assert quote(frozen) == original_quote
        assert ap.get(image, headers=frozen).content == png()
        assert not any(
            row["type"].startswith("message.recall") for row in events(frozen)
        )
