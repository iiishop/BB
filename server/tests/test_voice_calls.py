"""Voice signaling against the real app, storage and paired HTTPS listeners."""

import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from hashlib import sha256

import pytest
from argon2 import PasswordHasher
from bb_auth_contract import chat_v2 as v2
from bb_auth_contract.call_federation import PeerCallSignals
from bb_auth_contract.calls import PREFIX, CallSignalQuery
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation import UserRef
from fastapi.testclient import TestClient
from test_admin import HEADERS, change, client_for, login
from test_admin import PASSWORD as ADMIN_PASSWORD
from test_auth import register
from test_federation import DOMAINS, Node, ingress
from test_federation_directory import _pair
from test_federation_recovery import _until

from bb_server import call_store
from bb_server.app import create_app
from bb_server.chat_app_ids import user_id
from bb_server.federation_direct_chat import conversation_id
from bb_server.storage import connection


def audio_sdp(marker):
    return (
        f"v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=fingerprint:sha-256 {marker}\r\n"
    )


def user(api, path, name):
    account = register(api, username=name).json()["account"]
    return account, auth(api, account), ref(path, account)


def auth(api, account):
    reply = api.post("/auth/login", json={"account": account, "password": "Abc123"})
    assert reply.status_code == 200, reply.text
    return {"Authorization": "Bearer " + reply.json()["token"]}


def ref(path, account):
    from bb_server.federation_store import FederationStore

    with connection(path) as db:
        user_id = db.execute(
            "SELECT federation_id FROM users WHERE account=?", (account,)
        ).fetchone()[0]
    return {
        "user_id": user_id,
        "instance_id": FederationStore(path).local()[1].instance_id,
    }


def request(api, who, action, body, *, status=200):
    reply = api.post(PREFIX + "/" + action, json=body, headers=who)
    assert reply.status_code == status, reply.text
    return reply.json()


def invite(api, who, peer, operation_id="invite-one", *, action="invite", status=200):
    target = (
        {"user_id": user_id(UserRef.model_validate(peer))}
        if action == "invite-user"
        else {"peer": peer}
    )
    return request(
        api,
        who,
        action,
        {
            **target,
            "operation_id": operation_id,
            "protocol": "bb-audio-v1",
        },
        status=status,
    )


def command(api, who, peer, call, action, *, status=200, **extra):
    return request(
        api,
        who,
        "control",
        {
            "peer": peer,
            "call_id": call["call_id"],
            "state_version": call["state_version"],
            "ice_generation": call["ice_generation"],
            "expires_at": call["expires_at"],
            "action": action,
            "operation_id": extra.pop("operation_id", action + "-one"),
            **extra,
        },
        status=status,
    )


def events(api, who, *, calls=True):
    reply = api.get(
        "/events", params={"include_calls": str(calls).lower()}, headers=who
    )
    assert reply.status_code == 200, reply.text
    return reply.json()["items"]


def signal_page(api, who, peer, call, *, status=200, **options):
    return request(
        api,
        who,
        "signals",
        {
            "peer": peer,
            "call_id": call["call_id"],
            "state_version": call["state_version"],
            "ice_generation": call["ice_generation"],
            "expires_at": call["expires_at"],
            **options,
        },
        status=status,
    )


def assert_bidirectional_signals(caller, callee, connecting):
    caller_api, caller_auth, caller_ref = caller
    callee_api, callee_auth, callee_ref = callee
    offer, answer = (
        audio_sdp("synthetic-audio-offer"),
        audio_sdp("synthetic-audio-answer"),
    )
    command(caller_api, caller_auth, callee_ref, connecting, "offer", sdp=offer)
    assert (
        command(callee_api, callee_auth, caller_ref, connecting, "answer", sdp=answer)[
            "call"
        ]["state"]
        == "connecting"
    )
    assert (
        command(
            caller_api,
            caller_auth,
            callee_ref,
            connecting,
            "renew",
            media_connected=True,
        )["call"]["state"]
        == "connecting"
    )
    active = command(
        callee_api, callee_auth, caller_ref, connecting, "renew", media_connected=True
    )["call"]
    assert active["state"] == "active"
    assert active["ice_generation"] == connecting["ice_generation"]
    assert active["state_version"] == connecting["state_version"] + 1

    for sender, receiver, kind, sdp, port in (
        (caller, callee, "offer", offer, 41000),
        (callee, caller, "answer", answer, 42000),
    ):
        send_api, send_auth, send_ref = sender
        recv_api, recv_auth, recv_ref = receiver
        page = signal_page(recv_api, recv_auth, send_ref, connecting)
        (description,) = page["items"]
        assert (description["kind"], description["sdp"]) == (kind, sdp)
        candidate = {
            "candidate": f"candidate:1 1 udp 2122260223 192.0.2.1 {port} typ host",
            "sdp_mid": "audio",
            "sdp_mline_index": 0,
        }
        op = "candidate-after-connect"
        rejected = command(
            send_api,
            send_auth,
            recv_ref,
            connecting,
            "candidate",
            operation_id=op,
            status=409,
            **candidate,
        )
        assert rejected["error"]["code"] == "call_stale"
        assert not signal_page(
            recv_api, recv_auth, send_ref, connecting, after_cursor=page["next_cursor"]
        )["items"]
        receipt = command(
            send_api,
            send_auth,
            recv_ref,
            active,
            "candidate",
            operation_id=op,
            **candidate,
        )
        assert (
            command(
                send_api,
                send_auth,
                recv_ref,
                active,
                "candidate",
                operation_id=op,
                **candidate,
            )
            == receipt
        )
        continued = signal_page(
            recv_api, recv_auth, send_ref, connecting, after_cursor=page["next_cursor"]
        )
        (received,) = continued["items"]
        assert received["kind"] == "candidate"
        assert received["ice_generation"] == active["ice_generation"]
        assert {key: received[key] for key in candidate} == candidate
        assert continued["next_cursor"] == received["cursor"]
    return active


def assert_ice_restart_request(caller, callee, call):
    caller_api, caller_auth, caller_ref = caller
    callee_api, callee_auth, callee_ref = callee
    generation = call["ice_generation"]
    action = "ice_restart_request"
    opt_in = {"include_ice_restart_requests": True}

    sent = command(callee_api, callee_auth, caller_ref, call, action)
    assert sent["call"]["state_version"] == call["state_version"]
    assert sent["call"]["ice_generation"] == generation
    assert sent["call"]["state"] == call["state"]
    assert sent["call"]["expires_at"] == call["expires_at"]
    assert command(callee_api, callee_auth, caller_ref, call, action) == sent
    assert (
        command(
            callee_api,
            callee_auth,
            caller_ref,
            call,
            action,
            operation_id="retry-other-id",
        )["call"]
        == sent["call"]
    )

    page = signal_page(caller_api, caller_auth, callee_ref, call, **opt_in)
    (notice,) = [item for item in page["items"] if item["kind"] == action]
    assert notice["ice_generation"] == generation
    assert all(
        notice[field] is None
        for field in ("sdp", "candidate", "sdp_mid", "sdp_mline_index")
    )
    assert page["next_cursor"] == notice["cursor"]
    assert signal_page(caller_api, caller_auth, callee_ref, call, **opt_in) == page
    continued = signal_page(
        caller_api,
        caller_auth,
        callee_ref,
        call,
        after_cursor=notice["cursor"],
        **opt_in,
    )
    assert continued["items"] == []
    assert continued["next_cursor"] == notice["cursor"]
    assert signal_page(caller_api, caller_auth, callee_ref, call)["items"] == [
        item for item in page["items"] if item["kind"] != action
    ]
    assert action not in {
        item["kind"]
        for item in signal_page(callee_api, callee_auth, caller_ref, call, **opt_in)[
            "items"
        ]
    }

    restarted = command(caller_api, caller_auth, callee_ref, call, "ice_restart")[
        "call"
    ]
    assert restarted["ice_generation"] == generation + 1
    assert restarted["state_version"] == call["state_version"] + 1
    assert restarted["state"] == "connecting"
    replay = command(callee_api, callee_auth, caller_ref, call, action)
    assert replay["call"]["ice_generation"] == generation + 1
    for override in (
        {},
        {"state_version": restarted["state_version"]},
        {"ice_generation": restarted["ice_generation"]},
    ):
        assert (
            command(
                callee_api,
                callee_auth,
                caller_ref,
                {**call, **override},
                action,
                operation_id="delayed-notice",
                status=409,
            )["error"]["code"]
            == "call_stale"
        )
    assert (
        signal_page(caller_api, caller_auth, callee_ref, restarted, **opt_in)["items"]
        == []
    )
    assert (
        signal_page(callee_api, callee_auth, caller_ref, restarted, **opt_in)["items"]
        == []
    )
    return restarted


def test_ice_restart_request_opt_in_preserves_legacy_peer_query():
    actor = UserRef(instance_id="a" * 64, user_id="b" * 32)
    baseline = {
        "peer": {"instance_id": "c" * 64, "user_id": "d" * 32},
        "call_id": "e" * 32,
        "state_version": 2,
        "ice_generation": 0,
        "expires_at": 1_045.0,
        "after_cursor": 0,
    }
    for enabled in (False, True):
        query = CallSignalQuery(**baseline, include_ice_restart_requests=enabled)
        signed_body = PeerCallSignals(actor=actor, session="f" * 64, request=query)
        expected = (
            {**baseline, "include_ice_restart_requests": True} if enabled else baseline
        )
        assert signed_body.model_dump()["request"] == expected


def test_local_ice_restart_request_is_fenced_and_selected_caller_only(
    tmp_path, monkeypatch
):
    path = tmp_path / "bb.sqlite"
    now = [1_000.0]
    monkeypatch.setattr(call_store, "_MAX_SIGNALS", 2)
    with TestClient(create_app(path, clock=lambda: now[0])) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        _, eve, _ = user(api, path, "Evelyn")
        other_callee = auth(api, bob)
        other_caller = auth(api, alice)
        action = "ice_restart_request"
        ringing = invite(api, ah, br)["call"]
        accepted = command(api, bh, ar, ringing, "accept")["call"]
        offered = command(api, ah, br, accepted, "offer", sdp=audio_sdp("offer"))[
            "call"
        ]
        answered = command(api, bh, ar, offered, "answer", sdp=audio_sdp("answer"))[
            "call"
        ]
        command(api, ah, br, answered, "renew", media_connected=True)
        active = command(api, bh, ar, answered, "renew", media_connected=True)["call"]
        assert active["state"] == "active"
        assert (
            command(api, bh, ar, active, "candidate", candidate="overflow", status=409)[
                "error"
            ]["code"]
            == "call_signal_limit"
        )
        restarted = assert_ice_restart_request((api, ah, ar), (api, bh, br), active)

        for who, peer, fence, code, error in (
            (ah, br, restarted, 409, "call_action_conflict"),
            (other_callee, ar, restarted, 403, "call_device_not_selected"),
            (eve, ar, restarted, 404, "call_not_found"),
            ({}, ar, restarted, 401, "unauthenticated"),
            (bh, ar, {**restarted, "expires_at": now[0]}, 409, "call_expired"),
            (
                bh,
                ar,
                {**restarted, "expires_at": restarted["expires_at"] + 1},
                409,
                "call_stale",
            ),
        ):
            rejected = command(
                api, who, peer, fence, action, operation_id="invalid", status=code
            )
            assert rejected["error"]["code"] == error
        assert (
            command(
                api,
                bh,
                ar,
                restarted,
                action,
                operation_id="ice-new-with-payload",
                candidate="unexpected",
                status=422,
            )["error"]["code"]
            == "validation_error"
        )
        assert (
            command(api, bh, ar, restarted, action, status=409)["error"]["code"]
            == "call_idempotency_conflict"
        )
        assert (
            signal_page(
                api,
                other_caller,
                br,
                restarted,
                include_ice_restart_requests=True,
                status=403,
            )["error"]["code"]
            == "call_device_not_selected"
        )
        assert (
            signal_page(api, ah, br, restarted, include_ice_restart_requests=True)[
                "items"
            ]
            == []
        )
        command(api, bh, ar, restarted, action, operation_id="ice-new-generation")
        (notice,) = signal_page(
            api, ah, br, restarted, include_ice_restart_requests=True
        )["items"]
        assert (notice["kind"], notice["ice_generation"]) == (action, 1)
        ended = command(api, ah, br, restarted, "hangup")["call"]
        assert (
            command(api, bh, ar, ended, action, operation_id="ice-ended", status=409)[
                "error"
            ]["code"]
            == "call_ended"
        )
        assert (
            signal_page(api, ah, br, ended, include_ice_restart_requests=True)["items"]
            == []
        )
        next_ring = invite(api, ah, br, "invite-two")["call"]
        assert (
            command(
                api, bh, ar, next_ring, action, operation_id="ice-ringing", status=409
            )["error"]["code"]
            == "call_action_conflict"
        )


def age_session(path, headers):
    digest = sha256(
        headers["Authorization"].removeprefix("Bearer ").encode()
    ).hexdigest()
    with connection(path, write=True) as db:
        assert (
            db.execute(
                "UPDATE sessions SET last_seen_at=? WHERE token_hash=?",
                (time.time() - 91, digest),
            ).rowcount
            == 1
        )


@pytest.mark.parametrize("caller_is_authority", [True, False])
def test_cross_server_invite_and_ice_in_both_authority_directions(
    tmp_path, caller_is_authority
):
    with ingress(tmp_path) as (port, ca, routes, _), ExitStack() as stack:
        a, b = Node.cluster(tmp_path, ("a", "b"), port, ca)
        routes.update({DOMAINS[0]: a.port, DOMAINS[1]: b.port})
        ap, bp = [stack.enter_context(node.business()) for node in (a, b)]
        aa, ba = [stack.enter_context(node.admin()) for node in (a, b)]
        a.login(aa, first=True)
        b.login(ba, first=True)
        a.bind(aa, DOMAINS[0], 0)
        _pair(a, aa, b, ba, b.bind(ba, DOMAINS[1], 0))
        alice, ah, ar = user(ap, a.database, "Alice")
        bob, bh, br = user(bp, b.database, "Bobby")
        directions = sorted(
            ((ap, ah, ar, a.database, alice), (bp, bh, br, b.database, bob)),
            key=lambda side: side[2]["instance_id"],
        )
        caller, callee = directions if caller_is_authority else reversed(directions)
        cp, ch, cr, caller_db, caller_account = caller
        serve, target_auth, target_ref, callee_db, target_account = callee
        auth(cp, caller_account)
        search = cp.post(
            "/chat/app/users/search", headers=ch, json={"query": target_account}
        )
        assert search.status_code == 200, search.text
        (peer,) = [
            row
            for row in search.json()["items"]
            if row["user_id"] == user_id(UserRef.model_validate(target_ref))
        ]
        assert peer["presence"] == "unknown"
        assert "presence_ttl_seconds" not in peer

        def persisted():
            return call_writes(caller_db), call_writes(callee_db)

        before = persisted()
        age_session(caller_db, ch)
        assert cp.get("/auth/session", headers=ch).status_code == 200
        denied = invite(cp, ch, target_ref, action="invite-user", status=409)
        assert denied["error"]["code"] == "call_local_heartbeat_stale"
        assert persisted() == before
        assert cp.post("/auth/heartbeat", headers=ch).status_code == 200

        age_session(callee_db, target_auth)
        denied = invite(cp, ch, target_ref, action="invite-user", status=409)
        assert denied["error"]["code"] == "call_peer_offline"
        assert persisted() == before
        assert serve.post("/auth/heartbeat", headers=target_auth).status_code == 200

        ring = invite(cp, ch, target_ref, action="invite-user")["call"]
        accepted = command(serve, target_auth, cr, ring, "accept")["call"]
        active = assert_bidirectional_signals(caller[:3], callee[:3], accepted)
        restarted = assert_ice_restart_request(caller[:3], callee[:3], active)
        ended = command(cp, ch, target_ref, restarted, "hangup")["call"]
        before = persisted()
        age_session(caller_db, ch)
        age_session(callee_db, target_auth)
        assert invite(cp, ch, target_ref, action="invite-user")["call"] == ended
        assert (
            invite(cp, ch, target_ref, "new", status=409)["error"]["code"]
            == "call_local_heartbeat_stale"
        )
        assert cp.post("/auth/logout", headers=ch).status_code == 204
        assert (
            invite(cp, ch, target_ref, status=401)["error"]["code"] == "unauthenticated"
        )
        assert persisted() == before


def test_first_incoming_calls_identify_each_peer_without_message_history(tmp_path):
    path = tmp_path / "bb.sqlite"
    with TestClient(create_app(path)) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        cathy, ch, cr = user(api, path, "Cathy")
        first = invite(api, bh, ar)["call"]
        second = invite(api, ch, ar)["call"]
        with connection(path) as db:
            assert db.execute("SELECT count(*) FROM messages").fetchone()[0] == 0
            assert (
                db.execute("SELECT count(*) FROM chat_conversations").fetchone()[0] == 0
            )

        incoming = events(api, ah)
        assert [
            (row["peer_account"], row["conversation"], row["call"]["call_id"])
            for row in incoming
        ] == [
            (bob, {"type": "direct", "id": direct_id(alice, bob)}, first["call_id"]),
            (
                cathy,
                {"type": "direct", "id": direct_id(alice, cathy)},
                second["call_id"],
            ),
        ]
        for row, peer in zip(incoming, (br, cr), strict=True):
            assert row["call"]["peer_user_id"] == user_id(UserRef(**peer))
            assert row["call"]["peer_origin"] == {
                "instance_id": peer["instance_id"],
                "domain": None,
            }
        identity = v2.ExpectedIdentity(
            account=alice,
            auth_generation="first-login",
            consumer_id="voice-test",
            binding_revision=1,
        )
        for row in incoming:
            local = v2.VoiceCallEvent.model_validate(
                {
                    **{
                        key: value for key, value in row.items() if key != "occurred_at"
                    },
                    "version": 2,
                    "event_id": str(row["event_id"]),
                    "origin_identity": identity,
                }
            )
            assert local.peer_account == row["peer_account"]
            assert local.conversation.model_dump() == row["conversation"]


def call_writes(path):
    with connection(path) as db:
        return tuple(
            db.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
            for table in ("audio_calls", "audio_call_events", "audio_call_operations")
        )


@pytest.mark.parametrize("action", ["invite", "invite-user"])
def test_invite_uses_exact_caller_session_and_preserves_replays(tmp_path, action):
    path = tmp_path / "local.db"
    now = [1000.0]
    with TestClient(create_app(path, clock=lambda: now[0])) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, _, br = user(api, path, "Bobby")
        second_caller = auth(api, alice)
        second_callee = auth(api, bob)
        _, _, other = user(api, path, "Cathy")
        assert api.get("/chat/app/users", headers=ah).status_code == 200

        now[0] = 1089.999
        ring = invite(api, ah, br, action=action)["call"]
        assert ring["state"] == "ringing"
        ended = command(api, ah, br, ring, "cancel")["call"]
        before = call_writes(path)

        now[0] = 1090.0
        for headers in (second_caller, second_callee):
            assert api.post("/auth/heartbeat", headers=headers).status_code == 200
        assert api.get("/auth/session", headers=ah).status_code == 200
        assert invite(api, ah, br, action=action)["call"] == ended
        assert (
            invite(api, ah, other, action=action, status=409)["error"]["code"]
            == "call_idempotency_conflict"
        )
        new_op = "after-heartbeat"
        assert (
            invite(api, ah, br, new_op, action=action, status=409)["error"]["code"]
            == "call_local_heartbeat_stale"
        )
        assert call_writes(path) == before

        assert api.post("/auth/heartbeat", headers=ah).status_code == 200
        ring = invite(api, ah, br, new_op, action=action)["call"]
        assert ring["state"] == "ringing"
        accepted = command(api, second_callee, ar, ring, "accept")["call"]
        with connection(path) as db:
            assert db.execute("SELECT count(*) FROM audio_calls").fetchone()[0] == 2
        command(api, second_callee, ar, accepted, "hangup")
        assert api.post("/auth/logout", headers=second_callee).status_code == 204
        before = call_writes(path)
        assert (
            invite(api, ah, br, "offline-callee", action=action, status=409)["error"][
                "code"
            ]
            == "call_peer_offline"
        )
        assert api.post("/auth/logout", headers=ah).status_code == 204
        assert (
            invite(api, ah, br, new_op, action=action, status=401)["error"]["code"]
            == "unauthenticated"
        )
        now[0] += 86490.001
        assert (
            invite(api, second_caller, br, action=action, status=401)["error"]["code"]
            == "unauthenticated"
        )
        assert call_writes(path) == before


def test_local_voice_selection_generation_logout_and_legacy_history(tmp_path):
    path = tmp_path / "bb.sqlite"
    now = [1_000.0]
    with TestClient(
        create_app(path, clock=lambda: now[0], maintenance_interval=0.05)
    ) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        second = auth(api, bob)
        _, eve, _ = user(api, path, "Evelyn")

        invited = invite(api, ah, br)
        ringing = invited["call"]
        assert ringing["state"] == "ringing"
        assert not events(api, bh, calls=False)
        assert not events(api, eve)
        incoming = events(api, bh)
        assert [item["type"] for item in incoming] == ["call.incoming"]
        assert incoming[0]["call"]["call_id"] == ringing["call_id"]
        with api.websocket_connect("/events?include_calls=true", headers=bh) as socket:
            assert socket.receive_json() == incoming[0]
        accepted = command(api, bh, ar, ringing, "accept")["call"]
        assert accepted["accepted_here"] and accepted["state"] == "connecting"
        assert all(item["type"] != "call.incoming" for item in events(api, second))
        assert (
            command(api, second, ar, ringing, "accept", status=409)["error"]["code"]
            == "call_stale"
        )
        assert (
            command(api, second, ar, accepted, "hangup", status=403)["error"]["code"]
            == "call_device_not_selected"
        )

        active = assert_bidirectional_signals((api, ah, ar), (api, bh, br), accepted)
        restarted = command(api, ah, br, active, "ice_restart")["call"]
        assert restarted["ice_generation"] == 1
        assert (
            command(
                api, ah, br, active, "candidate", candidate="old-candidate", status=409
            )["error"]["code"]
            == "call_stale"
        )
        current = command(
            api,
            ah,
            br,
            restarted,
            "offer",
            operation_id="offer-two",
            sdp=audio_sdp("synthetic-restart"),
        )["call"]
        # A retry of the original restart must preserve the current generation's offer.
        assert command(api, ah, br, active, "ice_restart")["call"] == current
        page = request(
            api,
            bh,
            "signals",
            {
                "peer": ar,
                "call_id": current["call_id"],
                "state_version": current["state_version"],
                "ice_generation": 1,
                "expires_at": current["expires_at"],
            },
        )
        assert [item["sdp"] for item in page["items"]] == [
            audio_sdp("synthetic-restart")
        ]
        now[0] += 9
        ended = command(api, ah, br, current, "hangup")
        assert ended["call"]["end_reason"] == "completed"
        lookup = request(
            api, ah, "operation", {"peer": br, "operation_id": "hangup-one"}
        )
        assert lookup == ended
        assert command(api, ah, br, current, "hangup") == ended
        assert (
            command(
                api, ah, br, current, "cancel", operation_id="hangup-one", status=409
            )["error"]["code"]
            == "call_idempotency_conflict"
        )

        cid = f"dm:{min(alice, bob)}:{max(alice, bob)}"
        url = f"/chat/app/conversations/{cid}/messages"
        legacy = api.get(url, headers=bh).json()["items"]
        assert len(legacy) == 1 and legacy[0]["kind"] == "body"
        modern = api.get(url + "?include_calls=true", headers=bh).json()["items"]
        assert len(modern) == 1 and modern[0]["kind"] == "call_record"
        assert modern[0]["call_record"]["direction"] == "incoming"
        assert modern[0]["call_record"]["duration_seconds"] == 9

        next_call = invite(api, ah, br, "invite-two")["call"]
        assert api.post("/auth/logout", headers=ah).status_code == 204
        terminal = request(
            api, bh, "status", {"call_id": next_call["call_id"], "peer": ar}
        )
        assert terminal["state"] == "ended"
        assert all(item["type"] != "call.incoming" for item in events(api, bh))
    assert b"synthetic-audio-offer" not in path.read_bytes()
    assert b"synthetic-audio-answer" not in path.read_bytes()
    assert b"synthetic-restart" not in path.read_bytes()


def settings(secret):
    return {
        "expected_revision": 1,
        "stun_urls": ["stun:stun.example.net"],
        "turn_urls": ["turn:turn.example.net?transport=udp", "turns:turn.example.net"],
        "turn_enabled": True,
        "turn_ttl_seconds": 600,
        "allow_paired_relay": True,
        "shared_secret": secret,
    }


def test_turn_uses_current_selected_sessions_and_refresh_window(tmp_path):
    now = [1_000.0]
    path, admin_db = tmp_path / "bb.sqlite", tmp_path / "admin.db"
    secret = "synthetic-coturn-credential"
    with client_for(admin_db, lambda: now[0]) as admin:
        first = login(admin)
        assert change(admin, first).status_code == 204
        headers = login(admin, ADMIN_PASSWORD)
        body = settings(secret)
        route = "/admin/api/call-ice"
        assert admin.put(route, headers=HEADERS, json=body).status_code == 403
        invalid = admin.put(
            route,
            headers=headers,
            json={**body, "turn_urls": ["turns:host?transport=udp"]},
        )
        assert invalid.status_code == 422 and secret not in invalid.text
        saved = admin.put(route, headers=headers, json=body)
        assert saved.status_code == 200 and secret not in saved.text
        assert saved.json()["has_secret"] and saved.json()["revision"] == 2
        assert admin.put(route, headers=headers, json=body).status_code == 409
        assert secret not in admin.get(route).text
    with TestClient(
        create_app(path, admin_database=admin_db, clock=lambda: now[0])
    ) as api:
        _, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        competitor = auth(api, bob)
        ringing = invite(api, ah, br)["call"]
        active = command(api, bh, ar, ringing, "accept")["call"]
        lookup = {"call_id": active["call_id"]}
        a_ice = request(api, ah, "ice", {**lookup, "peer": br})
        b_ice = request(api, bh, "ice", {**lookup, "peer": ar})
        assert a_ice["turn"]["username"] != b_ice["turn"]["username"]
        assert a_ice["turn"]["credential"] != b_ice["turn"]["credential"]
        assert secret not in str((a_ice, b_ice))
        assert request(api, competitor, "ice", {**lookup, "peer": ar}, status=403)
        assert request(api, ah, "ice", {**lookup, "peer": br}) == a_ice

        for revision in range(1, 17):
            now[0] += 30
            assert api.post("/auth/heartbeat", headers=ah).status_code == 200
            assert api.post("/auth/heartbeat", headers=bh).status_code == 200
            active = command(
                api, ah, br, active, "renew", operation_id=f"renew-{revision}"
            )["call"]
            active = command(
                api, bh, ar, active, "renew", operation_id=f"renew-{revision}"
            )["call"]
        renewed = request(api, ah, "ice", {**lookup, "peer": br})
        assert renewed["turn"]["expires_at"] == int(now[0]) + 600
        assert renewed["turn"]["username"] != a_ice["turn"]["username"]
        assert renewed["turn"]["refresh_at"] == renewed["turn"]["expires_at"] - 120


@pytest.mark.parametrize("issuer_is_authority", [True, False])
def test_real_direct_pair_glare_cross_server_record_and_single_turn(
    tmp_path, issuer_is_authority
):
    with ingress(tmp_path) as (port, ca, routes, _), ExitStack() as stack:
        nodes = Node.cluster(tmp_path, ("a", "b", "c"), port, ca)
        routes.update({domain: node.port for domain, node in zip(DOMAINS, nodes)})
        ap, bp, cp = [stack.enter_context(node.business()) for node in nodes]
        aa, ba, ca = [stack.enter_context(node.admin()) for node in nodes]
        for node, admin in zip(nodes, (aa, ba, ca), strict=True):
            node.login(admin, first=True)
        a, b, c = nodes
        a.bind(aa, DOMAINS[0], 0)
        binding = b.bind(ba, DOMAINS[1], 0)
        _pair(a, aa, b, ba, binding)
        _pair(b, ba, c, ca, c.bind(ca, DOMAINS[2], 0))
        alice, bob = "10000001", "10000002"
        password_hash = PasswordHasher().hash("Abc123")
        for local_node, rows in (
            (a, [(alice, "Alice"), (bob, "Bobby number collision")]),
            (b, [(alice, "Alice number collision"), (bob, "Bobby")]),
        ):
            with connection(local_node.database, write=True) as db:
                db.executemany(
                    "INSERT INTO users(account,username,password) VALUES (?,?,?)",
                    [(account, name, password_hash) for account, name in rows],
                )
        ah, ar = auth(ap, alice), ref(a.database, alice)
        bh, br = auth(bp, bob), ref(b.database, bob)
        _, _, cr = user(cp, c.database, "Charlie")
        disallowed = request(
            ap,
            ah,
            "invite",
            {
                "peer": cr,
                "operation_id": "no-transitivity",
                "protocol": "bb-audio-v1",
            },
            status=403,
        )
        assert disallowed["error"]["code"] == "peer_required"
        relay_config = settings("one-sided-synthetic-secret")
        disabled_config = {**settings("unused"), "turn_enabled": False, "turn_urls": []}
        del disabled_config["shared_secret"]
        a_is_authority = ar["instance_id"] < br["instance_id"]
        if a_is_authority == issuer_is_authority:
            configurations = (relay_config, disabled_config)
        else:
            configurations = (disabled_config, relay_config)
        for node, admin, config in zip((a, b), (aa, ba), configurations, strict=True):
            saved = admin.put("/admin/api/call-ice", headers=node.headers, json=config)
            assert saved.status_code == 200, saved.text

        with ThreadPoolExecutor(max_workers=2) as pool:
            left = pool.submit(invite, ap, ah, br)
            right = pool.submit(invite, bp, bh, ar)
            first, second = left.result(), right.result()
        assert first["call"]["call_id"] == second["call"]["call_id"]
        assert first["collision"] != second["collision"]
        ring = first["call"]
        assert ring["state"] == "ringing"
        if ring["caller"] == ar:
            caller_api, caller_auth, caller_ref = ap, ah, ar
            callee_api, callee_auth, callee_ref = bp, bh, br
            receiver_db, caller_number, caller_domain = b.database, alice, DOMAINS[0]
        else:
            caller_api, caller_auth, caller_ref = bp, bh, br
            callee_api, callee_auth, callee_ref = ap, ah, ar
            receiver_db, caller_number, caller_domain = a.database, bob, DOMAINS[1]
        with connection(receiver_db) as db:
            assert db.execute("SELECT count(*) FROM messages").fetchone()[0] == 0
            assert (
                db.execute(
                    "SELECT count(*) FROM federation_direct_sessions"
                ).fetchone()[0]
                == 0
            )
            local_alias = ref(receiver_db, caller_number)
            assert local_alias["instance_id"] == callee_ref["instance_id"]
            assert local_alias != caller_ref
        (incoming,) = [
            event
            for event in events(callee_api, callee_auth)
            if event["type"] == "call.incoming"
        ]
        assert incoming["call"]["call_id"] == ring["call_id"]
        assert incoming["peer_account"] is None
        assert incoming["conversation"] == {
            "type": "direct",
            "id": "dm:" + conversation_id(UserRef(**caller_ref), UserRef(**callee_ref)),
        }
        expected_user = user_id(UserRef(**caller_ref))
        expected_origin = {
            "instance_id": caller_ref["instance_id"],
            "domain": caller_domain,
        }
        history_url = (
            "/chat/app/conversations/" + incoming["conversation"]["id"] + "/messages"
        )
        profile_url = f"/chat/app/users/{expected_user}/profile"
        cover_url = f"/chat/app/users/{expected_user}/cover"
        stranger = auth(callee_api, caller_number)
        with connection(receiver_db) as db:
            assert db.execute("SELECT count(*) FROM chat_app_people").fetchone()[0] == 0
        assert callee_api.get(profile_url, headers=stranger).status_code == 404
        assert callee_api.get(history_url, headers=stranger).status_code == 404

        history = callee_api.get(history_url, headers=callee_auth)
        assert history.status_code == 200, history.text
        assert history.json()["items"] == []
        view = request(
            callee_api,
            callee_auth,
            "status",
            {"peer": caller_ref, "call_id": ring["call_id"]},
        )
        for call in (view, incoming["call"]):
            assert call["peer_user_id"] == expected_user
            assert call["peer_origin"] == expected_origin

        if not issuer_is_authority:
            cover = callee_api.get(cover_url, headers=callee_auth)
            assert cover.status_code == 200 and cover.content, cover.text
        profile = callee_api.get(profile_url, headers=callee_auth)
        assert profile.status_code == 200, profile.text
        assert profile.json()["account"] == caller_number
        assert profile.json()["username"] == (
            "Alice" if caller_number == alice else "Bobby"
        )
        if issuer_is_authority:
            cover = callee_api.get(cover_url, headers=callee_auth)
            assert cover.status_code == 200 and cover.content, cover.text
        with connection(receiver_db) as db:
            cached = db.execute(
                "SELECT instance_id,user_id FROM chat_app_people WHERE id=?",
                (expected_user,),
            ).fetchone()
            assert dict(cached) == caller_ref
            assert (
                db.execute(
                    "SELECT count(*) FROM federation_direct_sessions"
                ).fetchone()[0]
                == 0
            )

        callback = request(
            callee_api,
            callee_auth,
            "invite-user",
            {
                "user_id": expected_user,
                "protocol": "bb-audio-v1",
                "operation_id": "opaque-peer-callback",
            },
        )
        assert callback["collision"] and callback["call"]["call_id"] == ring["call_id"]
        active = command(callee_api, callee_auth, caller_ref, ring, "accept")["call"]
        a_ice = request(ap, ah, "ice", {"peer": br, "call_id": ring["call_id"]})
        b_ice = request(bp, bh, "ice", {"peer": ar, "call_id": ring["call_id"]})
        assert (
            a_ice["turn"]["urls"] == b_ice["turn"]["urls"] == relay_config["turn_urls"]
        )
        assert a_ice["turn"]["username"] != b_ice["turn"]["username"]
        assert "one-sided-synthetic-secret" not in str((a_ice, b_ice))
        offer = audio_sdp("synthetic-federated-offer")
        command(caller_api, caller_auth, callee_ref, active, "offer", sdp=offer)
        polled = request(
            callee_api,
            callee_auth,
            "signals",
            {
                "peer": caller_ref,
                "call_id": active["call_id"],
                "state_version": active["state_version"],
                "ice_generation": active["ice_generation"],
                "expires_at": active["expires_at"],
            },
        )
        assert [signal["sdp"] for signal in polled["items"]] == [offer]
        answer = audio_sdp("synthetic-federated-answer")
        command(callee_api, callee_auth, caller_ref, active, "answer", sdp=answer)
        polled = request(
            caller_api,
            caller_auth,
            "signals",
            {
                "peer": callee_ref,
                "call_id": active["call_id"],
                "state_version": active["state_version"],
                "ice_generation": active["ice_generation"],
                "expires_at": active["expires_at"],
            },
        )
        assert [signal["sdp"] for signal in polled["items"]] == [answer]
        command(
            caller_api, caller_auth, callee_ref, active, "renew", media_connected=True
        )
        active = command(
            callee_api, callee_auth, caller_ref, active, "renew", media_connected=True
        )["call"]
        assert active["state"] == "active"
        authority = a if ar["instance_id"] < br["instance_id"] else b
        with connection(authority.database) as db:
            row = db.execute(
                "SELECT id,replica FROM audio_calls WHERE id=?", (active["call_id"],)
            ).fetchone()
            assert row and not row["replica"]
        ended = command(caller_api, caller_auth, callee_ref, active, "hangup")["call"]
        assert ended["state"] == "ended"
        for api, headers in ((ap, ah), (bp, bh)):
            response = api.get(
                "/chat/app/conversations?include_calls=true", headers=headers
            )
            assert response.status_code == 200, response.text
            entries = response.json()["items"]
            assert len(entries) == 1
            assert entries[0]["last_message"]["call_record"]["reason"] == "completed"
        for node in (a, b):
            with connection(node.database) as db:
                assert (
                    db.execute("SELECT count(*) FROM audio_call_records").fetchone()[0]
                    == 1
                )
            assert b"one-sided-synthetic-secret" not in node.database.read_bytes()

        authority_side, replica_side = (
            ((ap, ah, ar), (bp, bh, br))
            if a_is_authority
            else ((bp, bh, br), (ap, ah, ar))
        )
        calling, receiving = (
            (authority_side, replica_side)
            if issuer_is_authority
            else (replica_side, authority_side)
        )
        origin_api, origin_auth, _ = calling
        target_api, target_auth, target_ref = receiving
        missed = invite(origin_api, origin_auth, target_ref, "cross-server-missed")[
            "call"
        ]
        with connection(authority.database, write=True) as db:
            db.execute(
                "UPDATE audio_calls SET caller_deadline=? WHERE id=?",
                (time.time() - 1, missed["call_id"]),
            )
        assert (
            request(
                origin_api,
                origin_auth,
                "status",
                {"peer": target_ref, "call_id": missed["call_id"]},
            )["end_reason"]
            == "missed"
        )

        def read_row(api, auth):
            reply = api.get("/chat/app/conversations?include_calls=true", headers=auth)
            assert reply.status_code == 200, reply.text
            return reply.json()["items"][0]

        row = _until(
            lambda: read_row(target_api, target_auth),
            lambda item: "missed_call_unread" in item,
        )
        assert row["preview_message"]["call_record"]["call_id"] == missed["call_id"]
        marker = row["missed_call_unread"]
        assert marker == {
            "position": row["preview_message"]["position"],
            "message_id": row["preview_message"]["id"],
        }
        reply = target_api.get("/chat/app/users", headers=target_auth)
        assert reply.status_code == 200, reply.text
        contact = next(
            item
            for item in reply.json()["items"]
            if item["conversation"] == row["conversation"]
        )
        assert contact["missed_call_unread"] == marker
        assert contact["presence"] == "unknown"
        assert "presence_ttl_seconds" not in contact
        assert contact["preview_message"]["id"] == marker["message_id"]
        assert row["fallback_preview"]["call_record"]["call_id"] == active["call_id"]
        assert "missed_call_unread" not in read_row(origin_api, origin_auth)
        seen = {"conversation_id": row["conversation"]["id"], **marker}
        for api, headers, expected in (
            (origin_api, origin_auth, 404),
            (target_api, target_auth, 200),
        ):
            reply = api.post(
                "/chat/app/conversations/missed-calls/seen", headers=headers, json=seen
            )
            assert reply.status_code == expected, reply.text
        row = read_row(target_api, target_auth)
        assert "missed_call_unread" not in row
        assert row["preview_message"]["call_record"]["reason"] == "completed"
        assert row["latest_position"] == seen["position"]


def test_existing_databases_upgrade_in_place(tmp_path, monkeypatch):
    from test_migrations import migrate_through

    from bb_server.admin_storage import AdminStore
    from bb_server.storage import SCHEMA_VERSION, migrate

    path, admin_db = tmp_path / "bb.sqlite", tmp_path / "admin.db"
    migrate_through(path, monkeypatch, 24)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('10000009','Before',?)",
            ("$argon2id$synthetic",),
        )
    for _ in range(2):
        migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert (
            db.execute(
                "SELECT username FROM users WHERE account='10000009'"
            ).fetchone()[0]
            == "Before"
        )
        assert db.execute("SELECT count(*) FROM audio_calls").fetchone()[0] == 0

    store = AdminStore(admin_db, lambda: 1000.0)
    store.migrate()
    token, starter = store.login("admin", "admin")
    store.change_password(token, starter.csrf_token, "admin", ADMIN_PASSWORD)
    active, saved_session = store.login("admin", ADMIN_PASSWORD)
    with connection(admin_db, write=True) as db:
        db.execute("DROP TABLE call_ice_settings")
        db.execute("PRAGMA user_version=1")
    store.migrate()
    store.migrate()
    assert store.session(active) == saved_session
    assert admin_db.stat().st_mode & 0o077 == 0
    with connection(admin_db) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 3
        assert tuple(
            db.execute(
                "SELECT revision,shared_secret FROM call_ice_settings"
            ).fetchone()
        ) == (1, None)


def test_expired_rings_and_restart_never_restore_media(tmp_path):
    path = tmp_path / "bb.sqlite"
    now = [1_000.0]

    def create():
        return create_app(path, clock=lambda: now[0])

    with TestClient(create()) as api:
        _, ah, ar = user(api, path, "Alice")
        _, bh, br = user(api, path, "Bobby")
        ring = invite(api, ah, br)["call"]
        now[0] = ring["expires_at"]
        assert not any(event["type"] == "call.incoming" for event in events(api, bh))
        late = command(api, bh, ar, ring, "accept", status=409)
        assert late["error"]["code"] == "call_expired"
        lookup = {"peer": ar, "call_id": ring["call_id"]}
        assert request(api, bh, "status", lookup)["end_reason"] == "missed"
        other = invite(api, ah, br, "other")["call"]
        connected = command(api, bh, ar, other, "accept")["call"]
        command(api, ah, br, connected, "offer", sdp=audio_sdp("before-restart"))
    with TestClient(create()) as api:
        lookup = {"peer": ar, "call_id": connected["call_id"]}
        recovered = request(api, bh, "status", lookup)
        assert recovered["state"] == "ended"
        page = request(
            api,
            bh,
            "signals",
            {
                **lookup,
                "state_version": recovered["state_version"],
                "ice_generation": 0,
                "expires_at": recovered["expires_at"],
            },
        )
        assert not page["items"]
    with connection(path) as db:
        assert db.execute("SELECT count(*) FROM audio_call_records").fetchone()[0] == 2


@pytest.mark.parametrize("history", ["visible", "recalled", "calls-only", "newer-only"])
def test_missed_summary_includes_the_preview_after_viewing(tmp_path, history):
    path = tmp_path / "bb.sqlite"
    now = [1_800_000_000.0]
    with TestClient(create_app(path, clock=lambda: now[0])) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        cid = direct_id(alice, bob)
        conversation = {"id": cid, "type": "direct"}

        def send(nonce, body):
            response = api.post(
                "/chat/app/messages",
                headers=ah,
                json={
                    "conversation": conversation,
                    "client_nonce": nonce,
                    "content": [{"type": "text", "text": body}],
                },
            )
            assert response.status_code == 200, response.text
            return response.json()["id"]

        def row(route, headers):
            response = api.get(f"/chat/app/{route}", headers=headers)
            assert response.status_code == 200, response.text
            return next(
                item
                for item in response.json()["items"]
                if item["conversation"] == conversation
            )

        original = send("visible", "先发的可见正文") if history == "visible" else None
        if history in ("visible", "recalled"):
            recalled = send("recalled", "recalled")
            response = api.post(
                f"/chat/app/messages/{recalled}/recall",
                headers=ah,
                json={"conversation": conversation},
            )
            assert response.status_code == 200, response.text

        seen_url = "/chat/app/conversations/missed-calls/seen"
        for index in range(2):
            call = invite(api, ah, br, f"missed-{index}")["call"]
            now[0] = call["expires_at"]
            assert api.post("/auth/heartbeat", headers=ah).status_code == 200
            assert api.post("/auth/heartbeat", headers=bh).status_code == 200
            assert (
                request(api, bh, "status", {"peer": ar, "call_id": call["call_id"]})[
                    "end_reason"
                ]
                == "missed"
            )
        before = row("conversations", bh)
        marker = before["missed_call_unread"]
        assert marker == {
            "position": before["preview_message"]["position"],
            "message_id": before["preview_message"]["id"],
        }
        newer = send("newer", "未接听") if history == "newer-only" else None

        fallbacks = {}
        for route in ("conversations", "users"):
            summary = row(route, bh)
            assert summary["missed_call_unread"] == marker
            preview = summary["preview_message"]
            if newer is not None:
                assert preview["id"] == newer
                assert preview["id"] != marker["message_id"]
                if route == "users":
                    assert preview["preview_body"] == "未接听"
                else:
                    assert preview["kind"] == "body"
                    assert preview["content"] == [{"type": "text", "text": "未接听"}]
            else:
                assert preview["id"] == marker["message_id"]
                if route == "conversations":
                    assert preview["call_record"]["call_id"] == call["call_id"]
                else:
                    assert preview["preview_body"] == "未接听"
            fallback = summary["fallback_preview"]
            fallbacks[route] = fallback
            if original is None:
                assert fallback is None
            else:
                assert fallback["id"] == original
                if route == "users":
                    assert fallback["preview_body"] == "先发的可见正文"
                else:
                    assert fallback["content"] == [
                        {"type": "text", "text": "先发的可见正文"}
                    ]
            caller = row(route, ah)
            assert "missed_call_unread" not in caller
            assert "fallback_preview" not in caller

        response = api.post(
            seen_url, headers=bh, json={"conversation_id": cid, **marker}
        )
        assert response.status_code == 200, response.text
        assert response.json() == {"seen_through_position": marker["position"]}
        for route, fallback in fallbacks.items():
            cleared = row(route, bh)
            assert "missed_call_unread" not in cleared
            assert "fallback_preview" not in cleared
            if newer is None:
                assert cleared["preview_message"] == fallback
            else:
                assert cleared["preview_message"]["id"] == newer
                if route == "users":
                    assert cleared["preview_message"]["preview_body"] == "未接听"
                else:
                    assert cleared["preview_message"]["content"] == [
                        {"type": "text", "text": "未接听"}
                    ]


def test_missed_summary_recipient_watermark_is_account_scoped_monotonic_and_durable(
    tmp_path,
):
    path = tmp_path / "bb.sqlite"
    now = [1_800_000_000.0]

    def create():
        return create_app(path, clock=lambda: now[0])

    def summary(api, headers):
        result = api.get("/chat/app/conversations", headers=headers)
        assert result.status_code == 200, result.text
        return result.json()["items"][0]

    seen_url = "/chat/app/conversations/missed-calls/seen"
    with TestClient(create()) as api:
        alice, ah, ar = user(api, path, "Alice")
        bob, bh, br = user(api, path, "Bobby")
        _, ch, _ = user(api, path, "Cathy")
        other_device = auth(api, bob)
        cid = direct_id(alice, bob)
        conversation = {"id": cid, "type": "direct"}
        msg = api.post(
            "/chat/app/messages",
            headers=ah,
            json={
                "conversation": conversation,
                "client_nonce": "saved-text",
                "content": [{"type": "text", "text": "hello"}],
            },
        )
        assert msg.status_code == 200, msg.text
        original = msg.json()["id"]

        def expire_ringing(operation_id):
            call = invite(api, ah, br, operation_id)["call"]
            now[0] = call["expires_at"]
            assert api.post("/auth/heartbeat", headers=ah).status_code == 200
            assert api.post("/auth/heartbeat", headers=bh).status_code == 200
            assert (
                request(api, bh, "status", {"peer": ar, "call_id": call["call_id"]})[
                    "end_reason"
                ]
                == "missed"
            )
            return summary(api, bh)["missed_call_unread"]["position"]

        older = expire_ringing("first-missed")
        newer = expire_ringing("second-missed")
        assert older < newer
        assert "missed_call_unread" not in summary(api, ah)
        old_token = {"conversation_id": cid, "position": older}
        new_token = {"conversation_id": cid, "position": newer}
        for wrong in (ah, ch):
            assert api.post(seen_url, headers=wrong, json=old_token).status_code == 404
        assert api.post(seen_url, json=old_token).status_code == 401
        assert (
            api.post(
                seen_url, headers=bh, json={**new_token, "position": newer + 1}
            ).status_code
            == 404
        )
        assert api.post(seen_url, headers=bh, json=old_token).json() == {
            "seen_through_position": older,
        }
        assert summary(api, other_device)["missed_call_unread"]["position"] == newer
        assert summary(api, other_device)["fallback_preview"]["id"] == original
        before = {
            key: events(api, headers)
            for key, headers in (("caller", ah), ("callee", bh))
        }
        for token in (new_token, old_token, new_token):
            result = api.post(seen_url, headers=bh, json=token)
            assert result.status_code == 200, result.text
            assert result.json()["seen_through_position"] == newer
        after = events(api, other_device)
        assert len(after) == len(before["callee"]) + 1
        assert (
            after[-1]["type"] == "call.changed"
            and after[-1]["conversation"] == conversation
        )
        assert events(api, ah) == before["caller"]
        cleared = summary(api, other_device)
        assert "missed_call_unread" not in cleared
        assert cleared["preview_message"]["id"] == original
        assert cleared["latest_position"] == newer
        contacts = api.get("/chat/app/users", headers=bh).json()["items"]
        contact = next(
            item for item in contacts if item["conversation"] == conversation
        )
        assert contact["preview_message"]["preview_body"] == "hello"
        assert contact["last_contact_at"] == cleared["last_activity_at"]
        history = api.get(
            f"/chat/app/conversations/{cid}/messages?include_calls=true", headers=bh
        )
        assert [
            item["call_record"]["reason"] for item in history.json()["items"][-2:]
        ] == [
            "missed",
            "missed",
        ]

        answered = invite(api, ah, br, "answer-without-connecting")["call"]
        connecting = command(api, bh, ar, answered, "accept")["call"]
        now[0] = connecting["expires_at"]
        assert (
            request(api, bh, "status", {"peer": ar, "call_id": answered["call_id"]})[
                "end_reason"
            ]
            == "missed"
        )
        assert "missed_call_unread" not in summary(api, bh)
        assert (
            summary(api, bh)["preview_message"]["call_record"]["call_id"]
            == answered["call_id"]
        )

    with TestClient(create()) as api:
        assert "missed_call_unread" not in summary(api, auth(api, bob))
        assert summary(api, auth(api, bob))["latest_position"] > newer


def test_public_ice_and_managed_groups_are_ordered_and_separate(tmp_path):
    from bb_server.call_ice_store import (
        PUBLIC_STUN_URLS,
        PUBLIC_TURN_AUTH,
        PUBLIC_TURN_URLS,
    )

    path, admin_db = tmp_path / "bb.sqlite", tmp_path / "admin.db"
    with client_for(admin_db, lambda: 1800.0) as admin:
        assert change(admin, login(admin)).status_code == 204
        headers = login(admin, ADMIN_PASSWORD)
        route = "/admin/api/call-ice"
        defaults = admin.get(route).json()
        assert defaults["effective_stun_urls"] == list(PUBLIC_STUN_URLS)
        assert defaults["effective_turn_groups"] == [
            {"source": "public", "urls": list(PUBLIC_TURN_URLS)}
        ]
        body = {
            **settings("private-primary"),
            "managed_turn_groups": [
                {
                    "urls": ["turn:backup.example.net"],
                    "shared_secret": "private-backup",
                },
            ],
        }
        saved = admin.put(route, headers=headers, json=body)
        assert saved.status_code == 200, saved.text
        assert "private-" not in saved.text and PUBLIC_TURN_AUTH not in saved.text
        assert [item["source"] for item in saved.json()["effective_turn_groups"]] == [
            "managed",
            "managed",
            "public",
        ]
        with TestClient(
            create_app(path, admin_database=admin_db, clock=lambda: 1800.0)
        ) as api:
            _, ah, ar = user(api, path, "Alice")
            _, bh, br = user(api, path, "Bobby")
            ring = invite(api, ah, br)["call"]
            command(api, bh, ar, ring, "accept")
            lookup = {"peer": br, "call_id": ring["call_id"]}
            servers = request(api, ah, "ice", lookup)
            assert servers["stun_urls"] == body["stun_urls"]
            assert servers["turn_servers"][0] == {
                **servers["turn"],
                "source": "managed",
            }
            assert [group["urls"] for group in servers["turn_servers"]] == [
                body["turn_urls"],
                ["turn:backup.example.net"],
                list(PUBLIC_TURN_URLS),
            ]
            off = admin.put(
                route,
                headers=headers,
                json={
                    **body,
                    "expected_revision": 2,
                    "stun_urls": [],
                    "public_stun_enabled": False,
                    "public_turn_enabled": False,
                    "managed_turn_groups": [
                        {"index": 0, "urls": ["turn:backup.example.net"]}
                    ],
                },
            )
            assert off.status_code == 200, off.text
            after = request(api, ah, "ice", lookup)
            assert after["stun_urls"] == []
            assert len(after["turn_servers"]) == 2
            with connection(admin_db) as db:
                row = db.execute("SELECT * FROM call_ice_settings").fetchone()
                assert row["shared_secret"] == "private-primary"
                assert PUBLIC_TURN_AUTH not in str(tuple(row))
                assert "private-backup" in row["managed_turn_groups"]


def test_upgrade_from_31_and_admin_002_preserves_existing_configuration_and_history(
    tmp_path,
    monkeypatch,
):
    from test_migrations import migrate_through

    from bb_server.admin_storage import AdminStore
    from bb_server.call_ice_store import PUBLIC_STUN_URLS, load
    from bb_server.storage import migrate

    path, admin_db = tmp_path / "bb.sqlite", tmp_path / "admin.db"
    now = [1_800_000_000.0]
    store = AdminStore(admin_db, lambda: now[0])
    store.migrate()
    with connection(admin_db, write=True) as db:
        db.execute("ALTER TABLE call_ice_settings DROP COLUMN managed_turn_groups")
        db.execute("PRAGMA user_version=2")
        db.execute(
            "UPDATE call_ice_settings SET revision=3, settings=?, shared_secret=?",
            (
                '{"turn_enabled":true,"turn_urls":["turn:old.example.org"]}',
                "legacy-admin-secret",
            ),
        )
    # Standalone business listener can read v2 before a manager upgrades v3.
    assert load(admin_db).stun_urls == list(PUBLIC_STUN_URLS)
    for _ in range(2):
        store.migrate()
    with connection(admin_db) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 3
        assert tuple(
            db.execute(
                "SELECT revision,shared_secret,managed_turn_groups FROM call_ice_settings"
            ).fetchone()
        ) == (3, "legacy-admin-secret", "[]")

    # Seed the real call flow on the v32 schema, before reconstructing v31.
    with monkeypatch.context() as historical_startup:
        historical_startup.setattr(
            "bb_server.app.migrate",
            lambda db_path: migrate_through(db_path, monkeypatch, 32),
        )
        with TestClient(create_app(path, clock=lambda: now[0])) as api:
            alice, ah, ar = user(api, path, "Alice")
            bob, bh, br = user(api, path, "Bobby")
            call = invite(api, ah, br)["call"]
            now[0] = call["expires_at"]
            assert (
                request(api, bh, "status", {"peer": ar, "call_id": call["call_id"]})[
                    "end_reason"
                ]
                == "missed"
            )
    # Reconstruct the v31 schema with the terminal call and its original
    # message still intact. Only the schema and tables introduced by v32 differ.
    with connection(path, write=True) as db:
        db.execute("DROP TABLE missed_call_messages")
        db.execute("DROP TABLE missed_call_seen")
        db.execute(
            "ALTER TABLE federation_group_cache_grants DROP COLUMN summary_complete_through"
        )
        db.execute("PRAGMA user_version=31")
    migrate(path)
    migrate(path)
    with TestClient(create_app(path, clock=lambda: now[0])) as api:
        cid = direct_id(alice, bob)
        headers = auth(api, bob)
        response = api.get("/chat/app/conversations", headers=headers)
        assert response.status_code == 200, response.text
        (row,) = response.json()["items"]
        assert "missed_call_unread" not in row
        assert row["preview_message"]["call_record"]["call_id"] == call["call_id"]
        assert (
            api.post(
                "/chat/app/conversations/missed-calls/seen",
                headers=headers,
                json={"conversation_id": cid, "position": row["latest_position"]},
            ).status_code
            == 404
        )
