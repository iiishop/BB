"""Chunked access to media attached to an authorized federation group message."""

from typing import Annotated, Literal

from pydantic import Field

from .chat import Media, OpaqueId
from .federation import FederationModel, Hex32
from .federation_directory import FederatedGroupTarget, UserRef

CHUNK_BYTES = 256 * 1024
MAX_BYTES = 32 * 1024 * 1024


class FederationTextSegment(FederationModel):
    type: Literal["text"] = "text"
    text: str


class FederationMediaSegment(FederationModel):
    type: Literal["media"] = "media"
    media: Media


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
