"""Authorized group mentions, by recipient account."""

from pydantic import Field, model_validator

from .chat import (
    Account,
    FormattedBody,
    InlineMention,
    LocalBody,
    MessagePart,
    OperationId,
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


class MentionMessage(FormattedBody):
    message_id: MessageId
    position: PositivePosition
    sender_account: Account
    sender_username: str
    created_at: str
    content: list[MessagePart]


class MentionPage(Wire):
    items: list[MentionMessage]
    next_cursor: PositivePosition | None


class GroupMentionSend(LocalBody):
    conversation: GroupConversationRef
    operation_id: OperationId
    mentioned_accounts: list[Account] = Field(
        default_factory=list, max_length=100, json_schema_extra={"uniqueItems": True},
        exclude_if=lambda accounts: not accounts,
    )

    @model_validator(mode="after")
    def explicit_recipients(self):
        inline = any(isinstance(part, InlineMention) for part in self.content)
        if not inline and not self.mentioned_accounts:
            raise ValueError("include at least one mention")
        if self.mentioned_accounts and (inline or self.body_format):
            raise ValueError("use inline mentions for ordered or Markdown bodies")
        if len(set(self.mentioned_accounts)) != len(self.mentioned_accounts):
            raise ValueError("mention accounts must be unique")
        return self
