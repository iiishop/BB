"""Client and direct-peer contracts for the federated directory and group requests."""

from typing import Annotated, Literal

from pydantic import Field, StringConstraints, model_serializer

from .chat import Account
from .conversation import GroupConversationId, GroupNumber
from .cover import MAX_DISPLAY_BASE64, CoverMime
from .federation import PUBLIC_PREFIX, Domain, FederationModel, Hex32, PairGeneration
from .group import Description, Name
from .media import THUMB_MAX_BYTES, MediaVariant
from .profile import MAX_AVATAR_BYTES

CLIENT_PREFIX = "/chat/federation"
PEER_PREFIX = PUBLIC_PREFIX + "/directory"
LocalUserId = Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]
RequestId = Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]
Nickname = Annotated[str, Field(min_length=3, max_length=24)]
AvatarVersion = Annotated[str, Field(pattern=r"^(identicon-v1|sha256)-[0-9a-f]{64}$")]
Limit = Annotated[int, Field(ge=1, le=15)]
AVATAR_BASE64_LIMIT = ((THUMB_MAX_BYTES + 2) // 3) * 4
AVATAR_REPLY_LIMIT = AVATAR_BASE64_LIMIT + 2048
COVER_REPLY_LIMIT = MAX_DISPLAY_BASE64 + 2048
USER_AVATAR_BASE64_LIMIT = ((MAX_AVATAR_BYTES + 2) // 3) * 4


class UserRef(FederationModel):
    instance_id: Hex32
    user_id: LocalUserId


class GroupRef(FederationModel):
    instance_id: Hex32
    group_id: GroupConversationId


class Origin(FederationModel):
    instance_id: Hex32
    domain: Domain | None


class UserCard(FederationModel):
    user: UserRef
    account: Account
    username: Nickname


class UserProfileRead(FederationModel):
    viewer: UserRef
    user: UserRef


class UserProfileData(UserCard):
    signature: Annotated[str, Field(max_length=49)] | None


class UserCoverData(FederationModel):
    user: UserRef
    mime_type: CoverMime
    version: str = Field(pattern=r"^sha256-[0-9a-f]{64}$")
    is_default: bool
    data: str = Field(min_length=1, max_length=MAX_DISPLAY_BASE64, repr=False)


class UserAvatarRead(UserProfileRead):
    variant: MediaVariant = "original"


class UserAvatarData(FederationModel):
    user: UserRef
    variant: MediaVariant
    mime_type: Literal["image/png", "image/jpeg"]
    data: str = Field(min_length=1, max_length=USER_AVATAR_BASE64_LIMIT, repr=False)


class DirectoryChangeScan(FederationModel):
    after: int = Field(default=0, ge=0)


class DirectoryChange(FederationModel):
    seq: int = Field(ge=1)
    user_id: LocalUserId
    kind: Literal["profile.changed", "profile.access_revoked"]


class DirectoryChanges(FederationModel):
    items: list[DirectoryChange] = Field(max_length=100)
    scanned_through: int = Field(ge=0)


class UserPageQuery(FederationModel):
    query: Annotated[
        str, StringConstraints(strip_whitespace=True, min_length=1, max_length=24)
    ]
    after_account: Account | None = None
    limit: Limit = 15


class UserSearch(UserPageQuery):
    instance_id: Hex32 | None = None


class FederatedUserPage(FederationModel):
    items: list[UserCard] = Field(max_length=15)
    next_after_account: Account | None


class OriginUsers(FederatedUserPage):
    origin: Origin


class UserSearchResult(FederationModel):
    local_instance_id: Hex32
    pages: list[OriginUsers]
    unavailable: list[Origin]


class GroupLookup(FederationModel):
    group_number: GroupNumber


class UserNumber(FederationModel):
    account: Account


class FederatedGroupTarget(FederationModel):
    group: GroupRef


class GroupSummary(FederatedGroupTarget):
    group_number: GroupNumber
    name: Name
    avatar_version: AvatarVersion


class FederatedGroupProfile(GroupSummary):
    description: Description


class GroupHit(GroupSummary):
    origin: Origin


class LocatedGroup(FederatedGroupProfile):
    origin: Origin


class GroupSearchResult(FederationModel):
    local_instance_id: Hex32
    match: Literal["none", "unique", "multiple", "incomplete"]
    profile: LocatedGroup | None
    matches: list[GroupHit]
    unavailable: list[Origin]


class GroupAvatar(FederationModel):
    mime_type: Literal["image/png", "image/jpeg"]
    base64: str = Field(min_length=1, max_length=AVATAR_BASE64_LIMIT)
    avatar_version: AvatarVersion


class FederatedGroupInvite(FederatedGroupTarget):
    user: UserRef


class GroupRequest(FederatedGroupInvite):
    request_id: RequestId
    kind: Literal["invitation", "application"]
    actor: UserRef
    group_name: Name
    created_at: str


class InboxQuery(FederationModel):
    before_request_id: RequestId | None = None
    limit: Limit = 15


class Inbox(InboxQuery):
    instance_id: Hex32 | None = None


class InvitationQuery(InboxQuery):
    user: UserRef


class RequestPage(FederationModel):
    items: list[GroupRequest] = Field(max_length=15)
    next_before_request_id: RequestId | None


class OriginRequests(RequestPage):
    origin: Origin


class InboxResult(FederationModel):
    local_instance_id: Hex32
    pages: list[OriginRequests]
    unavailable: list[Origin]


class PeerCall[Body](FederationModel):
    sender: Hex32
    recipient: Hex32
    nonce: Hex32
    expires_at: Annotated[int, Field(ge=0, le=9007199254740991)]
    body: Body
    generation: PairGeneration = "legacy"

    @model_serializer(mode="wrap")
    def omit_legacy(self, handler):
        result = handler(self)
        if self.generation == "legacy":
            result.pop("generation", None)
        return result


class PeerResult[Body](FederationModel):
    request_digest: Hex32
    body: Body


PEER = {
    "users": (UserPageQuery, FederatedUserPage),
    "user": (UserRef, UserCard | None),
    "user-number": (UserNumber, UserCard | None),
    "user-profile": (UserProfileRead, UserProfileData | None),
    "user-cover": (UserProfileRead, UserCoverData | None),
    "user-avatar": (UserAvatarRead, UserAvatarData | None),
    "profile-changes": (DirectoryChangeScan, DirectoryChanges),
    "group-number": (GroupLookup, FederatedGroupProfile | None),
    "group-profile": (FederatedGroupTarget, FederatedGroupProfile | None),
    "group-avatar": (FederatedGroupTarget, GroupAvatar | None),
    "apply": (FederatedGroupInvite, GroupRequest | None),
    "invitations": (InvitationQuery, RequestPage),
}
