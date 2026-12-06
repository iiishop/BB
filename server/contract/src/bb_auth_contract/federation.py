"""DEA-541 instance identity, pairing and address binding wire types."""

import hashlib
import json
from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, model_serializer

PUBLIC_PREFIX = "/federation/v1"
ADMIN_PREFIX = "/admin/api/federation"
BODY_LIMIT = 8192

# ASCII DNS names, optionally with IDNA A-labels, with HTTPS on port 443.
_LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
Domain = Annotated[
    str,
    Field(
        max_length=253, pattern=rf"^(?:{_LABEL}\.)+[a-z](?:[a-z0-9-]{{0,61}}[a-z0-9])?$"
    ),
]
Hex32 = Annotated[str, Field(min_length=64, max_length=64, pattern=r"^[0-9a-f]{64}$")]
Signature = Annotated[
    str, Field(min_length=128, max_length=128, pattern=r"^[0-9a-f]{128}$")
]
Revision = Annotated[int, Field(ge=1, le=9007199254740991)]
EventSequence = Annotated[int, Field(ge=0, le=9007199254740991)]
PairGeneration = Literal["legacy"] | Hex32


class FederationModel(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid", hide_input_in_errors=True)


LocalUserId = Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]


class UserRef(FederationModel):
    instance_id: Hex32
    user_id: LocalUserId


class Origin(FederationModel):
    instance_id: Hex32
    domain: Domain | None


class InstanceIdentity(FederationModel):
    instance_id: Hex32
    public_key: Hex32


class InstanceBinding(FederationModel):
    identity: InstanceIdentity
    domain: Domain
    revision: Revision


class FederationStatus(FederationModel):
    identity: InstanceIdentity
    binding: InstanceBinding | None
    peers: list[InstanceBinding]


class FederationBindingEvent(FederationModel):
    sequence: Revision
    kind: Literal["peer_rebound", "peer_identity_conflict"]
    recorded_at: float
    previous: InstanceBinding
    observed: InstanceBinding


class FederationBindingEvents(FederationModel):
    items: list[FederationBindingEvent]
    next_after_sequence: EventSequence
    has_more: bool


class BindDomain(FederationModel):
    domain: Domain
    expected_revision: Annotated[int, Field(ge=0, le=9007199254740991)]


class PeerEndpoint(FederationModel):
    domain: Domain
    instance_id: Hex32


class PeerSelector(FederationModel):
    instance_id: Hex32


class PairRevocation(FederationModel):
    sender: Hex32
    recipient: Hex32
    generation: PairGeneration


class PeerQueueCount(PeerSelector):
    queued_count: EventSequence


class PeerQueueCounts(FederationModel):
    peers: list[PeerQueueCount]


class BindingChallenge(FederationModel):
    domain: Domain
    nonce: Hex32


class BindingProof(FederationModel):
    binding: InstanceBinding
    nonce: Hex32
    signature: Signature


class Invitation(FederationModel):
    invite_id: Hex32 = Field(repr=False)
    issuer: InstanceBinding
    recipient_id: Hex32
    expires_at: Annotated[int, Field(ge=0, le=9007199254740991)]


class Acceptance(FederationModel):
    invite_id: Hex32 = Field(repr=False)
    recipient: InstanceBinding
    issuer_id: Hex32


class BindingNotice(FederationModel):
    binding: InstanceBinding
    recipient_id: Hex32


class Signed[Payload: FederationModel](FederationModel):
    payload: Payload
    signature: Signature


class Receipt(FederationModel):
    request_digest: Hex32
    signature: Signature


class PairReceipt(Receipt):
    generation: PairGeneration = "legacy"

    @model_serializer(mode="wrap")
    def omit_legacy(self, handler):
        result = handler(self)
        if self.generation == "legacy":
            result.pop("generation", None)
        return result


def instance_id(public_key: bytes) -> str:
    return hashlib.sha256(public_key).hexdigest()


def signing_bytes(purpose: str, data: dict) -> bytes:
    """Canonical ASCII JSON. Each signature purpose has its own domain separator."""
    encoded = json.dumps(data, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return (f"BB federation v1/{purpose}\n" + encoded).encode("ascii")


class ConfirmInvitation(FederationModel):
    invitation: Signed[Invitation]
    issuer_domain: Domain | None = None
