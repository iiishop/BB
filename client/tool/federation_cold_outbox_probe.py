"""Run cancellation, group catch-up and cached history on isolated loopback A/B/C.

Run from the repository root:
uv run --project server --locked python client/tool/federation_cold_outbox_probe.py
"""

import json
import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "server" / folder) for folder in ("probes", "tests")]

from federation_client_lifecycle import controller
from test_federation import DOMAINS
from test_federation_chat import _history, _send
from test_federation_directory import ACCOUNT, PASSWORD, SECOND, _call, _group, _login
from test_federation_lifecycle import _enroll, _user
from test_federation_recovery import _until, recovery_nodes


def main():
    with (
        TemporaryDirectory(prefix="bb-cold-outbox-") as tmp,
        recovery_nodes(Path(tmp)) as (nodes, _, apis, admins, bindings, routes, _, _),
    ):
        _, b, _ = nodes
        ap, bp, cp = apis
        aid, bid = [binding["identity"]["instance_id"] for binding in bindings[:2]]
        ah, bh, ch = [_login(api, ACCOUNT) for api in apis]
        other = _login(ap, SECOND)
        peer, decoy_peer = _user(ap, ah, bid), _user(ap, ah, bid, SECOND)
        reverse_peer = _user(bp, bh, aid)

        def direct_id(auth, to, label):
            text = f"old-direct-{label}"
            return _call(
                ap,
                "/direct/send",
                {"peer": to, "client_nonce": text, "text": text},
                auth,
            )["message"]["conversation_id"]

        direct = {
            "primary": direct_id(ah, peer, "primary"),
            "decoy": direct_id(ah, decoy_peer, "decoy"),
            "other_account": direct_id(other, peer, "other-account"),
        }

        def make_group(number, label):
            group = {
                "instance_id": bid,
                "group_id": _group(b, bp, bh, number, f"cold-{label}"),
            }
            _enroll(bp, bh, ap, ah, group)
            _send(bp, bh, group, f"old-group-{label}")
            return group

        group = make_group("30000001", "primary")
        decoy_group = make_group("30000002", "decoy")
        gap_group = make_group("30000003", "gap-initial")
        assert _send(bp, bh, gap_group, "gap-last-read")["position"] == 2
        tail_group = {
            "instance_id": bid,
            "group_id": _group(b, bp, bh, "30000004", "cached-tail"),
        }
        _send(bp, bh, tail_group, "cache-before-join")
        _enroll(bp, bh, ap, ah, tail_group)
        for number in range(1, 502):
            assert (
                _send(bp, bh, tail_group, f"cache-tail-{number}")["position"]
                == number + 1
            )
        for cursor in range(1, 502, 20):
            _history(ap, ah, tail_group, after_position=cursor, limit=20)
        assert (
            _call(
                ap,
                "/groups/cached-history",
                {"group": tail_group, "after_position": 501},
                ah,
            )["items"][0]["text"]
            == "cache-tail-501"
        )
        _enroll(bp, bh, ap, other, group)
        _enroll(bp, bh, cp, ch, group)
        _send(bp, bh, group, "old-group-other-account")
        for auth, target, last in (
            (ah, group, "old-group-other-account"),
            (ah, decoy_group, "old-group-decoy"),
            (other, group, "old-group-other-account"),
        ):
            assert _history(ap, auth, target)["items"][-1]["text"] == last

        def go_offline():
            routes.pop(DOMAINS[1], None)

        def restore_and_check(kind, field, target, read_history):
            routes[DOMAINS[1]] = b.port
            marker = f"after-restore-{kind}"
            _call(
                ap,
                "/outbox/enqueue",
                {
                    "kind": kind,
                    "message": {field: target, "client_nonce": marker, "text": marker},
                },
                ah,
                202,
            )
            rows = _until(
                read_history,
                lambda items: marker in [row["text"] for row in items],
            )
            assert f"cancel-after-reopen-{kind}" not in [row["text"] for row in rows]

        def restore_with_group_gap():
            assert _send(bp, bh, gap_group, "gap-during-offline")["position"] == 3
            routes[DOMAINS[1]] = b.port
            own = _until(
                lambda: next(
                    (
                        row
                        for row in _history(bp, bh, gap_group)["items"]
                        if row["text"] == "gap-queued-send"
                    ),
                    None,
                ),
                lambda row: row is not None,
            )
            assert own["position"] == 4
            assert _send(bp, bh, gap_group, "gap-after-reconnect")["position"] == 5

        actions = {
            "/offline": go_offline,
            "/online": lambda: routes.update({DOMAINS[1]: b.port}),
            "/unpair": lambda: nodes[0].write(
                admins[0], "/peers/unpair", {"instance_id": bid}
            ),
            "/restore-with-group-gap": restore_with_group_gap,
            "/restore-direct": lambda: restore_and_check(
                "direct",
                "peer",
                peer,
                lambda: _call(bp, "/direct/history", {"peer": reverse_peer}, bh)[
                    "items"
                ],
            ),
            "/restore-group": lambda: restore_and_check(
                "group",
                "group",
                group,
                lambda: _history(bp, bh, group)["items"],
            ),
        }
        with controller(actions) as url:
            group_key = f"{bid}:{group['group_id']}"
            fixture = {
                "a_url": str(ap.base_url),
                "account": ACCOUNT,
                "other_account": SECOND,
                "password": PASSWORD,
                "control_url": url,
                "local_instance_id": aid,
                "gap_group": gap_group,
                "tail_group": tail_group,
                "direct": direct,
                "group": {
                    "primary": group_key,
                    "decoy": f"{bid}:{decoy_group['group_id']}",
                    "other_account": group_key,
                },
            }
            result = subprocess.run(
                [
                    "flutter",
                    "test",
                    "--no-pub",
                    "--reporter",
                    "expanded",
                    "test/live_federation_recovery_media_e2e_test.dart",
                    "--name",
                    "live A-B-C (cold outbox|group catch-up|cached tail)",
                ],
                cwd=ROOT / "client",
                env={
                    **os.environ,
                    "BB_LIVE_COLD_OUTBOX_FIXTURE_JSON": json.dumps(fixture),
                },
                check=False,
            )
            routes.clear()
            return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
