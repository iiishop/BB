import asyncio
import json
import os
import socket

import httpx
import pytest
from bb_auth_contract import ContractError
from bb_auth_contract import chat_v2 as v2
from jsonschema import Draft202012Validator
from mcp.types import ListToolsRequest

from bb_dsh_plugin import image_sources
from bb_dsh_plugin.guarded import AwaitingBinding, GuardedTransport, invoke_guarded
from bb_dsh_plugin.plugin import LocalClient, create_server
from bb_dsh_plugin.space_tools import invoke_space

SPACE_ARGS = {"draft_id": "draft", "operation_id": "add", "expected_version": 1}
IMAGE_TOOLS = [
    (invoke_guarded, "update_cover", {}),
    (invoke_space, "space_add_image", SPACE_ARGS),
]
IMAGE_URL = "https://images.example.test/picture.png"


@pytest.mark.parametrize(("invoke", "tool", "args"), IMAGE_TOOLS)
async def test_published_schema_matches_source_selection(invoke, tool, args):
    server = create_server(LocalClient("http://127.0.0.1"))
    reply = await server.request_handlers[ListToolsRequest](
        ListToolsRequest(method="tools/list")
    )
    schema = next(t.inputSchema for t in reply.root.tools if t.name == tool)
    validator = Draft202012Validator(schema)
    assert validator.is_valid({**args, "path": "~/picture.png", "base64": ""})
    assert validator.is_valid({**args, "url": IMAGE_URL})
    inline = {"base64": "YQ=="}
    if tool == "space_add_image":
        assert not validator.is_valid({**args, **inline})
        result = await invoke(AwaitingBinding(), tool, {**args, **inline})
        assert result.structuredContent["status"] == 422
        inline["filename"] = "picture.png"
    assert validator.is_valid({**args, **inline})
    for sources in ({}, {"path": ""}, {"url": IMAGE_URL, **inline}, {"url": None}):
        assert not validator.is_valid({**args, **sources})
        result = await invoke(AwaitingBinding(), tool, {**args, **sources})
        assert result.structuredContent["status"] == 422


@pytest.mark.parametrize(("invoke", "tool", "args"), IMAGE_TOOLS)
@pytest.mark.parametrize("source", [{"path": "private-file"}, {"url": IMAGE_URL}])
@pytest.mark.parametrize("bound", [False, True], ids=["unbound", "stale"])
async def test_source_is_not_opened_without_a_current_binding(
    monkeypatch, invoke, tool, args, source, bound
):
    def forbidden(*_, **__):
        pytest.fail("An unbound or stale tool tried to open the image source")

    monkeypatch.setattr(image_sources, "_read_file", forbidden)
    monkeypatch.setattr(image_sources, "_download", forbidden)
    identity = {
        "account": "12345678",
        "auth_generation": "generation",
        "consumer_id": "consumer",
        "binding_revision": 1,
    }

    def handle(request):
        assert request.url.path == v2.BOOTSTRAP["consumer_get"][0]
        v2.GetConsumer.model_validate(json.loads(request.content))
        return httpx.Response(
            200,
            json={
                "active": True,
                "identity": {**identity, "binding_revision": 2},
                "session_id": "session",
            },
        )

    client = (
        GuardedTransport(
            "http://127.0.0.1",
            "A" * 43,
            identity,
            transport=httpx.MockTransport(handle),
        )
        if bound
        else AwaitingBinding()
    )
    result = await invoke(client, tool, {**args, **source})
    assert result.isError
    assert result.structuredContent["error"]["code"] == "stale_binding"


def test_regular_file_limits_and_redacted_errors(tmp_path):
    file = tmp_path / "private-picture.png"
    file.write_bytes(b"abcd")
    assert image_sources._read_file(str(file), 4) == (b"abcd", file.name)
    with pytest.raises(ContractError) as oversized:
        image_sources._read_file(str(file), 3)
    assert oversized.value.status == 413

    paths = [tmp_path, tmp_path / "private-missing.png"]
    if hasattr(os, "mkfifo"):
        fifo = tmp_path / "private-fifo"
        os.mkfifo(fifo)
        paths.append(fifo)
    for path in paths:
        with pytest.raises(ContractError) as invalid:
            image_sources._read_file(str(path), 4)
        assert invalid.value.status == 422
        assert str(path) not in str(invalid.value.body)


class Chunks(httpx.AsyncByteStream):
    def __init__(self, *chunks):
        self.chunks = chunks
        self.read_count = 0

    async def __aiter__(self):
        for chunk in self.chunks:
            self.read_count += 1
            yield chunk


def download_double(monkeypatch, hosts, handle):
    async def resolve(host, port, *, type, proto):
        return [
            (socket.AF_INET, type, proto, "", (address, port))
            for address in hosts[host]
        ]

    def client(**kwargs):
        assert kwargs["trust_env"] is False and kwargs["follow_redirects"] is False
        return real_client(transport=httpx.MockTransport(handle), **kwargs)

    real_client = httpx.AsyncClient
    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", resolve)
    monkeypatch.setattr(image_sources.httpx, "AsyncClient", client)


async def test_redirect_rechecks_public_destination_and_sends_no_cookies(monkeypatch):
    hosts = {"images.example.test": ["93.184.216.34"], "cdn.example.test": ["1.1.1.1"]}
    seen = []

    def handle(request):
        hostname = request.headers["host"]
        assert request.url.host == hosts[hostname][0]
        assert request.extensions["sni_hostname"] == hostname
        assert request.headers["accept-encoding"] == "identity"
        assert {
            "cookie",
            "authorization",
            "proxy-authorization",
            "x-bb-consumer-key",
        }.isdisjoint(request.headers)
        seen.append((hostname, request.url.path))
        if len(seen) == 1:
            return httpx.Response(
                302,
                headers={
                    "Location": "/redirect",
                    "Set-Cookie": "private-cookie=secret; Path=/",
                },
            )
        if len(seen) == 2:
            return httpx.Response(
                307, headers={"Location": "https://cdn.example.test/image"}
            )
        return httpx.Response(200, stream=Chunks(b"image"))

    download_double(monkeypatch, hosts, handle)
    assert await image_sources._download(IMAGE_URL, 5) == b"image"
    assert seen == [
        ("images.example.test", "/picture.png"),
        ("images.example.test", "/redirect"),
        ("cdn.example.test", "/image"),
    ]


@pytest.mark.parametrize(
    "address", ["127.0.0.1", "10.1.2.3", "169.254.1.1", "::ffff:10.1.2.3"]
)
async def test_redirect_to_nonpublic_dns_never_opens_second_connection(
    monkeypatch, address
):
    seen = []

    def handle(request):
        seen.append(request.headers["host"])
        return httpx.Response(
            302, headers={"Location": "https://other.example.test/private-value"}
        )

    download_double(
        monkeypatch,
        {
            "images.example.test": ["93.184.216.34"],
            "other.example.test": ["93.184.216.34", address],
        },
        handle,
    )
    with pytest.raises(ContractError) as invalid:
        await image_sources._download(IMAGE_URL, 5)
    assert invalid.value.status == 422
    assert "private-value" not in str(invalid.value.body)
    assert seen == ["images.example.test"]


@pytest.mark.parametrize("known_length", [True, False])
async def test_download_enforces_size_with_or_without_content_length(
    monkeypatch, known_length
):
    stream = Chunks(b"x" * (64 * 1024), b"never read")
    headers = {"Content-Length": "65546"} if known_length else {}
    download_double(
        monkeypatch,
        {"images.example.test": ["93.184.216.34"]},
        lambda _: httpx.Response(200, headers=headers, stream=stream),
    )
    with pytest.raises(ContractError) as oversized:
        await image_sources._download(IMAGE_URL, 5)
    assert oversized.value.status == 413
    assert stream.read_count == (0 if known_length else 1)


async def test_url_timeout_includes_resolution_and_returns_no_url(monkeypatch):
    async def stalled(*_, **__):
        await asyncio.sleep(5)

    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", stalled)
    monkeypatch.setattr(image_sources, "URL_TIMEOUT", 0.01)
    with pytest.raises(ContractError) as timeout:
        await image_sources._download(IMAGE_URL + "?credential=private-value", 5)
    assert timeout.value.status == 504
    assert "private-value" not in str(timeout.value.body)


@pytest.mark.parametrize(
    "url",
    [
        "file:///private-value",
        "https://user:private-value@images.example.test/picture.png",
        "https://images.example.test:65536/private-value",
    ],
)
async def test_invalid_url_never_reaches_resolution(monkeypatch, url):
    async def forbidden(*_, **__):
        pytest.fail("Invalid URL reached name resolution")

    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", forbidden)
    with pytest.raises(ContractError) as invalid:
        await image_sources._download(url, 5)
    assert invalid.value.status == 422
    assert "private-value" not in str(invalid.value.body)


@pytest.mark.parametrize(
    ("location", "requests", "status"),
    [
        ("http://images.example.test/picture.png", 1, 422),
        ("/redirect", image_sources.MAX_REDIRECTS + 1, 502),
    ],
)
async def test_redirect_downgrade_and_hop_limits(
    monkeypatch, location, requests, status
):
    seen = []

    def handle(request):
        seen.append(request)
        return httpx.Response(302, headers={"Location": location})

    download_double(monkeypatch, {"images.example.test": ["93.184.216.34"]}, handle)
    with pytest.raises(ContractError) as invalid:
        await image_sources._download(IMAGE_URL, 5)
    assert invalid.value.status == status
    assert len(seen) == requests
