"""Isolated A-B-C group authority and bilateral direct-message persistence."""

from contextlib import ExitStack

import pytest
from argon2 import PasswordHasher
from bb_auth_contract import ContractError
from bb_auth_contract.federation_chat import (
    PEER_PREFIX,
    FederatedGroupMessage,
    GroupGrant,
)
from bb_auth_contract.federation_directory import GroupRef, UserRef
from test_federation import DOMAINS, Node, ingress
from test_federation_directory import (
    ACCOUNT,
    PASSWORD,
    SECOND,
    _call,
    _group,
    _items,
    _login,
    _pair,
    _post,
)

from bb_server.federation_group_chat import GroupChat
from bb_server.storage import connection


def _decide(api, auth, request, *, accept=True, status=200):
    return _call(
        api,
        "/groups/decide",
        {
            "group": request["group"],
            "request_id": request["request_id"],
            "accept": accept,
        },
        auth,
        status,
    )


def _history(api, auth, group, *, status=200, **bounds):
    return _call(api, "/groups/history", {"group": group, **bounds}, auth, status)


def _send(api, auth, group, nonce, *, status=200, **fields):
    return _call(
        api,
        "/groups/send",
        {"group": group, "client_nonce": nonce, "text": nonce, **fields},
        auth,
        status,
    )


def test_group_home_and_bilateral_direct_chat(tmp_path):
    with ingress(tmp_path) as (port, ca, routes, drops), ExitStack() as stack:
        nodes = [Node(tmp_path, label, port, ca) for label in ("a", "b", "c")]
        routes.update({domain: node.port for domain, node in zip(DOMAINS, nodes)})
        ap, bp, cp = [stack.enter_context(node.business()) for node in nodes]
        aa, ba, ca = [stack.enter_context(node.admin()) for node in nodes]
        password_hash = PasswordHasher().hash(PASSWORD)
        bindings = []
        for node, admin, domain in zip(nodes, (aa, ba, ca), DOMAINS):
            node.login(admin, first=True)
            with connection(node.database, write=True) as db:
                db.executemany(
                    "INSERT INTO users(account,username,password) VALUES (?,?,?)",
                    [
                        (ACCOUNT, "重号用户" + node.root.name, password_hash),
                        (SECOND, "第二用户" + node.root.name, password_hash),
                    ],
                )
            bindings.append(node.bind(admin, domain, 0))
        a, b, c = nodes
        _pair(a, aa, b, ba, bindings[1])
        _pair(b, ba, c, ca, bindings[2])
        aid, bid, cid = [binding["identity"]["instance_id"] for binding in bindings]
        ah, bh, ch = [_login(api, ACCOUNT) for api in (ap, bp, cp)]
        a2, b2, c2 = [_login(api, SECOND) for api in (ap, bp, cp)]
        refs = {
            item["user"]["instance_id"]: item["user"]
            for item in _items(_call(bp, "/users/search", {"query": ACCOUNT}, bh))
        }
        second = next(
            item["user"]
            for item in _items(
                _call(ap, "/users/search", {"query": SECOND, "instance_id": aid}, a2)
            )
            if item["account"] == SECOND
        )
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000001", "主服群"),
        }
        different = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000002", "另一群"),
        }
        old = _post(
            bp,
            "/messages",
            {
                "conversation": {"type": "group", "id": group["group_id"]},
                "client_nonce": "before-join",
                "content": [{"type": "text", "text": "旧历史"}],
            },
            bh,
        )
        outside = _send(bp, bh, different, "other-group")

        request = _call(ap, "/groups/apply", {"group": group}, ah)
        _history(ap, ah, group, status=404)
        _decide(bp, b2, request, status=403)
        _decide(ap, ah, request, status=403)
        rejected = _decide(bp, bh, request, accept=False)
        assert rejected["state"] == "rejected"
        assert _decide(bp, bh, request, accept=False) == rejected
        _decide(bp, bh, request, status=409)
        request = _call(ap, "/groups/apply", {"group": group}, ah)
        assert request["request_id"] != rejected["request"]["request_id"]
        accepted = _decide(bp, bh, request)
        assert (
            accepted["state"] == "accepted" and accepted["request"]["user"] == refs[aid]
        )
        assert _decide(bp, bh, request) == accepted

        invitation = _call(
            bp, "/groups/invite", {"group": group, "user": refs[cid]}, bh
        )
        _decide(cp, c2, invitation, status=403)
        assert _decide(cp, ch, invitation)["state"] == "accepted"
        assert not _items(_call(cp, "/groups/inbox", {}, ch))
        assert not _items(_call(bp, "/groups/inbox", {}, bh))
        assert _history(ap, ah, group)["grant"]["visible_after"] == old["position"]
        _send(ap, ah, group, "cannot-quote-old", reply_to=old["id"], status=404)
        _send(
            ap,
            ah,
            group,
            "cannot-quote-other-group",
            reply_to=outside["id"],
            status=404,
        )
        _send(ap, ah, group, "cannot-mention-unjoined", mentions=[second], status=404)

        first = _send(
            ap, ah, group, "甲发言", mentions=[refs[cid]], client_nonce="a-send"
        )
        second_message = _send(
            cp,
            ch,
            group,
            "丙回复",
            reply_to=first["id"],
            mentions=[refs[aid]],
            client_nonce="c-send",
        )
        assert first["author"] == refs[aid] and first["mentions"] == [refs[cid]]
        assert (
            second_message["author"] == refs[cid]
            and second_message["reply_to"] == first["id"]
        )
        assert second_message["position"] == first["position"] + 1
        assert [m["id"] for m in _history(cp, ch, group)["items"]] == [
            first["id"],
            second_message["id"],
        ]
        assert (
            _send(
                ap,
                ah,
                group,
                "甲发言",
                mentions=[refs[cid]],
                client_nonce="a-send",
            )
            == first
        )
        _send(ap, ah, group, "different payload", client_nonce="a-send", status=409)

        _history(ap, a2, group, status=404)
        _call(ap, "/groups/members", {"group": group}, a2, 404)
        request_second = _call(ap, "/groups/apply", {"group": group}, a2)
        assert request_second["user"] == second
        _decide(bp, bh, request_second)
        _send(
            ap,
            a2,
            group,
            "late member cannot reply",
            client_nonce="a2-before",
            reply_to=first["id"],
            status=404,
        )
        third = _send(
            ap,
            ah,
            group,
            "after-join",
            reply_to=second_message["id"],
            mentions=[second],
        )
        a1_history, a2_history = _history(ap, ah, group), _history(ap, a2, group)
        assert a1_history["items"] == [first, second_message, third]
        assert a2_history["grant"]["visible_after"] == second_message["position"]
        assert a2_history["items"] == [{**third, "reply_to": None}]
        assert [m["id"] for m in _history(bp, bh, group)["items"]] == [
            old["id"],
            first["id"],
            second_message["id"],
            third["id"],
        ]
        assert _history(ap, ah, group, before_position=third["position"], limit=1)[
            "items"
        ] == [second_message]
        roster = _call(cp, "/groups/members", {"group": group}, ch)
        assert {m["user"]["user_id"] for m in roster["items"]} == {
            user["user_id"] for user in (*refs.values(), second)
        }
        assert len([m for m in roster["items"] if m["account"] == ACCOUNT]) == 3

        with connection(a.database) as db:
            rows = db.execute(
                "SELECT viewer_id,position FROM federation_group_cache ORDER BY viewer_id,position"
            ).fetchall()
            assert {(row["viewer_id"], row["position"]) for row in rows} == {
                (refs[aid]["user_id"], first["position"]),
                (refs[aid]["user_id"], second_message["position"]),
                (refs[aid]["user_id"], third["position"]),
                (second["user_id"], third["position"]),
            }
            assert (
                db.execute("SELECT count(*) FROM federation_group_messages").fetchone()[
                    0
                ]
                == 0
            )
        _call(bp, "/groups/remove", {"group": group, "user": refs[aid]}, b2, 403)
        assert not _call(bp, "/groups/remove", {"group": group, "user": refs[aid]}, bh)[
            "active"
        ]
        assert _decide(bp, bh, request) == accepted
        _history(ap, ah, group, status=404)
        _send(ap, ah, group, "after-remove", status=404)
        with pytest.raises(ContractError, match="stale_group_grant"):
            GroupChat(a.database, None).cache(
                UserRef.model_validate(refs[aid]),
                GroupRef.model_validate(group),
                GroupGrant.model_validate(a1_history["grant"]),
                [
                    FederatedGroupMessage.model_validate(item)
                    for item in a1_history["items"]
                ],
            )
        assert _history(ap, a2, group)["items"] == [{**third, "reply_to": None}]
        with connection(a.database) as db:
            assert [
                row[0]
                for row in db.execute("SELECT viewer_id FROM federation_group_cache")
            ] == [second["user_id"]]

        _call(ap, "/users/search", {"query": ACCOUNT, "instance_id": cid}, a2, 403)
        _call(
            ap,
            "/direct/send",
            {"peer": refs[cid], "text": "no relay", "client_nonce": "no-relay"},
            a2,
            403,
        )
        during_absence = _send(ap, a2, group, "during-absence")
        new_invitation = _call(
            bp, "/groups/invite", {"group": group, "user": refs[aid]}, bh
        )
        assert _decide(ap, ah, new_invitation)["state"] == "accepted"
        assert _history(ap, ah, group)["grant"] == {
            "active": True,
            "revision": 3,
            "visible_after": during_absence["position"],
        }
        assert _history(ap, ah, group)["items"] == []
        _send(
            ap,
            ah,
            group,
            "cannot-quote-absence",
            reply_to=during_absence["id"],
            status=404,
        )
        assert not _call(cp, "/groups/leave", {"group": group}, ch)["active"]
        _call(cp, "/groups/members", {"group": group}, ch, 404)
        _history(cp, ch, group, status=404)

        lo, hi = sorted(((aid, ap, ah, DOMAINS[0]), (bid, bp, bh, DOMAINS[1])))
        low_id, low_api, low_auth, low_domain = lo
        high_id, high_api, high_auth, high_domain = hi
        outbound = {
            "peer": refs[high_id],
            "text": "私聊一",
            "client_nonce": "authority-send",
        }
        drops.add((high_domain, PEER_PREFIX + "/direct-replica"))
        _call(low_api, "/direct/send", outbound, low_auth, 502)
        assert (
            _call(low_api, "/direct/history", {"peer": refs[high_id]}, low_auth)[
                "items"
            ]
            == []
        )
        remote_copy = _call(
            high_api, "/direct/history", {"peer": refs[low_id]}, high_auth
        )["items"][0]
        drops.clear()
        dm1 = _call(low_api, "/direct/send", outbound, low_auth)["message"]
        assert dm1 == remote_copy
        _call(low_api, "/direct/send", {**outbound, "text": "冲突"}, low_auth, 409)
        inbound = {
            "peer": refs[low_id],
            "text": "私聊二",
            "client_nonce": "non-authority-send",
        }
        drops.add((low_domain, PEER_PREFIX + "/direct-send"))
        _call(high_api, "/direct/send", inbound, high_auth, 502)
        ordered_copy = _call(
            low_api, "/direct/history", {"peer": refs[high_id]}, low_auth
        )["items"][1]
        assert _call(high_api, "/direct/history", {"peer": refs[low_id]}, high_auth)[
            "items"
        ] == [dm1]
        drops.clear()
        dm2 = _call(high_api, "/direct/send", inbound, high_auth)["message"]
        assert dm2 == ordered_copy
        assert dm2["conversation_id"] == dm1["conversation_id"]
        assert [dm1["position"], dm2["position"]] == [1, 2]
        for api, auth, peer in ((ap, ah, refs[bid]), (bp, bh, refs[aid])):
            assert _call(api, "/direct/history", {"peer": peer}, auth)["items"] == [
                dm1,
                dm2,
            ]
            assert (
                _call(api, "/direct/sessions", {}, auth)["items"][0]["conversation_id"]
                == dm1["conversation_id"]
            )
        assert _call(ap, "/direct/sessions", {}, a2)["items"] == []
        _call(ap, "/direct/history", {"peer": refs[bid]}, a2, 404)
        for node, expected in ((a, 2), (b, 2), (c, 0)):
            with connection(node.database) as db:
                assert db.execute("SELECT count(*) FROM users").fetchone()[0] == 2
                assert (
                    db.execute(
                        "SELECT count(*) FROM federation_direct_messages WHERE confirmed=1"
                    ).fetchone()[0]
                    == expected
                )
                assert db.execute(
                    "SELECT count(*) FROM federation_direct_sessions"
                ).fetchone()[0] == (1 if expected else 0)
