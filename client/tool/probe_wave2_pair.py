"""Exercise the standalone Dart control API against two real BB listeners.

From the repository root, run
`PYTHONPATH=server/tests uv run --project server --locked python client/tool/probe_wave2_pair.py`.
Add `--space-author-ui` to exercise Flutter Space badges on the same pair.
"""

import argparse
import os
import re
import select
import subprocess
import sys
import tempfile
import time
from base64 import b64encode
from contextlib import contextmanager
from io import BytesIO
from pathlib import Path

import httpx
from bb_auth_contract import chat_app
from bb_auth_contract import space_federation as space
from PIL import Image
from space_support import call as space_legacy_call
from space_support import publish
from test_chat_app import _chat, _history, _joined, _request, _send, _upload, app_nodes
from test_federation import DOMAINS
from test_federation_directory import ACCOUNT, PASSWORD, _login
from test_federation_recovery import _until


@contextmanager
def dart_listener(port, root):
    command = [
        "dart",
        "run",
        "bin/bb_client_api.dart",
        "--port",
        "0",
        "--server-url",
        f"http://127.0.0.1:{port}",
        "--session-file",
        str(root / "session.json"),
    ]
    with (
        (root / "dart.stderr").open("w") as stderr,
        subprocess.Popen(
            command, cwd="client", stdout=subprocess.PIPE, stderr=stderr, bufsize=0
        ) as process,
    ):
        try:
            data = b""
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline and process.poll() is None:
                if select.select([process.stdout], [], [], 0.5)[0]:
                    data += os.read(process.stdout.fileno(), 4096)
                if match := re.search(rb"listening on (http://127.0.0.1:\d+)", data):
                    yield match.group(1).decode()
                    return
            raise AssertionError((process.poll(), (root / "dart.stderr").read_text()))
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def probe(root, *, space_author_ui=False):
    with (
        app_nodes(root) as ((a, b), (ap, bp), _, bindings, routes, _, _),
        dart_listener(a.port, root) as url,
        httpx.Client(base_url=url, timeout=20) as local,
    ):

        def call(path, body, status=200, owner="A" * 43):
            response = local.post(path, json=body, headers={"X-BB-Consumer-Key": owner})
            assert response.status_code == status, (
                path,
                response.status_code,
                response.text[:1200],
            )
            return response.json()

        call("/auth/login", {"account": ACCOUNT, "password": PASSWORD})
        auth = call("/v2/status", {})["auth"]
        bound = call(
            "/v2/consumers/create",
            {"expected_auth": auth, "session_id": "dea640-smoke"},
        )
        identity = bound["identity"]
        identity.update(auth)

        def guarded(path, body, status=200, **kwargs):
            result = call(
                "/v2/" + path,
                {"expected_identity": identity, **body},
                status,
                **kwargs,
            )
            if status == 200:
                assert result.pop("identity") == identity
                return result["result"]
            return result["error"]["code"]

        directory = guarded("chat/list_users", {"number": ACCOUNT, "federation": True})
        chat_app.DirectoryResolution.model_validate(directory)
        assert directory["multiple"] and not directory["incomplete"]
        assert len({c["ref"]["instance_id"] for c in directory["candidates"]}) == 2
        assert (
            guarded("chat/list_users", {"number": ACCOUNT}, 409, owner="B" * 43)
            == "stale_binding"
        )
        assert (
            guarded("chat/read_messages", {"account": ACCOUNT}, 422)
            == "validation_error"
        )
        peer = next(
            c["ref"]
            for c in directory["candidates"]
            if c["ref"]["instance_id"] == bindings[1]["identity"]["instance_id"]
        )
        print("PASS exact same-number resolution and consumer capability", flush=True)

        remote_auth = _login(bp, ACCOUNT)
        local_auth = _login(ap, ACCOUNT)
        _, home_group, _ = _joined(a, b, ap, bp, local_auth, remote_auth)
        directory = guarded(
            "groups/find", {"group_number": "30000001", "federation": True}
        )
        chat_app.DirectoryResolution.model_validate(directory)
        assert directory["multiple"] and not directory["incomplete"]
        group = {"instance_id": peer["instance_id"], "group_id": home_group["id"]}
        assert group in [row["ref"] for row in directory["candidates"]]
        roster = guarded("groups/members", {"group_ref": group})
        chat_app.AppGroupMemberPage.model_validate(roster)
        assert {row["user_ref"]["instance_id"] for row in roster["items"]} == {
            binding["identity"]["instance_id"] for binding in bindings
        }
        sent_group = guarded(
            "chat/send_message",
            {
                "target_ref": group,
                "operation_id": "dea640-group-message",
                "content": [{"type": "text", "text": "cross-server group by Ref"}],
            },
        )
        history = guarded("chat/read_messages", {"target_ref": group})
        assert any(row["message"]["id"] == sent_group["id"] for row in history["items"])
        print(
            "PASS same-number groups, federated roster and Ref-scoped group chat",
            flush=True,
        )

        own_post = publish(ap, (ACCOUNT, local_auth), "isolated local DEA-640 fixture")
        remote_post = publish(bp, (ACCOUNT, remote_auth), "isolated DEA-640 fixture")
        post = {"instance_id": peer["instance_id"], "post_id": remote_post}

        def space_call(action, **payload):
            model, response = space.CLIENT[action]
            model.model_validate(payload)
            result = guarded("space/federation/" + action, payload)
            response.model_validate(result)
            return result

        page = space_call("list_posts")
        assert any(x["post"] == post for x in page["items"])
        assert any(x["post"]["post_id"] == own_post for x in page["items"])
        assert space_call(
            "set_follow", author=peer, following=True, operation_id="dea640-follow"
        )["following"]
        assert space_call(
            "set_like", post=post, liked=True, operation_id="dea640-like"
        )["liked"]
        comment = {
            "post": post,
            "text": "test comment",
            "operation_id": "dea640-comment",
        }
        first = space_call("create_comment", **comment)
        assert space_call("create_comment", **comment) == first
        assert (
            guarded(
                "space/federation/create_comment",
                {**comment, "text": "changed"},
                409,
            )
            == "idempotency_conflict"
        )
        second = space_call(
            "create_comment",
            post=post,
            reply_to=first["comment"]["comment_id"],
            text="child",
            operation_id="dea640-child",
        )
        assert space_call("list_comments", post=post, root_id=first["root_id"])[
            "items"
        ] == [second]
        repost = space_call("repost", original=post, operation_id="dea640-repost")
        assert repost["original"] == post
        space_legacy_call(
            bp,
            (ACCOUNT, remote_auth),
            "update_post_visibility",
            post_id=remote_post,
            expected_version=1,
            visibility="followers",
        )
        (authorized,) = space_call("get_post", post=post)["items"]
        assert authorized["access"] == "readable"
        assert authorized["following"] and authorized["visibility"] == "followers"
        listed = next(
            row for row in space_call("list_posts")["items"] if row["post"] == post
        )
        assert listed == authorized
        _until(
            lambda: _request(ap, local_auth, "/events?include_federation=true"),
            lambda page: any(
                event["type"] == "space.access_revoked" and event["resource"] == post
                for event in page["items"]
            ),
        )
        print(
            "PASS source visibility event preserves an authorized follower projection",
            flush=True,
        )
        assert not space_call(
            "set_follow",
            author=peer,
            following=False,
            operation_id="dea640-unfollow",
        )["following"]
        assert not space_call("get_post", post=post)["items"]
        locked = next(
            row for row in space_call("list_posts")["items"] if row["post"] == post
        )
        assert locked["access"] == "followers_only"
        assert locked.keys().isdisjoint({"text", "images", "summary"})
        second_locked = publish(
            bp, (ACCOUNT, remote_auth), "isolated second followers-only fixture"
        )
        space_legacy_call(
            bp,
            (ACCOUNT, remote_auth),
            "update_post_visibility",
            post_id=second_locked,
            expected_version=1,
            visibility="followers",
        )
        locked_ids = {remote_post, second_locked}
        cursor = None
        seen_cursors = set()
        locked_page_by_id = {}
        for page_index in range(8):
            page = space_call(
                "list_posts", limit=1, **({"cursor": cursor} if cursor else {})
            )
            assert len(page["items"]) <= 1
            for row in page["items"]:
                post_id = row["post"]["post_id"]
                if (
                    row["post"]["instance_id"] == peer["instance_id"]
                    and post_id in locked_ids
                ):
                    assert post_id not in locked_page_by_id
                    assert row.keys() == set(space.SpaceLockedCard.model_fields)
                    assert row["access"] == "followers_only" and row["can_follow"]
                    locked_page_by_id[post_id] = page_index
            cursor = page["next_cursor"]
            if cursor is None:
                break
            assert cursor not in seen_cursors
            seen_cursors.add(cursor)
        else:
            raise AssertionError("Square pagination did not terminate")
        assert locked_page_by_id.keys() == locked_ids, locked_page_by_id
        assert max(locked_page_by_id.values()) > 0
        print(
            "PASS two real remote locked Square cards survive pagination without body, images or summary",
            flush=True,
        )
        restricted = space_call("get_post", post=repost["post"])["items"][0][
            "reference_preview"
        ]
        assert (
            restricted["message"] == "原帖收紧了可见范围" and not restricted["images"]
        )
        space_legacy_call(
            bp,
            (ACCOUNT, remote_auth),
            "update_post_visibility",
            post_id=remote_post,
            expected_version=2,
            visibility="public",
        )
        restored = space_call("get_post", post=repost["post"])["items"][0][
            "reference_preview"
        ]
        assert (
            restored["access"] == "readable"
            and restored["text"] == "isolated DEA-640 fixture"
        )
        print(
            "PASS cross-server Space feed, follow, like, comments, replay and repost",
            flush=True,
        )

        body = {
            "target_ref": peer,
            "operation_id": "dea640-message",
            "content": [{"type": "text", "text": "cross-server by Ref"}],
        }
        assert (
            guarded("chat/send_message", {**body, "target_account": ACCOUNT}, 422)
            == "validation_error"
        )
        sent = guarded("chat/send_message", body)
        assert sent["id"] == guarded("chat/send_message", body)["id"]
        page = guarded("chat/read_messages", {"target_ref": peer})
        assert any(row["message"]["id"] == sent["id"] for row in page["items"])
        print(
            "PASS Ref-scoped cross-server send, operation replay and history",
            flush=True,
        )

        raw = b"DEA-640 attached on Dart"
        sent_file = guarded(
            "chat/send_attachment",
            {
                "target_ref": peer,
                "operation_id": "dea640-outgoing-file",
                "source": {
                    "filename": "outgoing.bin",
                    "mime_type": "application/octet-stream",
                    "base64": b64encode(raw).decode("ascii"),
                },
            },
        )
        png = BytesIO()
        Image.new("RGB", (4, 3), "blue").save(png, format="PNG")
        sent_image = guarded(
            "chat/send_message",
            {
                "target_ref": peer,
                "operation_id": "dea640-outgoing-image",
                "content": [
                    {"type": "text", "text": "before"},
                    {
                        "type": "image",
                        "source": {
                            "filename": "outgoing.png",
                            "mime_type": "image/png",
                            "base64": b64encode(png.getvalue()).decode("ascii"),
                        },
                    },
                    {"type": "text", "text": "after"},
                ],
            },
        )
        conversations = guarded("chat/list_conversations", {"federation": True})
        conversation = next(
            row["conversation"]
            for row in conversations["items"]
            if row.get("peer_ref") == peer
        )
        received = {
            row["id"]: row
            for row in _history(bp, remote_auth, conversation)["items"]
        }
        attachment = received[sent_file["id"]]["attachment"]
        parts = received[sent_image["id"]]["content"]
        assert [part["type"] for part in parts] == ["text", "image", "text"]
        for media_id, original in [
            (attachment["media_id"], raw),
            (parts[1]["media_id"], png.getvalue()),
        ]:
            response = bp.get(f"/chat/app/media/{media_id}", headers=remote_auth)
            assert response.status_code == 200 and response.content == original
        print(
            "PASS cross-server file and inline image with ordered text and exact bytes",
            flush=True,
        )

        profile = guarded("profile/view_nickname", {"user_ref": peer})
        assert profile == {"account": ACCOUNT, "username": "同号用户b"}
        consumption = guarded("chat/consumption", {"target_ref": peer})
        assert consumption["consumption_key"]["target_ref"] == peer
        assert (
            consumption["consumption_key"]["home_instance_id"]
            == bindings[0]["identity"]["instance_id"]
        )
        subscription = guarded("events/subscribe", {"target_ref": peer})
        assert subscription["target_ref"] == peer
        backlog = guarded("events/read", {"federation": True})
        cursor = backlog["next_cursor"]
        guarded("notifications/set", {"enabled": True})
        conversation = subscription["conversation"]
        reply = _send(bp, remote_auth, conversation, "wave-two-incoming")
        feed = guarded(
            "events/wait",
            {"after_cursor": cursor, "federation": True, "timeout": 30},
        )
        assert any(
            e["event"].get("message_id") == reply["id"] for e in feed["items"]
        ), feed
        notifications = guarded(
            "notifications/changes", {"after_cursor": cursor, "federation": True}
        )
        assert any(
            row.get("peer_ref") == peer and row["new_count"] >= 1
            for row in notifications["items"]
        )
        print(
            "PASS cross-origin profile, scoped consumption key and event wait",
            flush=True,
        )

        data = b"DEA-640 synthetic attachment"
        upload = _upload(
            bp,
            remote_auth,
            conversation,
            data,
            "wave-two.bin",
            "application/octet-stream",
        )
        media = _chat(
            bp,
            remote_auth,
            "/messages/attachments",
            {
                "conversation": conversation,
                "client_nonce": "wave-two-file",
                "media_id": upload["media_id"],
            },
        )
        source = {
            "instance_id": peer["instance_id"],
            "conversation": conversation,
            "message_id": media["id"],
            "media_id": media["attachment"]["media_id"],
        }
        cold_png = BytesIO()
        Image.new("RGB", (320, 160), "#478c71").save(cold_png, format="PNG")
        cold_bytes = cold_png.getvalue()
        cold_upload = _upload(
            bp, remote_auth, conversation, cold_bytes, "cold-camp.png", "image/png"
        )
        cold_photo = _send(
            bp,
            remote_auth,
            conversation,
            "wave-two-cold-photo",
            content=[
                {"type": "text", "text": "before cold image"},
                {"type": "image", "media_id": cold_upload["media_id"]},
                {"type": "text", "text": "after cold image"},
            ],
        )
        photo_id = cold_photo["id"]
        assert any(
            row["id"] == photo_id
            for row in _history(ap, local_auth, conversation)["items"]
        )
        expected_photo = {
            "filename": "cold-camp.png",
            "byte_size": len(cold_bytes),
            "width": 320,
            "height": 160,
        }

        def start(id, status=202, **change):
            request = {
                "operation_id": id,
                "media_id": source["media_id"],
                "source_ref": {**source, **change},
            }
            raw = call(
                "/v2/downloads/start",
                {"expected_identity": identity, **request},
                status,
            )
            return raw["result"] if status == 202 else raw["error"]["code"]

        def wait_task(task):
            for _ in range(100):
                result = guarded("downloads/get", {"task_id": task["task_id"]})
                assert result["source_ref"] == source
                if result["status"] in ("succeeded", "failed"):
                    return result
                time.sleep(0.1)
            raise AssertionError("download did not settle")

        assert (
            start(
                "wave-two-wrong-origin",
                404,
                instance_id=bindings[0]["identity"]["instance_id"],
            )
            == "not_found"
        )
        port = routes.pop(DOMAINS[1])
        try:
            history = {
                item["id"]: item
                for item in _history(ap, local_auth, conversation)["items"]
            }
            image_part = history[photo_id]["content"][1]
            assert {
                field: image_part.get(field) for field in expected_photo
            } == expected_photo
            photo_media = f"/chat/app/media/{image_part['media_id']}"
            result = ap.get(
                photo_media, params={"variant": "thumb"}, headers=local_auth
            )
            assert (
                result.status_code == 503
                and result.json()["error"]["code"] == "sender_server_offline"
            )
            assert (
                guarded("chat/read_messages", {"conversation": conversation}, 503)
                == "sender_server_offline"
            )
            cold = wait_task(start("wave-two-cold"))
            assert (
                cold["status"] == "failed"
                and cold["error_code"] == "sender_server_offline"
            ), cold
            assert cold["actual_path"] is None
        finally:
            routes[DOMAINS[1]] = port
        online = wait_task(start("wave-two-retry"))
        assert online["status"] == "succeeded", online
        assert Path(online["actual_path"]).read_bytes() == data
        thumbnail = ap.get(photo_media, params={"variant": "thumb"}, headers=local_auth)
        assert thumbnail.status_code == 200 and thumbnail.content != cold_bytes
        assert ap.get(photo_media, headers=local_auth).content == cold_bytes
        history = guarded("chat/read_messages", {"target_ref": peer})["items"]
        saved = next(
            row["message"]["content"][1]
            for row in history
            if row["message"]["id"] == photo_id
        )
        assert {field: saved.get(field) for field in expected_photo} == expected_photo
        print(
            "PASS source-ref fence, cold sender offline code and recovery bytes",
            flush=True,
        )
        print(
            "PASS cold inline filename, size and 2:1 dimensions, thumbnail recovery and distinct original",
            flush=True,
        )

        if space_author_ui:
            sys.path.insert(0, str(Path("server/probes").resolve()))
            from federation_client_lifecycle import controller

            def disconnect_space_author(_):
                routes.pop(DOMAINS[0])
                directory = _chat(
                    bp,
                    remote_auth,
                    "/directory/resolve-number",
                    {"kind": "user", "number": ACCOUNT},
                )
                assert directory["multiple"] and directory["incomplete"]
                assert any(
                    row["source_label"] == DOMAINS[0] and row["stale"]
                    for row in directory["candidates"]
                )
                print(
                    "PASS B directory retains the stale A source after disconnect",
                    flush=True,
                )

            with controller({"/offline": disconnect_space_author}) as url:
                subprocess.run(
                    [
                        "flutter",
                        "test",
                        "--no-pub",
                        "--reporter",
                        "expanded",
                        "test/live_space_author_e2e_test.dart",
                    ],
                    cwd="client",
                    env={
                        **os.environ,
                        "BB_LIVE_FEDERATION_A_URL": f"http://127.0.0.1:{a.port}",
                        "BB_LIVE_FEDERATION_B_URL": f"http://127.0.0.1:{b.port}",
                        "BB_LIVE_FEDERATION_SAME_ACCOUNT": ACCOUNT,
                        "BB_LIVE_FEDERATION_PASSWORD": PASSWORD,
                        "BB_LIVE_SPACE_AUTHOR_SOURCE": DOMAINS[0],
                        "BB_LIVE_SPACE_CONTROL_URL": url,
                    },
                    timeout=120,
                    check=True,
                )


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument(
        "--space-author-ui",
        action="store_true",
        help="Also verify live Space author badges in Flutter.",
    )
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="dea640-pair-") as tmp:
        probe(Path(tmp), space_author_ui=args.space_author_ui)
