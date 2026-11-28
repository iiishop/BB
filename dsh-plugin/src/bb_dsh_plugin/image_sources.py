"""Resolve image uploads at the guarded MCP boundary."""

import asyncio
import base64
import ipaddress
import os
import re
import socket
import stat
from pathlib import Path
from urllib.parse import urlsplit

import httpx
from bb_auth_contract import ContractError
from bb_auth_contract.cover import MAX_COVER_BASE64
from bb_auth_contract.profile import StrictRequest, invalid
from pydantic import ConfigDict, Field, model_validator

SOURCE_FIELDS = ("path", "url", "base64")
SOURCE_SCHEMA = {
    "oneOf": [
        {"required": [name], "properties": {name: {"minLength": 1}}}
        for name in SOURCE_FIELDS
    ],
}
URL_MAX_LENGTH = 8192
URL_TIMEOUT = 15
HOP_TIMEOUT = 5
MAX_REDIRECTS = 3
REDIRECT_STATUSES = {301, 302, 303, 307, 308}
IPV6_GLOBAL_UNICAST = ipaddress.IPv6Network("2000::/3")


class ImageSourceInput(StrictRequest):
    model_config = ConfigDict(json_schema_extra=SOURCE_SCHEMA)
    path: str = Field(
        default="", max_length=4096, repr=False, description="Local image file path."
    )
    url: str = Field(
        default="",
        max_length=URL_MAX_LENGTH,
        repr=False,
        description="Public HTTP(S) image URL. Downloads use a bounded stream and no caller credentials.",
    )
    base64: str

    @model_validator(mode="after")
    def one_source(self):
        if sum(bool(getattr(self, name)) for name in SOURCE_FIELDS) != 1:
            invalid("body", "one_source", "Supply exactly one of path, url or base64")
        return self


class CoverImageInput(ImageSourceInput):
    base64: str = Field(
        default="",
        max_length=MAX_COVER_BASE64,
        repr=False,
        description="Raw padded standard base64 of a PNG, JPEG or WebP. At most 8 MiB decoded.",
    )


def _too_large(limit):
    return ContractError(
        413, "payload_too_large", f"Image exceeds the {limit} byte upload limit"
    )


def _check_nonempty(data):
    if not data:
        raise ContractError(422, "validation_error", "Image source is empty")


def _read_file(value, limit):
    try:
        file = Path(value).expanduser()
        if file.drive.startswith("\\\\") and not re.fullmatch(
            r"\\\\\?\\[A-Za-z]:", file.drive
        ):
            invalid("path", "format", "Image path must refer to a local file")
        if not stat.S_ISREG(file.stat().st_mode):
            invalid(
                "path", "format", "Image path must refer to a readable regular file"
            )

        def open_local(path, flags):
            return os.open(path, flags | getattr(os, "O_NONBLOCK", 0))

        with open(file, "rb", opener=open_local) as stream:
            # Check the opened descriptor too, in case the path changed since stat().
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode):
                invalid(
                    "path", "format", "Image path must refer to a readable regular file"
                )
            if info.st_size > limit:
                raise _too_large(limit)
            data = stream.read(limit + 1)
    except (OSError, RuntimeError, ValueError):
        invalid("path", "format", "Image path must refer to a readable regular file")
    if len(data) > limit:
        raise _too_large(limit)
    _check_nonempty(data)
    return data, file.name


def _image_url(value, base=None):
    try:
        if (
            not value
            or len(value) > URL_MAX_LENGTH
            or re.search(r"[\s\\\x00-\x1f\x7f]", value)
            or "@" in urlsplit(value).netloc
        ):
            raise ValueError
        url = httpx.URL(value) if base is None else base.join(value)
        if (
            url.scheme not in ("http", "https")
            or not url.raw_host
            or b"%" in url.raw_host
            or url.userinfo
            or (url.port is not None and not 1 <= url.port <= 65535)
            or (base is not None and base.scheme == "https" and url.scheme != "https")
        ):
            raise ValueError
        return url.copy_with(fragment=None)
    except (ValueError, httpx.InvalidURL):
        invalid("url", "format", "Image URL or redirect is invalid")


def _public_ip(address):
    if isinstance(address, ipaddress.IPv6Address):
        if address.ipv4_mapped is not None:
            return _public_ip(address.ipv4_mapped)
        if (
            address not in IPV6_GLOBAL_UNICAST
            or address.sixtofour is not None
            or address.teredo is not None
        ):
            return False
    return address.is_global and not address.is_multicast and not address.is_reserved


async def _public_addresses(url):
    port = url.port or (443 if url.scheme == "https" else 80)
    answers = await asyncio.get_running_loop().getaddrinfo(
        url.raw_host.decode("ascii"),
        port,
        type=socket.SOCK_STREAM,
        proto=socket.IPPROTO_TCP,
    )
    addresses = list(
        dict.fromkeys(ipaddress.ip_address(answer[4][0]) for answer in answers)
    )
    if not addresses or not all(_public_ip(address) for address in addresses):
        invalid(
            "url", "destination", "Image URL must resolve only to public IP addresses"
        )
    return addresses


async def _fetch_hop(url, limit):
    addresses = await _public_addresses(url)
    # A fresh client per hop isolates cookies and connections. Connect to the
    # checked address while retaining virtual hosting and TLS hostname checks.
    async with httpx.AsyncClient(
        trust_env=False, follow_redirects=False, timeout=HOP_TIMEOUT
    ) as http:
        for address in addresses:
            try:
                async with http.stream(
                    "GET",
                    url.copy_with(host=str(address)),
                    headers={"Host": url.netloc, "Accept-Encoding": "identity"},
                    extensions={"sni_hostname": url.raw_host.decode("ascii")},
                ) as response:
                    if response.status_code in REDIRECT_STATUSES:
                        return _image_url(response.headers.get("location"), url), None
                    if response.status_code != 200:
                        raise ContractError(
                            502, "upstream_unavailable", "Image download failed"
                        )
                    encoding = response.headers.get("content-encoding", "identity")
                    if encoding.strip().lower() != "identity":
                        raise ContractError(
                            502,
                            "upstream_unavailable",
                            "Image download encoding is unsupported",
                        )
                    length = response.headers.get("content-length", "")
                    if length.isascii() and length.isdecimal() and int(length) > limit:
                        raise _too_large(limit)
                    data = bytearray()
                    async for chunk in response.aiter_raw(chunk_size=64 * 1024):
                        if len(data) + len(chunk) > limit:
                            raise _too_large(limit)
                        data.extend(chunk)
                    _check_nonempty(data)
                    return None, data
            except (httpx.ConnectError, httpx.ConnectTimeout):
                if address == addresses[-1]:
                    raise


async def _download(value, limit):
    url = _image_url(value)
    try:
        async with asyncio.timeout(URL_TIMEOUT):
            for _ in range(MAX_REDIRECTS + 1):
                url, data = await _fetch_hop(url, limit)
                if data is not None:
                    return data
        raise ContractError(502, "upstream_unavailable", "Too many image redirects")
    except (TimeoutError, httpx.TimeoutException):
        raise ContractError(
            504, "upstream_timeout", "Image download timed out"
        ) from None
    except (OSError, ValueError, httpx.HTTPError, httpx.InvalidURL):
        raise ContractError(
            502, "upstream_unavailable", "Image download failed"
        ) from None


async def read_image_source(client, source, limit):
    if source.base64:
        return source.base64, None
    await client.check_binding()
    if source.path:
        data, filename = await asyncio.to_thread(_read_file, source.path, limit)
    else:
        data = await _download(source.url, limit)
        filename = None
    return base64.b64encode(data).decode("ascii"), filename
