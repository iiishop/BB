"""Application HTTP across two independently started BB instances."""

from contextlib import ExitStack, contextmanager
from time import time
from uuid import uuid4

import pytest
from argon2 import PasswordHasher
from bb_auth_contract.chat import Media, RecallInfo
from bb_auth_contract.chat_app import (
    AppConversationPage,
    AppDirectConversation,
    AppGroupConversation,
)
from bb_auth_contract.federation_chat import (
    PEER_PREFIX,
    DirectMessage,
    FederatedGroupMessage,
    GroupGrant,
    RecallChange,
)
from bb_auth_contract.federation_directory import GroupRef, UserRef
from bb_auth_contract.federation_lifecycle import GroupDissolved
from bb_auth_contract.federation_media import FederationMediaSegment, GroupPresentation
from fastapi.testclient import TestClient
from space_support import register
from test_federation import DOMAINS, Node, ingress
from test_federation_directory import (
    ACCOUNT,
    PASSWORD,
    SECOND,
    _call,
    _group,
    _login,
    _pair,
)
from test_federation_recovery import _until
from test_media import picture
from test_profile_cover import encode, numbered_cover, upload

from bb_server.app import create_app
from bb_server.chat_app_direct_media import DirectAppMedia
from bb_server.chat_app_directory import AppDirectory
from bb_server.chat_app_ids import group_address
from bb_server.chat_app_media import AppMedia
from bb_server.chat_app_messages import AppMessages
from bb_server.chat_store import set_group_membership
from bb_server.federation import Federation
from bb_server.federation_direct_chat import DirectChat, conversation_id
from bb_server.federation_group_chat import GroupChat
from bb_server.federation_lifecycle import _dissolve_remote, _retire_user
from bb_server.federation_recall import apply_direct_change, apply_group_change
from bb_server.storage import connection

PREFIX = "/chat/app"


@contextmanager
def app_nodes(tmp_path):
    with ingress(tmp_path) as (port, ca, routes, drops), ExitStack() as stack:
        a, b = Node.cluster(tmp_path, ("a", "b"), port, ca)
        nodes = (a, b)
        routes.update({domain: node.port for domain, node in zip(DOMAINS, nodes)})
        business = [stack.enter_context(ExitStack()) for _ in nodes]
        api = [
            life.enter_context(node.business()) for life, node in zip(business, nodes)
        ]
        admins = [stack.enter_context(node.admin()) for node in nodes]
        password_hash = PasswordHasher().hash(PASSWORD)
        bindings = []
        for node, admin, domain in zip(nodes, admins, DOMAINS):
            node.login(admin, first=True)
            with connection(node.database, write=True) as db:
                db.executemany(
                    "INSERT INTO users(account,username,password) VALUES (?,?,?)",
                    [
                        (ACCOUNT, "同号用户" + node.root.name, password_hash),
                        (SECOND, "第二用户" + node.root.name, password_hash),
                    ],
                )
            bindings.append(node.bind(admin, domain, 0))
        _pair(a, admins[0], b, admins[1], bindings[1])
        assert a.database != b.database
        assert (
            bindings[0]["identity"]["instance_id"]
            != bindings[1]["identity"]["instance_id"]
        )
        try:
            yield nodes, api, admins, bindings, routes, drops, business
        finally:
            routes.clear()


def _request(api, auth, path, body=None, *, status=200, **kwargs):
    response = (
        api.get(path, headers=auth, **kwargs)
        if body is None
        else api.post(path, headers=auth, json=body, **kwargs)
    )
    assert response.status_code == status, response.text
    return response.json()


def _chat(api, auth, path, body=None, **kwargs):
    return _request(api, auth, PREFIX + path, body, **kwargs)


def _send(api, auth, conversation, nonce, *, status=200, **fields):
    return _chat(
        api,
        auth,
        "/messages",
        {
            "conversation": conversation,
            "client_nonce": nonce,
            "content": [{"type": "text", "text": nonce}],
            **fields,
        },
        status=status,
    )


def _history(api, auth, conversation, *, status=200, **bounds):
    return _chat(
        api,
        auth,
        f"/conversations/{conversation['id']}/messages",
        status=status,
        params=bounds,
    )


def _list(api, auth):
    return _chat(api, auth, "/conversations")["items"]


@pytest.fixture(scope="module")
def summary_rows(tmp_path_factory):
    path = tmp_path_factory.mktemp("summary") / "chat.db"
    with TestClient(create_app(path)) as api:
        alice, auth = register(api, "Alice")
        bob, _ = register(api, "Bob")
        direct = {"type": "direct", "id": "dm:" + ":".join(sorted((alice, bob)))}
        group = _request(
            api,
            auth,
            "/chat/groups/create",
            {"name": "Example", "description": "Example", "operation_id": uuid4().hex},
        )["conversation"]
        _send(api, auth, direct, "direct-summary")
        _send(api, auth, group, "group-summary")
        return {row["conversation"]["type"]: row for row in _list(api, auth)}


@pytest.mark.parametrize(
    "kind,model", [("direct", AppDirectConversation), ("group", AppGroupConversation)]
)
@pytest.mark.parametrize("preview", ["absent", "empty", "content"])
def test_conversation_summary_preserves_preview_presence(
    summary_rows, kind, model, preview
):
    row = summary_rows[kind].copy()
    assert row["preview_message"]["id"] == row["last_message"]["id"]
    if preview == "absent":
        row.pop("preview_message")  # The shape served before DEA-660.
    elif preview == "empty":
        row["preview_message"] = None

    assert model.model_validate(row).model_dump(mode="json") == row
    page = {"items": [row], "next_cursor": None}
    assert AppConversationPage.model_validate(page).model_dump(mode="json") == page


def _joined(a, b, ap, bp, ah, bh):
    local_id = _group(a, ap, ah, "30000001", "本地测试群")
    hosted_id = _group(b, bp, bh, "30000001", "目标测试群")
    matches = _chat(ap, ah, "/groups/search", {"group_number": "30000001"})["items"]
    assert [group["group_number"] for group in matches] == ["30000001"] * 2
    remote = next(
        item["conversation"] for item in matches if item["name"] == "目标测试群"
    )
    home = {"type": "group", "id": hosted_id}
    local = {"type": "group", "id": local_id}
    assert remote not in (home, local)
    _chat(ap, ah, "/groups/apply", {"conversation": remote})
    pending = _request(bp, bh, "/chat/notices/list", {"filter": "pending"})["items"]
    application = next(item for item in pending if item["type"] == "group_application")
    assert "30000001" in application["text"]
    assert {action["id"] for action in application["actions"]} == {"approve", "reject"}
    settled = _request(
        bp,
        bh,
        "/chat/notices/execute_action",
        {
            "notification_id": application["id"],
            "action_id": "approve",
        },
    )
    assert settled["state"] == "processed"
    _until(
        lambda: _list(ap, ah),
        lambda items: remote in [i["conversation"] for i in items],
    )
    return local, home, remote


def test_application_chat_unifies_conversations_and_disables_sends(tmp_path):
    with app_nodes(tmp_path) as (nodes, api, admins, bindings, routes, drops, _):
        a, b = nodes
        ap, bp = api
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        local, home, remote = _joined(a, b, ap, bp, ah, bh)
        local_item = _send(ap, ah, local, "local")
        first = _send(bp, bh, home, "sent-at-home")
        # The reply picker gets its target from this authenticated transcript.
        (visible,) = _history(ap, ah, remote)["items"]
        assert visible["id"] == first["id"]
        answer = _send(ap, ah, remote, "sent-away", reply_to_message_id=visible["id"])
        assert answer["reply_to"]["preview"] == "sent-at-home"
        assert (
            _send(ap, ah, remote, "sent-away", reply_to_message_id=visible["id"])
            == answer
        )
        home_history = _history(bp, bh, home)
        assert [item["id"] for item in home_history["items"]] == [
            first["id"],
            answer["id"],
        ]
        before_loss = _history(ap, ah, remote)
        assert before_loss["send_capability"]["can_send"]
        assert before_loss["items"][-1]["reply_to"]["message_id"] == first["id"]
        assert (
            _chat(ap, ah, f"/messages/{answer['id']}/context")["items"][-1]["id"]
            == answer["id"]
        )
        assert _history(ap, a2, remote, status=404)["error"]["code"] == "not_found"
        assert _history(ap, ah, local)["items"][0]["id"] == local_item["id"]
        items = {item["conversation"]["id"]: item for item in _list(ap, ah)}
        assert set(items[remote["id"]]) == set(items[local["id"]])
        assert items[remote["id"]]["last_message"]["id"] == answer["id"]

        host_domain = DOMAINS[1]
        host_port = routes.pop(host_domain)
        page = _history(ap, ah, remote)
        enabled = {"can_send": True, "reason": None, "message": None}
        assert page["send_capability"] == enabled
        assert [item["id"] for item in page["items"]] == [first["id"], answer["id"]]
        for item in _list(ap, ah):
            if item["conversation"] == remote:
                assert item["send_capability"] == enabled
                break
        else:
            raise AssertionError("the group disappeared during a temporary outage")
        profile = _chat(ap, ah, "/groups/profile", {"conversation": remote})
        assert profile["send_capability"] == enabled
        offline = _send(ap, ah, remote, "retry-after-outage", status=503)
        assert set(offline) == {"error"}
        assert offline["error"]["code"] == "upstream_unavailable"
        assert [m["id"] for m in _history(bp, bh, home)["items"]] == [
            first["id"],
            answer["id"],
        ]
        routes[host_domain] = host_port
        recovered = _send(ap, ah, remote, "retry-after-outage")
        assert _send(ap, ah, remote, "retry-after-outage") == recovered

        # Drop the reply after the authority commits. Retrying the same nonce
        # must return the committed message rather than inserting a second one.
        dropped = (host_domain, PEER_PREFIX + "/group-queued-send")
        drops.add(dropped)
        try:
            ambiguous = _send(ap, ah, remote, "retry-lost-response", status=503)
            assert set(ambiguous) == {"error"}
            assert ambiguous["error"]["code"] == "upstream_unavailable"
            committed = _history(bp, bh, home)["items"][-1]
            assert committed["content"][0]["text"] == "retry-lost-response"
        finally:
            drops.remove(dropped)
        assert _send(ap, ah, remote, "retry-lost-response")["id"] == committed["id"]
        final_ids = [first["id"], answer["id"], recovered["id"], committed["id"]]
        assert [m["id"] for m in _history(bp, bh, home)["items"]] == final_ids
        assert [m["id"] for m in _history(ap, ah, remote)["items"]] == final_ids

        a.write(
            admins[0],
            "/peers/unpair",
            {"instance_id": bindings[1]["identity"]["instance_id"]},
        )
        page = _history(ap, ah, remote)
        assert page["send_capability"]["reason"] == "unpaired"
        assert [item["id"] for item in page["items"]] == final_ids
        assert (
            _send(ap, ah, remote, "reject-unpaired", status=409)["send_capability"]
            == page["send_capability"]
        )
        assert any(row["conversation"] == remote for row in _list(ap, ah))

        # A new pairing must reverify membership before exposing cached messages
        # or using the previous pairing's grant to send.
        _until(
            lambda: _call(
                bp,
                "/peers/access",
                {"instance_id": bindings[0]["identity"]["instance_id"]},
                bh,
            ),
            lambda result: not result["paired"],
        )
        blocked = {
            (host_domain, PEER_PREFIX + route)
            for route in ("/group-sync", "/group-history")
        }
        drops.update(blocked)
        try:
            _pair(a, admins[0], b, admins[1], bindings[1])
            row = next(row for row in _list(ap, ah) if row["conversation"] == remote)
            assert row["send_capability"] == enabled
            assert row["last_message"] is None
            assert (
                _history(ap, ah, remote, status=409)["error"]["code"]
                == "membership_verification_required"
            )
            verifying = _send(ap, ah, remote, "retry-after-verification", status=503)
            assert set(verifying) == {"error"}
            assert verifying["error"]["code"] == "upstream_unavailable"
        finally:
            drops.difference_update(blocked)
        assert [m["id"] for m in _history(bp, bh, home)["items"]] == final_ids
        assert [m["id"] for m in _history(ap, ah, remote)["items"]] == final_ids
        verified = _send(ap, ah, remote, "retry-after-verification")
        assert [m["id"] for m in _history(bp, bh, home)["items"]] == [
            *final_ids,
            verified["id"],
        ]


def test_application_rejects_nonce_reuse_between_home_group_write_paths(tmp_path):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), _, _, _, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        imported = _send(ap, ah, remote, "imported")
        first = _send(bp, bh, home, "mixed-first")
        conflict = _send(
            bp, bh, home, "mixed-first", reply_to_message_id=imported["id"], status=409
        )
        assert conflict["error"]["code"] == "conflict"

        second = _send(bp, bh, home, "mixed-second", reply_to_message_id=imported["id"])
        conflict = _send(bp, bh, home, "mixed-second", status=409)
        assert conflict["error"]["code"] == "conflict"
        assert [item["id"] for item in _history(bp, bh, home)["items"]] == [
            imported["id"],
            first["id"],
            second["id"],
        ]


def test_application_search_and_direct_identity_with_colliding_accounts(tmp_path):
    with app_nodes(tmp_path) as (_, api, _, _, _, _, _):
        ap, bp = api
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        # The profile also opens from a pre-existing chat before any directory query.
        native_direct = {
            "type": "direct",
            "id": f"dm:{min(ACCOUNT, SECOND)}:{max(ACCOUNT, SECOND)}",
        }
        _send(ap, ah, native_direct, "existing-native-chat")
        (native_item,) = _list(ap, ah)
        native_profile = _chat(ap, ah, f"/users/{native_item['peer_user_id']}/profile")
        assert native_profile["account"] == SECOND
        me = _chat(ap, ah, "/me")["user_id"]
        local = _chat(ap, a2, "/users/search", {"query": ACCOUNT, "limit": 1})
        assert local["next_cursor"]
        other = _chat(
            ap,
            a2,
            "/users/search",
            {
                "query": ACCOUNT,
                "limit": 1,
                "cursor": local["next_cursor"],
            },
        )
        hit, second = local["items"][0], other["items"][0]
        by_id = {row["user_id"]: row for row in (hit, second)}
        local_hit = by_id[me]
        remote_hit = second if hit is local_hit else hit
        assert local_hit.keys() == remote_hit.keys() | {"presence_ttl_seconds"}
        assert local_hit["presence"] == "online"
        assert 0 <= local_hit["presence_ttl_seconds"] <= 90
        assert remote_hit["presence"] == "unknown"
        assert "presence_ttl_seconds" not in remote_hit
        assert hit["account"] == second["account"] == ACCOUNT
        assert hit["user_id"] != second["user_id"]
        assert other["next_cursor"] is None
        search = _chat(ap, ah, "/users/search", {"query": ACCOUNT})
        assert (
            next(item for item in search["items"] if item["user_id"] == me)[
                "conversation"
            ]
            is None
        )
        peer = next(item for item in search["items"] if item["user_id"] != me)
        sent = _send(ap, ah, peer["conversation"], "same-account")
        assert sent["sender_account"] == sent["target_account"] == ACCOUNT
        assert sent["sender_id"] == me
        assert sent["target_user_id"] == peer["user_id"]
        assert _history(bp, bh, peer["conversation"])["items"][0]["id"] == sent["id"]
        assert _list(bp, bh)[0]["conversation"] == peer["conversation"]
        assert (
            _history(ap, a2, peer["conversation"], status=404)["error"]["code"]
            == "not_found"
        )
        contact = next(
            row
            for row in _chat(ap, ah, "/users")["items"]
            if row["conversation"] == peer["conversation"]
        )
        assert contact["last_message"]["sender_id"] == me
        assert contact["presence"] == "unknown"
        assert "presence_ttl_seconds" not in contact


def test_application_reads_selected_contact_profiles_at_each_home(tmp_path):
    with app_nodes(tmp_path) as (nodes, api, admins, bindings, routes, drops, _):
        a, _ = nodes
        ap, bp = api
        owners = [_login(listener, ACCOUNT) for listener in api]
        readers = [_login(listener, SECOND) for listener in api]
        profile_ids = []
        expected = {}
        for seed, listener, owner, reader in zip((546, 547), api, owners, readers):
            signature = f"同号用户的签名 {seed}"
            assert (
                listener.patch(
                    "/me/profile", headers=owner, json={"signature": signature}
                ).status_code
                == 200
            )
            assert (
                upload(listener, owner, encode(numbered_cover(seed))).status_code == 200
            )
            uid = _chat(listener, owner, "/me")["user_id"]
            profile_ids.append(uid)
            native = _request(listener, reader, f"/users/{ACCOUNT}/profile")
            cover = listener.get(f"/covers/{ACCOUNT}", headers=reader)
            assert native["signature"] == signature
            assert cover.status_code == 200
            assert cover.headers["x-bb-cover-default"] == "false"
            expected[uid] = native, cover
        a_id, b_id = profile_ids
        assert a_id != b_id
        assert expected[a_id][1].content != expected[b_id][1].content

        for listener, reader, local_id in zip(api, readers, profile_ids):
            found = _chat(listener, reader, "/users/search", {"query": ACCOUNT})[
                "items"
            ]
            assert {user["user_id"] for user in found} == set(profile_ids)
            for row in found:
                uid = row["user_id"]
                native, cover = expected[uid]
                root = f"{PREFIX}/users/{uid}"
                profile = _request(listener, reader, root + "/profile")
                for field in ("account", "username", "signature"):
                    assert profile[field] == native[field]
                assert profile["avatar_url"] == (
                    native["avatar_url"] if uid == local_id else ""
                )
                actual = listener.get(root + "/cover", headers=reader)
                assert actual.status_code == 200
                assert actual.content == cover.content
                for header in (
                    "etag",
                    "content-type",
                    "x-bb-cover-default",
                    "cache-control",
                    "vary",
                ):
                    assert actual.headers[header] == cover.headers[header]
                conditional = listener.get(
                    root + "/cover",
                    headers={**reader, "If-None-Match": actual.headers["etag"]},
                )
                assert conditional.status_code == 304
                assert conditional.content == b""

        # Only an actually unset profile gives a null signature and packaged cover.
        b_reader_id = _chat(bp, readers[1], "/me")["user_id"]
        found = _chat(ap, readers[0], "/users/search", {"query": SECOND})["items"]
        assert b_reader_id in {row["user_id"] for row in found}
        default_path = f"{PREFIX}/users/{b_reader_id}"
        assert _request(ap, readers[0], default_path + "/profile")["signature"] is None
        default = ap.get(default_path + "/cover", headers=readers[0])
        native_default = bp.get(f"/covers/{SECOND}", headers=owners[1])
        assert default.status_code == native_default.status_code == 200
        assert default.headers["x-bb-cover-default"] == "true"
        assert default.content == native_default.content
        assert default.headers["etag"] == native_default.headers["etag"]

        # Home writes are visible immediately and make a cached cover ETag stale.
        assert (
            bp.patch(
                "/me/profile", headers=owners[1], json={"signature": None}
            ).status_code
            == 200
        )
        assert upload(bp, owners[1], encode(numbered_cover(548))).status_code == 200
        remote_path = f"{PREFIX}/users/{b_id}"
        previous = expected[b_id][1]
        conditional = {**readers[0], "If-None-Match": previous.headers["etag"]}
        assert _request(ap, readers[0], remote_path + "/profile")["signature"] is None
        refreshed = ap.get(remote_path + "/cover", headers=conditional)
        assert refreshed.status_code == 200 and refreshed.content != previous.content
        assert (
            refreshed.content
            == bp.get(f"/covers/{ACCOUNT}", headers=readers[1]).content
        )
        assert refreshed.headers["etag"] != previous.headers["etag"]

        unknown = PREFIX + f"/users/{'0' * 64}"
        for suffix in ("/profile", "/cover"):
            assert ap.get(remote_path + suffix).status_code == 401
            assert ap.get(unknown + suffix, headers=readers[0]).status_code == 404
        beta_port = routes.pop(DOMAINS[1])
        try:
            for suffix in ("/profile", "/cover"):
                assert (
                    ap.get(remote_path + suffix, headers=conditional).status_code == 502
                )
        finally:
            routes[DOMAINS[1]] = beta_port

        # Suppress lifecycle delivery so the home must deny the deleted identity
        # even while the requester's directory projection still contains it.
        drops.add((DOMAINS[1], PEER_PREFIX + "/lifecycle"))
        assert (
            bp.post(
                "/me/account/delete",
                headers=owners[1],
                json={"confirm_account": ACCOUNT},
            ).status_code
            == 204
        )
        with connection(a.database) as db:
            assert db.execute(
                "SELECT 1 FROM chat_app_people WHERE id=?", (b_id,)
            ).fetchone()
            assert not db.execute("SELECT 1 FROM federation_retired_users").fetchone()
        for suffix in ("/profile", "/cover"):
            assert ap.get(remote_path + suffix, headers=conditional).status_code == 404

        a.write(
            admins[0],
            "/peers/unpair",
            {"instance_id": bindings[1]["identity"]["instance_id"]},
        )
        for suffix in ("/profile", "/cover"):
            assert ap.get(default_path + suffix, headers=readers[0]).status_code == 403
        assert (
            _request(ap, readers[0], f"{PREFIX}/users/{a_id}/profile")["signature"]
            == expected[a_id][0]["signature"]
        )


def _upload(api, auth, conversation, data, filename, mime, *, cover=None):
    response = api.post(
        PREFIX + "/media",
        headers=auth,
        data={
            "conversation_id": conversation["id"],
            **({"cover_media_id": cover} if cover else {}),
        },
        files={"file": (filename, data, mime)},
    )
    assert response.status_code == 200, response.text
    return response.json()


@pytest.mark.parametrize("transport", ["direct", "group-home", "group-staged"])
def test_cold_peer_reads_image_and_cover_metadata_without_source(tmp_path, transport):
    with app_nodes(tmp_path) as ((a, b), (ap, bp), _, _, routes, _, life):
        ah, bh, outsider = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        group = transport != "direct"
        sender, auth = bp, bh
        if group:
            _, source, receiver = _joined(a, b, ap, bp, ah, bh)
            if transport == "group-staged":
                sender, auth, source = ap, ah, receiver
        else:
            receiver = source = next(
                item["conversation"]
                for item in _chat(ap, ah, "/users/search", {"query": ACCOUNT})["items"]
                if item["conversation"] is not None
            )
            _send(ap, ah, receiver, "open-cold-direct")
        raw, cover_raw = picture((31, 53)), picture((54, 27))
        photo = _upload(sender, auth, source, raw, "photo.png", "image/png")
        cover = _upload(sender, auth, source, cover_raw, "cover.png", "image/png")
        video = _upload(
            sender,
            auth,
            source,
            b"0000ftyp" + b"cold video",
            "clip.mp4",
            "video/mp4",
            cover=cover["media_id"],
        )
        photo_message = _send(
            sender,
            auth,
            source,
            "cold-photo",
            content=[{"type": "image", "media_id": photo["media_id"]}],
        )
        video_message = _chat(
            sender,
            auth,
            "/messages/attachments",
            {
                "conversation": source,
                "client_nonce": "cold-clip",
                "media_id": video["media_id"],
            },
        )
        ids = {photo_message["id"], video_message["id"]}
        assert ids <= {item["id"] for item in _history(ap, ah, receiver)["items"]}

        port = routes.pop(DOMAINS[1])
        try:
            life[0].close()
            ap = life[0].enter_context(a.business())
            found = {item["id"]: item for item in _history(ap, ah, receiver)["items"]}
            (inline,) = found[photo_message["id"]]["content"]
            attachment = found[video_message["id"]]["attachment"]
            assert inline == {
                "type": "image",
                "media_id": inline["media_id"],
                "filename": "photo.png",
                "byte_size": len(raw),
                "width": 31,
                "height": 53,
            }
            assert "width" not in attachment and "height" not in attachment
            mids = (inline["media_id"], attachment["cover_media_id"])
            for mid, uploaded in zip(mids, (photo, cover), strict=True):
                url = f"{PREFIX}/media/{mid}"
                result = ap.get(url + "/metadata", headers=ah)
                assert result.status_code == 200, result.text
                assert result.json() == {**uploaded, "media_id": mid}
                assert ap.get(url + "/metadata", headers=outsider).status_code == 404
                cold = ap.get(url, headers=ah)
                assert cold.status_code == 503, cold.text
                if not group:
                    assert cold.json()["error"]["code"] == "sender_server_offline"
            table = "chat_app_group_media" if group else "chat_app_dm_media"
            with connection(a.database) as db:
                assert [
                    tuple(row)
                    for row in db.execute(
                        f"SELECT bytes FROM {table} WHERE id IN (?,?)", mids
                    )
                ] == [(None,), (None,)]
        finally:
            routes[DOMAINS[1]] = port
        assert ap.get(f"{PREFIX}/media/{mids[0]}", headers=ah).content == raw
        assert ap.get(f"{PREFIX}/media/{mids[1]}", headers=ah).content == cover_raw
        source_api = ap if transport == "group-staged" else bp
        for message_id, mid in zip(
            (photo_message["id"], video_message["id"]), mids, strict=True
        ):
            _chat(
                source_api,
                auth,
                f"/messages/{message_id}/recall",
                {"conversation": source},
            )
            recalled = _until(
                lambda message_id=message_id: _chat(ap, ah, f"/messages/{message_id}"),
                lambda data: data.get("status") == "recalled",
            )
            assert not recalled.get("content") and not recalled.get("attachment")
            assert (
                ap.get(f"{PREFIX}/media/{mid}/metadata", headers=ah).status_code == 404
            )


def test_application_media_survives_restart_and_syncs_deletion(tmp_path):
    from bb_auth_contract.federation_media import CHUNK_BYTES

    with app_nodes(tmp_path) as (nodes, api, _, _, routes, drops, life):
        a, b = nodes
        ap, bp = api
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        remote_bytes = bytes(range(251)) * (CHUNK_BYTES // 251 + 31)
        upload = _upload(
            ap, ah, remote, remote_bytes, "from-a.bin", "application/octet-stream"
        )
        submitted = {
            "conversation": remote,
            "client_nonce": "remote-attachment",
            "media_id": upload["media_id"],
        }
        lost_receipt = (DOMAINS[1], PEER_PREFIX + "/group-media-complete")
        drops.add(lost_receipt)
        try:
            _chat(ap, ah, "/messages/attachments", submitted, status=503)
            with connection(b.database) as db:
                staged = db.execute(
                    "SELECT content_sha256,verified_sha256,message_id FROM chat_app_peer_uploads WHERE id=?",
                    (upload["media_id"],),
                ).fetchone()
                assert (
                    staged["verified_sha256"] == staged["content_sha256"]
                    and staged["message_id"] is None
                )
        finally:
            drops.discard(lost_receipt)
        item = _chat(ap, ah, "/messages/attachments", submitted)
        assert _chat(ap, ah, "/messages/attachments", submitted)["id"] == item["id"]
        received = _history(bp, bh, home)["items"][-1]
        assert received["attachment"]["filename"] == "from-a.bin"
        assert received["id"] == item["id"]
        assert any(
            event["type"] == "federation.message_available"
            and event["conversation"] == remote
            and event["message_id"] == item["id"]
            for event in _request(ap, ah, "/events?include_federation=true")["items"]
        )
        path = PREFIX + "/media/" + received["attachment"]["media_id"]
        assert bp.get(path, headers=bh).content == remote_bytes
        assert ap.get(path, headers=ah).content == remote_bytes
        restricted = ap.get(path, headers=a2)
        assert restricted.status_code == 404, restricted.text
        ranged = ap.get(path, headers={**ah, "Range": "bytes=5-8"})
        assert ranged.status_code == 206
        assert ranged.content == remote_bytes[5:9]

        new_at_home = _upload(
            bp,
            bh,
            home,
            b"after the peer disconnects",
            "from-b.bin",
            "application/octet-stream",
        )
        host_port = routes.pop(DOMAINS[1])
        added = _chat(
            bp,
            bh,
            "/messages/attachments",
            {
                "conversation": home,
                "client_nonce": "home-attachment",
                "media_id": new_at_home["media_id"],
            },
        )
        life[0].close()
        ap = life[0].enter_context(a.business())
        cached = ap.get(path, headers=ah)
        assert cached.status_code == 200 and cached.content == remote_bytes
        assert [entry["id"] for entry in _history(ap, ah, remote)["items"]] == [
            item["id"]
        ]
        routes[DOMAINS[1]] = host_port
        # Establish server-side catch up before any live history request.
        _until(
            lambda: _list(ap, ah),
            lambda rows: any(
                row["last_message"] and row["last_message"]["id"] == added["id"]
                for row in rows
            ),
        )
        restored = _history(ap, ah, remote)
        assert [entry["id"] for entry in restored["items"]] == [item["id"], added["id"]]
        assert (
            ap.get(
                PREFIX + "/media/" + restored["items"][-1]["attachment"]["media_id"],
                headers=ah,
            ).content
            == b"after the peer disconnects"
        )

        routes.pop(DOMAINS[1])
        _chat(bp, bh, "/groups/dissolve", {"conversation": home})
        assert any(row["conversation"] == remote for row in _list(ap, ah))
        routes[DOMAINS[1]] = host_port
        _until(
            lambda: _list(ap, ah),
            lambda rows: all(row["conversation"] != remote for row in rows),
        )
        assert _history(ap, ah, remote, status=404)["error"]["code"] == "not_found"
        assert ap.get(path, headers=ah).status_code == 404


def test_application_invite_mentions_and_membership_revocation(tmp_path):
    with app_nodes(tmp_path) as (nodes, api, _, _, _, _, _):
        a, b = nodes
        ap, bp = api
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)
        hit = next(
            card
            for card in _chat(bp, bh, "/users/search", {"query": SECOND})["items"]
            if card["username"] == "第二用户a"
        )
        _chat(
            bp,
            bh,
            "/groups/invite",
            {"conversation": home, "user_ids": [hit["user_id"]]},
        )
        pending = _request(ap, a2, "/chat/notices/list", {"filter": "pending"})["items"]
        invite = next(row for row in pending if row["type"] == "group_invitation")
        accepted = _request(
            ap,
            a2,
            "/chat/notices/execute_action",
            {
                "notification_id": invite["id"],
                "action_id": "accept",
            },
        )
        assert accepted["state"] == "processed"
        assert accepted == _request(
            ap,
            a2,
            "/chat/notices/execute_action",
            {
                "notification_id": invite["id"],
                "action_id": "accept",
            },
        )
        assert any(row["conversation"] == remote for row in _list(ap, a2))
        membership = _chat(
            ap, ah, "/groups/members", {"conversation": remote, "include_counts": True}
        )
        member = next(
            item for item in membership["items"] if item["user_id"] == hit["user_id"]
        )
        assert membership["counts"]["total"] == 3
        mention = _send(
            ap,
            ah,
            remote,
            "mention",
            content=[
                {"type": "text", "text": "你好 "},
                {
                    "type": "mention",
                    "account": member["account"],
                    "user_id": member["user_id"],
                },
            ],
        )
        assert _history(ap, a2, remote)["items"][-1]["id"] == mention["id"]
        alert = _chat(ap, a2, "/alerts/list", {"conversation_id": remote["id"]})[
            "items"
        ][0]
        assert alert == {
            "message_id": mention["id"],
            "position": mention["position"],
            "mention": True,
            "reply": False,
        }
        summary = _chat(ap, a2, "/alerts/summary", {})["items"][0]
        assert (
            summary["conversation_id"] == remote["id"]
            and summary["unread_mention_count"] == 1
        )
        seen = _chat(
            ap,
            a2,
            "/alerts/mark_seen",
            {"conversation_id": remote["id"], "message_ids": [mention["id"]]},
        )
        assert seen["unread_mention_count"] == 0
        _history(ap, a2, remote)
        assert not _chat(ap, a2, "/alerts/list", {"conversation_id": remote["id"]})[
            "items"
        ]

        assert mention["content"] == [
            {"type": "text", "text": "你好 "},
            {"type": "mention", "text": "@第二用户a", "account": member["account"]},
        ]
        _chat(
            bp,
            bh,
            "/groups/remove_member",
            {"conversation": home, "user_id": member["user_id"]},
        )
        _until(
            lambda: _list(ap, a2),
            lambda rows: any(
                row["send_capability"]["reason"] == "not_member" for row in rows
            ),
        )
        denied = _send(ap, a2, remote, "removed", status=409)
        assert denied["send_capability"]["reason"] == "not_member"
        after_removal = _send(bp, bh, home, "after-removal")
        old_history = _history(ap, a2, remote)
        assert old_history["send_capability"]["reason"] == "not_member"
        assert [item["id"] for item in old_history["items"]] == [mention["id"]]
        assert (
            _chat(ap, a2, f"/messages/{after_removal['id']}", status=404)["error"][
                "code"
            ]
            == "not_found"
        )


def test_application_direct_reply_media_and_account_deletion(tmp_path):
    with app_nodes(tmp_path) as ((_, b), api, _, _, routes, _, _):
        ap, bp = api
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        peer = next(
            item
            for item in _chat(ap, ah, "/users/search", {"query": ACCOUNT})["items"]
            if item["conversation"] is not None
        )
        ref = peer["conversation"]
        text = _send(
            ap,
            ah,
            ref,
            "direct-original",
            body_format="markdown",
            content=[
                {"type": "text", "text": "**hello**"},
            ],
        )
        raw = b"authorized bilateral file"
        upload = _upload(bp, bh, ref, raw, "direct.bin", "application/octet-stream")
        payload = {
            "conversation": ref,
            "client_nonce": "direct-attachment",
            "reply_to_message_id": text["id"],
            "media_id": upload["media_id"],
        }
        item = _chat(bp, bh, "/messages/attachments", payload)
        assert _chat(bp, bh, "/messages/attachments", payload) == item
        source = PREFIX + "/media/" + item["attachment"]["media_id"]
        items = _history(ap, ah, ref)["items"]
        assert items[0]["body_format"] == "markdown"
        assert items[1]["reply_to"]["message_id"] == text["id"]
        assert items[1]["attachment"]["media_id"] == item["attachment"]["media_id"]
        assert any(
            event["type"] == "federation.message_available"
            and event["conversation"] == ref
            and event["message_id"] == item["id"]
            for event in _request(ap, ah, "/events?include_federation=true")["items"]
        )
        unavailable = routes.pop(DOMAINS[1])
        try:
            cold = ap.get(source, headers=ah)
            assert cold.status_code == 503
            assert cold.json()["error"]["code"] == "sender_server_offline"
        finally:
            routes[DOMAINS[1]] = unavailable
        assert ap.get(source, headers=ah).content == raw
        assert bp.get(source, headers=bh).content == raw
        assert ap.get(source, headers=a2).status_code == 404

        draft = _upload(
            bp, bh, ref, b"unsent draft", "draft.bin", "application/octet-stream"
        )
        suspended = routes.pop(DOMAINS[1])
        assert ap.get(source, headers=ah).content == raw
        deleted = bp.post(
            "/me/account/delete", headers=bh, json={"confirm_account": ACCOUNT}
        )
        assert deleted.status_code == 204, deleted.text
        with connection(b.database) as db:
            assert (
                db.execute(
                    "SELECT 1 FROM chat_app_dm_uploads WHERE id=?", (draft["media_id"],)
                ).fetchone()
                is None
            )
        assert _list(ap, ah)[0]["conversation"] == ref
        routes[DOMAINS[1]] = suspended
        _until(
            lambda: _list(ap, ah),
            lambda rows: all(row["conversation"] != ref for row in rows),
        )
        assert ap.get(source, headers=ah).status_code == 404
        assert _history(ap, ah, ref, status=404)["error"]["code"] in (
            "not_found",
            "federation_peer_deleted",
        )


def _seed_direct_attachment(path, viewer, peer):
    message = DirectMessage(
        id=uuid4().hex,
        conversation_id=conversation_id(viewer, peer),
        position=1,
        created_at="2026-01-01T00:00:00Z",
        sender=peer,
        recipient=viewer,
        text="[文件]",
        presentation=GroupPresentation(
            kind="attachment",
            segments=[
                FederationMediaSegment(
                    media=Media(
                        media_id=uuid4().hex,
                        media_type="other",
                        filename="remote.bin",
                        mime_type="application/octet-stream",
                        byte_size=32,
                        cover_media_id=None,
                    ),
                ),
            ],
        ),
    )
    DirectChat(path, time).copy(viewer.instance_id, message)
    return message


def test_application_direct_lookup_projects_recall_during_media_projection(
    tmp_path, monkeypatch
):
    path = tmp_path / "app.db"
    with TestClient(create_app(path)) as api:
        account = _request(
            api,
            {},
            "/auth/register",
            {"username": "Viewer", "password": PASSWORD},
            status=201,
        )["account"]
        auth = _login(api, account)
        local = Federation(path, time).store.local()[1].instance_id
        with connection(path) as db:
            viewer_id = db.execute(
                "SELECT federation_id FROM users WHERE account=?", (account,)
            ).fetchone()[0]
        viewer = UserRef(instance_id=local, user_id=viewer_id)
        peer = UserRef(instance_id="a" * 64, user_id=uuid4().hex)
        item = _seed_direct_attachment(path, viewer, peer)
        address = f"/messages/{item.id}"
        visible = _chat(api, auth, address)
        media_path = PREFIX + "/media/" + visible["attachment"]["media_id"]
        assert api.get(media_path + "/metadata", headers=auth).status_code == 200
        change = RecallChange(
            message_id=item.id,
            position=item.position,
            recall=RecallInfo(
                recalled_by=visible["sender_id"],
                recalled_by_name="Peer",
                recalled_at="2026-01-02T00:00:00Z",
            ),
        )
        project = DirectAppMedia.project

        def recall_during_projection(self, owner, message, media):
            assert message.id == item.id and message.recall is None
            with connection(path, write=True) as db:
                apply_direct_change(db, local, item.conversation_id, change)
            return project(self, owner, message, media)

        monkeypatch.setattr(DirectAppMedia, "project", recall_during_projection)
        recalled = _chat(api, auth, address)
        assert recalled["id"] == item.id and recalled["position"] == item.position
        assert recalled["status"] == "recalled"
        assert recalled["recall"] == change.recall.model_dump()
        assert recalled["content"] is recalled["attachment"] is None
        assert not recalled.get("reply_to")
        ref = {"id": "dm:" + item.conversation_id, "type": "direct"}
        assert _history(api, auth, ref)["items"] == [recalled]
        assert api.get(media_path + "/metadata", headers=auth).status_code == 404
        with connection(path) as db:
            assert (
                db.execute("SELECT count(*) FROM chat_app_dm_media").fetchone()[0] == 0
            )


@pytest.mark.parametrize("route", ["/conversations", "/users"])
def test_application_list_survives_peer_retirement_during_media_projection(
    tmp_path, monkeypatch, route
):
    path = tmp_path / "app.db"
    with TestClient(create_app(path)) as api:
        accounts = [
            _request(
                api,
                {},
                "/auth/register",
                {"username": name, "password": PASSWORD},
                status=201,
            )["account"]
            for name in ("Viewer", "Local peer")
        ]
        auth = _login(api, accounts[0])
        _request(
            api,
            auth,
            "/messages",
            {
                "target_account": accounts[1],
                "client_nonce": "unaffected",
                "content": [{"type": "text", "text": "unaffected"}],
            },
        )
        local = Federation(path, time).store.local()[1].instance_id
        with connection(path) as db:
            local_user = db.execute(
                "SELECT federation_id FROM users WHERE account=?", (accounts[0],)
            ).fetchone()[0]
        viewer = UserRef(instance_id=local, user_id=local_user)
        peer = UserRef(instance_id="a" * 64, user_id=uuid4().hex)
        message = _seed_direct_attachment(path, viewer, peer)
        session = message.conversation_id
        retired = {"id": "dm:" + session, "type": "direct"}
        before = _chat(api, auth, route)["items"]
        assert any(row["conversation"] == retired for row in before)
        project = DirectAppMedia.project
        projected = []

        def retire_during_projection(self, owner, item, media):
            projected.append(item.conversation_id)
            with connection(path, write=True) as db:
                _retire_user(db, peer.instance_id, peer.user_id, "2026-01-02T00:00:00Z")
            return project(self, owner, item, media)

        monkeypatch.setattr(DirectAppMedia, "project", retire_during_projection)
        after = api.get(PREFIX + route, headers=auth)
        assert projected == [session]
        assert after.status_code == 200, after.text
        assert after.json()["items"] == [
            row for row in before if row["conversation"] != retired
        ]
        assert _history(api, auth, retired, status=404)["error"]["code"] in (
            "not_found",
            "federation_peer_deleted",
        )
        with connection(path) as db:
            assert (
                db.execute("SELECT count(*) FROM chat_app_dm_media").fetchone()[0] == 0
            )


@pytest.mark.parametrize(
    "transition",
    [
        "profile_dissolution",
        "media_dissolution",
        "recall",
        "quote_recall",
        "freeze",
        "new_period",
        "unchanged",
    ],
)
def test_application_conversation_projection_observes_group_changes(
    tmp_path,
    monkeypatch,
    transition,
):
    path = tmp_path / "app.db"
    with TestClient(create_app(path, maintenance_interval=60)) as api:
        account = _request(
            api,
            {},
            "/auth/register",
            {"username": "Probe viewer", "password": PASSWORD},
            status=201,
        )["account"]
        auth = _login(api, account)
        local = Federation(path, time).store.local()[1].instance_id
        with connection(path) as db:
            viewer_id = db.execute(
                "SELECT federation_id FROM users WHERE account=?", (account,)
            ).fetchone()[0]
        viewer = UserRef(instance_id=local, user_id=viewer_id)
        peer = UserRef(instance_id="e" * 64, user_id="a" * 32)
        groups = sorted(
            (
                GroupRef(instance_id=peer.instance_id, group_id="group:" + char * 32)
                for char in "bc"
            ),
            key=lambda ref: group_address(local, ref),
        )
        group, unaffected = groups
        address, other_address = (group_address(local, ref) for ref in groups)
        home = GroupChat(path, time)
        attachment = FederatedGroupMessage(
            id="race-probe",
            position=2,
            created_at="2026-12-06T00:00:01Z",
            author=peer,
            kind="attachment",
            text="[附件]",
            reply_to="original",
            segments=[
                FederationMediaSegment(
                    media=Media(
                        media_id="c" * 32,
                        media_type="other",
                        filename="probe.bin",
                        mime_type="application/octet-stream",
                        byte_size=1,
                    )
                )
            ],
        )
        quoted = FederatedGroupMessage(
            id="original",
            position=1,
            created_at="2026-12-06T00:00:00Z",
            author=peer,
            kind="text",
            text="original quote",
        )
        grant = GroupGrant(active=True, revision=1, visible_after=0)
        home.cache(viewer, group, grant, [quoted, attachment], name="Changing group")
        home.cache(viewer, unaffected, grant, name="Other group")
        initial, other = _list(api, auth)
        assert initial["last_message"]["attachment"]["filename"] == "probe.bin"
        assert initial["last_message"]["reply_to"]["preview"] == "original quote"
        assert other["conversation"]["id"] == other_address
        media_id = initial["last_message"]["attachment"]["media_id"]
        media_path = PREFIX + "/media/" + media_id
        with connection(path, write=True) as db:
            db.execute(
                "UPDATE chat_app_group_media SET bytes=? WHERE id=?", (b"x", media_id)
            )

        transitions = []

        def change():
            transitions.append(transition)
            if transition.endswith("dissolution"):
                with connection(path, write=True) as db:
                    _dissolve_remote(
                        db,
                        local,
                        group.instance_id,
                        GroupDissolved(group_id=group.group_id),
                    )
            elif transition in ("recall", "quote_recall"):
                target = attachment if transition == "recall" else quoted
                with connection(path, write=True) as db:
                    apply_group_change(
                        db,
                        viewer,
                        group,
                        RecallChange(
                            message_id=target.id,
                            position=target.position,
                            recall=RecallInfo(
                                recalled_by="moderator",
                                recalled_by_name="Moderator",
                                recalled_at="2026-12-06T00:00:02Z",
                            ),
                        ),
                    )
            elif transition == "freeze":
                home.cache(
                    viewer, group, GroupGrant(active=False, revision=2, visible_after=0)
                )
            elif transition == "new_period":
                home.cache(
                    viewer, group, GroupGrant(active=False, revision=2, visible_after=0)
                )
                home.cache(
                    viewer, group, GroupGrant(active=True, revision=3, visible_after=2)
                )

        profile = AppDirectory.group_profile
        project = AppMedia.project
        render = AppMessages.group_message

        def project_profile(directory, caller, ref, **kwargs):
            if ref == group and transition == "profile_dissolution" and not transitions:
                change()
            return profile(directory, caller, ref, **kwargs)

        def project_media(media_service, caller, ref, message, media):
            if (
                ref == group
                and transition not in ("profile_dissolution", "quote_recall")
                and not transitions
            ):
                if transition == "new_period":
                    # The attachment was projected just before the old grant disappeared.
                    result = project(media_service, caller, ref, message, media)
                    change()
                    return result
                change()
            return project(media_service, caller, ref, message, media)

        def render_message(service, caller, ref, message, quote):
            result = render(service, caller, ref, message, quote)
            if ref == group and transition == "quote_recall" and not transitions:
                change()
            return result

        monkeypatch.setattr(AppDirectory, "group_profile", project_profile)
        monkeypatch.setattr(AppMedia, "project", project_media)
        monkeypatch.setattr(AppMessages, "group_message", render_message)
        limit = 2 if transition == "profile_dissolution" else 1
        page = _chat(api, auth, f"/conversations?limit={limit}")
        assert transitions == [transition]
        assert page["next_cursor"] == (address if limit == 1 else None)
        assert _chat(api, auth, f"/conversations?after_id={address}")["items"] == [
            other
        ]
        if transition.endswith("dissolution"):
            assert page["items"] == ([other] if limit == 2 else [])
        else:
            (row,) = page["items"]
            last = row["last_message"]
            if transition == "recall":
                assert last is None or (
                    last["status"] == "recalled" and last["attachment"] is None
                )
                assert api.get(media_path, headers=auth).status_code == 404
            elif transition == "quote_recall":
                assert last["reply_to"]["recalled"]
                assert last["reply_to"]["preview"] != quoted.text
                assert last["attachment"] == initial["last_message"]["attachment"]
            elif transition == "freeze":
                assert row["membership_revision"] == 2
                assert row["send_capability"]["reason"] == "not_member"
                assert last == initial["last_message"]
                assert api.get(media_path, headers=auth).content == b"x"
            elif transition == "new_period":
                assert row["membership_revision"] == 3
                assert row["history_through"] == 2
                assert last is None
                assert api.get(media_path, headers=auth).status_code == 404
            else:
                assert row == initial


def test_application_conversations_skip_native_group_when_membership_ends(
    tmp_path, monkeypatch
):
    path = tmp_path / "app.db"
    with TestClient(create_app(path, maintenance_interval=60)) as api:
        accounts = [
            _request(
                api,
                {},
                "/auth/register",
                {"username": name, "password": PASSWORD},
                status=201,
            )["account"]
            for name in ("Group owner", "Leaving member")
        ]
        group = _request(
            api,
            _login(api, accounts[0]),
            "/chat/groups/create",
            {
                "name": "Local group",
                "operation_id": "create-local-group",
            },
        )["conversation"]
        member = accounts[1]
        auth = _login(api, member)
        with connection(path, write=True) as db:
            set_group_membership(db, group["id"], member, True, "2026-12-06T00:00:00Z")
        sent = _send(api, auth, group, "local-group-message")
        assert _list(api, auth)[0]["last_message"]["id"] == sent["id"]
        history = AppMessages._native_group_history

        def leave_after_read(service, viewer, ref, *args):
            page = history(service, viewer, ref, *args)
            with connection(path, write=True) as db:
                assert set_group_membership(
                    db, ref.group_id, member, False, "2026-12-06T00:00:01Z"
                )
            return page

        monkeypatch.setattr(AppMessages, "_native_group_history", leave_after_read)
        assert _list(api, auth) == []


def test_application_preserves_native_revocation(tmp_path):
    with app_nodes(tmp_path) as ((a, _), (ap, _), _, _, _, _, _):
        ah, a2 = _login(ap, ACCOUNT), _login(ap, SECOND)
        ref = {"type": "group", "id": _group(a, ap, ah, "30000010", "本机群")}
        hit = next(
            card
            for card in _chat(ap, ah, "/users/search", {"query": SECOND})["items"]
            if card["username"] == "第二用户a"
        )
        _chat(
            ap,
            ah,
            "/groups/invite",
            {"conversation": ref, "user_ids": [hit["user_id"]]},
        )
        notification = _request(ap, a2, "/chat/notices/list", {"filter": "pending"})[
            "items"
        ][0]
        _request(
            ap,
            a2,
            "/chat/notices/execute_action",
            {
                "notification_id": notification["id"],
                "action_id": "accept",
            },
        )
        previous = ap.post(
            PREFIX + "/groups/profile", headers=ah, json={"conversation": ref}
        )
        assert previous.status_code == 200
        assert previous.headers["X-BB-Group-Profile-Revision"]
        _request(
            ap,
            ah,
            "/chat/groups/update",
            {"conversation": ref, "name": "改名后的本机群"},
        )
        current = ap.post(
            PREFIX + "/groups/profile", headers=ah, json={"conversation": ref}
        )
        assert current.status_code == 200 and current.json()["name"] == "改名后的本机群"
        before = tuple(
            map(int, previous.headers["X-BB-Group-Profile-Revision"].split("."))
        )
        after = tuple(
            map(int, current.headers["X-BB-Group-Profile-Revision"].split("."))
        )
        assert after > before
        first = _send(ap, a2, ref, "native-before-removal")
        assert first["id"] in [item["id"] for item in _history(ap, a2, ref)["items"]]
        _chat(
            ap,
            ah,
            "/groups/remove_member",
            {"conversation": ref, "user_id": hit["user_id"]},
        )
        assert _history(ap, a2, ref, status=404)["error"]["code"] == "not_found"
        assert (
            _send(ap, a2, ref, "native-after-removal", status=409)["send_capability"][
                "reason"
            ]
            == "not_member"
        )
        assert all(row["conversation"] != ref for row in _list(ap, a2))


def test_application_group_invitation_policy_is_enforced_at_group_home(tmp_path):
    with app_nodes(tmp_path) as (nodes, api, _, _, _, _, _):
        a, b = nodes
        ap, bp = api
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        a2, b2 = _login(ap, SECOND), _login(bp, SECOND)
        third = "10000003"
        for node, username in ((a, "第三用户a"), (b, "第三用户b")):
            with connection(node.database, write=True) as db:
                db.execute(
                    """INSERT INTO users(account,username,password)
                       SELECT ?,?,password FROM users WHERE account=?""",
                    (third, username, ACCOUNT),
                )
        a3, b3 = _login(ap, third), _login(bp, third)
        _, home, remote = _joined(a, b, ap, bp, ah, bh)

        def notices(api, auth, kind):
            page = _request(api, auth, "/chat/notices/list", {"filter": "pending"})
            return [row for row in page["items"] if row["type"] == kind]

        def act(api, auth, notice, action):
            return _request(
                api,
                auth,
                "/chat/notices/execute_action",
                {"notification_id": notice["id"], "action_id": action},
            )

        _chat(bp, b2, "/groups/apply", {"conversation": home})
        (application,) = notices(bp, bh, "group_application")
        assert act(bp, bh, application, "approve")["state"] == "processed"

        def permission(api, auth, ref):
            profile = _chat(api, auth, "/groups/profile", {"conversation": ref})
            assert profile["role"] == "member"
            assert profile["allow_member_invites"] is None
            return profile["can_invite"]

        def setting(enabled):
            _request(
                bp,
                bh,
                "/chat/groups/update",
                {"conversation": home, "allow_member_invites": enabled},
            )

        def account_id(api, auth, query, name):
            return next(
                row["user_id"]
                for row in _chat(api, auth, "/users/search", {"query": query})["items"]
                if row["username"] == name
            )

        setting(True)
        assert permission(bp, b2, home) is True
        assert permission(ap, ah, remote) is True
        assert not _chat(ap, a2, "/groups/profile", {"conversation": remote})[
            "can_invite"
        ]

        a2_on_a = account_id(ap, ah, SECOND, "第二用户a")
        b3_on_a = account_id(ap, ah, third, "第三用户b")
        b3_for_outsider = account_id(ap, a2, third, "第三用户b")
        assert b3_for_outsider == b3_on_a
        denied = _chat(
            ap,
            a2,
            "/groups/invite",
            {"conversation": remote, "user_ids": [b3_for_outsider]},
            status=403,
        )
        assert denied["error"]["code"] == "forbidden"
        assert not notices(bp, b3, "group_invitation")

        remote_invite = {"conversation": remote, "user_ids": [a2_on_a, b3_on_a]}
        sent = _chat(ap, ah, "/groups/invite", remote_invite)
        assert len(set(sent["request_ids"])) == 2
        assert _chat(ap, ah, "/groups/invite", remote_invite) == sent
        a2_on_b = account_id(bp, b2, SECOND, "第二用户a")
        same_invitation = _chat(
            bp,
            b2,
            "/groups/invite",
            {
                "conversation": home,
                "user_ids": [a2_on_b],
            },
        )
        assert same_invitation["request_ids"] == sent["request_ids"][:1]

        a3_on_b = account_id(bp, b2, third, "第三用户a")
        local_invite = {"conversation": home, "user_ids": [a3_on_b]}
        assert len(_chat(bp, b2, "/groups/invite", local_invite)["request_ids"]) == 1

        (away_notice,) = notices(ap, a2, "group_invitation")
        (home_notice,) = notices(bp, b3, "group_invitation")
        (local_inviter_notice,) = notices(ap, a3, "group_invitation")
        assert "同号用户a" in away_notice["text"]
        assert "同号用户a" in home_notice["text"]
        assert "第二用户b" in local_inviter_notice["text"]
        assert act(ap, a2, away_notice, "accept")["state"] == "processed"
        assert act(bp, b3, home_notice, "accept")["state"] == "processed"
        assert act(ap, a3, local_inviter_notice, "accept")["state"] == "processed"
        assert any(item["conversation"] == remote for item in _list(ap, a2))
        assert any(item["conversation"] == home for item in _list(bp, b3))
        assert any(item["conversation"] == remote for item in _list(ap, a3))

        setting(False)
        assert permission(bp, b2, home) is False
        assert permission(ap, ah, remote) is False
        for instance, actor, draft in ((ap, ah, remote_invite), (bp, b2, local_invite)):
            denied = _chat(instance, actor, "/groups/invite", draft, status=403)
            assert denied["error"]["code"] == "forbidden"
        owner = _chat(bp, bh, "/groups/profile", {"conversation": home})
        assert owner["can_invite"] and owner["allow_member_invites"] is False
        assert not notices(ap, a2, "group_invitation")
        assert not notices(bp, b3, "group_invitation")
