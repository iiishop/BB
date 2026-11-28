"""Authorized group mentions, by recipient account."""

from typing import Annotated

from pydantic import AfterValidator, Field, model_serializer

from .chat import (
    Account,
    Image,
    InlineMention,
    LocalImage,
    MessageMentionSpans,
    OperationId,
    RenderedText,
    Text,
)
from .chat_alerts import PositivePosition
from .chat_query import MessageId
from .conversation import GroupConversationId, GroupConversationRef
from .wire import Wire

DETAIL_PATH = "/chat/mentions/list"


class MentionQuery(Wire):
    conversation_id: GroupConversationId
    before_position: PositivePosition | None = None
    limit: int = Field(default=50, ge=1, le=100)


class MentionMessage(Wire):
    message_id: MessageId
    position: PositivePosition
    sender_account: Account
    sender_username: str
    created_at: str
    content: list[Annotated[RenderedText | Image, Field(discriminator="type")]]
    mention_spans: MessageMentionSpans | None = None

    @model_serializer(mode="wrap")
    def omit_unused_mentions(self, handler):
        value = handler(self)
        if self.mention_spans is None:
            value.pop("mention_spans", None)
        return value


class MentionPage(Wire):
    items: list[MentionMessage]
    next_cursor: PositivePosition | None


def require_inline_mention(parts):
    if not any(isinstance(part, InlineMention) for part in parts):
        raise ValueError("content must contain an inline mention")
    return parts


class GroupMentionSend(Wire):
    conversation: GroupConversationRef
    operation_id: OperationId
    content: Annotated[
        list[Annotated[Text | InlineMention | LocalImage, Field(discriminator="type")]],
        Field(min_length=1, max_length=100),
        AfterValidator(require_inline_mention),
    ] = Field(
        description="Ordered parts of one message, with at least one mention at its display position.",
        json_schema_extra={"contains": {"properties": {"type": {"const": "mention"}}}},
    )
