"""Management and client contracts for voice-call ICE servers."""

import ipaddress
import re
from typing import Annotated, Literal, NamedTuple

from pydantic import Field, SecretStr, field_validator

from .wire import Wire

DEFAULT_TTL = 600
REFRESH_WINDOW = 120
IceURL = Annotated[str, Field(min_length=1, max_length=512)]
ProbeStage = Literal["dns", "transport", "certificate", "binding", "allocate", "relay"]
ProbeOutcome = Literal[
    "ok",
    "timeout",
    "refused",
    "unreachable",
    "certificate_rejected",
    "protocol_error",
    "credential_expired",
    "authentication_rejected",
    "udp_unavailable_tcp_ok",
]


class IceEndpoint(NamedTuple):
    scheme: str
    host: str
    port: int
    transport: str


def ice_endpoint(value: str, protocols: tuple[str, ...]) -> IceEndpoint:
    match = re.fullmatch(
        r"(stun|stuns|turn|turns):(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]+)"
        r"(?::([0-9]{1,5}))?(?:\?transport=(udp|tcp))?",
        value,
    )
    if not match:
        raise ValueError("Invalid ICE URL")
    scheme, host, port_text, transport = match.groups()
    secure = scheme.endswith("s")
    if (
        scheme not in protocols
        or (scheme.startswith("stun") and transport)
        or (secure and transport == "udp")
    ):
        raise ValueError("Invalid ICE URL protocol or transport")
    if host.startswith("["):
        host = str(ipaddress.IPv6Address(host[1:-1]))
    elif len(host) > 253 or not all(
        re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
        for label in host.removesuffix(".").split(".")
    ):
        raise ValueError("Invalid ICE hostname")
    port = int(port_text) if port_text else (5349 if secure else 3478)
    if not 1 <= port <= 65535:
        raise ValueError("Invalid ICE port")
    return IceEndpoint(
        scheme,
        host.lower().removesuffix("."),
        port,
        transport or ("tcp" if secure else "udp"),
    )


class IceSettings(Wire):
    stun_urls: list[IceURL] = Field(default_factory=list, max_length=8)
    turn_urls: list[IceURL] = Field(default_factory=list, max_length=8)
    turn_enabled: bool = False
    turn_ttl_seconds: int = Field(default=DEFAULT_TTL, gt=REFRESH_WINDOW, le=86400)
    allow_paired_relay: bool = False
    public_stun_enabled: bool = True
    public_turn_enabled: bool = True

    @field_validator("stun_urls", "turn_urls")
    @classmethod
    def validate_urls(cls, values, info):
        prefix = info.field_name.removesuffix("_urls")
        endpoints = [ice_endpoint(value, (prefix, prefix + "s")) for value in values]
        if len(set(endpoints)) != len(endpoints):
            raise ValueError("Duplicate ICE endpoint")
        return values


class ManagedTurnGroup(Wire):
    urls: list[IceURL] = Field(min_length=1, max_length=8)

    @field_validator("urls")
    @classmethod
    def validate_urls(cls, values):
        endpoints = [ice_endpoint(value, ("turn", "turns")) for value in values]
        if len(set(endpoints)) != len(endpoints):
            raise ValueError("Duplicate TURN endpoint")
        return values


class SaveManagedTurnGroup(ManagedTurnGroup):
    index: int | None = Field(default=None, ge=0, lt=4)
    shared_secret: Annotated[SecretStr, Field(min_length=1, max_length=1024)] | None = (
        None
    )


class EffectiveTurnGroup(ManagedTurnGroup):
    source: Literal["managed", "public"]


class IceSettingsView(IceSettings):
    revision: int = Field(ge=1)
    has_secret: bool
    managed_turn_groups: list[ManagedTurnGroup]
    effective_stun_urls: list[IceURL]
    effective_turn_groups: list[EffectiveTurnGroup]


class SaveIceSettings(IceSettings):
    expected_revision: int = Field(ge=1)
    shared_secret: Annotated[SecretStr, Field(min_length=1, max_length=1024)] | None = (
        None
    )
    clear_secret: bool = False
    managed_turn_groups: list[SaveManagedTurnGroup] | None = Field(
        default=None, max_length=4
    )


class IceProbeStage(Wire):
    stage: ProbeStage
    outcome: ProbeOutcome


class IceProbeEndpoint(Wire):
    url: IceURL
    transport: Literal["udp", "tcp"]
    stages: list[IceProbeStage]
    outcome: ProbeOutcome


class IceProbeResult(Wire):
    revision: int = Field(ge=1)
    endpoints: list[IceProbeEndpoint]


class TurnCredential(Wire):
    urls: list[IceURL]
    username: str
    credential: str = Field(repr=False)
    expires_at: int
    refresh_at: int


class PeerIceServers(Wire):
    stun_urls: list[IceURL]
    turn: TurnCredential | None = None


class CallTurnServer(TurnCredential):
    source: Literal["managed", "paired", "public"]


class CallIceServers(PeerIceServers):
    public_stun_enabled: bool
    public_turn_enabled: bool
    turn_servers: list[CallTurnServer]
