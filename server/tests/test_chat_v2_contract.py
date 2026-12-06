"""Shared wire checks, not proof the Dart service implements these semantics."""

import copy
import importlib.util
import json
from pathlib import Path

import pytest
from bb_auth_contract import chat_v2 as v2
from pydantic import TypeAdapter, ValidationError

ROOT = Path(__file__).parents[1] / "contract"
spec = importlib.util.spec_from_file_location(
    "export_chat_v2", ROOT / "export_chat_v2.py"
)
exporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exporter)
CASES = json.loads((ROOT / "chat-v2-cases.json").read_text())


def test_generated_contract_is_current_and_all_refs_resolve():
    document = json.loads((ROOT / "chat-v2-openapi.json").read_text())
    assert document == exporter.schema()
    assert CASES == exporter.fixtures()

    def visit(value):
        if isinstance(value, dict):
            if "$ref" in value:
                node = document
                for part in value["$ref"].removeprefix("#/").split("/"):
                    node = node[part]
            for child in value.values():
                visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)

    visit(document)
    assert len(document["paths"]) == len(v2.OPERATIONS)


@pytest.mark.parametrize("has_content", [False, True])
@pytest.mark.parametrize("has_message_id", [False, True])
def test_direct_discovery_preserves_fallback_preview_with_missed_marker(
    has_content, has_message_id
):
    row = CASES["outputs"]["list_conversations"]["result"]["items"][0]
    fallback = row["last_message"] if has_content else None
    data = {**row, "fallback_preview": fallback}
    model = v2.DirectConversationDiscovery
    assert "fallback_preview" not in model.model_validate(data).model_dump(mode="json")

    marker = {"position": row["latest_position"]}
    if has_message_id:
        marker["message_id"] = row["last_message"]["id"]
    data["missed_call_unread"] = marker
    output = model.model_validate(data).model_dump(mode="json")
    assert output["missed_call_unread"] == marker
    if fallback is None:
        assert output["fallback_preview"] is None
    else:
        assert output["fallback_preview"]["id"] == fallback["id"]
    assert "preview_message" not in output


@pytest.mark.parametrize("name", v2.VOICE_BUSINESS)
def test_voice_overlay_keeps_existing_route_and_consumer_contracts(name):
    document = exporter.schema()
    path, request, response, _, owner = v2.VOICE_BUSINESS[name]
    operation = document["x-bb-voice"]["paths"][path]["post"]
    assert owner and operation["security"] == [{"consumerOwner": []}]
    if path in document["paths"]:
        assert document["paths"][path]["post"]["operationId"] in (
            "events_read",
            "events_wait",
        )
    body = CASES["voice"]["inputs"][name]
    request.model_validate(body)
    response.model_validate(CASES["voice"]["outputs"][name])
    with pytest.raises(ValidationError):
        request.model_validate(
            {key: value for key, value in body.items() if key != "expected_identity"}
        )


@pytest.mark.parametrize("request_type", [v2.VoiceEventsRead, v2.VoiceEventsWait])
def test_voice_peer_selection_validates_each_pull_independently(request_type):
    voice = CASES["voice"]
    first = voice["inputs"]["voice_events_read"]
    switch = voice["peer_selection"]["switch_to_cathy"]["input"]
    cross = voice["inputs"]["voice_events_wait"]
    direct = {
        **switch,
        "peer_account": None,
        "conversation": voice["peer_selection"]["entries"][1]["event"]["conversation"],
    }
    direct_id = direct["conversation"]["id"]
    cross_id = cross["conversation"]["id"]
    baseline = {"expected_identity": first["expected_identity"], "include_calls": True}
    assert (
        v2.Subscribe.model_validate(
            {
                "expected_identity": first["expected_identity"],
                "peer_account": first["peer_account"],
            }
        ).peer_account
        == "10000002"
    )
    assert request_type.model_validate(first).peer_account == "10000002"
    assert request_type.model_validate(switch).peer_account == "10000003"
    assert request_type.model_validate(direct).conversation.id == direct_id
    assert (
        request_type.model_validate(
            {**baseline, "conversation": cross["conversation"]}
        ).conversation.id
        == cross_id
    )
    assert request_type.model_validate(baseline).peer_account is None

    for invalid in (
        {"peer_account": first["peer_account"], "conversation": direct["conversation"]},
        {"peer_account": first["expected_identity"]["account"]},
        {"conversation": {"type": "direct", "id": "dm:10000002:10000003"}},
        {"conversation": {"type": "group", "id": "group:" + "a" * 32}},
    ):
        with pytest.raises(ValidationError):
            request_type.model_validate({**baseline, **invalid})


def test_voice_peer_selection_fixtures_preserve_consumer_events_and_scanned_cursor():
    voice = CASES["voice"]
    fixtures = voice["peer_selection"]
    entries = {
        entry["cursor"]: v2.VoiceEventEntry.model_validate(entry).event
        for entry in fixtures["entries"]
    }
    first = entries[1]
    remote = entries[4]
    assert first.peer_account == fixtures["remote_account_collision"]
    assert remote.peer_account is None and remote.conversation.id.count(":") == 1
    with pytest.raises(ValidationError):
        v2.VoiceCallEvent.model_validate(
            {**remote.model_dump(), "peer_account": first.peer_account}
        )

    bob = v2.VoiceEventsRead.model_validate(
        voice["inputs"]["voice_events_read"]
    ).peer_account
    assert [
        cursor
        for cursor, event in entries.items()
        if isinstance(event, v2.VoiceCallEvent) and event.peer_account == bob
    ] == [1]

    switch = fixtures["switch_to_cathy"]
    peer = v2.VoiceEventsRead.model_validate(switch["input"]).peer_account
    matching = [
        cursor
        for cursor in switch["scanned_cursors"]
        if not isinstance(entries[cursor], v2.VoiceCallEvent)
        or entries[cursor].peer_account == peer
    ]
    assert matching == switch["returned_cursors"] == [2, 3]
    assert entries[3].type == "download.succeeded"
    assert switch["next_cursor"] == max(switch["scanned_cursors"]) > max(matching)

    wait = fixtures["wait_for_cross_server"]
    expected_conversation = v2.VoiceEventsWait.model_validate(
        voice["inputs"]["voice_events_wait"]
    ).conversation
    unmatched, matching = wait["scanned_cursors_by_page"]
    assert all(isinstance(entries[cursor], v2.VoiceCallEvent) for cursor in unmatched)
    assert all(
        entries[cursor].conversation != expected_conversation for cursor in unmatched
    )
    assert wait["continue_after_cursor"] == max(unmatched)
    reply = v2.Reply[v2.VoiceEventWait].model_validate(
        voice["outputs"]["voice_events_wait"]
    )
    assert reply.result.reason == "events"
    assert [entry.cursor for entry in reply.result.items] == matching == [3, 4]
    assert reply.result.items[0].event.type == "download.succeeded"
    assert reply.result.items[1].event.conversation == expected_conversation
    assert reply.result.next_cursor == 4


@pytest.mark.parametrize("name", v2.OPERATIONS)
def test_each_request_and_response_fixture(name):
    _, request, response, _, owner = v2.OPERATIONS[name]
    request.model_validate(CASES["inputs"][name])
    response.model_validate(CASES["outputs"][name])
    if name in v2.BUSINESS:
        assert owner
        assert "expected_identity" in request.model_json_schema()["required"]
        assert "consumer_session" not in request.model_fields
        value = copy.deepcopy(CASES["inputs"][name])
        value["expected_identity"]["token"] = "must-never-be-reflected"
        with pytest.raises(ValidationError) as failure:
            request.model_validate(value)
        assert "must-never-be-reflected" not in str(failure.value)


@pytest.mark.parametrize("case", CASES["invalid_inputs"], ids=lambda c: c["id"])
def test_invalid_fixture_rejected(case):
    with pytest.raises(ValidationError):
        v2.OPERATIONS[case["operation"]][1].model_validate(case["input"])


def test_identity_and_peer_are_separate_and_owner_is_not_in_payload():
    request = v2.Ack.model_validate(CASES["inputs"]["ack_messages"])
    assert request.account != request.expected_identity.account
    assert set(request.expected_identity.model_dump()) == {
        "account",
        "auth_generation",
        "consumer_id",
        "binding_revision",
    }
    TypeAdapter(v2.OwnerKey).validate_python(CASES["owner_header"]["value"])
    for value in ["consumer-A", "", "x" * 42, "x" * 44]:
        with pytest.raises(ValidationError):
            TypeAdapter(v2.OwnerKey).validate_python(value)


@pytest.mark.parametrize("name", v2.ERRORS)
def test_errors_have_no_binding_payload(name):
    body = CASES["errors"][name]["body"]
    v2.ErrorEnvelope.model_validate(body)
    assert set(body["error"]) == {"code", "message", "fields"}
    assert CASES["errors"][name]["status"] == v2.ERRORS[name][0]


def test_no_legacy_routes_or_migration_contract():
    assert all(path.startswith("/v2/") for path, *_ in v2.OPERATIONS.values())
    assert "migration_required" not in v2.ERRORS
    assert "migration" not in v2.Binding.model_fields
    assert "migration" not in v2.Consumption.model_fields
    assert all(item["status"] == 404 for item in CASES["retired_local_routes"])


def test_uncertain_is_not_terminal_failure_or_success():
    base = {"operation_id": "logical-1", "kind": "message", "status": "uncertain"}
    assert v2.Operation.model_validate(base).status == "uncertain"
    with pytest.raises(ValidationError):
        v2.Operation.model_validate({**base, "error_code": "timeout-is-not-terminal"})
    with pytest.raises(ValidationError):
        v2.Operation.model_validate({**base, "status": "succeeded"})
    with pytest.raises(ValidationError):
        v2.Operation.model_validate({**base, "status": "failed"})


def test_download_cannot_publish_path_before_success():
    pending = CASES["outputs"]["start_download"]["result"]
    with pytest.raises(ValidationError):
        v2.Download.model_validate({**pending, "actual_path": "/synthetic/not-yet"})
    with pytest.raises(ValidationError):
        v2.Download.model_validate({**pending, "status": "succeeded"})


def test_group_operations_share_the_remote_business_contract():
    from bb_auth_contract import group

    assert v2.GROUP_BUSINESS.keys() == group.REMOTE.keys()
    document = json.loads((ROOT / "chat-v2-group-openapi.json").read_text())
    assert document == exporter.schema(include_groups=True)
    for path, request, _, _, owner in v2.GROUP_BUSINESS.values():
        assert owner
        assert "expected_identity" in request.model_json_schema()["required"]
        assert document["paths"][path]["post"]["security"] == [{"consumerOwner": []}]


@pytest.mark.parametrize("action", ["publish", "update", "delete"])
def test_announcement_write_requires_bound_consumer_and_matching_action(action):
    name = f"{action}_group_announcement"
    path, request, _, _, _ = v2.OPERATIONS[name]
    data = copy.deepcopy(CASES["inputs"][name])
    data["command"]["action"] = "list"
    with pytest.raises(ValidationError):
        request.model_validate(data)

    for snapshot in ("chat-v2-openapi.json", "chat-v2-group-openapi.json"):
        document = json.loads((ROOT / snapshot).read_text())
        operation = document["paths"][path]["post"]
        assert operation["security"] == [{"consumerOwner": []}]
        assert "403" in operation["responses"]
        assert document["x-bb-errors"]["forbidden"]["status"] == 403


def test_recall_attempt_wire_fields_extend_confirmed_receipts_and_events():
    receipt = copy.deepcopy(CASES["outputs"]["recall_message"])
    receipt["result"].update(reedit_until=None, pending=True)
    assert v2.OPERATIONS["recall_message"][2].model_validate(receipt).result.pending
    event = copy.deepcopy(
        CASES["outputs"]["events_read"]["result"]["items"][0]["event"]
    )
    for key in ("peer_account", "position"):
        del event[key]
    event.update(
        type="message.recall_failed",
        message_id="message-1",
        error_code="recall_window_elapsed",
    )
    assert (
        TypeAdapter(v2.LocalEvent).validate_python(event).error_code
        == "recall_window_elapsed"
    )


def test_explicit_group_uses_existing_guarded_chat_tools():
    conversation = {"type": "group", "id": "group:" + "a" * 32}
    expected_identity = CASES["inputs"]["send_message"]["expected_identity"]
    v2.Read.model_validate(
        {"expected_identity": expected_identity, "conversation": conversation}
    )
    v2.Subscribe.model_validate(
        {"expected_identity": expected_identity, "conversation": conversation}
    )
    data = copy.deepcopy(CASES["inputs"]["send_message"])
    data["conversation"] = conversation
    with pytest.raises(ValidationError):
        v2.Send.model_validate(data)
    data.pop("target_account")
    assert v2.Send.model_validate(data).conversation.id == conversation["id"]
    data["conversation"]["id"] = expected_identity["account"]
    with pytest.raises(ValidationError):
        v2.Send.model_validate(data)


def test_wave_two_full_target_is_separate_from_owner_identity():
    payload = copy.deepcopy(CASES["inputs"]["send_message"])
    target_account = payload.pop("target_account")
    identity = payload["expected_identity"]
    ref = {"instance_id": "e" * 64, "user_id": "a" * 32}
    send = v2.Send.model_validate({**payload, "target_ref": ref})
    assert send.target_ref.model_dump() == ref
    assert send.expected_identity.model_dump() == identity
    with pytest.raises(ValidationError):
        v2.Send.model_validate(
            {**payload, "target_ref": ref, "target_account": target_account}
        )
    with pytest.raises(ValidationError):
        v2.ProfileView.model_validate(
            {"expected_identity": identity, "user_ref": ref, "account": target_account}
        )
    assert (
        "features"
        not in v2.Negotiated.model_validate(CASES["outputs"]["negotiate"]).model_dump()
    )


def test_v2_federated_direct_address_preserves_legacy_discovery_and_reads():
    identity = CASES["inputs"]["recall_message"]["expected_identity"]
    address = {"type": "direct", "id": "dm:" + "a" * 64}
    for name in ("recall_message", "read_messages", "get_context", "events_subscribe"):
        _, model, _, _, _ = v2.OPERATIONS[name]
        payload = {
            **CASES["inputs"][name],
            "expected_identity": identity,
            "conversation": address,
        }
        payload.pop("account", None)
        payload.pop("peer_account", None)
        payload.pop("discover", None)
        assert model.model_validate(payload).conversation.id == address["id"]
        for invalid in ("dm:" + "a" * 63, "dm:" + "A" * 64, "dm:10000002:10000001"):
            with pytest.raises(ValidationError):
                model.model_validate(
                    {**payload, "conversation": {"type": "direct", "id": invalid}}
                )
    legacy = v2.Read.model_validate(
        {
            "expected_identity": identity,
            "conversation": {"id": "dm:10000001:10000002"},
        }
    )
    assert legacy.conversation.type == "direct"
