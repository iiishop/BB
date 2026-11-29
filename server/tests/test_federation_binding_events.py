"""Pairing word vectors and durable local binding facts through real BB listeners."""

import hashlib
import json
import time
from contextlib import ExitStack
from pathlib import Path

from bb_auth_contract.federation import ADMIN_PREFIX, FederationBindingEvents
from test_federation import DOMAINS, Node, _endpoint, ingress
from test_federation_directory import _pair

from bb_server.federation_store import FederationStore
from bb_server.storage import connection

EVENTS = ADMIN_PREFIX + "/events"


def test_pairing_word_vectors_are_equal_from_both_invitation_roles():
    path = Path(__file__).parents[1] / "contract/federation-pairing-words-v1.json"
    contract = json.loads(path.read_text(encoding="utf-8"))
    assert contract["word_list_version"] == "bb-zh-cn-64-v1"
    assert len(contract["words"]) == len(set(contract["words"])) == 64

    def derive(issuer, recipient, signed_domain):
        material = "\n".join(
            (
                contract["hash_prefix"],
                *(
                    value.strip().lower()
                    for value in (issuer, recipient, signed_domain)
                ),
            )
        )
        digest = hashlib.sha256(material.encode("ascii")).digest()
        pool = contract["words"].copy()
        return [pool.pop(value % len(pool)) for value in digest[:4]]

    for vector in contract["vectors"]:
        outgoing = derive(
            vector["issuer_id"], vector["recipient_id"], vector["issuer_domain"]
        )
        received = {
            "payload": {
                "issuer": {
                    "identity": {"instance_id": vector["issuer_id"]},
                    "domain": vector["issuer_domain"],
                },
                "recipient_id": vector["recipient_id"],
            },
            "issuer_domain": vector["https_override"],
        }
        invitation = received["payload"]
        incoming = derive(
            invitation["issuer"]["identity"]["instance_id"],
            invitation["recipient_id"],
            invitation["issuer"]["domain"],
        )
        assert outgoing == incoming == vector["words"]
        if received["issuer_domain"]:
            assert (
                derive(
                    vector["issuer_id"],
                    vector["recipient_id"],
                    received["issuer_domain"],
                )
                != incoming
            )


def test_version_one_binding_state_keeps_key_when_upgraded(tmp_path):
    store = FederationStore(tmp_path / "business.db")
    store.initialize()
    original = store.status()
    with connection(store.path, write=True) as db:
        db.execute("DROP TABLE binding_event")
        db.execute("DROP TABLE revoked_pair")
        db.execute("ALTER TABLE peer DROP COLUMN active")
        db.execute("ALTER TABLE peer DROP COLUMN generation")
        db.execute("ALTER TABLE invitation DROP COLUMN retired")
        db.execute("PRAGMA user_version=1")
    store.initialize()
    assert store.status() == original
    assert store.binding_events(0, 50).items == []
    with connection(store.path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 3


def _events(api, **query):
    response = api.get(EVENTS, params=query)
    assert response.status_code == 200, response.text
    return FederationBindingEvents.model_validate(response.json())


def test_binding_events_cover_closed_management_and_restart(tmp_path):
    alpha, beta, _, moved = DOMAINS
    with ingress(tmp_path) as (port, ca, routes, _), ExitStack() as stack:
        a, b, c = [Node(tmp_path, label, port, ca) for label in ("a", "b", "c")]
        routes.update({alpha: a.port, beta: b.port, moved: a.port})
        stack.enter_context(a.business())
        stack.enter_context(c.business())
        aa = stack.enter_context(a.admin())
        ca = stack.enter_context(c.admin())
        b_business = stack.enter_context(ExitStack())
        b_admin = stack.enter_context(ExitStack())
        bp = b_business.enter_context(b.business())
        ba = b_admin.enter_context(b.admin())
        for node, admin in ((a, aa), (b, ba), (c, ca)):
            node.login(admin, first=True)
        a1, b1 = a.bind(aa, alpha, 0), b.bind(ba, beta, 0)
        _pair(a, aa, b, ba, b1)
        assert _events(ba).items == []
        assert bp.get(EVENTS).status_code == 404

        b_admin.close()
        a2 = a.bind(aa, moved, 1)
        state = FederationStore(b.database)
        deadline = time.monotonic() + 38
        while not state.binding_events(0, 50).items:
            assert time.monotonic() < deadline
            time.sleep(0.05)
        ba = b_admin.enter_context(b.admin())
        assert ba.get(EVENTS).status_code == 401
        b.login(ba)
        (migration,) = _events(ba).items
        assert migration.kind == "peer_rebound"
        assert migration.previous.model_dump() == a1
        assert migration.observed.model_dump() == a2
        assert _events(ba, after_sequence=migration.sequence).items == []

        routes[alpha] = c.port
        c1 = c.bind(ca, alpha, 0)
        target = {**_endpoint(a2), "domain": alpha}
        for _ in range(2):
            failure = b.write(ba, "/peers/refresh", target, expected=409)
            assert failure["error"]["code"] == "instance_identity_mismatch"
        assert b.status(ba)["peers"] == [a2]
        page = _events(ba, limit=1)
        assert page.items == [migration] and page.has_more
        (collision,) = _events(ba, after_sequence=page.next_after_sequence).items
        assert collision.kind == "peer_identity_conflict"
        assert collision.previous.model_dump() == a2
        assert collision.observed.model_dump() == c1
        assert collision.previous.identity != collision.observed.identity

        b_admin.close()
        b_business.close()
        b_business.enter_context(b.business())
        ba = b_admin.enter_context(b.admin())
        b.login(ba)
        assert _events(ba).items == [migration, collision]
        assert b.status(ba)["peers"] == [a2]
