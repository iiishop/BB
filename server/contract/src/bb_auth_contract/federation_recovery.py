"""Durable sending and per-user remote group recovery."""

from typing import Annotated, Literal

from pydantic import Field

from .chat import OperationId
from .federation import FederationModel, Hex32
from .federation_chat import (
    DirectResult,
    DirectSend,
    FederatedGroupMessage,
    GroupGrant,
    GroupHistoryPage,
    GroupSend,
    PageSize,
    PeerGroupHistory,
    PeerGroupSend,
    Position,
)
from .federation_directory import GroupRef, UserRef

DeliveryState = Literal[
    "pending", "sending", "uncertain", "confirmed", "cancelled", "failed"
]
SendAccess = Literal["available", "offline", "checking", "unpaired", "not_member"]


class QueuedGroup(FederationModel):
    kind: Literal["group"]
    message: GroupSend


class QueuedDirect(FederationModel):
    kind: Literal["direct"]
    message: DirectSend


QueueSend = Annotated[QueuedGroup | QueuedDirect, Field(discriminator="kind")]


class QueueId(FederationModel):
    id: Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]


class QueuedSend(QueueId):
    kind: Literal["group", "direct"]
    client_nonce: OperationId
    target: GroupRef | UserRef
    draft: GroupSend | DirectSend | None
    state: DeliveryState
    error_code: str | None
    result: DirectResult | FederatedGroupMessage | None


class QueuePageQuery(FederationModel):
    after_sequence: Position = 0
    limit: PageSize = 20


class QueuePage(FederationModel):
    items: list[QueuedSend]
    next_after_sequence: Position
    has_more: bool


class RemoteGroupQuery(FederationModel):
    after_group: GroupRef | None = None
    limit: PageSize = 20


class RemoteGroupSession(FederationModel):
    group: GroupRef
    name: str | None
    grant: GroupGrant
    cached_through: Position
    send_access: SendAccess


class RemoteGroupPage(FederationModel):
    items: list[RemoteGroupSession]
    next_after_group: GroupRef | None


class PeerAccessQuery(FederationModel):
    instance_id: Hex32


class PeerAccess(PeerAccessQuery):
    paired: bool


class QueuedGroupSend(PeerGroupSend):
    expected_revision: Position


class SyncedGroup(FederationModel):
    page: GroupHistoryPage
    name: str | None


RECOVERY_PEER = {
    "group-queued-send": (QueuedGroupSend, FederatedGroupMessage),
    "group-sync": (PeerGroupHistory, SyncedGroup),
}
