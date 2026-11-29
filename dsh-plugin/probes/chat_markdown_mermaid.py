"""Read the mixed-label Mermaid snapshot through a real recipient MCP session.

After fetching the locked Flutter dependencies, run from the repository root:
uv run --project dsh-plugin --locked python dsh-plugin/probes/chat_markdown_mermaid.py OUTPUT.png
"""

import asyncio
import base64
import secrets
import subprocess
import sys
from contextlib import asynccontextmanager
from datetime import timedelta
from pathlib import Path

from group_mention_mcp import private_json
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from space_live import REPO, Live


@asynccontextmanager
async def client_session(live, account, role):
    live.login(account, owner=secrets.token_urlsafe(32), session=role)
    binding = live.root / f"{role}.json"
    private_json(binding, {"owner_key": live.owner, "identity": live.identity})
    config = StdioServerParameters(
        command=sys.executable,
        args=["-m", "bb_dsh_plugin"],
        cwd=str(live.root),
        env={"BB_CLIENT_BASE_URL": live.local, "BB_CONSUMER_STATE_FILE": str(binding)},
    )
    async with (
        stdio_client(config) as (reader, writer),
        ClientSession(
            reader, writer, read_timeout_seconds=timedelta(seconds=40)
        ) as mcp,
    ):
        await mcp.initialize()
        yield mcp


async def verify(live):
    sender = live.register("Mermaid Sender")
    receiver = live.register("Mermaid Receiver")
    mermaid = (REPO / "client/test/fixtures/markdown/mermaid-mixed.mmd").read_text(
        encoding="utf-8"
    )
    diagram = "```mermaid\n" + mermaid + "```"
    source = "Before\n\n" + diagram + "\n\nAfter."

    async with client_session(live, sender, "mermaid-sender") as mcp:
        reply = await mcp.call_tool(
            "send_message",
            {
                "target_account": receiver,
                "operation_id": "mermaid-labels",
                "content": [{"type": "text", "text": source}],
            },
        )
        assert not reply.isError, reply.structuredContent
        sent = reply.structuredContent

    async with client_session(live, receiver, "mermaid-receiver") as mcp:
        reply = await mcp.call_tool("read_messages", {"account": sender})
        assert not reply.isError, reply.structuredContent
        (entry,) = reply.structuredContent["items"]
        history = entry["message"]
        assert history["id"] == sent["id"] and history["body_format"] == "markdown"
        assert history["content"] == sent["content"]
        before, snapshot, after = history["content"]
        assert [part["type"] for part in history["content"]] == [
            "text",
            "image",
            "text",
        ]
        assert snapshot["markdown_source"] == diagram
        assert before["text"] + snapshot["markdown_source"] + after["text"] == source
        (block,) = [block for block in reply.content if block.type == "image"]
        assert block.mimeType == "image/png"
        png = base64.b64decode(block.data, validate=True)

    auth = live.post(
        "/auth/login", {"account": receiver, "password": "Abc123"}, api=True
    )
    persisted = live.http.get(
        f"{live.api}/media/{snapshot['media_id']}",
        headers={"Authorization": "Bearer " + auth["token"]},
    )
    persisted.raise_for_status()
    assert persisted.content == png
    return png


def main(output):
    with Live() as live:
        png = asyncio.run(verify(live))
    output.write_bytes(png)
    subprocess.run(
        [
            "dart",
            "run",
            "test/support/standalone_mermaid_probe.dart",
            "check",
            str(output),
        ],
        cwd=REPO / "client",
        check=True,
        timeout=60,
    )
    print("PASS recipient MCP history, BB media bytes and original fenced Markdown")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: chat_markdown_mermaid.py OUTPUT.png")
    main(Path(sys.argv[1]).resolve())
