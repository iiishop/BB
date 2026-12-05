"""Owner-managed Markdown announcements and member-scoped image reads."""

from typing import Annotated, Literal

from pydantic import Field, model_validator

from .chat import Media, OpaqueId, OperationId
from .conversation import GroupConversationRef
from .federation_chat import GroupGrant, GroupViewer, Position
from .federation_media import MAX_BYTES, FederationMediaChunk
from .media import MediaVariant
from .wire import Wire

IMAGE_STAGE_PATH = "/groups/announcements/images/stage"
MAX_IMAGE_BASE64 = 4 * ((MAX_BYTES + 2) // 3)


class Cursor(Wire):
    created_at: str = Field(min_length=20, max_length=32)
    id: OpaqueId


class ListAnnouncements(Wire):
    action: Literal["list"]
    limit: int = Field(default=20, ge=1, le=100)
    before: Cursor | None = None


class GetAnnouncement(Wire):
    action: Literal["get"]
    announcement_id: OpaqueId


class AnnouncementContent(Wire):
    operation_id: OperationId
    markdown: str = Field(max_length=20000)
    image_ids: list[OpaqueId] = Field(default_factory=list, max_length=16)

    @model_validator(mode="after")
    def valid_content(self):
        if not self.markdown.strip() and not self.image_ids:
            raise ValueError("an announcement requires text or an image")
        if len(set(self.image_ids)) != len(self.image_ids):
            raise ValueError("duplicate image IDs")
        return self


class PublishAnnouncement(AnnouncementContent):
    action: Literal["publish"]


class UpdateAnnouncement(AnnouncementContent):
    action: Literal["update"]
    announcement_id: OpaqueId


class DeleteAnnouncement(Wire):
    action: Literal["delete"]
    announcement_id: OpaqueId
    operation_id: OperationId


Command = Annotated[
    ListAnnouncements
    | GetAnnouncement
    | PublishAnnouncement
    | UpdateAnnouncement
    | DeleteAnnouncement,
    Field(discriminator="action"),
]


class AppAnnouncementRequest(Wire):
    conversation: GroupConversationRef
    command: Command


ImageMime = Literal["image/png", "image/jpeg", "image/webp"]
ImageBase64 = Annotated[
    str,
    Field(
        min_length=4,
        max_length=MAX_IMAGE_BASE64,
        pattern=r"^[A-Za-z0-9+/]+={0,2}$",
        repr=False,
    ),
]


class AnnouncementImageUpload(Wire):
    conversation: GroupConversationRef
    filename: str = Field(min_length=1, max_length=200)
    mime_type: ImageMime
    base64: ImageBase64


class AnnouncementImageRead(Wire):
    conversation: GroupConversationRef
    announcement_id: OpaqueId
    media_id: OpaqueId
    variant: MediaVariant = "original"


class AnnouncementImageData(Wire):
    mime_type: ImageMime
    base64: ImageBase64


class PeerAnnouncementRequest(GroupViewer):
    command: Command


class PeerAnnouncementImage(GroupViewer):
    announcement_id: OpaqueId
    media_id: OpaqueId
    offset: Position = 0


class PeerAnnouncementChanges(GroupViewer):
    after: Position = 0


class AnnouncementChange(Wire):
    sequence: Position
    announcement_id: OpaqueId
    action: Literal["publish", "update", "delete"]
    occurred_at: str


class AnnouncementChanges(Wire):
    items: list[AnnouncementChange] = Field(max_length=100)
    grant: GroupGrant
    next_after: Position
    has_more: bool


class Announcement(Wire):
    id: OpaqueId
    markdown: str
    created_at: str
    updated_at: str
    images: list[Media]


class AnnouncementsPage(Wire):
    type: Literal["page"] = "page"
    items: list[Announcement]
    next_cursor: Cursor | None


class AnnouncementDetail(Wire):
    type: Literal["announcement"] = "announcement"
    announcement: Announcement


class AnnouncementRemoved(Wire):
    type: Literal["deleted"] = "deleted"
    announcement_id: OpaqueId


Result = Annotated[
    AnnouncementsPage | AnnouncementDetail | AnnouncementRemoved,
    Field(discriminator="type"),
]

PEER = {
    "group-announcements": (PeerAnnouncementRequest, Result),
    "group-announcement-image": (PeerAnnouncementImage, FederationMediaChunk),
    "group-announcement-changes": (PeerAnnouncementChanges, AnnouncementChanges),
}
