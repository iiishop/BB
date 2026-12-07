"""Client and signed peer wire types for federation chat and group enrollment."""

from typing import Annotated, Literal

from pydantic import Field, StringConstraints, model_validator

from .chat import OpaqueId, OperationId, RecallInfo, RecallReceipt
from .federation import PUBLIC_PREFIX, FederationModel, Hex32
from .federation_directory import (
    FederatedGroupInvite,
    FederatedGroupTarget,
    GroupRequest,
    RequestId,
    UserCard,
    UserRef,
)
from .federation_media import (
    FederationGroupSegment,
    FederationMediaChunk,
    GroupMediaManifest,
    GroupMediaProgress,
    GroupMediaQuery,
    GroupMediaStage,
    GroupMediaStaged,
    GroupPresentation,
    PeerDirectMedia,
    PeerGroupMedia,
)
from .group import GroupRequests

PEER_PREFIX = PUBLIC_PREFIX + "/chat"
BODY_LIMIT = 16 * 1024
REPLY_LIMIT = 16 * 1024 * 1024
Position = Annotated[int, Field(ge=0, le=9007199254740991)]
ChatText = Annotated[str, StringConstraints(min_length=1, max_length=1600)]
PageSize = Annotated[int, Field(ge=1, le=20)]


class EnrollmentDecision(FederatedGroupTarget):
    request_id: RequestId
    accept: bool


class EnrollmentResult(FederationModel):
    request: GroupRequest
    state: Literal["accepted", "rejected"]


class PeerEnrollmentDecision(EnrollmentDecision):
    actor: UserCard


class GroupViewer(FederatedGroupTarget):
    viewer: UserRef


class EnrollmentStatusQuery(GroupViewer):
    request_id: RequestId


class EnrollmentStatus(FederationModel):
    state: Literal["pending", "accepted", "rejected", "superseded"]


class GroupInvitationAccess(FederationModel):
    role: Literal["owner", "member"] | None
    can_invite: bool
    allow_member_invites: bool | None


class PeerGroupInvitations(GroupViewer):
    users: list[UserRef] = Field(min_length=1, max_length=100)


class GroupGrant(FederationModel):
    active: bool
    revision: Position
    visible_after: Position


class GroupSend(FederatedGroupTarget):
    client_nonce: OperationId
    text: ChatText
    reply_to: OpaqueId | None = None
    mentions: list[UserRef] = Field(default_factory=list, max_length=100)
    presentation: GroupPresentation | None = Field(
        default=None, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def unique_mentions(self):
        if len({(ref.instance_id, ref.user_id) for ref in self.mentions}) != len(
            self.mentions
        ):
            raise ValueError("mention targets must be unique")
        return self


class PeerGroupSend(GroupSend, GroupViewer):
    pass


class FederatedGroupMessage(FederationModel):
    id: OpaqueId
    position: Position
    created_at: str
    author: UserRef | None
    kind: Literal["text", "system", "attachment"]
    text: str
    reply_to: OpaqueId | None = None
    mentions: list[UserRef] = Field(default_factory=list)
    body_format: Literal["markdown"] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    segments: list[FederationGroupSegment] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    recall: RecallInfo | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    announcement_id: OpaqueId | None = Field(
        default=None, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def recalled_content(self):
        if self.recall and (
            self.text
            or self.reply_to
            or self.mentions
            or self.body_format
            or self.segments
        ):
            raise ValueError("recalled messages carry metadata only")
        return self


class HistoryBounds(FederationModel):
    after_position: Position | None = None
    before_position: Annotated[int, Field(ge=1, le=9007199254740991)] | None = None
    limit: PageSize = 20

    @model_validator(mode="after")
    def one_bound(self):
        if self.after_position is not None and self.before_position is not None:
            raise ValueError("select one history boundary")
        return self


class GroupHistoryQuery(FederatedGroupTarget, HistoryBounds):
    pass


class PeerGroupHistory(GroupHistoryQuery, GroupViewer):
    pass


class GroupHistoryPage(FederationModel):
    grant: GroupGrant
    items: list[FederatedGroupMessage] = Field(max_length=20)
    next_position: Position
    has_more: bool


class GroupMemberQuery(FederatedGroupTarget):
    after_user: UserRef | None = None
    limit: PageSize = 20


class PeerGroupMembers(GroupMemberQuery, GroupViewer):
    pass


class FederatedGroupMember(UserCard):
    role: Literal["owner", "member"]


class GroupRoster(FederationModel):
    items: list[FederatedGroupMember] = Field(max_length=20)
    next_user: UserRef | None


class DirectTarget(FederationModel):
    peer: UserRef


class DirectDraft(FederationModel):
    client_nonce: OperationId
    text: ChatText
    reply_to: OpaqueId | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    presentation: GroupPresentation | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class DirectSend(DirectTarget, DirectDraft):
    pass


class PeerDirectSend(DirectDraft):
    sender: UserRef
    recipient: UserRef


class DirectMessage(FederationModel):
    id: OpaqueId
    conversation_id: Hex32
    position: Position
    created_at: str
    sender: UserRef
    recipient: UserRef
    text: Annotated[str, StringConstraints(max_length=1600)]
    reply_to: OpaqueId | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    presentation: GroupPresentation | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    recall: RecallInfo | None = Field(
        default=None, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def recalled_content(self):
        if self.recall:
            if self.text or self.reply_to or self.presentation:
                raise ValueError("recalled messages carry metadata only")
        elif not self.text:
            raise ValueError("text is required")
        return self


class DirectResult(FederationModel):
    message: DirectMessage


class PeerGroupRecall(GroupViewer):
    message_id: OpaqueId
    expected_revision: Position | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class PeerDirectRecall(DirectTarget):
    actor: UserCard
    message_id: OpaqueId


class GroupRecalls(GroupViewer):
    after: Position = 0


class DirectRecalls(DirectTarget):
    viewer: UserRef
    after: Position = 0


class RecallChange(FederationModel):
    message_id: OpaqueId
    position: Position
    recall: RecallInfo


class RecallChanges(FederationModel):
    items: list[RecallChange] = Field(max_length=100)
    next_after: Position
    has_more: bool
    group_grant: GroupGrant | None = None


class RecallCommit(FederationModel):
    receipt: RecallReceipt
    position: Position
    # Signed response to the initiating server. The application response
    # projects only the receipt and never includes the audit payload.
    audit_payload: str | None = None


class DirectHistoryQuery(DirectTarget):
    before_position: Annotated[int, Field(ge=1, le=9007199254740991)] | None = None
    limit: PageSize = 20


class DirectHistoryPage(DirectTarget):
    conversation_id: Hex32
    items: list[DirectMessage] = Field(max_length=20)
    next_before_position: Position | None


class DirectSessionQuery(FederationModel):
    after_conversation_id: Hex32 | None = None
    limit: PageSize = 20


class DirectSession(DirectTarget):
    conversation_id: Hex32
    last_position: Position


class DirectSessionPage(FederationModel):
    items: list[DirectSession] = Field(max_length=20)
    next_after_conversation_id: Hex32 | None


class ChatDenial(FederationModel):
    status: Literal[403, 404, 409, 416, 422]
    code: str


class ChatPeerAnswer[Body](FederationModel):
    body: Body | None = None
    error: ChatDenial | None = None

    @model_validator(mode="after")
    def one_result(self):
        if (self.body is None) == (self.error is None):
            raise ValueError("expected exactly one result or denial")
        return self


PEER = {
    "enrollment": (PeerEnrollmentDecision, EnrollmentResult),
    "enrollment-status": (EnrollmentStatusQuery, EnrollmentStatus),
    "group-send": (PeerGroupSend, FederatedGroupMessage),
    "group-history": (PeerGroupHistory, GroupHistoryPage),
    "group-members": (PeerGroupMembers, GroupRoster),
    "group-leave": (GroupViewer, GroupGrant),
    "group-invitation-access": (GroupViewer, GroupInvitationAccess),
    "group-invite": (PeerGroupInvitations, GroupRequests),
    "group-media": (PeerGroupMedia, FederationMediaChunk),
    "group-media-stage": (GroupMediaStage, GroupMediaStaged),
    "group-media-status": (GroupMediaManifest, GroupMediaProgress),
    "group-media-complete": (GroupMediaManifest, GroupMediaProgress),
    "group-recall": (PeerGroupRecall, RecallCommit),
    "group-recalls": (GroupRecalls, RecallChanges),
    "direct-send": (PeerDirectSend, DirectResult),
    "direct-replica": (DirectMessage, DirectResult),
    "direct-media": (PeerDirectMedia, FederationMediaChunk),
    "direct-recall": (PeerDirectRecall, RecallCommit),
    "direct-recalls": (DirectRecalls, RecallChanges),
}

CLIENT = {
    "/groups/decide": ("decide", EnrollmentDecision, EnrollmentResult),
    "/groups/send": ("group_send", GroupSend, FederatedGroupMessage),
    "/groups/history": ("group_history", GroupHistoryQuery, GroupHistoryPage),
    "/groups/media": ("group_media", GroupMediaQuery, FederationMediaChunk),
    "/groups/members": ("group_members", GroupMemberQuery, GroupRoster),
    "/groups/leave": ("group_leave", FederatedGroupTarget, GroupGrant),
    "/groups/remove": ("group_remove", FederatedGroupInvite, GroupGrant),
    "/direct/send": ("direct_send", DirectSend, DirectResult),
    "/direct/history": ("direct_history", DirectHistoryQuery, DirectHistoryPage),
    "/direct/sessions": ("direct_sessions", DirectSessionQuery, DirectSessionPage),
}
