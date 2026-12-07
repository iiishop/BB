import sqlite3
from contextlib import closing

import pytest
from bb_auth_contract import chat_v2
from fastapi.testclient import TestClient

from bb_server import storage
from bb_server.app import create_app
from bb_server.schema_readiness import read_schema_status


def sign_in(api):
    password = "Abc123"
    account = api.post(
        "/auth/register",
        json={
            "username": "Schema probe",
            "password": password,
        },
    ).json()["account"]
    token = api.post(
        "/auth/login", json={"account": account, "password": password}
    ).json()["token"]
    return {"Authorization": f"Bearer {token}"}


def test_schema_status_is_ready_after_real_lifespan(tmp_path):
    with TestClient(create_app(tmp_path / "business.db")) as api:
        assert api.get(chat_v2.SERVER_READINESS_PATH).status_code == 401
        reply = api.get(chat_v2.SERVER_READINESS_PATH, headers=sign_in(api))
        assert reply.headers["cache-control"] == "no-store"
        assert reply.json() == {
            "bridge_contract_version": chat_v2.BRIDGE_CONTRACT_VERSION,
            "current_schema_version": storage.SCHEMA_VERSION,
            "expected_schema_version": storage.SCHEMA_VERSION,
            "state": "ready",
        }


def test_schema_auth_does_not_maintain_or_accept_expired_sessions(tmp_path):
    path = tmp_path / "business.db"
    now = 1_000_000
    with TestClient(create_app(path, clock=lambda: now)) as api:
        headers = sign_in(api)
        with closing(sqlite3.connect(path)) as db:
            db.execute("UPDATE sessions SET last_seen_at=?", (now - 91,))
            db.commit()
            assert (
                api.get(chat_v2.SERVER_READINESS_PATH, headers=headers).status_code
                == 200
            )
            assert db.execute(
                "SELECT status, offline_since FROM sessions"
            ).fetchone() == ("online", None)
            db.execute("UPDATE sessions SET last_seen_at=?", (now - 86400 - 91,))
            db.commit()
            assert (
                api.get(chat_v2.SERVER_READINESS_PATH, headers=headers).status_code
                == 401
            )
            assert db.execute("SELECT status FROM sessions").fetchone() == ("online",)


@pytest.mark.parametrize(
    ("difference", "state"), [(-1, "migration_pending"), (1, "schema_version_ahead")]
)
def test_schema_status_reports_committed_version_without_migrating(
    tmp_path, difference, state
):
    path = tmp_path / "business.db"
    app = create_app(path)
    with TestClient(app) as api:
        headers = sign_in(api)
        version = storage.SCHEMA_VERSION + difference
        with closing(sqlite3.connect(path)) as db:
            db.execute(f"PRAGMA user_version={version}")
            assert (
                api.get(chat_v2.SERVER_READINESS_PATH, headers=headers).json()["state"]
                == state
            )
            assert db.execute("PRAGMA user_version").fetchone() == (version,)
            # A separately committed version change is observed without an app reload.
            db.execute(f"PRAGMA user_version={storage.SCHEMA_VERSION}")
            assert (
                api.get(chat_v2.SERVER_READINESS_PATH, headers=headers).json()["state"]
                == "ready"
            )


def test_schema_status_waits_for_sqlite_and_never_creates_missing_database(tmp_path):
    path = tmp_path / "business.db"
    response = read_schema_status(path, migrating=False)
    assert response.state == "storage_unavailable"
    assert response.current_schema_version is None
    assert not path.exists()

    assert read_schema_status(path, migrating=True).state == "migration_in_progress"
    with closing(sqlite3.connect(path)) as db:
        db.execute("BEGIN EXCLUSIVE")
        db.execute(f"PRAGMA user_version={storage.SCHEMA_VERSION}")
        assert read_schema_status(path, migrating=False).state == "storage_busy"
        db.commit()
        assert read_schema_status(path, migrating=False).state == "ready"


def test_local_status_advertises_readiness_opt_in_and_legacy_result():
    _, request, response, _, _ = chat_v2.BOOTSTRAP["status"]
    assert not request.model_validate({}).include_server_readiness
    assert request.model_validate(
        {"include_server_readiness": True}
    ).include_server_readiness
    legacy = response.model_validate({"protocol_version": 2, "auth": None})
    assert "server_readiness" not in legacy.model_fields_set
    advertised = response.model_validate(
        {
            "protocol_version": 2,
            "auth": None,
            "server_readiness": None,
        }
    )
    assert "server_readiness" in advertised.model_fields_set
    assert advertised.server_readiness is None
    assert (
        chat_v2.Negotiate.model_validate(
            {
                "supported_versions": [2],
                "want_features": ["server_readiness", "a_future_feature"],
            }
        ).want_features[-1]
        == "a_future_feature"
    )
