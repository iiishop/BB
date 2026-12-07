"""Typed requests for Space resources owned by an authenticated instance."""

from typing import Annotated, Literal

from pydantic import Field, model_validator

from .chat import ChatReplayEvent, EventPage, OpaqueId, OperationId
from .conversation import AppConversationRef
from .federation import Hex32
from .federation_chat import ChatDenial
from .federation_directory import GroupRef, LocalUserId, UserRef
from .media import MediaVariant
from .resource_refs import SpaceCommentRef, SpacePostRef
from .wire import Wire

PREFIX = "/space/federation"


class SpacePeerAnswer[T](Wire):
    body: T | None = None
    error: ChatDenial | None = None

    @model_validator(mode="after")
    def one_result(self):
        if (self.body is None) == (self.error is None):
            raise ValueError("expected a result or denial")
        return self


class SpaceIndexChange(Wire):
    seq: int = Field(ge=1)
    post_id: OpaqueId
    published_at: str
    revision: int = Field(ge=1)
    public: bool


class SpaceIndexScan(Wire):
    after: int = Field(default=0, ge=0)


class SpacePeerNotice(Wire):
    seq: Annotated[int, Field(gt=0)]
    recipient_id: LocalUserId
    notice_id: OpaqueId
    kind: Literal["reply", "repost"]
    post: SpacePostRef
    original_post_id: OpaqueId | None
    active: bool
    occurred_at: str


class SpacePeerNoticePage(Wire):
    items: list[SpacePeerNotice] = Field(max_length=100)


class SpaceIndexHint(Wire):
    head: int = Field(ge=1)


class SpaceHintReceipt(Wire):
    accepted: Literal[True] = True


class SpaceIndexPage(Wire):
    items: list[SpaceIndexChange] = Field(max_length=100)
    scanned_through: int = Field(ge=0)
    has_more: bool


class SpaceFederationEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    occurred_at: str
    type: Literal["space.changed", "space.access_revoked"]
    resource: SpacePostRef
    revision: int = Field(ge=1)


class ProfileFederationEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    occurred_at: str
    type: Literal["profile.changed", "profile.access_revoked", "space.follow_changed"]
    resource: UserRef
    revision: int = Field(ge=0)


class FederatedMessageAvailable(Wire):
    version: Literal[1] = 1
    event_id: int
    occurred_at: str
    type: Literal["federation.message_available"]
    conversation: AppConversationRef
    target_ref: GroupRef | UserRef
    message_id: OpaqueId
    position: int = Field(ge=1)
    membership_revision: int | None


FederationReplayEvent = (
    ChatReplayEvent
    | SpaceFederationEvent
    | ProfileFederationEvent
    | FederatedMessageAvailable
)


class FederationEventPage(EventPage):
    items: list[FederationReplayEvent]


class SpaceViewer(Wire):
    viewer: UserRef


class SpaceFeedQuery(Wire):
    limit: int = Field(default=20, ge=1, le=50)
    cursor: str | None = Field(default=None, max_length=4096)


class SpacePostLookup(Wire):
    post: SpacePostRef


class SpacePostBatch(SpaceViewer):
    posts: list[OpaqueId] = Field(min_length=1, max_length=50)
    square: bool = False


class SpaceReferenceLookup(SpacePostLookup, SpaceViewer):
    pass


class SpaceAuthor(Wire):
    user: UserRef
    username: str


class SpaceImageRef(Wire):
    image_id: OpaqueId
    filename: str
    mime_type: str
    byte_size: int = Field(ge=1)


class SpaceReferenceView(Wire):
    access: Literal["readable", "restricted", "unavailable"]
    message: str | None
    text: str | None
    images: list[SpaceImageRef]


class SpaceSquareCard(Wire):
    post: SpacePostRef
    author: SpaceAuthor
    published_at: str
    visibility: Literal["public", "followers", "private"]
    following: bool
    version: int = Field(ge=1)


class SpaceReadableCard(SpaceSquareCard):
    access: Literal["readable"] = "readable"
    text: str
    images: list[SpaceImageRef]
    liked: bool
    like_count: int = Field(ge=0)
    reference: SpacePostRef | None
    reference_preview: SpaceReferenceView | None = None


class SpaceLockedCard(Wire):
    access: Literal["followers_only"] = "followers_only"
    post: SpacePostRef
    author: SpaceAuthor
    published_at: str
    visibility: Literal["followers"] = "followers"
    can_follow: bool


SpaceFederatedCard = Annotated[
    SpaceReadableCard | SpaceLockedCard, Field(discriminator="access")
]


class SpacePostCards(Wire):
    items: list[SpaceFederatedCard] = Field(max_length=50)


class SpaceFeedPage(SpacePostCards):
    next_cursor: str | None
    partial: bool


class SpaceFollowLookup(Wire):
    author: UserRef


class SpaceFollowChange(SpaceFollowLookup):
    operation_id: OperationId
    following: bool


class SpacePeerFollowLookup(SpaceFollowLookup, SpaceViewer):
    pass


class SpacePeerFollowChange(SpaceFollowChange, SpaceViewer):
    pass


class SpaceFollowReceipt(SpaceFollowLookup):
    following: bool
    revision: int = Field(ge=0)


class SpaceLikeChange(SpacePostLookup):
    operation_id: OperationId
    liked: bool


class SpacePeerLikeChange(SpaceLikeChange, SpaceViewer):
    pass


class SpaceLikeReceipt(SpacePostLookup):
    liked: bool


class SpaceCommentCreate(SpacePostLookup):
    operation_id: OperationId
    reply_to: OpaqueId | None = None
    text: str = Field(min_length=1, max_length=2000)


class SpacePeerCommentCreate(SpaceCommentCreate, SpaceViewer):
    author_name: str = Field(min_length=3, max_length=24)


class SpaceComment(SpacePostLookup):
    comment: SpaceCommentRef
    author: SpaceAuthor
    root_id: OpaqueId
    reply_to: OpaqueId | None
    reply_to_author: SpaceAuthor | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    created_at: str
    text: str | None


class SpaceCommentList(SpacePostLookup):
    root_id: OpaqueId | None = None
    after: tuple[str, OpaqueId] | None = None
    limit: int = Field(default=20, ge=1, le=50)


class SpacePeerCommentList(SpaceCommentList, SpaceViewer):
    pass


class SpaceCommentPage(Wire):
    items: list[SpaceComment]
    next_cursor: tuple[str, OpaqueId] | None


class SpaceRepost(Wire):
    original: SpacePostRef
    operation_id: OperationId
    text: str = Field(default="", max_length=20000)
    visibility: Literal["public", "followers", "private"] = "public"


class SpaceRepostReceipt(SpacePostLookup):
    original: SpacePostRef


class SpaceImageRequest(SpacePostLookup):
    image_id: OpaqueId
    variant: MediaVariant = "original"


class SpacePeerImage(SpaceImageRequest, SpaceViewer):
    pass


class SpaceImageBytes(SpaceImageRequest):
    mime_type: Literal["image/png", "image/jpeg", "image/webp"]
    digest: str = Field(pattern=r"^[0-9a-f]{64}$")
    base64: str


class SpacePageCursor(Wire):
    viewer: UserRef
    local_head: int = Field(ge=0)
    index_head: int = Field(ge=0)
    pairs: dict[Hex32, str]
    before: tuple[str, Hex32, OpaqueId]
    expires_at: int = Field(ge=0)


CLIENT = {
    "list_posts": (SpaceFeedQuery, SpaceFeedPage),
    "get_post": (SpacePostLookup, SpacePostCards),
    "get_follow": (SpaceFollowLookup, SpaceFollowReceipt),
    "set_follow": (SpaceFollowChange, SpaceFollowReceipt),
    "set_like": (SpaceLikeChange, SpaceLikeReceipt),
    "create_comment": (SpaceCommentCreate, SpaceComment),
    "list_comments": (SpaceCommentList, SpaceCommentPage),
    "repost": (SpaceRepost, SpaceRepostReceipt),
    "get_image": (SpaceImageRequest, SpaceImageBytes),
}
PEER = {
    "index": (SpaceIndexScan, SpaceIndexPage),
    "hint": (SpaceIndexHint, SpaceHintReceipt),
    "posts": (SpacePostBatch, SpacePostCards),
    "reference": (SpaceReferenceLookup, SpaceReferenceView),
    "get-follow": (SpacePeerFollowLookup, SpaceFollowReceipt),
    "set-follow": (SpacePeerFollowChange, SpaceFollowReceipt),
    "set-like": (SpacePeerLikeChange, SpaceLikeReceipt),
    "create-comment": (SpacePeerCommentCreate, SpaceComment),
    "list-comments": (SpacePeerCommentList, SpaceCommentPage),
    "image": (SpacePeerImage, SpaceImageBytes),
    "interaction-notices": (SpaceIndexScan, SpacePeerNoticePage),
}
