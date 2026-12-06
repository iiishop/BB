"""Voice signaling against the real app, storage and paired HTTPS listeners."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack

import pytest
from argon2 import PasswordHasher
from bb_auth_contract import chat_v2 as v2
from bb_auth_contract.calls import PREFIX
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation import UserRef
from fastapi.testclient import TestClient
from test_admin import HEADERS, change, client_for, login
from test_admin import PASSWORD as ADMIN_PASSWORD
from test_auth import register
from test_federation import DOMAINS, Node, ingress
from test_federation_directory import _pair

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


def invite(api, who, peer, operation_id="invite-one"):
    return request(
        api,
        who,
        "invite",
        {
            "peer": peer,
            "operation_id": operation_id,
            "protocol": "bb-audio-v1",
        },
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

        offered = command(
            api, ah, br, accepted, "offer", sdp=audio_sdp("synthetic-audio-offer")
        )["call"]
        signals = request(
            api,
            bh,
            "signals",
            {
                "peer": ar,
                "call_id": offered["call_id"],
                "state_version": offered["state_version"],
                "ice_generation": 0,
                "expires_at": offered["expires_at"],
            },
        )
        assert [item["sdp"] for item in signals["items"]] == [
            audio_sdp("synthetic-audio-offer")
        ]
        active = command(
            api, bh, ar, offered, "answer", sdp=audio_sdp("synthetic-audio-answer")
        )["call"]
        assert active["state"] == "connecting"
        first_confirmation = command(
            api,
            ah,
            br,
            active,
            "renew",
            operation_id="media-confirm-1",
            media_connected=True,
        )["call"]
        assert first_confirmation["state"] == "connecting"
        active = command(
            api,
            bh,
            ar,
            active,
            "renew",
            operation_id="media-confirm-2",
            media_connected=True,
        )["call"]
        assert active["state"] == "active"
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


def test_existing_databases_upgrade_in_place(tmp_path):
    from bb_server.admin_storage import AdminStore
    from bb_server.storage import migrate

    path, admin_db = tmp_path / "bb.sqlite", tmp_path / "admin.db"
    migrate(path)
    with connection(path, write=True) as db:
        # Recreate the unchanged v24 structure by removing only the additive
        # migration's four tables from this isolated fixture.
        for table in (
            "audio_call_records",
            "audio_call_events",
            "audio_call_operations",
            "audio_calls",
        ):
            db.execute(f"DROP TABLE {table}")
        db.execute("PRAGMA user_version=24")
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('10000009','Before',?)",
            ("$argon2id$synthetic",),
        )
    for _ in range(2):
        migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 25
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
        assert db.execute("PRAGMA user_version").fetchone()[0] == 2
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
