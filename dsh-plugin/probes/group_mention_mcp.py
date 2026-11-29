"""Exercise inline mentions through MCP stdio, standalone Dart, FastAPI and Flutter on Linux."""

import asyncio
import json
import os
import sqlite3
import subprocess
import sys
from contextlib import closing
from datetime import timedelta

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from space_live import REPO, Live

PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
EXACT_TEXT = "请 @小林 看图，@小陈 回一下"


def private_json(path, payload):
    with os.fdopen(
        os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w"
    ) as out:
        json.dump(payload, out)


def synthetic_group(live):
    accounts = [
        live.register(name)
        for name in ("Sender", "Member Lin", "Member Chen", "Bystander")
    ]
    owner, lin, chen, bystander = accounts
    # The account schema requires at least three code points. Seed the exact
    # two-character acceptance names through this fixture connection only.
    with closing(sqlite3.connect(live.root / "db")) as db, db:
        db.execute("PRAGMA ignore_check_constraints=ON")
        db.executemany(
            "UPDATE users SET username=? WHERE account=?",
            [("小林", lin), ("小陈", chen), ("小林", bystander)],
        )
    auth = {}
    for account in accounts:
        login = live.post(
            "/auth/login", {"account": account, "password": "Abc123"}, api=True
        )
        auth[account] = {"Authorization": "Bearer " + login["token"]}
    group = live.post(
        "/chat/groups/create",
        {
            "name": "Inline mention test",
            "operation_id": "create",
            "invitees": accounts[1:],
        },
        api=True,
        headers=auth[owner],
    )["conversation"]
    for member in accounts[1:]:
        (notice,) = live.post(
            "/chat/notices/list", {"filter": "pending"}, api=True, headers=auth[member]
        )["items"]
        live.post(
            "/chat/notices/execute_action",
            {"notification_id": notice["id"], "action_id": "accept"},
            api=True,
            headers=auth[member],
        )
    return group, accounts, auth


def text(value):
    return {"type": "text", "text": value}


def mention(account):
    return {"type": "mention", "account": account}


def span(part_index, start, end, account):
    return {"part_index": part_index, "start": start, "end": end, "account": account}


async def send_from_mcp(live, group, accounts, auth):
    owner, lin, chen, bystander = accounts
    live.login(owner)
    binding = live.root / "mcp.json"
    private_json(binding, {"owner_key": live.owner, "identity": live.identity})
    params = StdioServerParameters(
        command=sys.executable,
        args=["-m", "bb_dsh_plugin"],
        cwd=str(live.root),
        env={"BB_CLIENT_BASE_URL": live.local, "BB_CONSUMER_STATE_FILE": str(binding)},
    )

    def alerts(account):
        response = live.post(
            "/chat/mentions/list",
            {"conversation_id": group["id"]},
            api=True,
            headers=auth[account],
        )
        return [item["message_id"] for item in response["items"]]

    async with (
        stdio_client(params) as (reader, writer),
        ClientSession(
            reader, writer, read_timeout_seconds=timedelta(seconds=30)
        ) as mcp,
    ):
        await mcp.initialize()

        async def call(tool, args):
            response = await mcp.call_tool(tool, args)
            assert not response.isError, response.structuredContent
            return response.structuredContent

        (tool,) = (
            tool
            for tool in (await mcp.list_tools()).tools
            if tool.name == "send_group_mention"
        )
        schema = tool.inputSchema
        assert set(schema["properties"]) == {
            "conversation", "operation_id", "content", "body_format"
        }
        assert set(
            schema["properties"]["content"]["items"]["discriminator"]["mapping"]
        ) == {"text", "mention", "image"}
        assert (
            schema["properties"]["content"]["contains"]["properties"]["type"]["const"]
            == "mention"
        )
        members = (await call("list_group_members", {"conversation": group}))["items"]
        assert {row["account"]: row["username"] for row in members} == {
            owner: "Sender",
            lin: "小林",
            chen: "小陈",
            bystander: "小林",
        }
        first_args = {
            "conversation": group,
            "operation_id": "inline-first",
            "body_format": None,
            "content": [
                text("请 "),
                mention(lin),
                text(" 看图，"),
                mention(chen),
                text(" 回一下"),
            ],
        }
        legacy = await mcp.call_tool(
            "send_group_mention",
            {**first_args, "mentioned_accounts": [lin], "content": [text("@小林")]},
        )
        assert legacy.isError and legacy.structuredContent["status"] == 422
        no_inline = await mcp.call_tool(
            "send_group_mention", {**first_args, "content": [text("@小林")]}
        )
        assert no_inline.isError and no_inline.structuredContent["status"] == 422
        first = await call("send_group_mention", first_args)
        assert first["content"] == [text(EXACT_TEXT)]
        assert first["mention_spans"] == [span(0, 2, 5, lin), span(0, 9, 12, chen)]
        assert alerts(lin) == alerts(chen) == [first["id"]]
        assert alerts(bystander) == []
        assert await call("send_group_mention", first_args) == first
        operation = await call(
            "get_operation", {"operation_id": first_args["operation_id"]}
        )
        assert operation["message"]["id"] == first["id"]
        assert operation["message"]["mention_spans"] == first["mention_spans"]
        reordered = await mcp.call_tool(
            "send_group_mention",
            {**first_args, "content": list(reversed(first_args["content"]))},
        )
        assert reordered.isError and reordered.structuredContent["status"] == 409

        mixed = await call(
            "send_group_mention",
            {
                "conversation": group,
                "operation_id": "inline-mixed",
                "body_format": None,
                "content": [
                    mention(chen),
                    mention(bystander),
                    text(" 纯文本@小林"),
                    {
                        "type": "image",
                        "source": {
                            "base64": PNG,
                            "filename": "one.png",
                            "mime_type": "image/png",
                        },
                    },
                    text("末尾 "),
                    mention(bystander),
                ],
            },
        )
        assert [part["type"] for part in mixed["content"]] == ["text", "image", "text"]
        assert mixed["content"][0] == text("@小陈@小林 纯文本@小林")
        assert mixed["content"][2] == text("末尾 @小林")
        assert mixed["mention_spans"] == [
            span(0, 0, 3, chen), span(0, 3, 6, bystander), span(2, 3, 6, bystander)
        ]
        viewed = (await call("get_message", {"message_id": mixed["id"]}))["item"]
        assert viewed["message"]["content"] == mixed["content"]
        assert viewed["message"]["mention_spans"] == mixed["mention_spans"]
        assert [part["type"] for part in viewed["blocks"]] == ["text", "image", "text"]
        plain = await call(
            "send_message",
            {
                "conversation": group,
                "operation_id": "plain-at",
                "body_format": None,
                "content": [text("纯文本 @小林 @小陈")],
            },
        )
        assert "mention_spans" not in plain
        assert alerts(lin) == [first["id"]]
        assert alerts(chen) == [mixed["id"], first["id"]]
        assert alerts(bystander) == [mixed["id"]]
        for index in range(10):
            await call(
                "send_message",
                {
                    "conversation": group,
                    "operation_id": f"history-{index}",
                    "content": [text(f"群聊历史 {index + 1}")],
                },
            )

        print(
            "PASS MCP stdio schema, ordered content, replay, migration and account alerts",
            flush=True,
        )
        viewer = bystander
        ready = live.root / "chat-open"
        sent = live.root / "mcp-sent.json"
        fixture = live.root / "flutter.json"
        private_json(
            fixture,
            {
                "origin": live.api,
                "group": group["id"],
                "viewer": viewer,
                "sender": accounts[0],
                "sender_token": auth[accounts[0]]["Authorization"].removeprefix("Bearer "),
                "same_accounts": [accounts[1], accounts[3]],
                "token": auth[viewer]["Authorization"].removeprefix("Bearer "),
                "first": first["id"],
                "mixed": mixed["id"],
                "image": mixed["content"][1]["media_id"],
                "ready": str(ready),
                "sent": str(sent),
                "screenshots": os.environ.get("BB_MENTION_SCREENSHOT_DIR"),
            },
        )
        flutter = await asyncio.to_thread(
            subprocess.Popen,
            [
                "flutter",
                "test",
                "--no-pub",
                "integration_test/auth_flow_test.dart",
                "-d",
                "linux",
                "--name",
                "DEA-527 real MCP group bubble|DEA-528 real manual group mention",
                "--dart-define",
                "BB_GROUP_MENTION_PROBE=" + str(fixture),
                "--reporter",
                "expanded",
            ],
            cwd=REPO / "client",
        )
        try:
            async with asyncio.timeout(300):
                while not ready.exists():
                    assert flutter.poll() is None, "Flutter exited before opening the test group"
                    await asyncio.sleep(0.1)
                ids = []
                for index, (left, right) in enumerate(((lin, bystander), (bystander, lin))):
                    request = {
                        "conversation": group,
                        "operation_id": f"same-name-{index}",
                        "content": [
                            text("🙂 "), mention(left), text(" / "),
                            mention(right), text(" / @小林"),
                        ],
                    }
                    if index == 0:
                        request["body_format"] = None
                    receipt = await call("send_group_mention", request)
                    if index == 0:
                        assert receipt["content"] == [text("🙂 @小林 / @小林 / @小林")]
                        assert receipt["mention_spans"] == [
                            span(0, 3, 6, left), span(0, 9, 12, right)
                        ]
                    else:
                        assert receipt["body_format"] == "markdown"
                        assert receipt["content"] == [
                            text("🙂 "), {**mention(left), "text": "@小林"}, text(" / "),
                            {**mention(right), "text": "@小林"}, text(" / @小林"),
                        ]
                        assert "mention_spans" not in receipt
                    assert await call("send_group_mention", request) == receipt
                    viewed = (await call("get_message", {"message_id": receipt["id"]}))["item"]
                    assert viewed["message"]["content"] == receipt["content"]
                    assert viewed["message"].get("mention_spans") == receipt.get("mention_spans")
                    ids.append(receipt["id"])
                pending = sent.with_suffix(".tmp")
                private_json(pending, ids)
                pending.replace(sent)
                while flutter.poll() is None:
                    await asyncio.sleep(0.1)
                assert flutter.returncode == 0, f"Flutter exit code {flutter.returncode}"
        finally:
            await asyncio.to_thread(live.stop, flutter)
        print("PASS Flutter manual and live MCP mention clicks before and after reopening", flush=True)


def main():
    with Live() as live:
        group, accounts, auth = synthetic_group(live)
        asyncio.run(send_from_mcp(live, group, accounts, auth))


if __name__ == "__main__":
    main()
