from concurrent.futures import ThreadPoolExecutor

from bb_auth_contract.conversation import direct_id
from bb_auth_contract.notification_preferences import (
    QUERY_OPTION,
    NotificationPreferencePut,
    NotificationReplayPage,
)
from fastapi.testclient import TestClient
from space_support import call, publish
from test_chat import chat  # noqa: F401
from test_voice_calls import auth, command, invite, ref

from bb_server.app import create_app
from bb_server.storage import connection

CONVERSATIONS = "/chat/app/conversations"
SNAPSHOT = CONVERSATIONS + "/notification-preferences"
OPT_IN = {QUERY_OPTION: "true"}


def preference(cid):
    return f"{CONVERSATIONS}/{cid}/notification-preference"


def update(api, headers, cid, operation, revision=0, *, muted=True):
    request = NotificationPreferencePut(
        muted=muted, expected_revision=revision, operation_id=operation
    )
    return api.put(preference(cid), headers=headers, json=request.model_dump())


def feed(api, who, *, after=0, **flags):
    reply = api.get(
        "/events",
        headers=who,
        params={**OPT_IN, "after_event_id": after, **flags},
    )
    assert reply.status_code == 200, reply.text
    NotificationReplayPage.model_validate(reply.json())
    return reply.json()["items"]


def test_preference_cas_replay_snapshot_and_old_wire(chat):  # noqa: F811
    api, path, (alice, bob, carol) = chat
    cid = direct_id(alice[0], bob[0])
    ah, bh, ch = alice[1], bob[1], carol[1]
    second = auth(api, alice[0])

    assert api.get(preference(cid)).status_code == 401
    assert update(api, ch, cid, "outsider").status_code == 404
    assert api.get(preference(cid), headers=ah).json()["revision"] == 0
    assert update(api, ah, cid, "initial-noop", muted=False).json()["revision"] == 0
    assert feed(api, ah) == []

    with ThreadPoolExecutor(max_workers=2) as pool:
        attempts = [
            pool.submit(update, api, headers, cid, operation)
            for headers, operation in [(ah, "device-one"), (second, "device-two")]
        ]
        first, other = (job.result() for job in attempts)
    assert sorted((first.status_code, other.status_code)) == [200, 409]
    winner = "device-one" if first.status_code == 200 else "device-two"
    success, conflict = (first, other) if first.status_code == 200 else (other, first)
    assert conflict.json()["error"]["code"] == "revision_conflict"
    assert conflict.json()["current"] == success.json()
    assert (
        update(api, second, cid, winner, muted=False).json()["error"]["code"]
        == "idempotency_conflict"
    )

    saved = feed(api, second)
    assert len(saved) == 1
    assert saved[0]["type"] == "conversation.notification_preference_changed"
    assert saved[0]["revision"] == 1 and saved[0]["muted"] is True
    assert (
        api.get("/events/head", headers=second, params=OPT_IN).json()["event_id"]
        == saved[0]["event_id"]
    )
    assert api.get("/events/head", headers=second).json() == {"event_id": 0}
    assert not api.get("/events", headers=second).json()["items"]
    assert not feed(api, bh)
    with api.websocket_connect(
        f"/events?{QUERY_OPTION}=true", headers=second
    ) as socket:
        assert socket.receive_json() == saved[0]

    snap = api.get(SNAPSHOT, headers=second).json()
    assert snap == {"items": [success.json()], "event_id": saved[0]["event_id"]}
    assert update(api, second, cid, "same-value", 1).json() == success.json()
    cleared = update(api, second, cid, "clear", 1, muted=False).json()
    assert cleared["revision"] == 2 and cleared["muted"] is False
    with TestClient(create_app(path)) as reopened:
        assert update(reopened, second, cid, winner).json() == success.json()
        assert reopened.get(SNAPSHOT, headers=second).json()["items"] == [cleared]
        assert [e["revision"] for e in feed(reopened, second)] == [1, 2]


def test_preference_event_receipt_and_state_roll_back_together(chat):  # noqa: F811
    api, path, (alice, bob, _) = chat
    cid = direct_id(alice[0], bob[0])
    with connection(path, write=True) as db:
        db.execute(
            """CREATE TRIGGER reject_notification_receipt BEFORE INSERT ON conversation_notification_operations
               BEGIN SELECT RAISE(ABORT,'injected failure'); END"""
        )
    failed = update(api, alice[1], cid, "retry")
    assert (
        failed.status_code == 503
        and failed.json()["error"]["code"] == "storage_unavailable"
    )
    assert api.get(SNAPSHOT, headers=alice[1]).json() == {"items": [], "event_id": 0}
    assert feed(api, alice[1]) == []
    with connection(path, write=True) as db:
        db.execute("DROP TRIGGER reject_notification_receipt")
    assert update(api, alice[1], cid, "retry").json()["revision"] == 1


def test_group_request_mention_and_membership_projection(chat):  # noqa: F811
    api, _, (alice, bob, carol) = chat
    ah, bh, ch = alice[1], bob[1], carol[1]
    created = api.post(
        "/chat/groups/create",
        headers=ah,
        json={"name": "Group", "operation_id": "create"},
    )
    assert created.status_code == 200, created.text
    group = created.json()["conversation"]
    cid = group["id"]

    application = api.post(
        "/chat/app/groups/apply", headers=bh, json={"conversation": group}
    )
    assert application.status_code == 200, application.text
    rid = application.json()["request_ids"][0]
    assert update(api, bh, cid, "before-join").status_code == 404
    (notice,) = [e for e in feed(api, ah) if e["type"] == "group.enrollment_notice"]
    assert (notice["kind"], notice["state"], notice["action"]) == (
        "group_application",
        "pending",
        "show",
    )
    assert notice["target"] == group and notice["request_id"] == rid
    assert not feed(api, ch)
    read = api.post(
        "/chat/notices/mark_read",
        headers=ah,
        json={"notification_id": notice["notice_id"]},
    )
    assert read.status_code == 200, read.text
    (read_notice,) = feed(api, ah, after=notice["event_id"])
    assert read_notice["state"] == "read" and read_notice["action"] == "cancel"
    assert read_notice["revision"] > notice["revision"]

    settled = api.post(
        "/chat/notices/execute_action",
        headers=ah,
        json={"notification_id": notice["notice_id"], "action_id": "approve"},
    )
    assert settled.status_code == 200, settled.text
    (result,) = [e for e in feed(api, bh) if e["type"] == "group.enrollment_notice"]
    assert result["request_id"] == rid and result["state"] == "accepted"
    assert update(api, bh, cid, "joined").json()["revision"] == 1

    sent = api.post(
        "/messages",
        headers=ah,
        json={
            "conversation": group,
            "client_nonce": "mention",
            "content": [
                {"type": "mention", "account": bob[0]},
            ],
        },
    )
    assert sent.status_code == 200, sent.text
    message_id = sent.json()["id"]
    for headers, expectation in ((ah, "none"), (bh, "self")):
        (event,) = [
            e
            for e in feed(api, headers, include_groups="true")
            if e.get("message_id") == message_id
        ]
        assert event["mention"] == expectation
        (original,) = [
            e
            for e in api.get("/events?include_groups=true", headers=headers).json()[
                "items"
            ]
            if e.get("message_id") == message_id
        ]
        assert "mention" not in original

    removed = api.post(
        "/chat/groups/remove_member",
        headers=ah,
        json={"conversation": group, "account": bob[0]},
    )
    assert removed.status_code == 200, removed.text
    assert api.get(preference(cid), headers=bh).status_code == 404
    assert update(api, bh, cid, "joined").status_code == 404
    assert api.get(SNAPSHOT, headers=bh).json()["items"] == []
    assert not any(
        e["type"] == "conversation.notification_preference_changed"
        for e in feed(api, bh)
    )


def test_space_recipient_coalescing_and_cancellation(chat):  # noqa: F811
    api, _, (alice, bob, carol) = chat
    call(api, bob, "set_follow", target_account=alice[0], following=True)
    assert not feed(api, bob[1], include_federation="true")
    (followed,) = feed(api, alice[1])
    assert followed["interaction_kind"] == "follow" and followed["action"] == "show"
    call(api, bob, "set_follow", target_account=alice[0], following=False)
    (unfollowed,) = feed(api, alice[1], after=followed["event_id"])
    assert unfollowed["notice_id"] == followed["notice_id"]
    assert unfollowed["action"] == "cancel"

    post = publish(api, alice)
    call(api, bob, "set_like", post_id=post, liked=True)
    (liked,) = feed(api, alice[1], after=unfollowed["event_id"])
    assert liked["post_ref"]["post_id"] == post and liked["action"] == "show"
    call(api, carol, "set_like", post_id=post, liked=True)
    (aggregate,) = feed(api, alice[1], after=liked["event_id"])
    assert (
        aggregate["notice_id"] == liked["notice_id"] and aggregate["action"] == "update"
    )
    (coalesced,) = feed(api, alice[1], after=unfollowed["event_id"])
    assert coalesced["notice_id"] == aggregate["notice_id"]
    assert (
        coalesced["action"] == "show"
        and coalesced["occurred_at"] == liked["occurred_at"]
    )
    call(api, bob, "set_like", post_id=post, liked=False)
    call(api, carol, "set_like", post_id=post, liked=False)
    (cancelled,) = feed(api, alice[1], after=aggregate["event_id"])
    assert (
        cancelled["notice_id"] == liked["notice_id"] and cancelled["action"] == "cancel"
    )
    assert not feed(api, bob[1]) and not feed(api, carol[1])


def test_call_replay_uses_current_version_and_authorized_recipient(chat):  # noqa: F811
    api, path, (alice, bob, carol) = chat
    ar, br = ref(path, alice[0]), ref(path, bob[0])
    ringing = invite(api, alice[1], br)["call"]
    (incoming,) = feed(api, bob[1], include_calls="true")
    assert incoming["type"] == "call.incoming"
    assert incoming["conversation"]["id"] == direct_id(alice[0], bob[0])
    assert incoming["call"]["call_id"] == ringing["call_id"]
    assert incoming["call"]["expires_at"] == ringing["expires_at"]
    assert not feed(api, carol[1], include_calls="true")
    ended = command(api, bob[1], ar, ringing, "reject")["call"]
    history = feed(api, bob[1], include_calls="true")
    assert not any(event["type"] == "call.incoming" for event in history)
    call_events = [event for event in history if "call" in event]
    assert call_events[-1]["call"]["state"] == "ended"
    assert (
        call_events[-1]["call"]["state_version"]
        == ended["state_version"]
        > ringing["state_version"]
    )


def test_federated_preferences_replay_membership_and_pair_generation(tmp_path):
    from test_chat_app import _chat, _history, _joined, _send, app_nodes
    from test_federation_directory import ACCOUNT, SECOND, _call, _login, _pair
    from test_federation_recovery import _until

    with app_nodes(tmp_path) as ((a, b), (ap, bp), (aa, ba), bindings, _, _, _):
        ah, bh, outsider = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        local, home, remote = _joined(a, b, ap, bp, ah, bh)
        assert update(ap, outsider, remote["id"], "outsider").status_code == 404
        alias = "group:" + "a" * 32
        with connection(a.database, write=True) as db:
            db.execute(
                "UPDATE chat_app_groups SET id=? WHERE id=?", (alias, remote["id"])
            )
        saved = update(ap, ah, alias, "remote-group")
        assert saved.status_code == 200 and saved.json()["conversation"] == remote
        assert update(ap, ah, remote["id"], "remote-group").json() == saved.json()
        assert ap.get(preference(alias), headers=outsider).status_code == 404
        assert ap.get(preference(local["id"]), headers=ah).json()["revision"] == 0

        me = _chat(ap, ah, "/me")["user_id"]
        remote_account = next(
            item
            for item in _chat(ap, ah, "/users/search", {"query": ACCOUNT})["items"]
            if item["user_id"] != me
        )
        direct = remote_account["conversation"]
        assert update(ap, ah, direct["id"], "remote-direct").status_code == 200
        assert update(ap, outsider, direct["id"], "spoofed-dm").status_code == 404
        assert bp.get(preference(direct["id"]), headers=bh).json()["revision"] == 0

        result = _until(
            lambda: [e for e in feed(ap, ah) if e["type"] == "group.enrollment_notice"],
            bool,
        )[0]
        assert result["target"] == remote and result["state"] == "accepted"
        legacy = ap.get(
            "/events?include_groups=true&include_notice_changes=true", headers=ah
        )
        assert legacy.status_code == 200, legacy.text
        assert all(
            event.get("notification_id") != result["notice_id"]
            for event in legacy.json()["items"]
        )

        root = _chat(bp, bh, "/groups/members", {"conversation": home})["items"]
        member = next(m for m in root if m["user_id"] == me)
        sent = _send(
            bp,
            bh,
            home,
            "remote-mention",
            content=[{"type": "mention", "account": ACCOUNT, "user_id": me}],
        )
        _history(ap, ah, remote)
        (event,) = [
            e
            for e in feed(ap, ah, include_groups="true", include_federation="true")
            if e.get("message_id") == sent["id"]
        ]
        assert event["mention"] == "self" and event["direction"] == "incoming"
        assert member["account"] == ACCOUNT
        sent_dm = _send(ap, ah, direct, "cross-server-same-number")
        (incoming,) = [
            e
            for e in feed(bp, bh, include_federation="true")
            if e.get("message_id") == sent_dm["id"]
        ]
        assert incoming["direction"] == "incoming"

        a.write(
            aa, "/peers/unpair", {"instance_id": bindings[1]["identity"]["instance_id"]}
        )
        assert ap.get(preference(remote["id"]), headers=ah).status_code == 404
        assert ap.get(preference(direct["id"]), headers=ah).status_code == 404
        assert ap.get(SNAPSHOT, headers=ah).json()["items"] == []
        assert not any(
            e["type"] == "conversation.notification_preference_changed"
            for e in feed(ap, ah)
        )
        _until(
            lambda: _call(
                bp,
                "/peers/access",
                {"instance_id": bindings[0]["identity"]["instance_id"]},
                bh,
            ),
            lambda result: not result["paired"],
        )
        _pair(a, aa, b, ba, bindings[1])
        _history(ap, ah, remote)
        assert ap.get(preference(remote["id"]), headers=ah).json()["revision"] == 0
        assert ap.get(preference(direct["id"]), headers=ah).json()["revision"] == 0
        assert (
            update(ap, ah, direct["id"], "remote-direct").json()["error"]["code"]
            == "idempotency_conflict"
        )


def test_space_federated_reply_and_follow_only_reach_their_recipient(tmp_path):
    from test_chat_app import app_nodes
    from test_federation_directory import ACCOUNT, SECOND, _login
    from test_federation_recovery import _until
    from test_wave_two import space_call

    with app_nodes(tmp_path) as ((_, b), (ap, bp), _, bindings, _, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        author = (ACCOUNT, bh)
        other = (SECOND, _login(bp, SECOND))
        target_ref = ref(b.database, ACCOUNT)
        space_call(
            ap,
            ah,
            "set_follow",
            author=target_ref,
            following=True,
            operation_id="follows",
        )
        our = [
            e
            for e in feed(ap, ah, include_federation="true")
            if e["type"] == "space.interaction_notice"
        ]
        assert our == []
        (followed,) = [e for e in feed(bp, bh) if e.get("interaction_kind") == "follow"]
        assert (
            followed["actor_ref"]["instance_id"]
            == bindings[0]["identity"]["instance_id"]
        )

        post_id = publish(bp, author)
        post_ref = {
            "instance_id": bindings[1]["identity"]["instance_id"],
            "post_id": post_id,
        }
        root = space_call(
            ap, ah, "create_comment", post=post_ref, text="Root", operation_id="root"
        )
        reply_id = call(
            bp,
            other,
            "create_comment",
            post_id=post_id,
            reply_to_id=root["comment"]["comment_id"],
            text="Reply",
        )["resource_id"]
        shown = _until(
            lambda: [e for e in feed(ap, ah) if e.get("interaction_kind") == "reply"],
            bool,
        )[0]
        assert shown["comment_ref"] == {**post_ref, "comment_id": reply_id}
        assert not any(e.get("interaction_kind") == "reply" for e in feed(bp, bh))
        call(bp, other, "delete_comment", comment_id=reply_id)
        cancelled = _until(
            lambda: [
                e
                for e in feed(ap, ah, after=shown["event_id"])
                if e.get("interaction_kind") == "reply"
            ],
            bool,
        )[0]
        assert cancelled["notice_id"] == shown["notice_id"]
        assert cancelled["action"] == "cancel" and cancelled["comment_ref"] is None

        repost = space_call(
            ap, ah, "repost", original=post_ref, text="Repost", operation_id="repost"
        )
        repost_notice = _until(
            lambda: [e for e in feed(bp, bh) if e.get("interaction_kind") == "repost"],
            bool,
        )[0]
        assert repost_notice["post_ref"] == repost["post"]
        assert (
            repost_notice["comment_ref"] is None and repost_notice["action"] == "show"
        )
        assert not any(e.get("interaction_kind") == "repost" for e in feed(ap, ah))
        call(ap, (ACCOUNT, ah), "delete_post", post_id=repost["post"]["post_id"])
        cancelled_repost = _until(
            lambda: [
                e
                for e in feed(bp, bh, after=repost_notice["event_id"])
                if e.get("interaction_kind") == "repost"
            ],
            bool,
        )[0]
        assert cancelled_repost["notice_id"] == repost_notice["notice_id"]
        assert cancelled_repost["action"] == "cancel"
