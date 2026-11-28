import errno
import json
import os
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Event
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from public_fixture import FakeCloud, FakePlatform, FakeVerifier
from test_public_challenge import answer

from bb_server.admin import create_admin_app
from bb_server.public_challenge import InstanceVerifier
from bb_server.public_cloud import PublicFailure
from bb_server.public_runtime import PublicRuntime
from bb_server.public_store import PublicStore
from bb_server.storage import connection

ORIGIN = "http://127.0.0.1:9001"
BASE = "/admin/api"
MANUAL = BASE + "/public-config/verification"


@pytest.fixture
def api(tmp_path):
    path = tmp_path / "admin.db"
    runtime = PublicRuntime(
        path,
        business_port=8000,
        challenge_directory=tmp_path / "challenge",
        adapter=FakePlatform(tmp_path / "private"),
        cloud_factory=lambda token: FakeCloud(),
        verifier=FakeVerifier(),
    )
    ui = tmp_path / "dist"
    (ui / "assets").mkdir(parents=True)
    (ui / "index.html").write_text("<html>synthetic production build fixture</html>")
    (ui / "assets/app.js").write_text('console.log("fixture")')
    (tmp_path / "outside.txt").write_text("PRIVATE_FILE")
    (ui / "assets/leak.js").symlink_to(tmp_path / "outside.txt")
    with TestClient(
        create_admin_app(path, port=9001, public_runtime=runtime, ui_directory=ui),
        base_url=ORIGIN,
        client=("127.0.0.1", 12000),
    ) as client:
        headers = {"origin": ORIGIN, "x-bb-admin": "1"}
        session = client.post(
            BASE + "/login",
            json={"username": "admin", "password": "admin"},
            headers=headers,
        ).json()
        headers["x-csrf-token"] = session["csrf_token"]
        assert (
            client.post(
                BASE + "/password",
                json={"old_password": "admin", "new_password": "Synthetic-Secret-123"},
                headers=headers,
            ).status_code
            == 204
        )
        session = client.post(
            BASE + "/login",
            json={"username": "admin", "password": "Synthetic-Secret-123"},
            headers=headers,
        ).json()
        headers["x-csrf-token"] = session["csrf_token"]
        yield client, headers, runtime


def eventually(runtime, task_id, stage):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        result = runtime.store.get(task_id)
        if result.stage == stage:
            return result
        time.sleep(0.01)
    raise AssertionError(runtime.store.get(task_id))


def test_manual_verification_is_tokenless_and_persists_only_current_version(api):
    client, headers, runtime = api

    class Verifier:
        def verify(self, domain, *, distinguish_failures):
            assert distinguish_failures
            if domain == "bb.wrong.test":
                raise PublicFailure(
                    "public_target_mismatch", "synthetic remote response"
                )
            if domain == "bb.down.test":
                raise PublicFailure(
                    "public_dns_unavailable", "synthetic resolver failure"
                )

    runtime.verifier = Verifier()

    def unexpected(*args, **kwargs):
        pytest.fail("manual checks must not inspect Cloudflare or the platform")

    runtime.cloud_factory = unexpected
    runtime.adapter.inspect = unexpected
    assert client.get(MANUAL).json() == {
        "config_version": 0,
        "domain": None,
        "status": "not_checked",
        "checked_at": None,
    }
    assert (
        client.post(MANUAL, json={"expected_version": 0}, headers=headers).status_code
        == 409
    )
    for version, (domain, status) in enumerate(
        [
            ("bb.correct.test", "reachable"),
            ("bb.wrong.test", "target_mismatch"),
            ("bb.down.test", "failed"),
        ]
    ):
        saved = client.put(
            BASE + "/public-config",
            json={"expected_version": version, "domain": domain},
            headers=headers,
        )
        assert saved.status_code == 200
        assert saved.json()["active"] is None
        unset = {
            "config_version": version + 1,
            "domain": domain,
            "status": "not_checked",
            "checked_at": None,
        }
        assert client.get(MANUAL).json() == unset
        assert (
            client.post(
                MANUAL, json={"expected_version": version}, headers=headers
            ).status_code
            == 409
        )
        result = client.post(
            MANUAL, json={"expected_version": version + 1}, headers=headers
        )
        assert result.status_code == 200
        snapshot = result.json()
        assert time.time() - 10 < snapshot["checked_at"] <= time.time()
        assert snapshot == {
            **unset,
            "status": status,
            "checked_at": snapshot["checked_at"],
        }
        assert client.get(MANUAL).json() == snapshot
        restarted = PublicStore(runtime.store.path, time.time)
        restarted.migrate()
        assert (
            restarted.manual_verification(runtime.manual_target).model_dump()
            == snapshot
        )
        assert (
            restarted.manual_verification("another-business-target").model_dump()
            == unset
        )
    assert client.get(BASE + "/tasks/current").json() == {"task": None}


def test_manual_verification_rejects_caller_target_and_csrf_or_forwarding(api):
    client, headers, _ = api
    for field in ("domain", "url", "port", "management_token"):
        result = client.post(
            MANUAL, json={"expected_version": 0, field: "rejected"}, headers=headers
        )
        assert result.status_code == 422
        assert "rejected" not in result.text
    for invalid in (
        {"x-csrf-token": ""},
        {"origin": "https://example.test"},
        {"x-forwarded-for": "127.0.0.1"},
    ):
        assert (
            client.post(
                MANUAL, json={"expected_version": 0}, headers={**headers, **invalid}
            ).status_code
            == 403
        )


@pytest.mark.parametrize("previously_reachable", [False, True])
def test_manual_verification_records_unwritable_proof_directory(
    api, tmp_path, monkeypatch, previously_reachable
):
    client, headers, runtime = api
    domain = "bb.correct.test"
    request = {"expected_version": 1}
    saved = client.put(
        BASE + "/public-config",
        json={"expected_version": 0, "domain": domain},
        headers=headers,
    )
    assert saved.status_code == 200
    if previously_reachable:
        runtime.store.clock = lambda: 1000.0
        runtime.store.record_verification(
            1, runtime.manual_target, "reachable", auth=lambda db: None
        )
    assert client.get(MANUAL).json()["status"] == (
        "reachable" if previously_reachable else "not_checked"
    )

    directory = tmp_path / "challenge"

    def unexpected_connection(*args, **kwargs):
        pytest.fail("Challenge connections require a local proof file")

    runtime.verifier = InstanceVerifier(
        directory,
        8000,
        resolver=lambda *args, **options: answer("1.1.1.1"),
        local_connection=unexpected_connection,
        public_connection=unexpected_connection,
    )
    real_open = os.open

    def unwritable_proof(path, flags, *args, **kwargs):
        # Only inject EACCES when creating the proof. The management DB stays writable.
        if isinstance(path, Path) and path.parent == directory and flags & os.O_EXCL:
            raise PermissionError(errno.EACCES, "Challenge directory is not writable")
        return real_open(path, flags, *args, **kwargs)

    runtime.store.clock = lambda: 2000.0
    with monkeypatch.context() as patch:
        patch.setattr(os, "open", unwritable_proof)
        result = client.post(MANUAL, json=request, headers=headers)
    assert result.status_code == 200, result.text
    failed = {
        "config_version": 1,
        "domain": domain,
        "status": "failed",
        "checked_at": 2000.0,
    }
    assert result.json() == client.get(MANUAL).json() == failed
    restarted = PublicStore(runtime.store.path, time.time)
    restarted.migrate()
    assert restarted.manual_verification(runtime.manual_target).model_dump() == failed
    assert list(directory.iterdir()) == []
    assert client.get(BASE + "/tasks/current").json() == {"task": None}


def test_manual_verification_database_write_failure_preserves_previous_result(api):
    client, headers, runtime = api
    assert (
        client.put(
            BASE + "/public-config",
            json={"expected_version": 0, "domain": "bb.correct.test"},
            headers=headers,
        ).status_code
        == 200
    )
    prior = runtime.store.record_verification(
        1, runtime.manual_target, "reachable", auth=lambda db: None
    )
    with connection(runtime.store.path, write=True) as db:
        db.execute(
            "CREATE TRIGGER fail_verification_write BEFORE INSERT ON public_verification "
            "BEGIN SELECT RAISE(ABORT, 'injected write failure'); END"
        )

    class Verifier:
        def verify(self, domain, *, distinguish_failures):
            assert distinguish_failures
            raise PermissionError(errno.EACCES, "Challenge directory is not writable")

    runtime.verifier = Verifier()
    result = client.post(MANUAL, json={"expected_version": 1}, headers=headers)
    assert result.status_code == 503
    assert result.json()["error"]["code"] == "storage_unavailable"
    assert "injected write failure" not in result.text
    assert client.get(MANUAL).json() == prior.model_dump()


@pytest.mark.parametrize("invalidate_by", ["domain_save", "logout"])
def test_manual_verification_does_not_publish_after_version_or_session_changes(
    api, invalidate_by
):
    client, headers, runtime = api
    entered, release = Event(), Event()

    class Verifier:
        def verify(self, domain, *, distinguish_failures):
            entered.set()
            assert release.wait(5)

    runtime.verifier = Verifier()
    assert (
        client.put(
            BASE + "/public-config",
            json={"expected_version": 0, "domain": "bb.correct.test"},
            headers=headers,
        ).status_code
        == 200
    )

    def verify():
        return client.post(MANUAL, json={"expected_version": 1}, headers=headers)

    with ThreadPoolExecutor(max_workers=1) as executor:
        pending = executor.submit(verify)
        try:
            assert entered.wait(5)
            busy = verify()
            assert busy.status_code == 409
            assert busy.json()["error"]["code"] == "verification_busy"
            if invalidate_by == "domain_save":
                saved = client.put(
                    BASE + "/public-config",
                    json={"expected_version": 1, "domain": "bb.changed.test"},
                    headers=headers,
                )
                assert saved.status_code == 200
            else:
                assert (
                    client.post(BASE + "/logout", json={}, headers=headers).status_code
                    == 204
                )
        finally:
            release.set()
        result = pending.result(timeout=5)
    assert result.status_code == (409 if invalidate_by == "domain_save" else 401)
    latest = runtime.manual_verification()
    assert latest.status == "not_checked" and latest.checked_at is None
    assert latest.config_version == (2 if invalidate_by == "domain_save" else 1)


def test_actual_api_refresh_authorization_and_sse_replay(api):
    client, headers, runtime = api
    assert client.get(BASE + "/public-config").json() == {
        "version": 0,
        "domain": None,
        "active": None,
    }
    saved = client.put(
        BASE + "/public-config",
        json={"expected_version": 0, "domain": "bb.example.com"},
        headers=headers,
    )
    assert saved.status_code == 200
    task = client.post(
        BASE + "/probes",
        json={"expected_version": 1, "idempotency_key": str(uuid4())},
        headers=headers,
    )
    assert task.status_code == 202
    task_id = task.json()["task_id"]
    awaiting = eventually(runtime, task_id, "awaiting_authorization")
    current = client.get(BASE + "/tasks/current").json()["task"]
    assert current["task_id"] == task_id
    token = "synthetic-api-token-private"
    authorized = client.post(
        BASE + f"/tasks/{task_id}/authorization",
        json={"management_token": token},
        headers=headers,
    )
    assert authorized.status_code == 202
    assert authorized.json()["task_id"] == task_id
    terminal = eventually(runtime, task_id, "finished")
    stream = client.get(
        BASE + f"/tasks/{task_id}/events?after_seq=0",
        headers={"Last-Event-ID": str(awaiting.seq)},
    )
    assert stream.status_code == 200
    assert stream.headers["content-type"].startswith("text/event-stream")
    assert stream.headers["cache-control"] == "no-store"
    ids = [
        int(line[4:]) for line in stream.text.splitlines() if line.startswith("id: ")
    ]
    assert ids == list(range(awaiting.seq + 1, terminal.seq + 1))
    for line in stream.text.splitlines():
        if line.startswith("data: "):
            assert json.loads(line[6:])["task_id"] == task_id
    assert token not in stream.text
    assert token.encode() not in runtime.store.path.read_bytes()
    assert (
        client.post(
            BASE + f"/tasks/{task_id}/authorization",
            json={"management_token": token},
            headers=headers,
        ).status_code
        == 409
    )
    assert (
        client.post(
            BASE + f"/tasks/{uuid4()}/authorization",
            json={"management_token": token},
            headers=headers,
        ).status_code
        == 404
    )
    assert (
        client.get(
            BASE + f"/tasks/{task_id}/events", headers={"Last-Event-ID": "future"}
        ).status_code
        == 422
    )
    assert (
        client.get(BASE + f"/tasks/{task_id}/events?after_seq=999999").status_code
        == 409
    )


def test_static_mount_is_inside_management_boundary_and_never_masks_api(api):
    client, _, _ = api
    for route in ("/admin/", "/admin/home", "/admin/config"):
        result = client.get(route)
        assert result.status_code == 200 and "<html>" in result.text
        assert "default-src 'self'" in result.headers["content-security-policy"]
    assert client.get("/admin/assets/app.js").status_code == 200
    assert client.get("/admin/assets/missing.js").status_code == 404
    assert client.get("/admin/assets/leak.js").status_code == 404
    assert (
        "PRIVATE_FILE" not in client.get("/admin/assets/%2e%2e/%2e%2e/outside.txt").text
    )
    assert client.get("/admin/api/does-not-exist").status_code == 404
    assert "<html>" not in client.get("/admin/api/does-not-exist").text
    assert client.get("/admin/", headers={"Host": "attacker.test"}).status_code == 403
    assert (
        client.get("/admin/", headers={"X-Forwarded-For": "127.0.0.1"}).status_code
        == 403
    )


def test_revocation_rechecked_inside_configuration_write_transaction(api, monkeypatch):
    client, headers, runtime = api
    original = runtime.store.save

    def revoke_then_save(*args, **kwargs):
        with connection(runtime.store.path, write=True) as db:
            db.execute("DELETE FROM admin_sessions")
        return original(*args, **kwargs)

    monkeypatch.setattr(runtime.store, "save", revoke_then_save)
    result = client.put(
        BASE + "/public-config",
        json={"expected_version": 0, "domain": "bb.example.com"},
        headers=headers,
    )
    assert result.status_code == 401
    assert runtime.store.config().version == 0


def test_authorization_secret_validation_never_echoes_payload(api):
    client, headers, _ = api
    value = "PRIVATE" * 1000
    result = client.post(
        BASE + f"/tasks/{uuid4()}/authorization",
        json={"management_token": value},
        headers=headers,
    )
    assert result.status_code == 422
    assert value not in result.text
