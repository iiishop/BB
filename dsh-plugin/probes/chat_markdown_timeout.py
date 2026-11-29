"""Exercise the stock Dart 20 s download and 120 s upload deadlines over TCP.

After fetching the locked Flutter dependencies, run from the repository root:
uv run --project dsh-plugin --locked python dsh-plugin/probes/chat_markdown_timeout.py
"""

import asyncio
import base64
import os
import sys
from collections import Counter
from datetime import timedelta
from pathlib import Path
from time import monotonic


def serve_with_upload_gate():
    import uvicorn
    from bb_server.app import create_app
    from fastapi import Request, Response

    app = create_app(
        os.environ["BB_DATABASE_PATH"],
        os.environ["BB_AVATAR_DIRECTORY"],
        media_directory=os.environ["BB_MEDIA_DIRECTORY"],
    )
    gate = Path(os.environ["BB_PROBE_UPLOAD_GATE"])

    @app.middleware("http")
    async def delay_upload_response(request: Request, call_next):
        if request.method == "POST" and request.url.path == "/media":
            body = await request.body()
            if b'name="file"; filename="slow-upload.png"\r\n' in body:
                gate.touch(exist_ok=False)
                # Withhold every response byte until Dart closes the request.
                # A test-generated 504 would bypass its actual transfer deadline.
                async with asyncio.timeout(150):
                    while (await request.receive())["type"] != "http.disconnect":
                        pass
                gate.with_suffix(".closed").touch()
                return Response(status_code=204)
        return await call_next(request)

    uvicorn.run(
        app,
        host=os.environ["BB_HOST"],
        port=int(os.environ["BB_PORT"]),
        access_log=False,
    )


async def verify(live, pngs):
    import httpx
    from group_mention_mcp import private_json
    from mcp import ClientSession, StdioServerParameters
    from mcp.client.stdio import stdio_client

    sender = live.register("Timeout Sender")
    receiver = live.register("Timeout Receiver")
    login = live.post(
        "/auth/login", {"account": receiver, "password": "Abc123"}, api=True
    )
    live.login(sender)
    binding = live.root / "markdown-timeout-binding.json"
    private_json(binding, {"owner_key": live.owner, "identity": live.identity})
    parameters = StdioServerParameters(
        command=sys.executable,
        args=["-m", "bb_dsh_plugin"],
        cwd=str(live.root),
        env={"BB_CLIENT_BASE_URL": live.local, "BB_CONSUMER_STATE_FILE": str(binding)},
    )

    requests = Counter()
    download_waiting = asyncio.Event()
    download_closed = asyncio.Event()
    fixture_errors = []

    async def serve_image(reader, writer):
        try:
            head = await reader.readuntil(b"\r\n\r\n")
            method, target, _ = head.split(b"\r\n", 1)[0].split()
            assert method == b"GET"
            assert b"\r\nauthorization:" not in head.lower()
            assert b"\r\ncookie:" not in head.lower()
            route = target.decode("ascii")
            requests[route] += 1
            if route == "/slow-download.png":
                download_waiting.set()
                async with asyncio.timeout(35):
                    assert await reader.read() == b""
                download_closed.set()
                return
            data = pngs[route]
            writer.write(
                f"HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n"
                f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode()
                + data
            )
            await writer.drain()
        except (AssertionError, OSError, TimeoutError, ValueError, KeyError) as error:
            fixture_errors.append(type(error).__name__)
        finally:
            writer.close()
            await writer.wait_closed()

    image_server = await asyncio.start_server(serve_image, "127.0.0.1", 0)
    (socket,) = image_server.sockets
    origin = f"http://127.0.0.1:{socket.getsockname()[1]}"
    first = f"![first]({origin}/first.png)"
    last = f"![last]({origin}/last.png)"
    slow_download = f"{origin}/slow-download.png"
    slow_upload = f"{origin}/slow-upload.png"
    draft = {
        "target_account": receiver,
        "operation_id": "external-image-deadlines",
        "content": [
            {
                "type": "text",
                "text": (
                    f"Before {first} one ![]({slow_download}) "
                    f"two ![upload]({slow_upload}) three {last} after"
                ),
            }
        ],
    }

    async with (
        image_server,
        httpx.AsyncClient(
            base_url=live.api,
            trust_env=False,
            headers={"Authorization": "Bearer " + login["token"]},
        ) as api,
        stdio_client(parameters) as (read, write),
        ClientSession(read, write, read_timeout_seconds=timedelta(seconds=175)) as mcp,
    ):

        async def history():
            response = await api.get(f"/conversations/{sender}/messages")
            response.raise_for_status()
            return response.json()["items"]

        await mcp.initialize()
        assert await history() == []
        async with asyncio.TaskGroup() as tasks:
            send = tasks.create_task(mcp.call_tool("send_message", draft))

            async def observe_deadline(label, entered, closed, deadline):
                async with asyncio.timeout(35):
                    while not entered():
                        assert not send.done(), "send completed before a media gate"
                        await asyncio.sleep(0.05)
                started = monotonic()
                assert not send.done() and await history() == []
                print(f"{label}: socket held, receiver history empty", flush=True)
                await asyncio.sleep(max(0, started + deadline - 2 - monotonic()))
                assert not closed() and not send.done() and await history() == []
                async with asyncio.timeout(8):
                    while not closed():
                        await asyncio.sleep(0.05)
                elapsed = monotonic() - started
                assert deadline - 1 <= elapsed < deadline + 6, elapsed
                return elapsed

            download = tasks.create_task(
                observe_deadline(
                    "Download", download_waiting.is_set, download_closed.is_set, 20
                )
            )
            upload = tasks.create_task(
                observe_deadline(
                    "Upload",
                    live.gate.exists,
                    live.gate.with_suffix(".closed").exists,
                    120,
                )
            )
            reply = await send

        assert not reply.isError, reply.structuredContent
        message = reply.structuredContent
        (received,) = await history()
        assert received["id"] == message["id"]
        assert received["body_format"] == "markdown"
        assert received["content"] == message["content"]
        parts = received["content"]
        assert [part["type"] for part in parts] == [
            "text",
            "image",
            "text",
            "text",
            "text",
            "text",
            "text",
            "image",
            "text",
        ]
        assert [part["text"] for part in parts if part["type"] == "text"] == [
            "Before ",
            " one ",
            f"[{slow_download}]({slow_download})",
            " two ",
            f"[upload]({slow_upload})",
            " three ",
            " after",
        ]
        for part, source, path in (
            (parts[1], first, "/first.png"),
            (parts[7], last, "/last.png"),
        ):
            assert part["markdown_source"] == source
            response = await api.get(f"/media/{part['media_id']}")
            response.raise_for_status()
            assert response.content == pngs[path]
        replay = await mcp.call_tool("send_message", draft)
        assert not replay.isError and replay.structuredContent["id"] == received["id"]
        assert await history() == [received]
        assert not fixture_errors, fixture_errors
        assert dict(requests) == dict.fromkeys(
            ("/first.png", "/slow-download.png", "/slow-upload.png", "/last.png"), 1
        )
        print(
            f"PASS download deadline {download.result():.2f} s, "
            f"upload deadline {upload.result():.2f} s, receiver history 0 → 1, "
            "two in-place link fallbacks, two ordered snapshots, stable replay",
            flush=True,
        )


def main():
    from group_mention_mcp import PNG
    from space_live import REPO, Live

    class GatedLive(Live):
        def launch(self, command, origin, env=None):
            if command is self.server_command:
                self.gate = self.root / "upload.waiting"
                env = {**env, "BB_PROBE_UPLOAD_GATE": str(self.gate)}
                command = [
                    "uv",
                    "run",
                    "--project",
                    "server",
                    "--locked",
                    "python",
                    str(Path(__file__).resolve()),
                    "--serve-with-upload-gate",
                ]
            return super().launch(command, origin, env)

    first = base64.b64decode(PNG)
    last = (REPO / "client/test/fixtures/avatars/sample-photo.png").read_bytes()
    assert first != last
    with GatedLive() as live:
        asyncio.run(
            verify(
                live,
                {
                    "/first.png": first,
                    "/slow-upload.png": first,
                    "/last.png": last,
                },
            )
        )


if __name__ == "__main__":
    if sys.argv[1:] == ["--serve-with-upload-gate"]:
        serve_with_upload_gate()
    else:
        main()
