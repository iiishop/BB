"""Real origin and participant restarts exercise persistent deletion fences."""

from pathlib import Path

import pytest
from bb_auth_contract import ContractError
from bb_auth_contract.deletion import SELF_DELETE_PATH
from bb_auth_contract.federation_chat import (
    DirectMessage,
    FederatedGroupMessage,
    GroupGrant,
)
from bb_auth_contract.federation_directory import GroupRef, UserRef
from test_account_deletion_http import join, notices
from test_admin_http import group_call, register_http_user
from test_federation_chat import _decide, _history, _send
from test_federation_directory import ACCOUNT, SECOND, _call, _group, _login, _post
from test_federation_media import _attachment, _upload
from test_federation_recovery import _queue, _until, recovery_nodes

from bb_server.federation_direct_chat import DirectChat
from bb_server.federation_group_chat import GroupChat
from bb_server.storage import connection


def _user(api, headers, instance, account=ACCOUNT):
    return _call(
        api, "/users/search", {"query": account, "instance_id": instance}, headers
    )["pages"][0]["items"][0]["user"]


def _delete(api, auth, account):
    response = api.post(
        SELF_DELETE_PATH, headers=auth, json={"confirm_account": account}
    )
    assert response.status_code == 204, response.text


def _enroll(home, owner, member_api, member_auth, group):
    _decide(
        home, owner, _call(member_api, "/groups/apply", {"group": group}, member_auth)
    )
    return _history(member_api, member_auth, group)["grant"]


def _cached(api, auth, group, status=200):
    return _call(api, "/groups/cached-history", {"group": group}, auth, status)


def test_account_deletion_removes_bilateral_dms_after_offline_restart(tmp_path):
    with recovery_nodes(tmp_path) as (nodes, life, apis, _, bindings, _, _, _):
        a, b, _ = nodes
        ap, bp, cp = apis
        aid, bid, cid = [binding["identity"]["instance_id"] for binding in bindings]
        ah, bh, ch = [_login(api, ACCOUNT) for api in apis]
        a_ref, b_ref, c_ref = (
            _user(bp, bh, aid),
            _user(ap, ah, bid),
            _user(bp, bh, cid),
        )
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000001", "存续群"),
        }
        _enroll(bp, bh, ap, ah, group)
        _enroll(bp, bh, cp, ch, group)
        history = _send(ap, ah, group, "retain-group-message")
        _until(lambda: _cached(cp, ch, group), lambda data: data["items"] == [history])

        def dm(api, auth, peer, nonce):
            return _call(
                api,
                "/direct/send",
                {
                    "peer": peer,
                    "client_nonce": nonce,
                    "text": nonce,
                },
                auth,
            )["message"]

        dm(ap, ah, b_ref, "remove-at-origin")
        dm(bp, bh, a_ref, "remove-at-peer")
        unrelated = dm(bp, bh, c_ref, "keep-other-instance-same-number")
        peer_pass = _call(bp, "/direct/history", {"peer": a_ref}, bh)
        assert len(peer_pass["items"]) == 2
        assert (
            _call(ap, "/direct/history", {"peer": b_ref}, ah)["items"]
            == peer_pass["items"]
        )

        life[1].close()
        _delete(ap, ah, ACCOUNT)
        assert ap.get("/auth/session", headers=ah).status_code == 401
        with connection(a.database) as db:
            assert not db.execute("SELECT * FROM federation_direct_sessions").fetchall()
            assert not db.execute("SELECT * FROM federation_direct_messages").fetchall()
            assert not db.execute(
                "SELECT * FROM federation_group_cache_grants"
            ).fetchall()
        life[0].close()

        bp = life[1].enter_context(b.business())
        assert (
            _call(bp, "/direct/history", {"peer": a_ref}, bh)["items"]
            == peer_pass["items"]
        )
        queued = _call(
            bp,
            "/outbox/enqueue",
            {
                "kind": "direct",
                "message": {
                    "peer": a_ref,
                    "client_nonce": "offline-draft",
                    "text": "draft",
                },
            },
            bh,
            202,
        )
        assert queued["result"] is None
        ap = life[0].enter_context(a.business())
        assert ap.get("/auth/session", headers=ah).status_code == 401
        _until(
            lambda: bp.post(
                "/chat/federation/direct/history", json={"peer": a_ref}, headers=bh
            ),
            lambda response: response.status_code == 404,
        )
        assert _call(bp, "/direct/sessions", {}, bh)["items"][0]["peer"] == c_ref
        assert _call(bp, "/direct/history", {"peer": c_ref}, bh)["items"] == [unrelated]
        assert not _call(bp, "/outbox/list", {}, bh)["items"]
        _call(
            bp,
            "/outbox/enqueue",
            {
                "kind": "direct",
                "message": {
                    "peer": a_ref,
                    "client_nonce": "new-draft",
                    "text": "draft",
                },
            },
            bh,
            404,
        )

        assert _history(bp, bh, group)["items"] == [history]
        assert _cached(cp, ch, group)["items"] == [history]
        roster = _call(cp, "/groups/members", {"group": group}, ch)["items"]
        assert {item["user"]["instance_id"] for item in roster} == {bid, cid}
        assert not _call(
            bp, "/users/search", {"query": ACCOUNT, "instance_id": aid}, bh
        )["pages"][0]["items"]

        life[1].close()
        bp = life[1].enter_context(b.business())
        with pytest.raises(ContractError) as rejected:
            DirectChat(b.database, lambda: 0).copy(
                bid, DirectMessage.model_validate(peer_pass["items"][0])
            )
        assert rejected.value.status == 404
        _call(bp, "/direct/history", {"peer": a_ref}, bh, 404)
        with connection(b.database) as db:
            assert (
                db.execute(
                    "SELECT count(*) FROM federation_direct_messages"
                ).fetchone()[0]
                == 1
            )
            assert not db.execute("PRAGMA foreign_key_check").fetchall()


def test_remote_successor_dissolves_and_offline_peer_erases_group(tmp_path):
    with recovery_nodes(tmp_path) as (nodes, life, apis, _, bindings, _, _, _):
        a, b, c = nodes
        ap, bp, cp = apis
        aid, bid, cid = [binding["identity"]["instance_id"] for binding in bindings]
        ah, b_member, ch = [_login(api, ACCOUNT) for api in apis]
        bh = _login(bp, SECOND)
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000001", "跨服继任群"),
        }
        grant = _enroll(bp, bh, cp, ch, group)
        _enroll(bp, bh, ap, ah, group)
        group_ref = {"type": "group", "id": group["group_id"]}
        join(bp, bh, b_member, group_ref)
        _post(
            bp,
            "/messages",
            {
                "conversation": group_ref,
                "client_nonce": "founder-history",
                "content": [{"type": "text", "text": "founder-history"}],
            },
            bh,
        )
        last = _send(cp, ch, group, "participant-history")
        before = _history(cp, ch, group)["items"]
        assert last == before[-1]
        _until(lambda: _cached(cp, ch, group), lambda data: data["items"] == before)

        _delete(bp, bh, SECOND)
        roster = _call(cp, "/groups/members", {"group": group}, ch)["items"]
        assert [
            (item["user"]["instance_id"], item["role"])
            for item in roster
            if item["role"] == "owner"
        ] == [(cid, "owner")]
        assert any(item["user"]["instance_id"] == aid for item in roster)
        assert _history(cp, ch, group)["items"] == before
        for api, auth in ((ap, ah), (cp, ch), (bp, b_member)):
            transfer = _until(
                lambda api=api, auth=auth: notices(
                    api, auth, "group_owner_transferred"
                )[0],
                bool,
            )
            assert len(transfer) == 1 and "共有用户c" in transfer[0]["text"]

        applicant, applicant_auth = register_http_user(bp, "Group Applicant")
        group_call(bp, applicant_auth, "apply_to_group", conversation=group_ref)
        _call(ap, "/groups/applications", {"group": group}, ah, 403)
        (application,) = _call(cp, "/groups/applications", {"group": group}, ch)[
            "items"
        ]
        assert application["user"] == _user(bp, applicant_auth, bid, applicant)
        assert _decide(cp, ch, application)["state"] == "accepted"
        assert _decide(cp, ch, application)["state"] == "accepted"
        assert len(notices(bp, applicant_auth, "group_join_result")[0]) == 1

        _call(ap, "/groups/dissolve", {"group": group}, ah, 403)
        # A must have its own cached history before it goes offline.
        _until(
            lambda: _cached(ap, ah, group),
            lambda data: data["items"][: len(before)] == before,
        )
        life[0].close()
        assert _call(cp, "/groups/dissolve", {"group": group}, ch) == {
            "group": group,
            "dissolved": True,
        }
        assert _call(cp, "/groups/dissolve", {"group": group}, ch)["dissolved"]
        _until(
            lambda: _call(cp, "/groups/sessions", {}, ch)["items"],
            lambda data: not data,
        )
        _cached(cp, ch, group, 404)
        with connection(b.database) as db:
            for table in ("messages", "federation_group_messages"):
                assert not db.execute(f"SELECT * FROM {table}").fetchall()
            assert (
                db.execute(
                    "SELECT status FROM chat_groups WHERE conversation_id=?",
                    (group["group_id"],),
                ).fetchone()[0]
                == "dissolved"
            )

        life[1].close()
        ap = life[0].enter_context(a.business())
        # The offline participant only has its previously authorized local copy.
        assert _cached(ap, ah, group)["items"]
        pending = _queue(ap, ah, group, "draft-after-offline-dissolution")
        assert pending["state"] == "pending"
        bp = life[1].enter_context(b.business())
        _until(
            lambda: _call(ap, "/groups/sessions", {}, ah)["items"],
            lambda data: not data,
        )
        _cached(ap, ah, group, 404)
        assert not _call(ap, "/outbox/list", {}, ah)["items"]
        _history(bp, b_member, group, status=404)

        life[2].close()
        cp = life[2].enter_context(c.business())
        viewer = _user(cp, ch, cid)
        with pytest.raises(ContractError) as rejected:
            GroupChat(c.database, lambda: 0).cache(
                UserRef.model_validate(viewer),
                GroupRef.model_validate(group),
                GroupGrant.model_validate(grant),
                [FederatedGroupMessage.model_validate(item) for item in before],
            )
        assert rejected.value.status == 404
        _cached(cp, ch, group, 404)
        for node in (a, c):
            with connection(node.database) as db:
                assert not db.execute(
                    "SELECT * FROM federation_group_cache_grants"
                ).fetchall()
                assert not db.execute("SELECT * FROM federation_group_cache").fetchall()
                assert not db.execute("PRAGMA foreign_key_check").fetchall()
        assert len(notices(ap, ah, "group_dissolved")[0]) == 1


def test_retired_remote_owner_dissolves_group_without_heir(tmp_path):
    with recovery_nodes(tmp_path) as (nodes, life, apis, _, bindings, _, _, _):
        _, b, c = nodes
        _, bp, cp = apis
        bid, cid = [binding["identity"]["instance_id"] for binding in bindings[1:]]
        bh, observer, ch = _login(bp, SECOND), _login(bp, ACCOUNT), _login(cp, ACCOUNT)
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000001", "无继任者群"),
        }
        _enroll(bp, bh, cp, ch, group)
        media = _upload(bp, bh, group, "owned.txt", b"synthetic file", "text/plain")
        media_id = media["media_id"]
        _attachment(bp, bh, group, "founder-file", media_id)
        media_path = Path(b.env["BB_MEDIA_DIRECTORY"]) / media_id
        assert media_path.is_file()
        message = _send(cp, ch, group, "removed-on-last-owner-retirement")
        _until(
            lambda: _cached(cp, ch, group), lambda data: data["items"][-1:] == [message]
        )
        _delete(bp, bh, SECOND)
        roster = _call(cp, "/groups/members", {"group": group}, ch)["items"]
        assert [(item["user"]["instance_id"], item["role"]) for item in roster] == [
            (cid, "owner")
        ]

        life[1].close()
        _delete(cp, ch, ACCOUNT)
        life[2].close()
        bp = life[1].enter_context(b.business())
        with connection(b.database) as db:
            assert (
                db.execute("SELECT status FROM chat_groups").fetchone()[0] == "active"
            )
        life[2].enter_context(c.business())

        def status():
            with connection(b.database) as db:
                return db.execute("SELECT status FROM chat_groups").fetchone()[0]

        _until(status, lambda result: result == "dissolved")
        _until(media_path.exists, lambda exists: not exists)
        _history(bp, observer, group, status=404)
        with connection(b.database) as db:
            assert not db.execute("SELECT * FROM federation_group_messages").fetchall()
