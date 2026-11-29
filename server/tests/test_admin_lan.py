"""LAN exposure of the management surface: who is allowed in, who is not.

The boundary is exercised as plain ASGI so the peer address can be a LAN
client; a loopback-only test client could never prove the change.
"""

import asyncio
import json

import pytest
from bb_auth_contract import ContractError
from bb_auth_contract.admin import PREFIX

from bb_server.admin import LocalManagementBoundary, is_lan_address, parse_lan_hosts

WAN_PEER = ("198.51.100.7", 41000)
LAN_PEER = ("192.168.0.31", 41000)
LAN_HOST = "192.168.0.104:9001"


class UnusedStore:
    def session(self, token):  # pragma: no cover - only API paths reach this
        raise AssertionError("store must not be touched by boundary checks")


async def _call(
    *, host, peer, lan_hosts=(), origin=None, method="GET", path="/admin/", extra=()
):
    async def app(scope, receive, send):
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"ok"})

    headers = [(b"host", host.encode()), *[(k.encode(), v.encode()) for k, v in extra]]
    if origin is not None:
        headers.append((b"origin", origin.encode()))
    scope = {
        "type": "http",
        "method": method,
        "path": path,
        "headers": headers,
        "client": peer,
    }
    sent = []

    async def receive():
        return {"type": "http.request", "body": b"", "more_body": False}

    async def send(message):
        sent.append(message)

    boundary = LocalManagementBoundary(app, UnusedStore(), 9001, lan_hosts)
    try:
        await boundary(scope, receive, send)
    except ContractError as error:  # pragma: no cover - the boundary answers itself
        return error.status, error.body["error"]["code"]
    status = sent[0]["status"]
    body = b"".join(
        m.get("body", b"") for m in sent if m["type"] == "http.response.body"
    )
    code = None
    if body:
        try:
            code = json.loads(body)["error"]["code"]
        except (ValueError, KeyError, TypeError):
            code = None
    return status, code


def call(**kwargs):
    return asyncio.run(_call(**kwargs))


def test_default_boundary_stays_loopback_only():
    assert call(host="127.0.0.1:9001", peer=("127.0.0.1", 5000)) == (200, None)
    assert call(host="127.0.0.1:9001", peer=LAN_PEER) == (
        403,
        "local_management_only",
    )


def test_lan_host_accepts_lan_client_but_not_the_internet():
    assert call(host=LAN_HOST, peer=LAN_PEER, lan_hosts=(LAN_HOST,)) == (200, None)
    assert call(host=LAN_HOST, peer=WAN_PEER, lan_hosts=(LAN_HOST,)) == (
        403,
        "local_management_only",
    )
    assert call(
        host="127.0.0.1:9001", peer=("127.0.0.1", 5000), lan_hosts=(LAN_HOST,)
    ) == (200, None)


def test_lan_mode_rejects_unlisted_host_and_forwarded_requests():
    assert call(host="10.0.0.9:9001", peer=LAN_PEER, lan_hosts=(LAN_HOST,)) == (
        403,
        "local_management_only",
    )
    assert call(host="example.test", peer=LAN_PEER, lan_hosts=(LAN_HOST,)) == (
        403,
        "local_management_only",
    )


def test_origin_must_match_the_host_that_served_the_page():
    assert call(
        host=LAN_HOST, peer=LAN_PEER, lan_hosts=(LAN_HOST,), origin=f"http://{LAN_HOST}"
    ) == (200, None)
    assert call(
        host=LAN_HOST, peer=LAN_PEER, lan_hosts=(LAN_HOST,), origin="http://evil.test"
    ) == (403, "origin_rejected")


def test_mutations_still_require_the_admin_header_and_json_body():
    common = {
        "host": LAN_HOST,
        "peer": LAN_PEER,
        "lan_hosts": (LAN_HOST,),
        "origin": f"http://{LAN_HOST}",
        "method": "POST",
        "path": PREFIX + "/login",
    }
    assert call(**common) == (403, "csrf_rejected")
    assert call(**common, extra=(("x-bb-admin", "1"),)) == (415, "json_required")


def test_parse_lan_hosts_only_accepts_private_addresses_on_the_admin_port():
    assert parse_lan_hosts("", 9001) == ()
    assert parse_lan_hosts(None, 9001) == ()
    assert parse_lan_hosts("192.168.0.104:9001, 10.0.0.5:9001", 9001) == (
        LAN_HOST,
        "10.0.0.5:9001",
    )
    with pytest.raises(ValueError):
        parse_lan_hosts("203.0.113.7:9001", 9001)
    with pytest.raises(ValueError):
        parse_lan_hosts("192.168.0.104:9010", 9001)
    with pytest.raises(ValueError):
        parse_lan_hosts("bb.example.com:9001", 9001)


def test_lan_address_classification():
    assert is_lan_address("127.0.0.1")
    assert is_lan_address("192.168.0.104")
    assert is_lan_address("10.1.2.3")
    assert not is_lan_address("203.0.113.7")
    assert not is_lan_address("not-an-address")
