"""Opt-in three-source readback through MCP stdio, Dart TCP and FastAPI.

From the Multica checkout root, run after `flutter pub get` in client/:
`uv run --project dsh-plugin --locked python dsh-plugin/probes/image_sources_live.py`
Requires public HTTPS access to the immutable image fixture.
"""

import asyncio
import base64
import hashlib
import json
import secrets
import sys
from datetime import timedelta

from jsonschema import Draft202012Validator
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from space_live import REPO, Live

FIXTURE = "client/test/fixtures/covers/custom-cover.png"
FIXTURE_URL = (
    "https://raw.githubusercontent.com/iiishop/BB/"
    "61b7c5cfdfcb740ec1268a1afe3960ed620d2fe8/" + FIXTURE
)


async def call(session, tool, args):
    reply = await session.call_tool(tool, args)
    assert not reply.isError, (tool, reply.structuredContent)
    return reply


def record(tool, source, read, expected, **details):
    images = [block for block in read.content if block.type == "image"]
    assert len(images) == 1 and images[0].mimeType == "image/png"
    image = base64.b64decode(images[0].data, validate=True)
    assert image == expected, (tool, source)
    return {
        "tool": tool,
        "source": source,
        "mime": images[0].mimeType,
        "bytes": len(image),
        "sha256": hashlib.sha256(image).hexdigest(),
        **details,
    }


async def verify(session, account, source, value, expected):
    await session.initialize()
    tools = {tool.name: tool.inputSchema for tool in (await session.list_tools()).tools}
    sources = {source: value}
    cover_schema = Draft202012Validator(tools["update_cover"])
    assert cover_schema.is_valid(sources)
    assert not cover_schema.is_valid({})
    assert not cover_schema.is_valid({"path": FIXTURE, "url": FIXTURE_URL})
    before = (await call(session, "view_cover", {})).structuredContent
    assert before["is_default"]
    cover = (await call(session, "update_cover", sources)).structuredContent
    read = await call(session, "view_cover", {})
    after = read.structuredContent
    assert not after["is_default"] and after["account"] == account
    assert after["cover_url"] == cover["cover_url"] == f"/covers/{account}"
    assert after["cover_version"] == cover["cover_version"] != before["cover_version"]
    cover_record = record("update_cover", source, read, expected, default_replaced=True)
    assert after["cover_version"] == "sha256-" + cover_record["sha256"]

    created = await call(session, "space_create_draft", {"operation_id": "create"})
    draft_id = created.structuredContent["resource_id"]
    image_args = {
        "draft_id": draft_id,
        "operation_id": "upload",
        "expected_version": created.structuredContent["resource_version"],
        **sources,
    }
    if source == "base64":
        image_args["filename"] = "custom-cover.png"
    space_schema = Draft202012Validator(tools["space_add_image"])
    assert space_schema.is_valid(image_args)
    assert not space_schema.is_valid(
        {**image_args, "path": FIXTURE, "url": FIXTURE_URL}
    )
    uploaded = (await call(session, "space_add_image", image_args)).structuredContent
    saved = (
        await call(session, "space_get_draft", {"draft_id": draft_id})
    ).structuredContent
    assert saved["state"] == "draft" and saved["post_id"] is None
    assert (
        saved["version"]
        == uploaded["resource_version"]
        == image_args["expected_version"] + 1
    )
    assert len(saved["images"]) == 1
    image = saved["images"][0]
    assert image["image_id"] == uploaded["resource_id"]
    assert image["byte_size"] == len(expected)
    assert image["filename"] == ("image" if source == "url" else "custom-cover.png")
    read = await call(session, "space_get_image", {"image_id": image["image_id"]})
    space_record = record(
        "space_add_image", source, read, expected, draft_version=saved["version"]
    )
    return [cover_record, space_record]


async def main():
    path = REPO / FIXTURE
    expected = path.read_bytes()
    sources = {
        "path": str(path),
        "url": FIXTURE_URL,
        "base64": base64.b64encode(expected).decode("ascii"),
    }
    results = []
    with Live() as live:
        for source, value in sources.items():
            account = live.register(f"Image probe {source}")
            live.login(
                account, owner=secrets.token_urlsafe(32), session=f"test-{source}"
            )
            state = live.root / f"binding-{source}.json"
            state.touch(0o600, exist_ok=False)
            state.write_text(
                json.dumps({"owner_key": live.owner, "identity": live.identity}),
                encoding="utf-8",
            )
            parameters = StdioServerParameters(
                command=sys.executable,
                args=["-m", "bb_dsh_plugin"],
                env={
                    "BB_CLIENT_BASE_URL": live.local,
                    "BB_CONSUMER_STATE_FILE": str(state),
                },
            )
            async with (
                stdio_client(parameters) as (read, write),
                ClientSession(
                    read, write, read_timeout_seconds=timedelta(seconds=40)
                ) as session,
            ):
                results.extend(await verify(session, account, source, value, expected))
                assert (await call(session, "space_list_posts", {})).structuredContent[
                    "items"
                ] == []
    assert len(results) == 6
    for result in results:
        print(json.dumps(result))


if __name__ == "__main__":
    asyncio.run(main())
