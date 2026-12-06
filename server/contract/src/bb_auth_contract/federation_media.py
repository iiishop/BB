"""Chunked access to media attached to an authorized federation group message."""

from typing import Annotated, Literal

from pydantic import Field

from .chat import BodyFormat, Media, OpaqueId
from .federation import FederationModel, Hex32
from .federation_directory import FederatedGroupTarget, UserRef

CHUNK_BYTES = 256 * 1024
MAX_BYTES = 32 * 1024 * 1024
ContentSHA256 = Annotated[str, Field(pattern=r"^[0-9a-f]{64}$")]


class FederationTextSegment(FederationModel):
    type: Literal["text"] = "text"
    text: str
    mention: UserRef | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class FederationMediaSegment(FederationModel):
    type: Literal["media"] = "media"
    media: Media
    markdown_source: str | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


FederationGroupSegment = Annotated[
    FederationTextSegment | FederationMediaSegment, Field(discriminator="type")
]


class GroupMediaQuery(FederatedGroupTarget):
    message_id: OpaqueId
    media_id: Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]
    offset: Annotated[int, Field(ge=0, le=MAX_BYTES)] = 0


class PeerGroupMedia(GroupMediaQuery):
    viewer: UserRef


class FederationMediaChunk(FederationModel):
    media: Media
    offset: Annotated[int, Field(ge=0, le=MAX_BYTES)]
    base64: Annotated[str, Field(min_length=1, max_length=((CHUNK_BYTES + 2) // 3) * 4)]
    sha256: Hex32
    complete: bool


class GroupPresentation(FederationModel):
    """Optional v1 send extension used by the ordinary chat endpoint."""

    kind: Literal["text", "attachment"] = "text"
    body_format: BodyFormat | None = None
    segments: list[FederationGroupSegment] = Field(min_length=1, max_length=300)


class GroupMediaStage(FederatedGroupTarget):
    viewer: UserRef
    membership_revision: Annotated[int, Field(ge=1)]
    media: Media
    offset: Annotated[int, Field(ge=0, le=MAX_BYTES)]
    base64: Annotated[str, Field(min_length=1, max_length=((CHUNK_BYTES + 2) // 3) * 4)]
    sha256: Hex32
    content_sha256: ContentSHA256 | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class GroupMediaStaged(FederationModel):
    next_offset: Annotated[int, Field(ge=1, le=MAX_BYTES)]


class GroupMediaManifest(FederatedGroupTarget):
    viewer: UserRef
    membership_revision: Annotated[int, Field(ge=1)]
    media: Media
    content_sha256: ContentSHA256


class GroupMediaProgress(FederationModel):
    next_offset: Annotated[int, Field(ge=0, le=MAX_BYTES)]
    verified: bool


class PeerDirectMedia(FederationModel):
    conversation_id: Hex32
    viewer: UserRef
    message_id: OpaqueId
    media_id: Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]
    offset: Annotated[int, Field(ge=0, le=MAX_BYTES)] = 0
