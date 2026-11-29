"""Isolated main, locked builds, real business children and authenticated control."""

import io
import sqlite3
import subprocess
import tarfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from threading import Event

import httpx
import pytest
from bb_auth_contract.admin import COOKIE, PREFIX
from bb_auth_contract.federation import ADMIN_PREFIX as FEDERATION
from fastapi.testclient import TestClient
from PIL import Image
from test_admin_http import free_port
from test_chat import send

from bb_server.admin import create_admin_app
from bb_server.admin_profiles import AdminProfiles
from bb_server.storage import SCHEMA_VERSION
from bb_server.update_data import BusinessData
from bb_server.update_process import BusinessProcess
from bb_server.update_runtime import UpdateRuntime
from bb_server.update_source import MainSource
from bb_server.update_store import UpdateStore

UPDATES = PREFIX + "/updates"
ORIGIN = "http://127.0.0.1:9001"
HEADERS = {"origin": ORIGIN, "x-bb-admin": "1"}
NEW_PASSWORD = "Synthetic-Update-Pass-123!"


def test_update_runtime_reserves_business_sqlite_sidecars(tmp_path):
    settings = {
        "BB_DATABASE_PATH": str(tmp_path / "business.db"),
        "BB_AVATAR_DIRECTORY": str(tmp_path / "avatars"),
        "BB_MEDIA_DIRECTORY": str(tmp_path / "media"),
        "BB_HOST": "127.0.0.1",
        "BB_PORT": "8000",
    }
    with pytest.raises(ValueError, match="locations must be distinct"):
        UpdateRuntime(tmp_path / "business.db-wal", tmp_path / "update", settings, None)


def git(directory, *args):
    return subprocess.check_output(
        [
            "git",
            "-C",
            str(directory),
            "-c",
            "user.name=BB Test",
            "-c",
            "user.email=bb-test@example.invalid",
            *args,
        ],
        stderr=subprocess.PIPE,
    )


@pytest.fixture(scope="module")
def server_tree():
    project = Path(__file__).resolve().parents[2]
    return git(project, "archive", "HEAD", "server")


@pytest.fixture
def installation(tmp_path, server_tree):
    remote = tmp_path / "remote"
    remote.mkdir()
    with tarfile.open(fileobj=io.BytesIO(server_tree)) as archive:
        archive.extractall(remote, filter="data")
    git(remote, "init", "--initial-branch=main", "--template=")
    base = commit(remote, "Synthetic base")
    root = tmp_path / "private-update"
    admin_db = tmp_path / "admin.db"
    settings = {
        "BB_DATABASE_PATH": str(tmp_path / "business.db"),
        "BB_AVATAR_DIRECTORY": str(tmp_path / "avatars"),
        "BB_MEDIA_DIRECTORY": str(tmp_path / "media"),
        "BB_HOST": "127.0.0.1",
        "BB_PORT": str(free_port()),
    }
    return remote, root, admin_db, settings, base


def commit(remote, message):
    git(remote, "add", ".")
    git(remote, "commit", "--no-gpg-sign", "-m", message)
    return git(remote, "rev-parse", "HEAD").decode().strip()


def open_admin(installation):
    remote, root, admin_db, settings, base = installation
    source = MainSource(root, remote=remote.as_uri())
    runtime = UpdateRuntime(admin_db, root, settings, base, source=source)
    profiles = AdminProfiles(
        Path(settings["BB_DATABASE_PATH"]),
        Path(settings["BB_AVATAR_DIRECTORY"]),
        time.time,
    )
    app = create_admin_app(
        admin_db,
        port=9001,
        update_runtime=runtime,
        business_profiles=profiles,
        business_database=profiles.path,
        business_port=int(settings["BB_PORT"]),
    )
    return TestClient(app, base_url=ORIGIN, client=("127.0.0.1", 50000))


def status(admin, predicate, installation):
    pending = {"queued", "deploying"}
    deadline = time.monotonic() + 45
    log = installation[1] / "business.log"
    while time.monotonic() < deadline:
        response = admin.get(UPDATES + "/current")
        assert response.status_code == 200
        current = response.json()
        if predicate(current, pending):
            return current
        time.sleep(0.04)
    pytest.fail(
        f"Timed out at {current}; child log: {log.read_text() if log.exists() else ''}"
    )


def login(admin):
    body = {"username": "admin", "password": "admin"}
    initial = admin.post(PREFIX + "/login", headers=HEADERS, json=body)
    assert initial.status_code == 200
    csrf = {"x-csrf-token": initial.json()["csrf_token"]}
    assert (
        admin.post(UPDATES + "/check", headers={**HEADERS, **csrf}, json={}).status_code
        == 403
    )
    changed = admin.post(
        PREFIX + "/password",
        headers={**HEADERS, **csrf},
        json={"old_password": "admin", "new_password": NEW_PASSWORD},
    )
    assert changed.status_code == 204
    signed_in = admin.post(
        PREFIX + "/login", headers=HEADERS, json={**body, "password": NEW_PASSWORD}
    )
    assert signed_in.status_code == 200
    return {**HEADERS, "x-csrf-token": signed_in.json()["csrf_token"]}


def check(admin, headers):
    response = admin.post(UPDATES + "/check", headers=headers, json={})
    assert response.status_code == 200, response.text
    return response.json()


def business_client(installation):
    settings = installation[3]
    return httpx.Client(
        base_url=f"http://127.0.0.1:{settings['BB_PORT']}",
        trust_env=False,
        timeout=5,
    )


def version(remote, label):
    app = remote / "server/src/bb_server/app.py"
    code = app.read_text()
    index = code.index("    install_challenge_route(app, directory_for(path), clock)")
    code = (
        code[:index]
        + (
            '    @app.get("/_isolated_version")\n'
            "    def isolated_version():\n"
            f"        return {label!r}\n\n"
        )
        + code[index:]
    )
    app.write_text(code)
    return commit(remote, "Synthetic " + label)


def record(api):
    accounts = []
    for name in ("Update Alice", "Update Bob"):
        account = api.post(
            "/auth/register", json={"username": name, "password": "Abc123"}
        ).json()["account"]
        token = api.post(
            "/auth/login", json={"account": account, "password": "Abc123"}
        ).json()["token"]
        accounts.append((account, {"authorization": "Bearer " + token}))
    alice, bob = accounts
    image = io.BytesIO()
    Image.new("RGB", (5, 5), "red").save(image, format="PNG")
    file = ("test.png", image.getvalue(), "image/png")
    upload = api.post(
        "/media",
        headers=alice[1],
        data={"target_account": bob[0]},
        files={"file": file},
    )
    assert upload.status_code == 200
    media = "/media/" + upload.json()["media_id"]
    avatar = api.post("/me/avatar", headers=alice[1], files={"file": file})
    assert avatar.status_code == 200, avatar.text
    avatar_path = "/avatars/" + alice[0] + ".png"
    message = send(api, alice, bob, "before-update", "accepted before restart").json()
    return (
        alice,
        bob,
        media,
        api.get(avatar_path, headers=bob[1]).content,
        message,
        image.getvalue(),
    )


def readback(api, recorded):
    alice, bob, media, avatar, message, image = recorded
    assert api.get("/auth/session", headers=alice[1]).json()["account"] == alice[0]
    assert (
        api.get("/operations/before-update", headers=alice[1]).json()["message"]
        == message
    )
    assert api.get(media, headers=bob[1]).content == image
    assert api.get("/avatars/" + alice[0] + ".png", headers=bob[1]).content == avatar


def confirm(admin, headers, plan):
    payload = {
        "plan_id": plan["plan_id"],
        "target_sha": plan["target_sha"],
        "confirmed": True,
    }
    accepted = admin.post(UPDATES, headers=headers, json=payload)
    assert accepted.status_code == 202, accepted.text
    return payload


def terminal(admin, installation):
    return status(
        admin, lambda s, p: s["task"] and s["task"]["state"] not in p, installation
    )


def interrupt_after_release(
    monkeypatch, installation, recorded, ending, *, committed=False
):
    """Lose the final status write after a client received a real committed result."""
    accepted = []
    advance = UpdateStore.advance

    def interrupt(store, row, state, phase, issue=None, *, active=None):
        if state == ending and not accepted:
            alice, bob = recorded[:2]
            with business_client(installation) as api:
                accepted.append(
                    send(api, alice, bob, "after-release").raise_for_status().json()
                )
            if committed:
                advance(store, row, state, phase, issue, active=active)
            raise OSError("Synthetic lost terminal update")
        return advance(store, row, state, phase, issue, active=active)

    monkeypatch.setattr(UpdateStore, "advance", interrupt)
    return accepted


def read_after_release(api, recorded, accepted):
    assert len(accepted) == 1
    response = api.get("/operations/after-release", headers=recorded[0][1])
    assert response.status_code == 200 and response.json()["message"] == accepted[0]


def test_profile_edit_drains_before_snapshot_and_survives_rollback(
    installation, monkeypatch
):
    remote, _, _, _, base = installation
    prepared, editing, snapshotted = Event(), Event(), Event()
    cutover, finish_edit, start_candidate = Event(), Event(), Event()
    prepare, edit, snapshot = (
        MainSource.prepare,
        AdminProfiles.edit_user,
        BusinessData.snapshot,
    )

    def pause_after_prepare(source, sha):
        checkout = prepare(source, sha)
        prepared.set()
        assert cutover.wait(20)
        return checkout

    def pause_edit(profiles, *args):
        editing.set()
        assert finish_edit.wait(20)
        return edit(profiles, *args)

    def pause_after_snapshot(data, directory):
        snapshot(data, directory)
        snapshotted.set()
        assert start_candidate.wait(20)

    with open_admin(installation) as admin, business_client(installation) as business:
        headers = login(admin)
        status(admin, lambda s, _: s["running_sha"] == base, installation)
        federation_before = admin.get(FEDERATION).raise_for_status().json()
        recorded = record(business)
        alice = recorded[0]
        users_path = PREFIX + "/users"
        edit_path = f"{users_path}/{alice[0]}"
        source = remote / "server/src/bb_server/app.py"
        code = source.read_text()
        startup = "        cleanup_sessions(path, clock())"
        assert startup in code
        source.write_text(
            code.replace(
                startup,
                "        federation.store.path.write_bytes(b'Failed state conversion')\n"
                "        raise RuntimeError('Synthetic startup failure')",
                1,
            )
        )
        target = commit(remote, "Synthetic startup fault")
        monkeypatch.setattr(MainSource, "prepare", pause_after_prepare)
        monkeypatch.setattr(AdminProfiles, "edit_user", pause_edit)
        monkeypatch.setattr(BusinessData, "snapshot", pause_after_snapshot)
        plan = check(admin, headers)["plan"]
        assert plan["target_sha"] == target
        confirm(admin, headers, plan)
        with ThreadPoolExecutor(max_workers=1) as pool:
            try:
                assert prepared.wait(30)
                saved = pool.submit(
                    admin.patch,
                    edit_path,
                    headers=headers,
                    json={"username": "Before cutover"},
                )
                assert editing.wait(10)
                cutover.set()
                deadline = time.monotonic() + 10
                while (listing := admin.get(users_path)).status_code == 200:
                    assert time.monotonic() < deadline, "Profile access was not drained"
                    time.sleep(0.04)
                assert listing.status_code == 503
                assert listing.json()["error"]["code"] == "business_unavailable"
                assert not snapshotted.is_set()
                finish_edit.set()
                assert (
                    saved.result(timeout=10).raise_for_status().json()["username"]
                    == "Before cutover"
                )
                assert snapshotted.wait(10)
                rejected = admin.patch(
                    edit_path, headers=headers, json={"username": "During cutover"}
                )
                assert rejected.status_code == 503
                assert rejected.json()["error"]["code"] == "business_unavailable"
                federation_during = admin.get(FEDERATION)
                assert federation_during.status_code == 503
                assert (
                    federation_during.json()["error"]["code"] == "business_unavailable"
                )
            finally:
                finish_edit.set()
                cutover.set()
                start_candidate.set()

        assert terminal(admin, installation)["task"]["state"] == "rolled_back"
        assert admin.get(FEDERATION).raise_for_status().json() == federation_before
        profiles = admin.get(users_path).raise_for_status().json()["items"]
        assert (
            next(user for user in profiles if user["account"] == alice[0])["username"]
            == "Before cutover"
        )
        profile = business.get(
            f"/users/{alice[0]}/profile", headers=alice[1]
        ).raise_for_status()
        assert profile.json()["username"] == "Before cutover"
        readback(business, recorded)


@pytest.mark.parametrize(
    "committed", [False, True], ids=["write_failed", "receipt_lost"]
)
def test_main_comparison_and_pinned_deployment(installation, monkeypatch, committed):
    remote, root, _, _, base = installation
    with open_admin(installation) as admin, business_client(installation) as business:
        assert admin.get(UPDATES + "/current").status_code == 401
        headers = login(admin)
        status(admin, lambda s, _: s["running_sha"] == base, installation)
        assert check(admin, headers) == {
            "state": "up_to_date",
            "running_sha": base,
            "main_sha": base,
            "plan": None,
        }
        assert business.get(UPDATES + "/current").status_code == 404
        assert business.get("/_isolated_version").status_code == 404
        recorded = record(business)
        accepted = interrupt_after_release(
            monkeypatch, installation, recorded, "succeeded", committed=committed
        )
        # No stale result may mask an unreachable remote or an untrusted local source.
        unavailable = remote.with_name("remote-offline")
        remote.rename(unavailable)
        assert check(admin, headers)["state"] == "remote_unreachable"
        unavailable.rename(remote)
        tracked = root / f"source-{base}" / "server/README.md"
        original = tracked.read_bytes()
        tracked.write_bytes(original + b"\nLocal edit\n")
        assert check(admin, headers)["state"] == "local_modified"
        tracked.write_bytes(original)
        unrelated = (
            git(remote, "commit-tree", "HEAD^{tree}", "-m", "Unrelated main")
            .decode()
            .strip()
        )
        git(remote, "update-ref", "refs/heads/main", unrelated, base)
        assert check(admin, headers)["state"] == "local_diverged"
        git(remote, "update-ref", "refs/heads/main", base, unrelated)
        target = version(remote, "selected")
        checked = check(admin, headers)
        assert checked["state"] == "available"
        assert checked["plan"]["running_sha"] == base
        assert checked["main_sha"] == checked["plan"]["target_sha"] == target
        later = version(remote, "later")
        assert admin.get(UPDATES + "/current").json()["task"] is None
        assert business.get("/_isolated_version").status_code == 404
        plan_id = checked["plan"]["plan_id"]
        payload = {"plan_id": plan_id, "target_sha": target, "confirmed": True}
        assert (
            admin.post(
                UPDATES, headers=headers, json={**payload, "target_sha": later}
            ).status_code
            == 409
        )
        assert (
            admin.post(
                UPDATES, headers=headers, json={**payload, "confirmed": 1}
            ).status_code
            == 422
        )
        assert (
            admin.post(
                UPDATES, headers=headers, json={**payload, "repository": str(remote)}
            ).status_code
            == 422
        )
        assert admin.post(UPDATES, headers=HEADERS, json=payload).status_code == 403
        confirm(admin, headers, checked["plan"])
        duplicate = admin.post(UPDATES, headers=headers, json=payload)
        assert duplicate.status_code == 202 and duplicate.json()["plan_id"] == plan_id
        result = status(
            admin,
            lambda s, pending: (
                s["task"]["state"] not in pending and not any(root.glob("rollback-*"))
            ),
            installation,
        )
        assert (
            result["task"]["state"] == "succeeded" and result["running_sha"] == target
        )
        assert business.get("/_isolated_version").json() == "selected"
        readback(business, recorded)
        read_after_release(business, recorded, accepted)
        assert check(admin, headers)["plan"]["target_sha"] == later
        assert (
            admin.post(UPDATES, headers=headers, json=payload).json() == result["task"]
        )


@pytest.mark.parametrize(
    "failure", ["migration", "startup", "unreadable", "unreadable_cold_retry"]
)
def test_failed_update_recovers_config_sessions_and_received_data(
    installation, failure, monkeypatch
):
    remote, root, _, settings, base = installation
    business_db = Path(settings["BB_DATABASE_PATH"])
    cold_retry = failure == "unreadable_cold_retry"
    interrupted = False
    replace = Path.replace

    def interrupt_restore(staged, destination):
        nonlocal interrupted
        if destination == business_db and not interrupted:
            with closing(sqlite3.connect(staged)) as db:
                assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
            interrupted = True
            raise OSError(
                "Synthetic interruption before replacing the business database"
            )
        return replace(staged, destination)

    if cold_retry:
        monkeypatch.setattr(Path, "replace", interrupt_restore)

    with open_admin(installation) as admin, business_client(installation) as business:
        headers = login(admin)
        status(admin, lambda s, _: s["running_sha"] == base, installation)
        recorded = record(business)
        accepted = (
            None
            if cold_retry
            else interrupt_after_release(
                monkeypatch, installation, recorded, "rolled_back"
            )
        )
        config_path = PREFIX + "/public-config"
        saved = admin.put(
            config_path,
            headers=headers,
            json={"expected_version": 0, "domain": "bb.isolated.example"},
        )
        assert saved.status_code == 200
        cookie = admin.cookies.get(COOKIE)
        if failure == "migration":
            source = remote / "server/src/bb_server/storage.py"
            code = source.read_text()
            version = f"SCHEMA_VERSION = {SCHEMA_VERSION}"
            migration_list_end = "        ]:\n"
            assert code.count(version) == code.count(migration_list_end) == 1
            source.write_text(
                code.replace(
                    version, f"SCHEMA_VERSION = {SCHEMA_VERSION + 1}", 1
                ).replace(
                    migration_list_end,
                    f'            ({SCHEMA_VERSION + 1}, "isolated_failure.sql"),\n'
                    + migration_list_end,
                    1,
                )
            )
            (source.parent / "migrations/isolated_failure.sql").write_text(
                "DELETE FROM sessions; INVALID MIGRATION;"
            )
        elif failure == "startup":
            source = remote / "server/src/bb_server/app.py"
            source.write_text(
                source.read_text().replace(
                    "        cleanup_sessions(path, clock())",
                    "        with sqlite3.connect(path) as db:\n"
                    "            db.execute('DELETE FROM sessions')\n"
                    "            db.execute('DELETE FROM messages')\n"
                    "        for folder in (avatars, media_root):\n"
                    "            for entry in folder.rglob('*'):\n"
                    "                if entry.is_file():\n"
                    "                    entry.unlink()\n"
                    "        raise RuntimeError('Synthetic startup failure')",
                    1,
                )
            )
        else:
            source = remote / "server/src/bb_server/app.py"
            code = source.read_text()
            startup = "        cleanup_sessions(path, clock())"
            assert startup in code
            source.write_text(
                code.replace(
                    startup,
                    "        path.write_bytes(b'Incomplete database conversion' * 200)\n"
                    "        for suffix in ('-journal', '-wal', '-shm'):\n"
                    "            path.with_name(path.name + suffix).write_bytes(b'stale')\n"
                    "        raise RuntimeError('Interrupted database conversion')",
                    1,
                )
            )
        target = commit(remote, "Synthetic " + failure + " fault")
        checked = check(admin, headers)
        assert checked["plan"]["target_sha"] == target
        payload = confirm(admin, headers, checked["plan"])
        result = terminal(admin, installation)
        if cold_retry:
            assert result["task"]["state"] == "recovery_required"
            assert result["running_sha"] is None
            assert interrupted
            snapshot = next(root.glob("rollback-*/business.db"))
            with closing(
                sqlite3.connect(snapshot.as_uri() + "?mode=ro", uri=True)
            ) as db:
                assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
                assert db.execute("SELECT count(*) FROM messages").fetchone()[0] > 0
        else:
            assert result["task"]["state"] == "rolled_back", result
            assert result["running_sha"] == base
            assert result["task"]["issue_code"] == "startup_failed"
            readback(business, recorded)
    released = []
    if cold_retry:
        accepted = interrupt_after_release(
            monkeypatch, installation, recorded, "rolled_back"
        )
        release = BusinessProcess.release

        def observe_release(process):
            release(process)
            released.append(process)

        monkeypatch.setattr(BusinessProcess, "release", observe_release)
    with (
        open_admin(installation) as restarted,
        business_client(installation) as business,
    ):
        restarted.cookies.set(COOKIE, cookie, path="/admin")
        assert (
            restarted.get(PREFIX + "/session").json()["csrf_token"]
            == headers["x-csrf-token"]
        )
        assert restarted.get(config_path).json() == saved.json()
        recovered = status(
            restarted,
            lambda s, _: (
                s["running_sha"] == base and s["task"]["state"] == "rolled_back"
            ),
            installation,
        )
        if not cold_retry:
            assert recovered == result
        else:
            assert len(released) == 1 and released[0].running
            assert check(restarted, headers)["plan"]["target_sha"] == target
        assert (
            restarted.post(UPDATES, headers=headers, json=payload).json()
            == recovered["task"]
        )
        readback(business, recorded)
        read_after_release(business, recorded, accepted)
        with closing(sqlite3.connect(business_db)) as db:
            assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert not any(
            business_db.with_name(business_db.name + suffix).exists()
            for suffix in ("-journal", "-wal", "-shm")
        )
