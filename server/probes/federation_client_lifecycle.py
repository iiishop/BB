"""Run the Flutter lifecycle regression against the existing real A/B/C fixture."""

import json
import os
import subprocess
import sys
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER / "tests"))

from test_federation import DOMAINS
from test_federation_chat import _send
from test_federation_directory import ACCOUNT, PASSWORD, SECOND, _call, _group, _login
from test_federation_lifecycle import _delete, _enroll, _user
from test_federation_recovery import recovery_nodes


@contextmanager
def controller(actions):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            action = actions.get(self.path)
            if action is None:
                self.send_error(404)
                return
            self.rfile.read(int(self.headers.get("Content-Length", "0")))
            action()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            worker.join()


def main():
    with (
        TemporaryDirectory(prefix="bb-client-lifecycle-") as tmp,
        recovery_nodes(Path(tmp)) as (nodes, life, apis, _, bindings, routes, _, _),
    ):
        a, b, _ = nodes
        ap, bp, cp = apis
        bid = bindings[1]["identity"]["instance_id"]
        ah, bh, ch = [_login(api, ACCOUNT) for api in apis]
        retired = _login(bp, SECOND)
        peer = _user(ap, ah, bid, SECOND)
        group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000001", "离线解散测试群"),
        }
        _enroll(bp, bh, ap, ah, group)
        _enroll(bp, bh, cp, ch, group)
        _send(bp, bh, group, "old-group-history")
        direct = _call(
            ap,
            "/direct/send",
            {
                "peer": peer,
                "client_nonce": "old-direct-history",
                "text": "old-direct-history",
            },
            ah,
        )["message"]

        def retire_while_offline():
            routes.pop(DOMAINS[0])
            life[0].close()
            _delete(bp, retired, SECOND)
            _call(bp, "/groups/dissolve", {"group": group}, bh)
            routes.pop(DOMAINS[1])
            life[1].close()
            life[0].enter_context(a.business())
            routes[DOMAINS[0]] = a.port

        def restore_origin():
            life[1].enter_context(b.business())
            routes[DOMAINS[1]] = b.port

        with controller(
            {"/retire": retire_while_offline, "/restore": restore_origin}
        ) as url:
            fixture = {
                "a_url": str(ap.base_url),
                "control_url": url,
                "account": ACCOUNT,
                "password": PASSWORD,
                "group": group,
                "peer": peer,
                "direct_id": direct["conversation_id"],
            }
            result = subprocess.run(
                [
                    "flutter",
                    "test",
                    "--no-pub",
                    "--reporter",
                    "expanded",
                    "test/live_federation_recovery_media_e2e_test.dart",
                    "--plain-name",
                    "live A-B-C lifecycle: reopen after remote deletion",
                ],
                cwd=SERVER.parent / "client",
                env={
                    **os.environ,
                    "BB_LIVE_LIFECYCLE_FIXTURE_JSON": json.dumps(fixture),
                },
                check=False,
            )
            routes.clear()
            return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
