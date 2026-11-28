"""Real A–B–C recovery through partitionable loopback HTTPS."""

import time
from contextlib import ExitStack, contextmanager

from argon2 import PasswordHasher
from bb_auth_contract.federation_chat import PEER_PREFIX
from test_federation import DOMAINS, Node, ingress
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
        _pair(a, admins[0], b, admins[1], bindings[1])
        _pair(b, admins[1], c, admins[2], bindings[2])
        yield nodes, business, apis, admins, bindings, routes, drops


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
    with recovery_nodes(tmp_path) as (nodes, life, apis, _, bindings, routes, drops):
        a, b, _ = nodes
        ap, bp, _ = apis
        ah, bh, a2 = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(ap, SECOND)
        group = {
            "instance_id": bindings[1]["identity"]["instance_id"],
            "group_id": _group(b, bp, bh, "30000001", "补漏群"),
        }
        _decide(bp, bh, _call(ap, "/groups/apply", {"group": group}, ah))
        _history(ap, ah, group)

        beta = DOMAINS[1]
        original_route = routes.pop(beta)
        dropped = _queue(ap, ah, group, "cancel-before-dispatch")
        kept = _queue(ap, ah, group, "queued-while-offline")
        assert kept["state"] == "pending"
        assert _queue(ap, ah, group, "queued-while-offline") == kept
        assert _call(ap, "/outbox/cancel", {"id": dropped["id"]}, a2, 404)
        assert (
            _call(ap, "/outbox/cancel", {"id": dropped["id"]}, ah)["state"]
            == "cancelled"
        )
        assert not _call(ap, "/outbox/list", {}, a2)["items"]
        sent_in_gap = [
            _send(bp, bh, group, nonce) for nonce in ("gap-first", "gap-next")
        ]
        with connection(a.database) as db:
            events_before = db.execute("SELECT count(*) FROM events").fetchone()[0]

        life[0].close()
        ap = life[0].enter_context(a.business())
        assert _state(ap, ah, kept)["state"] == "pending"
        assert _state(ap, ah, dropped)["state"] == "cancelled"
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
