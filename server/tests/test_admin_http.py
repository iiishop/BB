"""Real CLI listeners, temporary data, no cloud/system changes or test doubles."""

import base64
import io
import json
import os
import random
import socket
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path

import httpx
from bb_auth_contract.admin import (
    COOKIE,
    PREFIX,
    AdminGroupEdit,
    AdminGroupMemberPage,
    AdminGroupPage,
    AdminUserEdit,
    AdminUserPage,
    HomeMetrics,
)
from bb_auth_contract.chat import SendMessage
from bb_auth_contract.group import PROFILE_REVISION_HEADER, REMOTE
from PIL import Image

from bb_server.storage import connection


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


@contextmanager
def running(entrypoint, env, url, log_path, *, argv=None):
    executable = Path(sys.executable).with_name(
        entrypoint + (".exe" if os.name == "nt" else "")
    )
    with log_path.open("wb") as log:
        process = subprocess.Popen(
            argv or [str(executable)], env=env, stdout=log, stderr=log
        )
        try:
            with httpx.Client(base_url=url, trust_env=False, timeout=2) as api:
                deadline = time.monotonic() + 20
                while True:
                    assert process.poll() is None, log_path.read_text()
                    try:
                        api.get("/")
                        break
                    except httpx.ConnectError:
                        assert time.monotonic() < deadline, log_path.read_text()
                        time.sleep(0.05)
                yield api
        finally:
            # Platform guard applies only when running within Multica, never in CI.
            if process.poll() is None:
                if cli := os.environ.get("MULTICA_CLI_PATH"):
                    daemon = json.loads(
                        subprocess.check_output(
                            [cli, "daemon", "status", "--output", "json"]
                        )
                    )
                    assert process.pid != daemon["pid"]
                process.terminate()
            process.wait(timeout=10)


def cli_environment(tmp_path):
    business_port, admin_port = free_port(), free_port()
    while business_port == admin_port:
        admin_port = free_port()
    env = {
        **os.environ,
        "BB_DATABASE_PATH": str(tmp_path / "business.db"),
        "BB_AVATAR_DIRECTORY": str(tmp_path / "avatars"),
        "BB_MEDIA_DIRECTORY": str(tmp_path / "media"),
        "BB_HOST": "127.0.0.1",
        "BB_PORT": str(business_port),
        "BB_ADMIN_DATABASE_PATH": str(tmp_path / "admin.db"),
        "BB_ADMIN_PORT": str(admin_port),
    }
    admin_url, business_url = (
        f"http://127.0.0.1:{admin_port}",
        f"http://127.0.0.1:{business_port}",
    )
    return env, admin_url, business_url


def test_real_cli_initialization_restart_and_tunnel_target(tmp_path):
    metrics_path = PREFIX + "/home-metrics"
    env, admin_url, business_url = cli_environment(tmp_path)
    headers = {"origin": admin_url, "x-bb-admin": "1"}
    new_password = "Synthetic-Admin-Pass-123!"
    with running("bb-server", env, business_url, tmp_path / "business.log") as business:
        with running("bb-admin", env, admin_url, tmp_path / "admin.log") as admin:
            assert admin.get(PREFIX + "/session").status_code == 401
            assert admin.get(metrics_path).status_code == 401
            # Simulate Tunnel requests on the ONLY eligible public target: business port.
            for path in (
                "/admin",
                PREFIX + "/session",
                PREFIX + "/login",
                PREFIX + "/public-config",
                metrics_path,
            ):
                assert (
                    business.get(
                        path, headers={"x-forwarded-for": "203.0.113.10"}
                    ).status_code
                    == 404
                )
            assert (
                business.post(
                    PREFIX + "/login", json={"username": "admin", "password": "admin"}
                ).status_code
                == 404
            )
            denied = admin.post(
                PREFIX + "/login",
                json={"username": "admin", "password": "admin"},
                headers={**headers, "x-forwarded-for": "203.0.113.10"},
            )
            assert denied.status_code == 403
            login = admin.post(
                PREFIX + "/login",
                json={"username": "admin", "password": "admin"},
                headers=headers,
            )
            assert login.status_code == 200
            assert login.json()["must_change_password"] is True
            old_cookie = admin.cookies.get(COOKIE)
            headers["x-csrf-token"] = login.json()["csrf_token"]
            assert admin.get(PREFIX + "/public-config").status_code == 403
            metrics_before_password_change = admin.get(metrics_path)
            assert metrics_before_password_change.status_code == 403
            assert metrics_before_password_change.json()["error"]["code"] == (
                "password_change_required"
            )
            changed = admin.post(
                PREFIX + "/password",
                json={"old_password": "admin", "new_password": new_password},
                headers=headers,
            )
            assert changed.status_code == 204
            assert (
                admin.get(
                    PREFIX + "/session", headers={"cookie": f"{COOKIE}={old_cookie}"}
                ).status_code
                == 401
            )
        with running("bb-admin", env, admin_url, tmp_path / "restart.log") as restarted:
            assert (
                restarted.post(
                    PREFIX + "/login",
                    json={"username": "admin", "password": "admin"},
                    headers=headers,
                ).status_code
                == 401
            )
            login = restarted.post(
                PREFIX + "/login",
                json={"username": "admin", "password": new_password},
                headers=headers,
            )
            assert login.status_code == 200
            assert login.json()["must_change_password"] is False
            assert restarted.get(PREFIX + "/public-config").status_code == 200
            metrics = restarted.get(metrics_path)
            assert metrics.status_code == 200
            assert metrics.headers["cache-control"] == "no-store"
            assert (
                HomeMetrics.model_validate_json(metrics.content).storage.status
                == "available"
            )
            for header, value, error in (
                ("host", "example.test", "local_management_only"),
                ("x-forwarded-for", "127.0.0.1", "local_management_only"),
                ("origin", "http://example.test", "origin_rejected"),
                ("sec-fetch-site", "cross-site", "origin_rejected"),
            ):
                denied = restarted.get(metrics_path, headers={header: value})
                assert denied.status_code == 403
                assert denied.json()["error"]["code"] == error
            headers["x-csrf-token"] = login.json()["csrf_token"]
            token = restarted.cookies.get(COOKIE)
            assert (
                restarted.post(PREFIX + "/logout", json={}, headers=headers).status_code
                == 204
            )
            assert (
                restarted.get(
                    PREFIX + "/session", headers={"cookie": f"{COOKIE}={token}"}
                ).status_code
                == 401
            )
            assert (
                restarted.get(
                    metrics_path, headers={"cookie": f"{COOKIE}={token}"}
                ).status_code
                == 401
            )
        # Existing public business flow remains real and independent.
        registered = business.post(
            "/auth/register", json={"username": "Synthetic User", "password": "Abc123"}
        )
        assert registered.status_code == 201
        logged_in = business.post(
            "/auth/login",
            json={"account": registered.json()["account"], "password": "Abc123"},
        )
        assert logged_in.status_code == 200
        assert (
            business.get(
                "/auth/session",
                headers={"authorization": f"Bearer {logged_in.json()['token']}"},
            ).status_code
            == 200
        )
    for path in tmp_path.iterdir():
        if path.is_file():
            assert new_password.encode() not in path.read_bytes()


def register_http_user(api, username="Same Tester"):
    password = "Abc123"
    registered = api.post(
        "/auth/register", json={"username": username, "password": password}
    )
    assert registered.status_code == 201, registered.text
    account = registered.json()["account"]
    logged_in = api.post("/auth/login", json={"account": account, "password": password})
    assert logged_in.status_code == 200, logged_in.text
    return account, {"Authorization": f"Bearer {logged_in.json()['token']}"}


def group_call(api, auth, operation, **body):
    path, request, response = REMOTE[operation]
    request.model_validate(body)
    result = api.post(path, json=body, headers=auth)
    assert result.status_code == 200, result.text
    response.model_validate(result.json())
    return result


def management_pages(api, path, model):
    results = []
    cursor = None
    while True:
        params = {"limit": 1}
        if cursor is not None:
            params["after"] = cursor
        response = api.get(path, params=params)
        assert response.status_code == 200, response.text
        parsed = model.model_validate(response.json())
        results.extend(parsed.items)
        if parsed.next_cursor is None:
            return results
        assert len(parsed.items) == 1
        assert cursor is None or parsed.next_cursor > cursor
        cursor = parsed.next_cursor


def test_real_cli_management_profiles_and_business_readback(tmp_path):
    env, admin_url, business_url = cli_environment(tmp_path)
    headers = {"origin": admin_url, "x-bb-admin": "1"}
    with (
        running("bb-server", env, business_url, tmp_path / "business.log") as business,
        running("bb-admin", env, admin_url, tmp_path / "admin.log") as admin,
    ):
        account, auth = register_http_user(business)
        peer, peer_auth = register_http_user(business)
        group = group_call(
            business, auth, "create_group", name="Same Group", operation_id="one"
        ).json()
        twin = group_call(
            business, auth, "create_group", name="Same Group", operation_id="two"
        ).json()
        number = group["group_number"]
        target = {"conversation": group["conversation"]}
        target_path = f"{PREFIX}/groups/{number}"
        user_path = f"{PREFIX}/users/{account}"
        group_call(business, peer_auth, "apply_to_group", **target)
        notices = group_call(business, auth, "list_notices").json()["items"]
        application = next(
            item for item in notices if item["type"] == "group_application"
        )
        action = next(
            item for item in application["actions"] if item["id"] == "approve"
        )
        group_call(
            business,
            auth,
            "execute_notice_action",
            notification_id=application["id"],
            action_id=action["id"],
        )

        assert business.get(PREFIX + "/users", headers=auth).status_code == 404
        assert admin.get(PREFIX + "/users", headers=auth).status_code == 401
        login = admin.post(
            PREFIX + "/login",
            json={"username": "admin", "password": "admin"},
            headers=headers,
        )
        assert login.status_code == 200
        headers["x-csrf-token"] = login.json()["csrf_token"]
        assert admin.get(PREFIX + "/users").status_code == 403
        password = "Synthetic-Profile-Test-123!"
        changed = admin.post(
            PREFIX + "/password",
            json={"old_password": "admin", "new_password": password},
            headers=headers,
        )
        assert changed.status_code == 204
        login = admin.post(
            PREFIX + "/login",
            json={"username": "admin", "password": password},
            headers=headers,
        )
        assert login.status_code == 200
        headers["x-csrf-token"] = login.json()["csrf_token"]

        assert admin.get(PREFIX + "/users", params={"limit": 101}).status_code == 422
        assert (
            admin.get(PREFIX + "/users", params={"after": "Same Tester"}).status_code
            == 422
        )
        users = management_pages(admin, PREFIX + "/users", AdminUserPage)
        assert [item.account for item in users] == sorted([account, peer])
        assert all(
            item.username == "Same Tester"
            and item.registered_at.endswith("Z")
            and item.last_spoke_at is None
            for item in users
        )
        group_rows = management_pages(admin, PREFIX + "/groups", AdminGroupPage)
        assert [item.group_number for item in group_rows] == sorted(
            [number, twin["group_number"]]
        )
        assert all(
            item.name == "Same Group"
            and item.creator.account == account
            and item.created_at.endswith("Z")
            and item.last_spoke_at is None
            for item in group_rows
        )
        members = management_pages(
            admin, target_path + "/members", AdminGroupMemberPage
        )
        assert {item.account: item.role for item in members} == {
            account: "owner",
            peer: "member",
        }
        assert all(item.username == "Same Tester" for item in members)

        message = SendMessage.model_validate(
            {
                **target,
                "client_nonce": "message-one",
                "content": [{"type": "text", "text": "Synthetic speaking time"}],
            }
        )
        sent = business.post(
            "/messages", json=message.model_dump(exclude_none=True), headers=auth
        )
        assert sent.status_code == 200, sent.text
        spoke_at = sent.json()["created_at"]
        before = group_call(business, peer_auth, "find_group", group_number=number)
        event_params = {"include_groups": "true"}
        event_head = business.get(
            "/events/head", params=event_params, headers=peer_auth
        )
        assert event_head.status_code == 200, event_head.text

        image = io.BytesIO()
        pixels = random.Random(23).randbytes(128 * 128 * 3)
        Image.frombytes("RGB", (128, 128), pixels).save(image, "PNG")
        image_value = {
            "base64": base64.b64encode(image.getvalue()).decode(),
            "mime_type": "image/png",
        }
        assert len(image_value["base64"]) > 16 * 1024
        user_edit = {"username": "  Updated Tester  ", "avatar": image_value}
        group_edit = {"name": "  Updated Group  ", "avatar": image_value}
        AdminUserEdit.model_validate(user_edit)
        AdminGroupEdit.model_validate(group_edit)
        assert admin.patch(user_path, json=user_edit).status_code == 403
        assert (
            admin.patch(
                user_path,
                json=user_edit,
                headers={**headers, "origin": "http://localhost"},
            ).status_code
            == 403
        )
        assert (
            admin.patch(
                user_path,
                json=user_edit,
                headers={**headers, "x-forwarded-for": "127.0.0.1"},
            ).status_code
            == 403
        )
        assert (
            admin.patch(
                user_path, json={**user_edit, "reset_avatar": True}, headers=headers
            ).status_code
            == 422
        )
        assert (
            admin.patch(
                user_path,
                json={
                    **user_edit,
                    "avatar": {**image_value, "mime_type": "image/jpeg"},
                },
                headers=headers,
            ).status_code
            == 415
        )
        assert (
            business.get(f"/users/{account}/profile", headers=auth).json()["username"]
            == "Same Tester"
        )
        oversized = {
            **user_edit,
            "avatar": {**image_value, "base64": "A" * (7 * 1024 * 1024)},
        }
        assert (
            admin.patch(user_path, json=oversized, headers=headers).status_code == 413
        )
        assert (
            admin.put(
                PREFIX + "/public-config",
                json={"domain": "x" * (17 * 1024)},
                headers=headers,
            ).status_code
            == 413
        )

        updated_user = admin.patch(user_path, json=user_edit, headers=headers)
        updated_group = admin.patch(target_path, json=group_edit, headers=headers)
        for response, name_field, name in (
            (updated_user, "username", "Updated Tester"),
            (updated_group, "name", "Updated Group"),
        ):
            assert response.status_code == 200, response.text
            updated = response.json()
            assert updated[name_field] == name and updated["last_spoke_at"] == spoke_at
            preview = admin.get(updated["avatar_url"])
            assert preview.status_code == 200
            assert preview.headers["cache-control"] == "no-store"
            assert preview.headers["content-type"] == "image/jpeg"

        profile = business.get(f"/users/{account}/profile", headers=peer_auth)
        assert profile.status_code == 200
        assert profile.json()["username"] == "Updated Tester"
        assert profile.json()["avatar_version"] == updated_user.json()["avatar_version"]
        after = group_call(business, peer_auth, "find_group", group_number=number)
        assert after.json()["name"] == "Updated Group"
        assert after.json()["avatar_version"] == updated_group.json()["avatar_version"]
        assert (
            before.headers[PROFILE_REVISION_HEADER]
            != after.headers[PROFILE_REVISION_HEADER]
        )
        for path in (profile.json()["avatar_url"], after.json()["avatar_url"]):
            image_response = business.get(path, headers=peer_auth)
            assert image_response.status_code == 200
            assert (
                Image.open(io.BytesIO(image_response.content)).convert("RGB").tobytes()
                == pixels
            )
        replay = business.get(
            "/events",
            params={**event_params, "after_event_id": event_head.json()["event_id"]},
            headers=peer_auth,
        )
        assert replay.status_code == 200
        rename = next(
            item
            for item in replay.json()["items"]
            if item["type"] == "message.available"
        )
        notice = business.get(f"/messages/{rename['message_id']}", headers=peer_auth)
        assert notice.status_code == 200, notice.text
        assert notice.json()["system"]["type"] == "group.renamed"
        assert (
            group_call(
                business, auth, "find_group", group_number=twin["group_number"]
            ).json()["name"]
            == "Same Group"
        )
        assert (
            business.get(f"/users/{peer}/profile", headers=auth).json()["username"]
            == "Same Tester"
        )

        # Force a storage failure after a rename and the new avatar were staged.
        gallery = Path(env["BB_AVATAR_DIRECTORY"]) / "groups"
        originals = {file.name for file in gallery.iterdir()}
        replay_head = replay.json()["next_event_id"]
        with connection(Path(env["BB_DATABASE_PATH"]), write=True) as db:
            db.execute(
                """CREATE TRIGGER fail_avatar BEFORE UPDATE OF avatar_path ON chat_groups
                BEGIN SELECT RAISE(ABORT,'synthetic write fault'); END"""
            )
        failed = admin.patch(
            target_path, json={**group_edit, "name": "Must Roll Back"}, headers=headers
        )
        assert failed.status_code == 503, failed.text
        original = group_call(business, peer_auth, "find_group", group_number=number)
        assert original.json() == after.json()
        assert (
            original.headers[PROFILE_REVISION_HEADER]
            == after.headers[PROFILE_REVISION_HEADER]
        )
        assert {file.name for file in gallery.iterdir()} == originals
        assert business.get(
            "/events/head", params=event_params, headers=peer_auth
        ).json() == {"event_id": replay_head}
