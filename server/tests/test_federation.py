"""Stage-one federation through actual BB processes and a loopback HTTPS ingress."""

import hashlib
import http.client
import json
import os
import socket
import sqlite3
import ssl
import sys
import threading
import time
from contextlib import ExitStack, contextmanager
from datetime import UTC, datetime, timedelta
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest
from bb_auth_contract import ContractError
from bb_auth_contract.federation import (
    ADMIN_PREFIX,
    PUBLIC_PREFIX,
    BindingChallenge,
    InstanceBinding,
    Invitation,
    Signed,
)
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
from test_admin_http import free_port, running

from bb_server.federation import FederationHTTPS

DOMAINS = ["alpha.bb.test", "beta.bb.test", "gamma.bb.test", "new-alpha.bb.test"]
LISTENER = """
import http.client
import os
import socket
import ssl
import sys

from bb_server.federation import FederationHTTPS
from bb_server.__main__ import main as business_main
from bb_server.admin_main import main as admin_main

class LoopbackIngress(http.client.HTTPSConnection):
    def __init__(self, domain, address):
        assert address == "8.8.8.8"
        super().__init__(
            domain, timeout=2,
            context=ssl.create_default_context(cafile=os.environ["BB_TEST_CA"]),
        )

    def connect(self):
        raw = socket.create_connection(("127.0.0.1", int(os.environ["BB_TEST_TLS_PORT"])))
        try:
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host)
        except BaseException:
            raw.close()
            raise

def resolve(domain, port, *, type):
    return [(socket.AF_INET, type, 0, "", ("8.8.8.8", port))]

main = business_main if sys.argv[1] == "bb-server" else admin_main
main(federation_https=FederationHTTPS(resolver=resolve, connect=LoopbackIngress))
"""


def _tls_context(tmp_path):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "BB Loopback TLS")])
    now = datetime.now(UTC)
    certificate = (
        x509.CertificateBuilder()
        .issuer_name(name)
        .subject_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(minutes=1))
        .not_valid_after(now + timedelta(hours=1))
        .add_extension(
            x509.SubjectAlternativeName([x509.DNSName(domain) for domain in DOMAINS]),
            False,
        )
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), True)
        .sign(key, hashes.SHA256())
    )
    ca = tmp_path / "tls.pem"
    ca.write_bytes(certificate.public_bytes(serialization.Encoding.PEM))
    private = tmp_path / "tls.key"
    private.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
    if os.name == "posix":
        private.chmod(0o600)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(ca, private)
    return context, ca


@contextmanager
def ingress(tmp_path):
    routes = {}
    dropped_replies = set()

    class Proxy(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def forward(self):
            domain = self.headers.get("Host")
            target = routes.get(domain)
            if target is None:
                self.send_error(503)
                return
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            connection = http.client.HTTPConnection("127.0.0.1", target, timeout=4)
            try:
                connection.request(
                    self.command,
                    self.path,
                    body=body,
                    headers={
                        "Content-Type": "application/json",
                        "X-Forwarded-Proto": "https",
                    },
                )
                response = connection.getresponse()
                payload = response.read()
            except (ConnectionError, TimeoutError, http.client.IncompleteRead):
                # A routed test listener can stop or restart mid-forward.
                self.send_error(503)
                return
            finally:
                connection.close()
            if (domain, self.path) in dropped_replies:
                self.send_error(503)
                return
            self.send_response(response.status)
            for header in ("Content-Type", "Cache-Control"):
                if value := response.getheader(header):
                    self.send_header(header, value)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        do_GET = do_POST = forward

    context, ca = _tls_context(tmp_path)
    with ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as listener:
        listener.socket = context.wrap_socket(listener.socket, server_side=True)
        run = threading.Thread(
            target=partial(listener.serve_forever, poll_interval=0.05)
        )
        run.start()
        try:
            yield listener.server_port, ca, routes, dropped_replies
        finally:
            listener.shutdown()
            run.join(timeout=5)
            assert not run.is_alive()


def test_ingress_returns_unavailable_while_routed_listener_is_stopped(tmp_path):
    with ingress(tmp_path) as (port, ca, routes, _), socket.socket() as stopped:
        stopped.bind(("127.0.0.1", 0))
        domain = DOMAINS[0]
        routes[domain] = stopped.getsockname()[1]
        context = ssl.create_default_context(cafile=ca)
        with (
            socket.create_connection(("127.0.0.1", port), timeout=2) as raw,
            context.wrap_socket(raw, server_hostname=domain) as secured,
        ):
            client = http.client.HTTPConnection(domain)
            try:
                client.sock = secured
                client.request("GET", "/probe")
                assert client.getresponse().status == 503
            finally:
                client.close()


class Node:
    @classmethod
    def cluster(cls, tmp_path, names, tls_port, tls_ca):
        ports = {tls_port}

        def allocate():
            port = free_port()
            while port in ports:
                port = free_port()
            ports.add(port)
            return port

        return [
            cls(tmp_path, name, tls_port, tls_ca, allocate(), allocate())
            for name in names
        ]

    def __init__(self, tmp_path, name, tls_port, tls_ca, port, admin_port):
        self.root = tmp_path / name
        self.root.mkdir()
        self.database = self.root / "business.db"
        self.port, self.admin_port = port, admin_port
        self.admin_url = f"http://127.0.0.1:{self.admin_port}"
        self.env = {
            **os.environ,
            "BB_DATABASE_PATH": str(self.database),
            "BB_AVATAR_DIRECTORY": str(self.root / "avatars"),
            "BB_MEDIA_DIRECTORY": str(self.root / "media"),
            "BB_HOST": "127.0.0.1",
            "BB_PORT": str(self.port),
            "BB_ADMIN_DATABASE_PATH": str(self.root / "admin.db"),
            "BB_ADMIN_PORT": str(self.admin_port),
            "BB_SESSION_MAINTENANCE_SECONDS": "0.1",
            "BB_TEST_TLS_PORT": str(tls_port),
            "BB_TEST_CA": str(tls_ca),
        }
        self.headers = {"origin": self.admin_url, "x-bb-admin": "1"}

    def business(self):
        return running(
            "bb-server",
            self.env,
            f"http://127.0.0.1:{self.port}",
            self.root / "business.log",
            argv=[sys.executable, "-c", LISTENER, "bb-server"],
        )

    def admin(self):
        return running(
            "bb-admin",
            self.env,
            self.admin_url,
            self.root / "admin.log",
            argv=[sys.executable, "-c", LISTENER, "bb-admin"],
        )

    def login(self, api, *, first=False):
        password = "Synthetic-Admin-123"
        login = api.post(
            "/admin/api/login",
            json={"username": "admin", "password": "admin" if first else password},
            headers=self.headers,
        )
        assert login.status_code == 200, login.text
        self.headers["x-csrf-token"] = login.json()["csrf_token"]
        if first:
            assert (
                api.post(
                    "/admin/api/password",
                    json={"old_password": "admin", "new_password": password},
                    headers=self.headers,
                ).status_code
                == 204
            )
            self.login(api)

    def status(self, api):
        response = api.get(ADMIN_PREFIX)
        assert response.status_code == 200, response.text
        return response.json()

    def write(self, api, operation, body, *, method="POST", expected=200):
        response = api.request(
            method, ADMIN_PREFIX + operation, json=body, headers=self.headers
        )
        assert response.status_code == expected, response.text
        return response.json()

    def bind(self, api, domain, revision):
        binding = self.write(
            api,
            "/binding",
            {"domain": domain, "expected_revision": revision},
            method="PUT",
        )
        InstanceBinding.model_validate(binding)
        return binding


def _endpoint(binding):
    return {
        "domain": binding["domain"],
        "instance_id": binding["identity"]["instance_id"],
    }


def test_federation_processes_pair_recover_and_move(tmp_path):
    alpha, beta, gamma, moved = DOMAINS
    with ingress(tmp_path) as (tls_port, ca, routes, drops), ExitStack() as stack:
        a, b, c = Node.cluster(tmp_path, ("a", "b", "c"), tls_port, ca)
        routes.update({alpha: a.port, beta: b.port, gamma: c.port})
        a_lifetime, b_lifetime = ExitStack(), ExitStack()
        stack.enter_context(a_lifetime)
        stack.enter_context(b_lifetime)
        a_business = a_lifetime.enter_context(a.business())
        b_lifetime.enter_context(b.business())
        c_business = stack.enter_context(c.business())
        a_admin = a_lifetime.enter_context(a.admin())
        b_admin = b_lifetime.enter_context(b.admin())
        c_admin = stack.enter_context(c.admin())
        for node, api in ((a, a_admin), (b, b_admin), (c, c_admin)):
            assert api.get(ADMIN_PREFIX).status_code == 401
            node.login(api, first=True)
            assert node.status(api)["binding"] is None
        assert a_business.get(ADMIN_PREFIX).status_code == 404
        assert a_business.post(ADMIN_PREFIX + "/confirm", json={}).status_code == 404
        assert a_admin.post(ADMIN_PREFIX + "/invitations", json={}).status_code == 403
        assert (
            a_admin.get(
                ADMIN_PREFIX, headers={"x-forwarded-for": "203.0.113.10"}
            ).status_code
            == 403
        )
        assert (
            a_business.post(
                PUBLIC_PREFIX + "/proof",
                content=b"x" * 8193,
                headers={"content-type": "application/json"},
            ).status_code
            == 413
        )

        a1, b1, c1 = (
            a.bind(a_admin, alpha, 0),
            b.bind(b_admin, beta, 0),
            c.bind(c_admin, gamma, 0),
        )
        assert len({entry["identity"]["instance_id"] for entry in (a1, b1, c1)}) == 3
        assert a.bind(a_admin, alpha, 1) == a1
        failure = a.write(
            a_admin,
            "/binding",
            {"domain": beta, "expected_revision": 1},
            method="PUT",
            expected=502,
        )
        assert failure["error"]["code"] == "federation_https_unverified"
        assert a.status(a_admin)["binding"] == a1
        routes["missing-cert.bb.test"] = a.port
        failure = a.write(
            a_admin,
            "/binding",
            {"domain": "missing-cert.bb.test", "expected_revision": 1},
            method="PUT",
            expected=502,
        )
        assert failure["error"]["code"] == "federation_https_unverified"
        assert a.status(a_admin)["binding"] == a1
        a.write(
            a_admin,
            "/invitations",
            {**_endpoint(b1), "instance_id": c1["identity"]["instance_id"]},
            expected=409,
        )

        invite = a.write(a_admin, "/invitations", _endpoint(b1))
        Signed[Invitation].model_validate(invite)
        c.write(c_admin, "/confirm", {"invitation": invite}, expected=403)
        tampered = {**invite, "signature": "0" * 128}
        b.write(b_admin, "/confirm", {"invitation": tampered}, expected=409)
        assert a.status(a_admin)["peers"] == b.status(b_admin)["peers"] == []
        assert c.status(c_admin)["peers"] == []

        # A durably commits before B receives its reply. Restart both and replay
        # the same invitation. A single peer survives on each side.
        drops.add((alpha, PUBLIC_PREFIX + "/accept"))
        b.write(b_admin, "/confirm", {"invitation": invite}, expected=502)
        assert a.status(a_admin)["peers"] == [b1]
        assert b.status(b_admin)["peers"] == []
        drops.clear()
        a_lifetime.close()
        b_lifetime.close()
        a_business = a_lifetime.enter_context(a.business())
        b_lifetime.enter_context(b.business())
        a_admin = a_lifetime.enter_context(a.admin())
        b_admin = b_lifetime.enter_context(b.admin())
        a.login(a_admin)
        b.login(b_admin)
        assert a.status(a_admin)["binding"] == a1
        assert b.status(b_admin)["binding"] == b1
        assert b.write(b_admin, "/confirm", {"invitation": invite}) == a1
        assert b.write(b_admin, "/confirm", {"invitation": invite}) == a1
        assert a.status(a_admin)["peers"] == [b1]
        assert b.status(b_admin)["peers"] == [a1]

        # B is offline when A verifies the replacement ingress. Restart A
        # before B comes back to exercise the durable migration work.
        b_lifetime.close()
        routes[moved] = a.port
        a2 = a.bind(a_admin, moved, 1)
        assert a2 == {**a1, "domain": moved, "revision": 2}
        assert a.status(a_admin)["peers"] == [b1]
        a_lifetime.close()
        a_business = a_lifetime.enter_context(a.business())
        a_admin = a_lifetime.enter_context(a.admin())
        a.login(a_admin)
        assert a.status(a_admin)["binding"] == a2
        # Run the rejected address-reuse branch while B's snapshot still points
        # at the old domain. Prevent the new callback briefly, without editing DBs.
        del routes[moved]
        routes[alpha] = c.port
        c2 = c.bind(c_admin, alpha, 1)
        b_lifetime.enter_context(b.business())
        b_admin = b_lifetime.enter_context(b.admin())
        b.login(b_admin)
        assert b.status(b_admin)["peers"] == [a1]
        failure = b.write(
            b_admin,
            "/peers/refresh",
            {**_endpoint(a1), "domain": c2["domain"]},
            expected=409,
        )
        assert failure["error"]["code"] == "instance_identity_mismatch"
        failure = b.write(b_admin, "/invitations", _endpoint(c2), expected=409)
        assert failure["error"]["code"] == "domain_in_use"
        assert b.status(b_admin)["peers"] == [a1]
        assert c.status(c_admin)["peers"] == []
        assert (
            a_business.post(
                PUBLIC_PREFIX + "/proof",
                json={"domain": alpha, "nonce": "0" * 64},
            ).status_code
            == 404
        )

        routes[moved] = a.port
        # B can recover automatically. A retry delayed by the offline interval
        # is also covered by the real foreground test deadline.
        deadline = time.monotonic() + 37
        while b.status(b_admin)["peers"] != [a2]:
            assert time.monotonic() < deadline
            time.sleep(0.1)
        assert b.write(b_admin, "/peers/refresh", _endpoint(a2)) == a2
        assert (
            b.write(
                b_admin,
                "/confirm",
                {"invitation": invite, "issuer_domain": moved},
            )
            == a2
        )
        assert b.status(b_admin)["peers"] == [a2]
        assert c.status(c_admin)["peers"] == []
        assert c_business.get(ADMIN_PREFIX).status_code == 404
        for node in (a, b, c):
            state = Path(str(node.database) + ".federation.db")
            if os.name == "posix":
                assert state.stat().st_mode & 0o077 == 0
            with sqlite3.connect(state) as db:
                private = (
                    db.execute("SELECT private_key FROM instance").fetchone()[0].hex()
                )
            for log in node.root.glob("*.log"):
                assert private not in log.read_text(encoding="utf-8")
            for candidate in (a1, a2, b1, c1, c2, invite):
                assert private not in json.dumps(candidate)


@pytest.mark.parametrize("host", ["127.0.0.1", "::1", "169.254.169.254", "100.64.0.1"])
def test_federation_https_rejects_non_public_addresses_before_connect(host):
    def no_connect(*_args):
        pytest.fail("HTTPS must not connect to a rejected address")

    https = FederationHTTPS(
        resolver=lambda *_args, **_kwargs: [(0, 0, 0, "", (host, 443))],
        connect=no_connect,
    )
    with pytest.raises(ContractError) as caught:
        https.prove("alpha.bb.test", hashlib.sha256(b"test").hexdigest())
    assert caught.value.status == 502


def test_proof_challenge_models_reject_urls():
    with pytest.raises(ValueError):
        BindingChallenge(domain="https://alpha.bb.test", nonce="0" * 64)


def test_node_cluster_reserves_distinct_listener_ports(tmp_path, monkeypatch):
    ports = iter((61001, 61002, 61002, 61003, 61004))
    monkeypatch.setattr(sys.modules[__name__], "free_port", lambda: next(ports))
    a, b = Node.cluster(tmp_path, ("a", "b"), 61000, tmp_path / "test-ca.pem")
    assert len({a.port, a.admin_port, b.port, b.admin_port}) == 4
