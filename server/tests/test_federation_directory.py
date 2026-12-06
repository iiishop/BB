"""Real A-B-C discovery and group requests through BB's signed HTTPS routes."""

import sqlite3
from contextlib import ExitStack
from pathlib import Path
from uuid import uuid4

import pytest
from argon2 import PasswordHasher
from bb_auth_contract.federation_directory import (
    CLIENT_PREFIX,
    PEER_PREFIX,
    GroupRequest,
    GroupSearchResult,
    InboxResult,
    LocatedGroup,
    UserSearchResult,
)
from test_federation import DOMAINS, Node, _endpoint, ingress

from bb_server.storage import SCHEMA_VERSION, connection, migrate

ACCOUNT = "10000001"
SECOND = "10000002"
PASSWORD = "SyntheticUser123"
COLLIDING_GROUP = "30000001"
UNIQUE_FROM_A = "30000002"


def _post(api, path, body, auth, status=200):
    response = api.post(path, json=body, headers=auth)
    assert response.status_code == status, response.text
    return response.json()


def _call(api, path, body, auth, status=200):
    return _post(api, CLIENT_PREFIX + path, body, auth, status)


def _login(api, account):
    session = _post(api, "/auth/login", {"account": account, "password": PASSWORD}, {})
    return {"Authorization": "Bearer " + session["token"]}


def _group(node, api, auth, number, name):
    profile = _post(
        api,
        "/chat/groups/create",
        {"name": name, "description": name + "资料", "operation_id": uuid4().hex},
        auth,
    )
    group_id = profile["conversation"]["id"]
    # Provision real legacy rows with forced number collisions in isolated databases.
    with connection(node.database, write=True) as db:
        db.execute(
            "UPDATE chat_groups SET group_number=? WHERE conversation_id=?",
            (number, group_id),
        )
    return group_id


def _pair(node, api, peer, peer_api, binding):
    ticket = node.write(api, "/invitations", _endpoint(binding))
    peer.write(peer_api, "/confirm", {"invitation": ticket})


def _items(result):
    return [entry for page in result["pages"] for entry in page["items"]]


def test_one_hop_directory_and_group_request_ownership(tmp_path):
    with ingress(tmp_path) as (port, ca, routes, drops), ExitStack() as stack:
        nodes = Node.cluster(tmp_path, ("a", "b", "c"), port, ca)
        routes.update({domain: node.port for domain, node in zip(DOMAINS, nodes)})
        businesses = [stack.enter_context(node.business()) for node in nodes]
        admins = [stack.enter_context(node.admin()) for node in nodes]
        digest = PasswordHasher().hash(PASSWORD)
        owner_auth, other_auth, bindings = [], [], []
        for index, (node, api, admin) in enumerate(zip(nodes, businesses, admins)):
            node.login(admin, first=True)
            with connection(node.database, write=True) as db:
                db.executemany(
                    "INSERT INTO users(account,username,password) VALUES (?,?,?)",
                    [
                        (ACCOUNT, "共享昵称" + node.root.name, digest),
                        (SECOND, "共享访客", digest),
                    ],
                )
            owner_auth.append(_login(api, ACCOUNT))
            other_auth.append(_login(api, SECOND))
            bindings.append(node.bind(admin, DOMAINS[index], 0))
        a, b, c = nodes
        aa, ba, ca = admins
        ap, bp, cp = businesses
        ah, bh, ch = owner_auth
        ao, bo, co = other_auth
        aid, bid, cid = [binding["identity"]["instance_id"] for binding in bindings]
        _pair(a, aa, b, ba, bindings[1])
        _pair(b, ba, c, ca, bindings[2])
        assert [peer["identity"]["instance_id"] for peer in a.status(aa)["peers"]] == [
            bid
        ]
        assert {peer["identity"]["instance_id"] for peer in b.status(ba)["peers"]} == {
            aid,
            cid,
        }

        groups = [
            {
                "instance_id": identifier,
                "group_id": _group(node, api, auth, COLLIDING_GROUP, name),
            }
            for node, api, auth, identifier, name in zip(
                nodes, businesses, owner_auth, (aid, bid, cid), ("甲群", "乙群", "丙群")
            )
        ]
        secondary_group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, UNIQUE_FROM_A, "乙第二群"),
        }
        _group(c, cp, ch, UNIQUE_FROM_A, "丙第二群")

        exact_path = "/chat/app/directory/resolve-number"
        for kind, number in (("user", ACCOUNT), ("group", COLLIDING_GROUP)):
            result = _post(ap, exact_path, {"kind": kind, "number": number}, ah)
            assert result["multiple"] and not result["incomplete"]
            assert {hit["ref"]["instance_id"] for hit in result["candidates"]} == {
                aid,
                bid,
            }
        dropped_port = routes.pop(DOMAINS[1])
        try:
            result = _post(ap, exact_path, {"kind": "user", "number": ACCOUNT}, ah)
            assert result["multiple"] and result["incomplete"]
            stale = [hit for hit in result["candidates"] if hit["stale"]]
            assert len(stale) == 1 and stale[0]["ref"]["instance_id"] == bid
            assert stale[0]["conversation"] is None
        finally:
            routes[DOMAINS[1]] = dropped_port

        assert (
            ap.post(
                CLIENT_PREFIX + "/users/search", json={"query": ACCOUNT}
            ).status_code
            == 401
        )
        assert (
            bp.post(
                PEER_PREFIX + "/users", json={"query": ACCOUNT}, headers=bh
            ).status_code
            == 422
        )
        users = _call(ap, "/users/search", {"query": ACCOUNT}, ah)
        UserSearchResult.model_validate(users)
        assert users["local_instance_id"] == aid and not users["unavailable"]
        assert {
            (p["origin"]["instance_id"], p["origin"]["domain"]) for p in users["pages"]
        } == {(aid, DOMAINS[0]), (bid, DOMAINS[1])}
        found = _items(users)
        assert {item["account"] for item in found} == {ACCOUNT}
        assert {item["username"] for item in found} == {"共享昵称a", "共享昵称b"}
        assert len({item["user"]["user_id"] for item in found}) == 2
        a_user = next(
            item["user"] for item in found if item["user"]["instance_id"] == aid
        )
        all_three = _items(_call(bp, "/users/search", {"query": ACCOUNT}, bh))
        assert {item["user"]["instance_id"] for item in all_three} == {aid, bid, cid}
        assert len({item["user"]["user_id"] for item in all_three}) == 3
        page = _call(ap, "/users/search", {"query": "共享", "limit": 1}, ah)
        assert all(page["next_after_account"] == ACCOUNT for page in page["pages"])
        continued = _call(
            ap,
            "/users/search",
            {"query": "共享", "limit": 1, "after_account": ACCOUNT, "instance_id": bid},
            ah,
        )
        assert [item["account"] for item in _items(continued)] == [SECOND]
        _call(ap, "/users/search", {"query": ACCOUNT, "instance_id": cid}, ah, 403)

        _call(ap, "/groups/search", {"name": "乙群"}, ah, 422)
        assert (
            _call(ap, "/groups/search", {"group_number": "30000003"}, ah)["match"]
            == "none"
        )
        multiple = _call(ap, "/groups/search", {"group_number": COLLIDING_GROUP}, ah)
        GroupSearchResult.model_validate(multiple)
        assert multiple["match"] == "multiple" and multiple["profile"] is None
        assert [(hit["group"], hit["name"]) for hit in multiple["matches"]] == [
            (groups[0], "甲群"),
            (groups[1], "乙群"),
        ]
        assert [hit["origin"]["domain"] for hit in multiple["matches"]] == DOMAINS[:2]
        assert all(
            hit["group_number"] == COLLIDING_GROUP and hit["avatar_version"]
            for hit in multiple["matches"]
        )
        unique = _call(ap, "/groups/search", {"group_number": UNIQUE_FROM_A}, ah)
        assert unique["match"] == "unique" and unique["matches"] == []
        assert (
            unique["profile"]["group"] == secondary_group
            and unique["profile"]["description"] == "乙第二群资料"
        )
        selected = _call(ap, "/groups/profile", {"group": groups[1]}, ah)
        LocatedGroup.model_validate(selected)
        assert selected["group"] == groups[1] and selected["description"] == "乙群资料"
        avatar = _call(ap, "/groups/avatar", {"group": groups[1]}, ah)
        assert (
            avatar["mime_type"] == "image/jpeg"
            and avatar["avatar_version"] == selected["avatar_version"]
        )
        assert avatar["base64"].startswith("/9j/")
        _call(ap, "/groups/profile", {"group": groups[2]}, ah, 403)

        # B must invite as a member of B's selected group and target the exact A identity.
        invitation_body = {"group": groups[1], "user": a_user}
        _call(bp, "/groups/invite", invitation_body, bo, 404)
        _call(bp, "/groups/invite", {**invitation_body, "group": groups[0]}, bh, 403)
        _call(
            bp,
            "/groups/invite",
            {**invitation_body, "user": {**a_user, "user_id": "f" * 32}},
            bh,
            404,
        )
        invitation = _call(bp, "/groups/invite", invitation_body, bh)
        GroupRequest.model_validate(invitation)
        assert invitation["group"] == groups[1] and invitation["user"] == a_user
        assert (
            invitation["actor"]["instance_id"] == bid
            and invitation["kind"] == "invitation"
        )
        assert _call(bp, "/groups/invite", invitation_body, bh) == invitation
        inbox = _call(ap, "/groups/inbox", {}, ah)
        InboxResult.model_validate(inbox)
        assert _items(inbox) == [invitation]
        assert _items(_call(ap, "/groups/inbox", {}, ao)) == []
        assert _items(_call(cp, "/groups/inbox", {}, ch)) == []

        # The application carries the authenticated A identity and commits at B.
        _call(ap, "/groups/apply", {"group": groups[1], "user": a_user}, ao, 422)
        _call(ap, "/groups/apply", {"group": groups[2]}, ah, 403)
        _call(
            ap, "/groups/apply", {"group": {**groups[0], "instance_id": bid}}, ah, 404
        )
        drops.add((DOMAINS[1], PEER_PREFIX + "/apply"))
        _call(ap, "/groups/apply", {"group": selected["group"]}, ah, 502)
        (application,) = _items(_call(bp, "/groups/inbox", {}, bh))
        drops.clear()
        assert application["group"] == groups[1] and application["user"] == a_user
        assert application["actor"] == a_user and application["kind"] == "application"
        assert (
            _call(ap, "/groups/apply", {"group": selected["group"]}, ah) == application
        )
        assert _items(_call(bp, "/groups/inbox", {}, bh)) == [application]
        assert _items(_call(bp, "/groups/inbox", {}, bo)) == []
        assert _items(_call(cp, "/groups/inbox", {}, co)) == []

        for node, expected in ((a, 0), (b, 2), (c, 0)):
            with connection(node.database) as db:
                assert (
                    db.execute(
                        "SELECT count(*) FROM federation_group_requests"
                    ).fetchone()[0]
                    == expected
                )
                assert db.execute("SELECT count(*) FROM users").fetchone()[0] == 2
                assert (
                    db.execute(
                        "SELECT count(*) FROM chat_group_join_requests"
                    ).fetchone()[0]
                    == 0
                )

        # A missing direct origin makes group cardinality incomplete. C is never queried from A.
        del routes[DOMAINS[1]]
        incomplete = _call(ap, "/groups/search", {"group_number": COLLIDING_GROUP}, ah)
        assert incomplete["match"] == "incomplete"
        assert (
            incomplete["profile"] is None
            and incomplete["matches"][0]["group"] == groups[0]
        )
        assert [origin["instance_id"] for origin in incomplete["unavailable"]] == [bid]

        # Single-server endpoints continue to use their existing local accounts and groups.
        old = _post(ap, "/chat/groups/find", {"group_number": COLLIDING_GROUP}, ah)
        assert old["conversation"]["id"] == groups[0]["group_id"]
        assert _post(
            ap, "/chat/groups/apply", {"conversation": old["conversation"]}, ao
        )["request_ids"]


def test_federation_user_ids_backfill_and_cannot_follow_reused_bb_numbers(tmp_path):
    path = tmp_path / "legacy.db"
    initial = Path(__file__).parents[1] / "src/bb_server/migrations/001_auth.sql"
    with sqlite3.connect(path) as db:
        db.executescript(initial.read_text(encoding="utf-8"))
        db.execute("PRAGMA user_version=1")
        db.execute(
            "INSERT INTO users VALUES (?,?,?)", (ACCOUNT, "旧账号", "$argon2id$fixture")
        )
    migrate(path)
    with connection(path, write=True) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        old = db.execute(
            "SELECT federation_id FROM users WHERE account=?", (ACCOUNT,)
        ).fetchone()[0]
        assert len(old) == 32
        db.execute("UPDATE users SET username='新昵称' WHERE account=?", (ACCOUNT,))
        assert (
            db.execute(
                "SELECT federation_id FROM users WHERE account=?", (ACCOUNT,)
            ).fetchone()[0]
            == old
        )
        with pytest.raises(sqlite3.IntegrityError, match="immutable"):
            db.execute(
                "UPDATE users SET federation_id=NULL WHERE account=?", (ACCOUNT,)
            )
        db.execute("DELETE FROM users WHERE account=?", (ACCOUNT,))
        db.execute(
            "INSERT INTO users(account,username,password) VALUES (?,?,?)",
            (ACCOUNT, "新账号", "$argon2id$fixture"),
        )
        new = db.execute(
            "SELECT federation_id FROM users WHERE account=?", (ACCOUNT,)
        ).fetchone()[0]
        assert len(new) == 32 and new != old
    migrate(path)
    with connection(path) as db:
        assert (
            db.execute(
                "SELECT federation_id FROM users WHERE account=?", (ACCOUNT,)
            ).fetchone()[0]
            == new
        )
