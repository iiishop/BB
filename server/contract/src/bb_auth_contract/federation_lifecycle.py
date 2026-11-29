"""Signed, instance-scoped lifecycle changes and remote owner operations."""

from typing import Annotated, Literal

from pydantic import Field, model_validator

from .chat import Account
from .conversation import GroupConversationId, GroupNumber
from .federation import FederationModel
from .federation_chat import GroupGrant, GroupViewer, Position
from .federation_directory import (
    FederatedGroupInvite,
    FederatedGroupTarget,
    GroupRef,
    InboxQuery,
    LocalUserId,
    Nickname,
    RequestPage,
)

PAGE_SIZE = 32


class AccountDeleted(FederationModel):
    kind: Literal["account_deleted"] = "account_deleted"
    user_id: LocalUserId


class GroupDissolved(FederationModel):
    kind: Literal["group_dissolved"] = "group_dissolved"
    group_id: GroupConversationId
    group_name: Annotated[str, Field(max_length=80)] | None = None
    viewer_id: LocalUserId | None = None

    @model_validator(mode="after")
    def notification_recipient(self):
        if (self.group_name is None) != (self.viewer_id is None):
            raise ValueError(
                "group name and notification recipient must occur together"
            )
        return self


class GroupOwnerTransferred(FederationModel):
    kind: Literal["group_owner_transferred"] = "group_owner_transferred"
    group_id: GroupConversationId
    group_name: Annotated[str, Field(max_length=80)]
    group_number: GroupNumber
    viewer_id: LocalUserId
    successor_account: Account
    successor_name: Nickname


LifecycleEvent = Annotated[
    AccountDeleted | GroupDissolved | GroupOwnerTransferred, Field(discriminator="kind")
]


class LifecycleEntry(FederationModel):
    sequence: Position
    event: LifecycleEvent


class LifecycleQuery(FederationModel):
    after_sequence: Position = 0


class LifecyclePage(FederationModel):
    items: list[LifecycleEntry] = Field(max_length=PAGE_SIZE)
    has_more: bool


class GroupDissolution(FederationModel):
    group: GroupRef
    dissolved: Literal[True] = True


class GroupOwnerRemoval(FederatedGroupInvite, GroupViewer):
    pass


class GroupApplications(FederatedGroupTarget, InboxQuery):
    pass


class PeerGroupApplications(GroupApplications, GroupViewer):
    pass


LIFECYCLE_PEER = {
    "lifecycle": (LifecycleQuery, LifecyclePage),
    "group-dissolve": (GroupViewer, GroupDissolution),
    "group-applications": (PeerGroupApplications, RequestPage),
    "group-remove": (GroupOwnerRemoval, GroupGrant),
}

LIFECYCLE_CLIENT = {
    "/groups/dissolve": ("group_dissolve", FederatedGroupTarget, GroupDissolution),
    "/groups/applications": ("group_applications", GroupApplications, RequestPage),
}
