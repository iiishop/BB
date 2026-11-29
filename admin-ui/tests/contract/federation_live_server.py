"""Isolated multi-instance BB harness for real admin-ui federation API tests.

Starts:
- A loopback HTTPS ingress routing alpha.bb.test / new-alpha.bb.test -> A and beta.bb.test -> B
- Node A (bb-server + bb-admin)
- Node B (bb-server + bb-admin)
- Node C (bb-admin only, without business DB -> 503 instance_unavailable)

Prints one JSON line of base URLs on stdout when all listeners are ready, then
waits for stdin EOF before shutting down all spawned child processes.
"""

from __future__ import annotations

import http.client
import json
import os
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from contextlib import ExitStack
from datetime import UTC, datetime, timedelta
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

DOMAINS = ["alpha.bb.test", "beta.bb.test", "new-alpha.bb.test"]

CHILD_BOOTSTRAP = """
import http.client
import os
import socket
import ssl
import sys

from bb_server.__main__ import main as business_main
from bb_server.admin_main import main as admin_main
from bb_server.federation import FederationHTTPS


class LoopbackIngress(http.client.HTTPSConnection):
    def __init__(self, domain, address):
        assert address == "8.8.8.8"
        super().__init__(
            domain,
            timeout=2,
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


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def build_tls(tmp_path: Path) -> tuple[ssl.SSLContext, Path]:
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


def wait_ready(url: str, process: subprocess.Popen[bytes], log_path: Path) -> None:
    deadline = time.monotonic() + 20
    while True:
        if process.poll() is not None:
            raise RuntimeError(
                f"Process exited early ({process.returncode}):\n{log_path.read_text(encoding='utf-8', errors='replace')}"
            )
        try:
            with urllib.request.urlopen(url + "/", timeout=1):
                return
        except urllib.error.HTTPError:
            return
        except OSError:
            if time.monotonic() >= deadline:
                raise TimeoutError(
                    f"Timed out waiting for {url}:\n{log_path.read_text(encoding='utf-8', errors='replace')}"
                )
            time.sleep(0.05)


def spawn_node(
    stack: ExitStack,
    root: Path,
    name: str,
    tls_port: int,
    tls_ca: Path,
    *,
    start_business: bool = True,
) -> dict[str, object]:
    node_dir = root / name
    node_dir.mkdir(parents=True, exist_ok=True)
    business_port = free_port()
    admin_port = free_port()
    while admin_port == business_port:
        admin_port = free_port()

    env = {
        **os.environ,
        "BB_DATABASE_PATH": str(node_dir / "business.db"),
        "BB_AVATAR_DIRECTORY": str(node_dir / "avatars"),
        "BB_MEDIA_DIRECTORY": str(node_dir / "media"),
        "BB_HOST": "127.0.0.1",
        "BB_PORT": str(business_port),
        "BB_ADMIN_DATABASE_PATH": str(node_dir / "admin.db"),
        "BB_ADMIN_PORT": str(admin_port),
        "BB_TEST_TLS_PORT": str(tls_port),
        "BB_TEST_CA": str(tls_ca),
    }

    children: list[tuple[subprocess.Popen[bytes], str, Path]] = []

    def stop_children() -> None:
        for proc, _url, _log in reversed(children):
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)

    stack.callback(stop_children)

    if start_business:
        b_log = node_dir / "business.log"
        b_file = stack.enter_context(b_log.open("wb"))
        b_proc = subprocess.Popen(
            [sys.executable, "-c", CHILD_BOOTSTRAP, "bb-server"],
            env=env,
            stdout=b_file,
            stderr=b_file,
        )
        children.append((b_proc, f"http://127.0.0.1:{business_port}", b_log))

    a_log = node_dir / "admin.log"
    a_file = stack.enter_context(a_log.open("wb"))
    a_proc = subprocess.Popen(
        [sys.executable, "-c", CHILD_BOOTSTRAP, "bb-admin"],
        env=env,
        stdout=a_file,
        stderr=a_file,
    )
    children.append((a_proc, f"http://127.0.0.1:{admin_port}", a_log))

    for proc, url, log in children:
        wait_ready(url, proc, log)

    return {
        "business_port": business_port,
        "business_url": f"http://127.0.0.1:{business_port}",
        "admin_port": admin_port,
        "admin_url": f"http://127.0.0.1:{admin_port}",
    }


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="bb-admin-ui-fed-") as tmp_str:
        root = Path(tmp_str)
        context, ca = build_tls(root)
        routes: dict[str, int] = {}

        class Proxy(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def forward(self):
                domain = self.headers.get("Host")
                target = routes.get(domain or "")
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
                    self.send_response(response.status)
                    for header in ("Content-Type", "Cache-Control"):
                        if value := response.getheader(header):
                            self.send_header(header, value)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                finally:
                    connection.close()

            do_GET = do_POST = forward

        with ExitStack() as stack:
            listener = ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
            listener.socket = context.wrap_socket(listener.socket, server_side=True)
            thread = threading.Thread(
                target=partial(listener.serve_forever, poll_interval=0.05),
                daemon=True,
            )
            thread.start()

            def stop_ingress() -> None:
                listener.shutdown()
                listener.server_close()
                thread.join(timeout=5)

            stack.callback(stop_ingress)

            tls_port = listener.server_port
            a = spawn_node(stack, root, "a", tls_port, ca, start_business=True)
            b = spawn_node(stack, root, "b", tls_port, ca, start_business=True)
            c = spawn_node(stack, root, "c", tls_port, ca, start_business=False)

            routes["alpha.bb.test"] = int(a["business_port"])
            routes["new-alpha.bb.test"] = int(a["business_port"])
            routes["beta.bb.test"] = int(b["business_port"])

            print(
                json.dumps(
                    {
                        "a_admin": a["admin_url"],
                        "a_business": a["business_url"],
                        "b_admin": b["admin_url"],
                        "b_business": b["business_url"],
                        "c_admin": c["admin_url"],
                    }
                ),
                flush=True,
            )
            sys.stdin.read()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
