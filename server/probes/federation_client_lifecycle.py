"""Exercise application chat through Flutter and two real loopback BB listeners."""

import hashlib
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

from test_chat_app import _chat, _joined, _send, _upload, app_nodes
from test_federation import DOMAINS
from test_federation_directory import (
    ACCOUNT,
    PASSWORD,
    SECOND,
    _call,
    _group,
    _login,
    _pair,
)
from test_federation_recovery import _until


@contextmanager
def controller(actions):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            action = actions.get(self.path)
            if action is None:
                self.send_error(404)
                return
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            action(payload)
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


def flutter(env, *tests):
    return subprocess.run(
        ["flutter", "test", "--no-pub", "--reporter", "expanded", *tests],
        cwd=SERVER.parent / "client",
        env={**os.environ, **env},
        check=False,
    ).returncode


def directory_and_chat(root):
    with app_nodes(root) as ((a, b), (ap, bp), _, _, _, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        _group(a, ap, ah, "30000001", "同号甲群")
        _group(b, bp, bh, "30000001", "同号乙群")
        return flutter(
            {
                "BB_LIVE_FEDERATION_A_URL": str(ap.base_url),
                "BB_LIVE_FEDERATION_B_URL": str(bp.base_url),
                "BB_LIVE_FEDERATION_SAME_ACCOUNT": ACCOUNT,
                "BB_LIVE_FEDERATION_PASSWORD": PASSWORD,
                "BB_LIVE_FEDERATION_COLLIDING_GROUP": "30000001",
            },
            "test/live_federation_chat_e2e_test.dart",
            "test/live_federation_directory_e2e_test.dart",
        )


def recovery(root):
    with app_nodes(root) as ((a, b), (ap, bp), (aa, ba), (ab, bb), routes, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        _, home, _ = _joined(a, b, ap, bp, ah, bh)
        data = bytes(range(251)) * 1500
        media = _upload(bp, bh, home, data, "fixture.bin", "application/octet-stream")
        _chat(
            bp,
            bh,
            "/messages/attachments",
            {
                "conversation": home,
                "client_nonce": "fixture-attachment",
                "media_id": media["media_id"],
            },
        )
        _until(
            lambda: _chat(ap, ah, "/conversations")["items"],
            lambda rows: any(
                item["last_message"] and item["last_message"]["attachment"]
                for item in rows
            ),
        )

        def partition(payload):
            if payload["down"]:
                routes.pop(DOMAINS[1])
            else:
                routes[DOMAINS[1]] = b.port

        def unpair(_):
            a.write(aa, "/peers/unpair", {"instance_id": bb["identity"]["instance_id"]})

        def repair(_):
            _until(
                lambda: _call(
                    bp,
                    "/peers/access",
                    {"instance_id": ab["identity"]["instance_id"]},
                    bh,
                ),
                lambda result: not result["paired"],
            )
            _pair(a, aa, b, ba, bb)

        with controller(
            {"/partition_b": partition, "/unpair_ab": unpair, "/repair_ab": repair}
        ) as url:
            return flutter(
                {
                    "BB_LIVE_STAGE4_A_URL": str(ap.base_url),
                    "BB_LIVE_STAGE4_CTRL_URL": url,
                    "BB_LIVE_STAGE4_ACCOUNT": ACCOUNT,
                    "BB_LIVE_STAGE4_PASSWORD": PASSWORD,
                    "BB_LIVE_STAGE4_FIXTURE_JSON": json.dumps(
                        {
                            "bin_sha256": hashlib.sha256(data).hexdigest(),
                            "bin_byte_size": len(data),
                        }
                    ),
                },
                "test/live_federation_recovery_media_e2e_test.dart",
                "--plain-name",
                "partition and unpair preserve cached history and media",
            )


def lifecycle(root):
    with app_nodes(root) as ((a, b), (ap, bp), _, _, routes, _, _):
        ah, bh, victim = _login(ap, ACCOUNT), _login(bp, ACCOUNT), _login(bp, SECOND)
        local, home, remote = _joined(a, b, ap, bp, ah, bh)
        _chat(ap, ah, "/groups/dissolve", {"conversation": local})
        message = _send(bp, bh, home, "old-group-history")
        history = f"/conversations/{remote['id']}/messages"
        assert _chat(ap, ah, history)["items"][0]["id"] == message["id"]
        peer = next(
            item
            for item in _chat(ap, ah, "/users/search", {"query": SECOND})["items"]
            if item["username"] == "第二用户b"
        )
        _send(ap, ah, peer["conversation"], "old-direct-history")

        def retire(_):
            routes.pop(DOMAINS[1])
            response = bp.post(
                "/me/account/delete", headers=victim, json={"confirm_account": SECOND}
            )
            assert response.status_code == 204, response.text
            _chat(bp, bh, "/groups/dissolve", {"conversation": home})

        def restore(_):
            routes[DOMAINS[1]] = b.port

        with controller({"/retire": retire, "/restore": restore}) as url:
            return flutter(
                {
                    "BB_LIVE_LIFECYCLE_FIXTURE_JSON": json.dumps(
                        {
                            "a_url": str(ap.base_url),
                            "control_url": url,
                            "account": ACCOUNT,
                            "password": PASSWORD,
                            "group_number": "30000001",
                            "peer_account": SECOND,
                        }
                    ),
                },
                "test/live_federation_recovery_media_e2e_test.dart",
                "--plain-name",
                "deletion sync invalidates open conversations",
            )


def main():
    for run in (directory_and_chat, recovery, lifecycle):
        with TemporaryDirectory(prefix="bb-client-chat-") as tmp:
            result = run(Path(tmp))
        if result:
            return result
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
