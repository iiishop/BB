"""STUN Binding and authenticated TURN relay round trip from the management host."""

import hashlib
import hmac
import ipaddress
import secrets
import socket
import ssl
import struct
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager

from bb_auth_contract.call_ice import (
    IceProbeEndpoint,
    IceProbeResult,
    IceProbeStage,
    ice_endpoint,
)

_COOKIE = 0x2112A442
_TIMEOUT = 1.5
_NETWORK_FAILURE = {"timeout", "refused", "unreachable"}
_BINDING = 0x001
_ALLOCATE = 0x003
_REFRESH = 0x004
_PERMISSION = 0x008
_SEND = 0x016
_DATA = 0x017
_INTEGRITY = 0x0008


class ProtocolError(Exception):
    pass


def _attribute(kind, value):
    return struct.pack("!HH", kind, len(value)) + value + bytes(-len(value) % 4)


def _message(kind, transaction, attributes=(), key=None):
    payload = b"".join(_attribute(tag, value) for tag, value in attributes)
    header = struct.pack(
        "!HHI12s", kind, len(payload) + (24 if key else 0), _COOKIE, transaction
    )
    message = header + payload
    if key:
        message += _attribute(_INTEGRITY, hmac.digest(key, message, "sha1"))
    return message


def _decode(data, key=None):
    if len(data) < 20:
        raise ProtocolError()
    kind, length, cookie, transaction = struct.unpack_from("!HHI12s", data)
    if kind & 0xC000 or cookie != _COOKIE or length % 4 or len(data) != 20 + length:
        raise ProtocolError()
    attrs = {}
    trusted = False
    offset = 20
    while offset < len(data):
        tag, size = struct.unpack_from("!HH", data, offset)
        end = offset + 4 + size
        if end > len(data) or tag in attrs:
            raise ProtocolError()
        value = data[offset + 4 : end]
        if tag == _INTEGRITY and key:
            prefix = data[:2] + struct.pack("!H", end - 20) + data[4:offset]
            trusted = hmac.compare_digest(value, hmac.digest(key, prefix, "sha1"))
            if not trusted:
                raise ProtocolError()
        if not trusted or tag == _INTEGRITY:
            attrs[tag] = value
        offset = end + (-size % 4)
    return kind, transaction, attrs, trusted


def _read_exact(sock, length):
    data = bytearray()
    while len(data) < length:
        received = sock.recv(length - len(data))
        if not received:
            raise ConnectionError()
        data.extend(received)
    return bytes(data)


def _receive(sock, stream):
    if stream:
        header = _read_exact(sock, 20)
        length = struct.unpack_from("!H", header, 2)[0]
        return header + _read_exact(sock, length)
    return sock.recv(65535)


def _send(sock, stream, payload):
    if stream:
        sock.sendall(payload)
    else:
        sock.send(payload)


def _request(sock, stream, kind, attributes=(), key=None):
    tx = secrets.token_bytes(12)
    _send(sock, stream, _message(kind, tx, attributes, key))
    received, response_tx, attrs, trusted = _decode(_receive(sock, stream), key)
    if response_tx != tx or received not in (kind | 0x100, kind | 0x110):
        raise ProtocolError()
    if received == kind | 0x100:
        if key and not trusted:
            raise ProtocolError()
        return tx, attrs, None
    error = attrs.get(0x0009, b"")
    if len(error) < 4:
        raise ProtocolError()
    return tx, attrs, (error[2] & 7) * 100 + error[3]


def _address(value, transaction, *, decode):
    if decode:
        if (
            len(value) not in (8, 20)
            or value[0]
            or value[1] != (1 if len(value) == 8 else 2)
        ):
            raise ProtocolError()
        raw, port = value[4:], struct.unpack_from("!H", value, 2)[0]
    else:
        host, port = value[:2]
        raw = ipaddress.ip_address(host).packed
    port ^= _COOKIE >> 16
    mask = struct.pack("!I", _COOKIE) + transaction
    converted = bytes(first ^ second for first, second in zip(raw, mask, strict=False))
    if decode:
        return str(ipaddress.ip_address(converted)), port
    return struct.pack("!BBH", 0, 1 if len(raw) == 4 else 2, port) + converted


@contextmanager
def _socket(endpoint, address, family, kind, protocol, stages):
    with socket.socket(family, kind, protocol) as sock:
        sock.settimeout(_TIMEOUT)
        sock.connect(address)
        stages.append(IceProbeStage(stage="transport", outcome="ok"))
        if endpoint.scheme.endswith("s"):
            with ssl.create_default_context().wrap_socket(
                sock, server_hostname=endpoint.host
            ) as tls:
                stages.append(IceProbeStage(stage="certificate", outcome="ok"))
                yield tls
        else:
            yield sock


def _auth_fields(username, realm, nonce):
    return ((0x0006, username), (0x0014, realm), (0x0015, nonce))


def _authenticated(sock, stream, kind, attrs, key, *, transaction=None):
    tx = transaction or secrets.token_bytes(12)
    _send(sock, stream, _message(kind, tx, attrs, key))
    response, received_tx, result, trusted = _decode(_receive(sock, stream), key)
    if received_tx != tx or response != kind | 0x100 or not trusted:
        raise ProtocolError()
    return result


def _relay(sock, stream, tx, attrs, auth, key, family):
    relayed = _address(attrs.get(0x0016, b""), tx, decode=True)
    if not relayed[1] or len(attrs.get(0x000D, b"")) != 4:
        raise ProtocolError()
    with closing(socket.socket(family, socket.SOCK_DGRAM)) as peer:
        peer.settimeout(_TIMEOUT)
        # The echo peer belongs to this probe. Pick the interface used to reach TURN.
        host = sock.getsockname()[0]
        peer.bind((host, 0))
        peer.connect(relayed)
        permission_tx = secrets.token_bytes(12)
        peer_address = (
            0x0012,
            _address(peer.getsockname(), permission_tx, decode=False),
        )
        _authenticated(
            sock,
            stream,
            _PERMISSION,
            (*auth, peer_address),
            key,
            transaction=permission_tx,
        )
        payload = secrets.token_bytes(24)
        send_tx = secrets.token_bytes(12)
        target = _address(peer.getsockname(), send_tx, decode=False)
        _send(
            sock,
            stream,
            _message(_SEND, send_tx, ((0x0012, target), (0x0013, payload))),
        )
        data = peer.recv(1024)
        if data != payload:
            raise ProtocolError()
        peer.send(data[::-1])
        kind, reply_tx, reply, _ = _decode(_receive(sock, stream))
        if (
            kind != _DATA
            or reply.get(0x0013) != payload[::-1]
            or _address(reply.get(0x0012, b""), reply_tx, decode=True)
            != peer.getsockname()[:2]
        ):
            raise ProtocolError()


def _allocate(sock, stream, family, credential, clock, stages):
    requested = ((0x0019, b"\x11\0\0\0"),)
    if family == socket.AF_INET6:
        requested += ((0x0017, b"\x02\0\0\0"),)
    _, attrs, error = _request(sock, stream, _ALLOCATE, requested)
    realm, nonce = attrs.get(0x0014), attrs.get(0x0015)
    if error != 401 or not realm or not nonce:
        raise ProtocolError()
    username = credential.username.encode()
    key = hashlib.md5(
        b":".join((username, realm, credential.credential.encode())),
        usedforsecurity=False,
    ).digest()
    auth = _auth_fields(username, realm, nonce)
    tx, allocated, error = _request(sock, stream, _ALLOCATE, (*requested, *auth), key)
    if error == 438 and allocated.get(0x0015):
        auth = _auth_fields(username, realm, allocated[0x0015])
        tx, allocated, error = _request(
            sock, stream, _ALLOCATE, (*requested, *auth), key
        )
    if error == 401:
        return (
            "credential_expired"
            if clock() >= credential.expires_at
            else "authentication_rejected"
        )
    if error:
        raise ProtocolError()
    stages.append(IceProbeStage(stage="allocate", outcome="ok"))
    try:
        _relay(sock, stream, tx, allocated, auth, key, family)
    finally:
        try:
            _authenticated(sock, stream, _REFRESH, (*auth, (0x000D, bytes(4))), key)
        except (OSError, ProtocolError):
            pass
    stages.append(IceProbeStage(stage="relay", outcome="ok"))
    return "ok"


def _failure(error):
    if isinstance(error, ssl.SSLCertVerificationError):
        return "certificate_rejected"
    if isinstance(error, ssl.SSLError):
        return "protocol_error"
    if isinstance(error, TimeoutError):
        return "timeout"
    if isinstance(error, ConnectionRefusedError):
        return "refused"
    return "protocol_error" if isinstance(error, ProtocolError) else "unreachable"


def _binding(sock, stream, stages):
    try:
        tx, attrs, error = _request(sock, stream, _BINDING)
        if error:
            raise ProtocolError()
        _address(attrs.get(0x0020, b""), tx, decode=True)
        outcome = "ok"
    except (OSError, ProtocolError) as error:
        outcome = _failure(error)
    stages.append(IceProbeStage(stage="binding", outcome=outcome))
    return outcome


def _probe(url, endpoint, group, clock):
    stages = []
    stream = endpoint.transport == "tcp"
    kind = socket.SOCK_STREAM if stream else socket.SOCK_DGRAM
    turn = endpoint.scheme.startswith("turn")
    protocol_stage = "allocate" if turn else "binding"
    try:
        answers = socket.getaddrinfo(endpoint.host, endpoint.port, type=kind)
    except OSError:
        stages.append(IceProbeStage(stage="dns", outcome="unreachable"))
        return IceProbeEndpoint(
            url=url, transport=endpoint.transport, stages=stages, outcome="unreachable"
        )
    stages.append(IceProbeStage(stage="dns", outcome="ok"))
    unique = list(dict.fromkeys(answers))
    outcome, attempt = "unreachable", stages
    for family, kind, protocol, _, address in unique[:4]:
        attempt = stages[:1]
        try:
            with _socket(endpoint, address, family, kind, protocol, attempt) as sock:
                outcome = _binding(sock, stream, attempt)
                if turn and (stream or outcome not in _NETWORK_FAILURE):
                    outcome = _allocate(
                        sock, stream, family, group.credential(clock()), clock, attempt
                    )
                    if outcome != "ok":
                        attempt.append(IceProbeStage(stage="allocate", outcome=outcome))
        except (OSError, ProtocolError) as error:
            outcome = _failure(error)
            last = attempt[-1].stage
            stage = (
                "transport"
                if last == "dns"
                else "certificate"
                if last == "transport" and endpoint.scheme.endswith("s")
                else "relay"
                if last == "allocate"
                else protocol_stage
            )
            attempt.append(IceProbeStage(stage=stage, outcome=outcome))
        if outcome in ("ok", "authentication_rejected", "credential_expired"):
            break
    return IceProbeEndpoint(
        url=url, transport=endpoint.transport, stages=attempt, outcome=outcome
    )


def probe(config, clock):
    work = [
        (url, ice_endpoint(url, ("stun", "stuns")), None, clock)
        for url in config.stun_urls
    ]
    groups = {}
    for group in config.managed() + config.public():
        for url in group.urls:
            groups[url] = group
            work.append((url, ice_endpoint(url, ("turn", "turns")), group, clock))
    with ThreadPoolExecutor(max_workers=8) as workers:
        results = list(workers.map(lambda entry: _probe(*entry), work))
        tcp = {}
        for item in results:
            if item.url in groups and item.transport == "tcp":
                endpoint = ice_endpoint(item.url, ("turn", "turns"))
                key = groups[item.url], endpoint.host
                if item.outcome == "ok" or key not in tcp:
                    tcp[key] = item
        fallback = {}
        for item in results:
            if (
                not item.url.startswith("turn:")
                or item.transport != "udp"
                or item.outcome not in _NETWORK_FAILURE
            ):
                continue
            endpoint = ice_endpoint(item.url, ("turn",))
            group = groups[item.url]
            key = group, endpoint.host
            if key not in tcp and key not in fallback:
                fallback_url = item.url.split("?")[0] + "?transport=tcp"
                fallback[key] = workers.submit(
                    _probe,
                    fallback_url,
                    endpoint._replace(transport="tcp"),
                    group,
                    clock,
                )
        for key, future in fallback.items():
            tcp[key] = future.result()
        for item in results:
            if (
                item.url.startswith("turn:")
                and item.transport == "udp"
                and item.outcome in _NETWORK_FAILURE
            ):
                endpoint = ice_endpoint(item.url, ("turn",))
                peer = tcp.get((groups[item.url], endpoint.host))
                if peer is not None and peer.outcome == "ok":
                    item.outcome = "udp_unavailable_tcp_ok"
        results.extend(tcp[key] for key in fallback)
    return IceProbeResult(revision=config.revision, endpoints=results)
