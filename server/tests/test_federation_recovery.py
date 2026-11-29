"""Real A–B–C recovery through partitionable loopback HTTPS."""

import time
from contextlib import ExitStack, contextmanager

from argon2 import PasswordHasher
from bb_auth_contract.federation_chat import PEER_PREFIX
from test_federation import DOMAINS, Node, _endpoint, ingress
from test_federation_chat import _decide, _history, _send
from test_federation_directory import (
    ACCOUNT,
    PASSWORD,
    SECOND,
    _call,
    _group,
    _login,
    _pair,
)

from bb_server.storage import connection


def _until(read, condition, seconds=16):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        result = read()
        if condition(result):
            return result
        time.sleep(0.08)
    raise AssertionError("federation recovery did not converge")


@contextmanager
def recovery_nodes(tmp_path):
    with ingress(tmp_path) as (port, ca, routes, drops), ExitStack() as stack:
        nodes = [Node(tmp_path, label, port, ca) for label in ("a", "b", "c")]
        routes.update({domain: node.port for domain, node in zip(DOMAINS, nodes)})
        business = [stack.enter_context(ExitStack()) for _ in nodes]
        apis = [
            life.enter_context(node.business()) for life, node in zip(business, nodes)
        ]
        admins = [stack.enter_context(node.admin()) for node in nodes]
        digest = PasswordHasher().hash(PASSWORD)
        bindings = []
        for node, admin, domain in zip(nodes, admins, DOMAINS):
            node.login(admin, first=True)
            with connection(node.database, write=True) as db:
                db.executemany(
                    "INSERT INTO users(account,username,password) VALUES (?,?,?)",
                    [
                        (ACCOUNT, "共有用户" + node.root.name, digest),
                        (SECOND, "另一账号", digest),
                    ],
                )
            bindings.append(node.bind(admin, domain, 0))
        a, b, c = nodes
        ticket = a.write(admins[0], "/invitations", _endpoint(bindings[1]))
        b.write(admins[1], "/confirm", {"invitation": ticket})
        _pair(b, admins[1], c, admins[2], bindings[2])
        yield nodes, business, apis, admins, bindings, routes, drops, ticket


def _queue(api, auth, group, nonce):
    return _call(
        api,
        "/outbox/enqueue",
        {
            "kind": "group",
            "message": {"group": group, "client_nonce": nonce, "text": nonce},
        },
        auth,
        202,
    )


def _state(api, auth, job):
    return next(
        row
        for row in _call(api, "/outbox/list", {}, auth)["items"]
        if row["id"] == job["id"]
    )


def test_group_offline_queue_and_cold_start_catch_up(tmp_path):
    with recovery_nodes(tmp_path) as (nodes, life, apis, _, bindings, routes, drops, _):
        a, b, _ = nodes
        ap, bp, _ = apis
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        group = {
            "instance_id": bindings[1]["identity"]["instance_id"],
            "group_id": _group(b, bp, bh, "30000001", "补漏群"),
        }
        _decide(bp, bh, _call(ap, "/groups/apply", {"group": group}, ah))
        _history(ap, ah, group)
        b_ref = _call(
            ap,
            "/users/search",
            {"query": ACCOUNT, "instance_id": group["instance_id"]},
            ah,
        )["pages"][0]["items"][0]["user"]
        aid = bindings[0]["identity"]["instance_id"]
        a_ref = _call(
            bp,
            "/users/search",
            {"query": ACCOUNT, "instance_id": aid},
            bh,
        )["pages"][0]["items"][0]["user"]

        beta = DOMAINS[1]
        original_route = routes.pop(beta)
        dropped = _queue(ap, ah, group, "cancel-before-dispatch")
        kept = _queue(ap, ah, group, "queued-while-offline")
        direct = _call(
            ap,
            "/outbox/enqueue",
            {
                "kind": "direct",
                "message": {
                    "peer": b_ref,
                    "client_nonce": "direct-offline",
                    "text": "下线私聊",
                },
            },
            ah,
            202,
        )
        dropped_direct_body = {
            "kind": "direct",
            "message": {
                "peer": b_ref,
                "client_nonce": dropped["client_nonce"],
                "text": "取消的离线私聊",
            },
        }
        dropped_direct = _call(ap, "/outbox/enqueue", dropped_direct_body, ah, 202)
        assert dropped_direct["id"] != dropped["id"]
        assert kept["state"] == "pending"
        assert _queue(ap, ah, group, "queued-while-offline") == kept
        sent_in_gap = [
            _send(bp, bh, group, nonce) for nonce in ("gap-first", "gap-next")
        ]
        with connection(a.database) as db:
            events_before = db.execute("SELECT count(*) FROM events").fetchone()[0]

        life[0].close()
        ap = life[0].enter_context(a.business())
        assert _state(ap, ah, kept)["state"] == "pending"
        assert _state(ap, ah, direct)["state"] == "pending"
        group_pending = _state(ap, ah, dropped)
        direct_pending = _state(ap, ah, dropped_direct)
        assert group_pending["state"] == direct_pending["state"] == "pending"
        assert group_pending["target"] == group
        assert group_pending["draft"] == {
            "group": group,
            "client_nonce": "cancel-before-dispatch",
            "text": "cancel-before-dispatch",
            "reply_to": None,
            "mentions": [],
        }
        assert direct_pending["target"] == b_ref
        assert direct_pending["draft"] == dropped_direct_body["message"]
        assert not _call(ap, "/outbox/list", {}, a2)["items"]
        for pending in (group_pending, direct_pending):
            key = {"id": pending["id"]}
            _call(ap, "/outbox/cancel", key, a2, 404)
            cancelled = _call(ap, "/outbox/cancel", key, ah)
            assert cancelled["state"] == "cancelled"
            assert cancelled["draft"] is None
            assert _call(ap, "/outbox/cancel", key, ah) == cancelled
        (listed,) = _call(ap, "/groups/sessions", {}, ah)["items"]
        assert listed["group"] == group
        assert not _call(ap, "/groups/sessions", {}, a2)["items"]

        drops.add((beta, PEER_PREFIX + "/group-queued-send"))
        routes[beta] = original_route
        _until(
            lambda: _state(ap, ah, kept), lambda result: result["state"] == "uncertain"
        )
        assert _call(ap, "/outbox/cancel", {"id": kept["id"]}, ah, 409)
        accepted = _history(bp, bh, group)["items"]
        assert [item["text"] for item in accepted] == [
            "gap-first",
            "gap-next",
            "queued-while-offline",
        ]
        drops.clear()
        done = _until(
            lambda: _state(ap, ah, kept), lambda result: result["state"] == "confirmed"
        )
        assert done["result"] == accepted[-1]
        direct_done = _until(
            lambda: _state(ap, ah, direct),
            lambda result: result["state"] == "confirmed",
        )["result"]["message"]
        assert _call(ap, "/direct/history", {"peer": b_ref}, ah)["items"] == [
            direct_done
        ]
        assert _call(bp, "/direct/history", {"peer": a_ref}, bh)["items"] == [
            direct_done
        ]
        cached = _until(
            lambda: _call(ap, "/groups/cached-history", {"group": group}, ah),
            lambda result: len(result["items"]) == 3,
        )
        assert cached["items"] == [*sent_in_gap, done["result"]]
        assert _history(bp, bh, group)["items"] == accepted
        _call(ap, "/groups/cached-history", {"group": group}, a2, 404)
        with connection(a.database) as db:
            assert (
                db.execute("SELECT count(*) FROM events").fetchone()[0] == events_before
            )
            assert (
                db.execute(
                    "SELECT count(*) FROM federation_outbox WHERE draft IS NOT NULL"
                ).fetchone()[0]
                == 0
            )


def test_unpair_retires_queues_and_repair_rechecks_each_membership(tmp_path):
    with recovery_nodes(tmp_path) as (
        nodes,
        _,
        apis,
        admins,
        bindings,
        routes,
        _,
        old_ticket,
    ):
        a, b, c = nodes
        ap, bp, cp = apis
        aa, ba, ca = admins
        aid, bid, cid = [binding["identity"]["instance_id"] for binding in bindings]
        ah, a2, bh, ch = (
            _login(ap, ACCOUNT),
            _login(ap, SECOND),
            _login(bp, ACCOUNT),
            _login(cp, ACCOUNT),
        )
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000010", "重配群"),
        }
        enrolled = []
        for auth in (ah, a2):
            request = _call(ap, "/groups/apply", {"group": group}, auth)
            enrolled.append(request["user"])
            _decide(bp, bh, request)
        before = _send(bp, bh, group, "before-cut")
        for auth in (ah, a2):
            assert _history(ap, auth, group)["items"] == [before]
        b_ref = _call(ap, "/users/search", {"query": ACCOUNT, "instance_id": bid}, ah)[
            "pages"
        ][0]["items"][0]["user"]
        confirmed = _call(
            ap,
            "/direct/send",
            {"peer": b_ref, "client_nonce": "first", "text": "已有私聊"},
            ah,
        )
        beta = DOMAINS[1]
        routes.pop(beta)
        pending = _queue(ap, ah, group, "retire-this-draft")
        counts = aa.get("/admin/api/federation/queue-counts")
        assert counts.status_code == 200
        assert counts.json()["peers"] == [{"instance_id": bid, "queued_count": 1}]
        a.write(aa, "/peers/unpair", {"instance_id": bid})
        assert not _call(ap, "/peers/access", {"instance_id": bid}, ah)["paired"]
        assert _state(ap, ah, pending)["state"] == "cancelled"
        assert (
            _call(ap, "/groups/sessions", {}, ah)["items"][0]["send_access"]
            == "unpaired"
        )
        assert _call(ap, "/groups/cached-history", {"group": group}, ah)["items"] == [
            before
        ]
        assert _call(ap, "/direct/history", {"peer": b_ref}, ah)["items"] == [
            confirmed["message"]
        ]
        _call(
            ap,
            "/outbox/enqueue",
            {
                "kind": "group",
                "message": {
                    "group": group,
                    "client_nonce": "no-new-draft",
                    "text": "deny",
                },
            },
            ah,
            403,
        )

        routes[beta] = b.port
        _until(
            lambda: _call(bp, "/peers/access", {"instance_id": aid}, bh),
            lambda result: not result["paired"],
        )
        _call(bp, "/groups/remove", {"group": group, "user": enrolled[1]}, bh)
        during = _send(bp, bh, group, "during-cut")
        b.write(ba, "/confirm", {"invitation": old_ticket}, expected=409)

        alpha = DOMAINS[0]
        routes[alpha] = c.port
        replacement = c.bind(ca, alpha, 1)
        assert replacement["identity"]["instance_id"] == cid
        b.write(ba, "/invitations", {"domain": alpha, "instance_id": aid}, expected=409)
        _history(cp, ch, group, status=404)
        assert _call(cp, "/outbox/list", {}, ch)["items"] == []
        routes[alpha] = a.port

        fresh = a.write(aa, "/invitations", _endpoint(bindings[1]))
        b.write(ba, "/confirm", {"invitation": fresh})
        _until(
            lambda: _call(ap, "/groups/sessions", {}, a2)["items"][0],
            lambda item: item["send_access"] == "not_member",
        )
        _call(ap, "/groups/cached-history", {"group": group}, a2, 404)
        _send(ap, a2, group, "old-member-cannot-send", status=404)
        _until(
            lambda: _call(ap, "/groups/sessions", {}, ah)["items"][0],
            lambda item: item["send_access"] == "available",
        )
        assert _call(ap, "/groups/cached-history", {"group": group}, ah)["items"] == [
            before,
            during,
        ]
        assert _state(ap, ah, pending)["state"] == "cancelled"
        assert _history(bp, bh, group)["items"] == [before, during]
        assert _send(ap, ah, group, "new-generation")["position"] > during["position"]
        with connection(a.database) as db:
            assert (
                db.execute(
                    "SELECT count(*) FROM federation_outbox WHERE draft IS NOT NULL"
                ).fetchone()[0]
                == 0
            )
