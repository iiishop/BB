import json
from pathlib import Path

import pytest
from bb_auth_contract.federation import PUBLIC_PREFIX
from bb_auth_contract.federation_chat import PEER as CHAT_PEER
from bb_auth_contract.federation_chat import PEER_PREFIX as CHAT_PEER_PREFIX
from bb_auth_contract.federation_directory import PEER, PEER_PREFIX
from bb_auth_contract.federation_lifecycle import LIFECYCLE_PEER
from bb_auth_contract.federation_recovery import RECOVERY_PEER
from bb_auth_contract.space_federation import PEER as SPACE_PEER
from fastapi.testclient import TestClient
from test_profile import login

from bb_server.app import create_app

ROOT = Path(__file__).parents[1]
CASES = json.loads((ROOT / "contract/profile-cases.json").read_text(encoding="utf-8"))


@pytest.mark.parametrize(
    "case",
    [case for case in CASES if case["operation"] == "patch_profile"],
    ids=lambda case: case["id"],
)
def test_profile_shared_http_cases(tmp_path, case):
    with TestClient(create_app(tmp_path / "db")) as api:
        _, headers = login(api)
        response = api.patch("/me/profile", headers=headers, json=case["input"])
    if "status" in case:
        assert response.status_code == case["status"]
        assert case["field_code"] in [
            f["code"] for f in response.json()["error"]["fields"]
        ]
    else:
        assert response.status_code == 200
        for key, value in case["normalized"].items():
            assert response.json()[key] == value


def canonical_status_descriptions(schema):
    # HTTPStatus renamed these reason phrases in Python 3.13. Preserve every
    # other field and unexpected description so real contract drift still fails.
    for operations in schema["paths"].values():
        for operation in operations.values():
            for status, old, new in (
                ("422", "Unprocessable Entity", "Unprocessable Content"),
                ("413", "Request Entity Too Large", "Content Too Large"),
            ):
                response = operation.get("responses", {}).get(status, {})
                if response.get("description") == old:
                    response["description"] = new
    return schema


def test_status_normalization_preserves_contract_changes():
    responses = {
        "422": {
            "description": "Custom validation contract",
            "content": {"changed": True},
        },
        "413": {"description": "Custom upload limit"},
        "400": {"description": "Unprocessable Entity"},
    }
    schema = {"paths": {"/test": {"post": {"responses": responses}}}}
    expected = json.loads(json.dumps(schema))
    assert canonical_status_descriptions(schema) == expected


def test_openapi_snapshot_and_security_do_not_drift():
    from bb_auth_contract.announcements import PEER as ANNOUNCEMENT_PEER
    from bb_auth_contract.call_federation import PEER_OPERATIONS as CALL_PEER
    from bb_auth_contract.calls import PEER_PREFIX as CALL_PEER_PREFIX

    schema = create_app(Path("unused-schema-database")).openapi()
    expected = json.loads((ROOT / "openapi.json").read_text(encoding="utf-8"))
    assert canonical_status_descriptions(schema) == canonical_status_descriptions(
        expected
    )
    for route in ("invite", "invite-user"):
        responses = schema["paths"][f"/chat/app/calls/{route}"]["post"]["responses"]
        assert "call_local_heartbeat_stale" in responses["409"]["description"]
        assert "call_peer_offline" in responses["409"]["description"]
        assert responses["409"]["content"]["application/json"]["schema"] == {
            "$ref": "#/components/schemas/ErrorResponse"
        }
    models = schema["components"]["schemas"]
    for name in ("AppContact", "AppDirectoryUser"):
        model = models[name]
        assert model["properties"]["presence"]["enum"] == [
            "online",
            "offline",
            "unknown",
        ]
        ttl = model["properties"]["presence_ttl_seconds"]
        assert {"type": "integer", "minimum": 0, "maximum": 90} in ttl["anyOf"]
        assert "presence_ttl_seconds" not in model["required"]
    peer_routes = {
        PUBLIC_PREFIX + suffix for suffix in ("/proof", "/accept", "/rebind", "/unpair")
    }
    peer_routes.update(PEER_PREFIX + "/" + operation for operation in PEER)
    peer_routes.update(
        PUBLIC_PREFIX + "/space/" + operation for operation in SPACE_PEER
    )
    peer_routes.update(
        CHAT_PEER_PREFIX + "/" + operation
        for operation in CHAT_PEER | RECOVERY_PEER | LIFECYCLE_PEER | ANNOUNCEMENT_PEER
    )
    peer_routes.update(PUBLIC_PREFIX + "/" + CALL_PEER_PREFIX + op for op in CALL_PEER)
    assert peer_routes <= schema["paths"].keys()
    for path, operations in schema["paths"].items():
        if path in peer_routes:
            assert list(operations) == ["post"]
            assert operations["post"]["security"] == []
        elif path not in ("/auth/register", "/auth/login"):
            assert all(
                operation["security"] == [{"HTTPBearer": []}]
                for operation in operations.values()
            )
    assert (
        "account" not in schema["components"]["schemas"]["ProfilePatch"]["properties"]
    )
    assert (
        schema["components"]["schemas"]["ProfilePatch"]["additionalProperties"] is False
    )
