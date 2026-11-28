"""One-use proof with address pinning: public responses must match this business process."""

import http.client
import ipaddress
import json
import os
import secrets
import socket
import ssl
import threading
import time
from concurrent.futures import Future
from contextlib import ExitStack, suppress
from pathlib import Path
from uuid import UUID, uuid4

from fastapi import HTTPException
from fastapi.responses import JSONResponse

from bb_server.public_cloud import PublicFailure

CHALLENGE_PATH = "/.well-known/bb-instance/"
VERIFY_SECONDS = 5
MAX_PROOF_BYTES = 1024
_DNS_SLOTS = threading.BoundedSemaphore(2)
_IPV6_UNICAST = ipaddress.ip_network("2000::/3")
_IPV6_TRANSITION = (
    ipaddress.ip_network("2001::/32"),
    ipaddress.ip_network("2002::/16"),
)


def directory_for(database):
    path = Path(database)
    return path.parent / (path.name + ".public-challenges")


def install_challenge_route(app, directory, clock=time.time):
    @app.get(CHALLENGE_PATH + "{challenge_id}", include_in_schema=False)
    def challenge(challenge_id: UUID):
        try:
            path = Path(directory) / (str(challenge_id) + ".json")
            if path.is_symlink() or path.stat().st_size > MAX_PROOF_BYTES:
                raise ValueError()
            value = json.loads(path.read_text(encoding="utf-8"))
            if not clock() < value["expires_at"] <= clock() + 61:
                raise ValueError()
            proof = value["proof"]
            if not isinstance(proof, str) or len(proof) != 64:
                raise ValueError()
        except (OSError, ValueError, KeyError, TypeError):
            raise HTTPException(404) from None
        return JSONResponse(
            {"proof": proof},
            headers={"Cache-Control": "no-store, max-age=0", "Pragma": "no-cache"},
        )


def resolve_fqdn(domain, port, **options):
    return socket.getaddrinfo(domain + ".", port, **options)


def public_ip(value):
    address = ipaddress.ip_address(value)
    if not address.is_global or address.is_multicast or address.is_reserved:
        return False
    if address.version == 6:
        return (
            address.scope_id is None
            and address in _IPV6_UNICAST
            and not any(address in subnet for subnet in _IPV6_TRANSITION)
        )
    return True


def public_addresses(domain, resolver=resolve_fqdn):
    try:
        values = resolver(domain, 443, type=socket.SOCK_STREAM)
    except OSError:
        raise PublicFailure("public_dns_unavailable", "公网域名暂不能解析") from None
    addresses = list(dict.fromkeys(item[4][0] for item in values))
    if not addresses or any(not public_ip(ip) for ip in addresses):
        raise PublicFailure("public_address_rejected", "域名包含非公网目标，拒绝连接")
    return addresses


class NetworkDeadline:
    def __init__(self, seconds):
        self.end = time.monotonic() + seconds

    def remaining(self):
        remaining = self.end - time.monotonic()
        if remaining <= 0:
            raise TimeoutError()
        return remaining

    def resolve(self, resolver, domain, port, **options):
        # libc resolution cannot be cancelled. Cap outstanding lookups even when
        # a resolver outlives the request deadline.
        if not _DNS_SLOTS.acquire(timeout=self.remaining()):
            raise TimeoutError()
        result = Future()

        def lookup():
            try:
                result.set_result(resolver(domain, port, **options))
            except OSError as error:
                result.set_exception(error)
            finally:
                _DNS_SLOTS.release()

        try:
            threading.Thread(target=lookup, daemon=True).start()
        except RuntimeError as error:
            _DNS_SLOTS.release()
            raise OSError() from error
        return result.result(timeout=self.remaining())

    def watch(self, raw, cleanup):
        # The duplicate can interrupt both TLS handshake and buffered HTTP reads,
        # even after http.client hands a Connection: close socket to its response.
        interrupt = raw.dup()
        cleanup.callback(interrupt.close)

        def abort():
            with suppress(OSError):
                interrupt.shutdown(socket.SHUT_RDWR)

        timer = threading.Timer(self.remaining(), abort)
        timer.daemon = True
        cleanup.callback(timer.cancel)
        timer.start()


def connect_numeric(address, port, *, deadline=None, cleanup=None, wrap=None):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    raw = socket.socket(family, socket.SOCK_STREAM)
    try:
        raw.settimeout(deadline.remaining() if deadline else VERIFY_SECONDS)
        if deadline:
            deadline.watch(raw, cleanup)
        raw.connect((address, port))
        return wrap(raw) if wrap else raw
    except BaseException:
        raw.close()
        raise


class PinnedHTTPS(http.client.HTTPSConnection):
    def __init__(self, domain, address, *, deadline=None, cleanup=None):
        super().__init__(domain, context=ssl.create_default_context())
        self.address, self.deadline, self.cleanup = address, deadline, cleanup

    def connect(self):
        # No second DNS lookup. SNI and certificate validation still use the domain.
        self.sock = connect_numeric(
            self.address,
            443,
            deadline=self.deadline,
            cleanup=self.cleanup,
            wrap=lambda raw: self._context.wrap_socket(raw, server_hostname=self.host),
        )


class LocalHTTP(http.client.HTTPConnection):
    def __init__(self, port, deadline, cleanup):
        super().__init__("127.0.0.1", port)
        self.deadline, self.cleanup = deadline, cleanup

    def connect(self):
        self.sock = connect_numeric(
            self.host, self.port, deadline=self.deadline, cleanup=self.cleanup
        )


class TargetMismatch(ValueError):
    pass


def fetch(connection, path):
    with ExitStack() as cleanup:
        cleanup.callback(connection.close)
        connection.request(
            "GET",
            path,
            headers={
                "Cache-Control": "no-cache, no-store",
                "Accept": "application/json",
            },
        )
        response = connection.getresponse()
        cleanup.callback(response.close)
        if response.status in (408, 429) or response.status >= 500:
            raise OSError()
        cache_directives = response.getheader("Cache-Control", "").lower().split(",")
        if response.status != 200 or "no-store" not in {
            directive.strip() for directive in cache_directives
        }:
            raise TargetMismatch()
        if response.length is not None and response.length > MAX_PROOF_BYTES:
            raise ValueError()
        body = response.read(MAX_PROOF_BYTES + 1)
        if len(body) > MAX_PROOF_BYTES or response.length:
            raise ValueError()
        try:
            return json.loads(body)
        except ValueError:
            raise TargetMismatch() from None


class InstanceVerifier:
    def __init__(
        self,
        directory,
        business_port,
        *,
        resolver=resolve_fqdn,
        public_connection=None,
        local_connection=None,
    ):
        self.directory = Path(directory)
        self.port = business_port
        self.resolver, self.public_connection, self.local_connection = (
            resolver,
            public_connection,
            local_connection,
        )

    def verify(self, domain, *, distinguish_failures=False):
        deadline = NetworkDeadline(VERIFY_SECONDS)
        addresses = public_addresses(
            domain,
            lambda *args, **options: deadline.resolve(self.resolver, *args, **options),
        )
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        challenge_id = str(uuid4())
        path = self.directory / (challenge_id + ".json")
        proof = secrets.token_hex(32)
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as file:
                json.dump({"proof": proof, "expires_at": time.time() + 60}, file)
            with ExitStack() as cleanup:
                connection = (
                    self.local_connection(
                        "127.0.0.1", self.port, timeout=deadline.remaining()
                    )
                    if self.local_connection
                    else LocalHTTP(self.port, deadline, cleanup)
                )
                local = fetch(connection, CHALLENGE_PATH + challenge_id)
            if local != {"proof": proof}:
                raise OSError()
            try:
                with ExitStack() as cleanup:
                    connection = (
                        self.public_connection(domain, addresses[0])
                        if self.public_connection
                        else PinnedHTTPS(
                            domain, addresses[0], deadline=deadline, cleanup=cleanup
                        )
                    )
                    remote = fetch(connection, CHALLENGE_PATH + challenge_id)
                deadline.remaining()
                if remote != {"proof": proof}:
                    raise TargetMismatch()
            except TargetMismatch:
                deadline.remaining()
                if distinguish_failures:
                    raise PublicFailure(
                        "public_target_mismatch", "公网响应未匹配当前业务实例"
                    ) from None
                raise
        except (OSError, ValueError, http.client.HTTPException):
            raise PublicFailure(
                "instance_verification_failed",
                "公网挑战未匹配当前业务实例；普通 HTTP 200 不代表就绪",
            ) from None
        finally:
            path.unlink(missing_ok=True)
