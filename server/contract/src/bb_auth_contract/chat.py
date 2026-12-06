"""Chat R2: shared strict wire models. Account credentials never cross local replies."""

from typing import Annotated, Literal

from pydantic import Field, model_serializer, model_validator

from .calls import CallEvent
from .conversation import (
    Account,
    AppConversationRef,
    ConversationRef,
    GroupConversationRef,
)
from .wire import Wire

OperationId = Annotated[str, Field(pattern=r"^[A-Za-z0-9_-]{1,128}$")]
OpaqueId = Annotated[str, Field(pattern=r"^[A-Za-z0-9_-]{1,200}$")]
BodyFormat = Literal["markdown"]
MarkdownSource = Annotated[str, Field(min_length=1, max_length=20000)]


class SendTarget(Wire):
    target_account: Account | None = None
    conversation: ConversationRef | None = None

    @model_validator(mode="after")
    def one_target(self):
        if (self.target_account is None) == (self.conversation is None):
            raise ValueError("select one target account or conversation")
        return self


class RenderedText(Wire):
    type: Literal["text"]
    text: str = Field(min_length=1)


class Text(RenderedText):
    text: str = Field(min_length=1, max_length=20000)


class Image(Wire):
    type: Literal["image"]
    media_id: str
    markdown_source: MarkdownSource | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class RenderedImage(Image):
    filename: str | None = Field(default=None, exclude_if=lambda value: value is None)
    byte_size: int | None = Field(
        default=None, gt=0, exclude_if=lambda value: value is None
    )
    width: int | None = Field(
        default=None, gt=0, exclude_if=lambda value: value is None
    )
    height: int | None = Field(
        default=None, gt=0, exclude_if=lambda value: value is None
    )


class InlineMention(Wire):
    type: Literal["mention"]
    account: Account = Field(
        description="Eight-digit account of a current group member."
    )


class RenderedMention(InlineMention):
    text: str = Field(min_length=1)


MessagePart = Annotated[
    RenderedText | RenderedImage | RenderedMention, Field(discriminator="type")
]


class FormattedBody(Wire):
    body_format: BodyFormat | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class MentionRange(Wire):
    start: int = Field(
        ge=0, description="Inclusive UTF-16 offset within the text part."
    )
    end: int = Field(gt=0, description="Exclusive UTF-16 offset within the text part.")
    account: Account


class ComposerText(Text):
    mentions: list[MentionRange] | None = Field(
        default=None,
        min_length=1,
        description="Ordered selections in the source text. The server resolves their display names.",
    )

    @model_validator(mode="after")
    def valid_mention_ranges(self):
        if self.mentions is None:
            return self
        text = self.text.encode("utf-16-le")
        previous_end = 0
        for mention in self.mentions:
            start, end = mention.start * 2, mention.end * 2
            if (
                start < previous_end
                or end <= start + 2
                or end > len(text)
                or text[start : start + 2] != b"@\x00"
                or (end < len(text) and (text[end + 1] & 0xFC) == 0xDC)
            ):
                raise ValueError("invalid mention range")
            previous_end = end
        return self

    @model_serializer(mode="wrap")
    def omit_unused_mentions(self, handler):
        value = handler(self)
        if self.mentions is None:
            value.pop("mentions", None)
        return value


class MessageMentionSpan(MentionRange):
    part_index: int = Field(
        ge=0, description="Zero-based index of the rendered text part."
    )


MessageMentionSpans = Annotated[
    list[MessageMentionSpan],
    Field(
        min_length=1,
        description="Ordered, non-overlapping bindings in rendered body text.",
    ),
]


class SendMessage(SendTarget, FormattedBody):
    client_nonce: OperationId
    reply_to_message_id: OpaqueId | None = None
    content: list[
        Annotated[ComposerText | Image | InlineMention, Field(discriminator="type")]
    ] = Field(min_length=1, max_length=100)
    mentioned_accounts: list[Account] = Field(
        default_factory=list, max_length=100, json_schema_extra={"uniqueItems": True}
    )

    @model_validator(mode="after")
    def group_mentions(self):
        inline = any(
            isinstance(part, InlineMention)
            or (isinstance(part, ComposerText) and part.mentions)
            for part in self.content
        )
        if inline and self.mentioned_accounts:
            raise ValueError("use either inline mentions or mentioned_accounts")
        if self.body_format and (
            self.mentioned_accounts
            or any(
                isinstance(part, ComposerText) and part.mentions
                for part in self.content
            )
        ):
            raise ValueError("Markdown mentions require inline mention parts")
        if (inline or self.mentioned_accounts) and (
            self.conversation is None or self.conversation.type != "group"
        ):
            raise ValueError("mentions require a group conversation")
        if len(set(self.mentioned_accounts)) != len(self.mentioned_accounts):
            raise ValueError("mention accounts must be unique")
        if self.body_format is None and any(
            isinstance(part, Image) and part.markdown_source is not None
            for part in self.content
        ):
            raise ValueError("image Markdown source requires Markdown body format")
        return self


class SendAttachment(SendTarget):
    client_nonce: OperationId
    media_id: str
    reply_to_message_id: OpaqueId | None = None


class Media(Wire):
    media_id: str
    media_type: Literal["image", "video", "audio", "document", "other"]
    filename: str
    mime_type: str
    byte_size: int
    cover_media_id: str | None = None
    width: int | None = Field(
        default=None, gt=0, exclude_if=lambda value: value is None
    )
    height: int | None = Field(
        default=None, gt=0, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def image_dimensions(self):
        if (self.width is None) != (self.height is None) or (
            self.width is not None and self.media_type != "image"
        ):
            raise ValueError("image dimensions require both width and height")
        return self


class MessageEntry(Wire):
    id: str
    position: int
    created_at: str


class ReplyQuote(Wire):
    message_id: OpaqueId
    sender_account: Account | None
    sender_username: str | None
    preview: str
    recalled: Literal[True] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class RecallInfo(Wire):
    recalled_by: str
    recalled_by_name: str
    recalled_at: str


class RecallReceipt(Wire):
    message_id: OpaqueId
    recall: RecallInfo
    reedit_until: str | None = None
    pending: Literal[True] | None = Field(
        default=None,
        exclude_if=lambda value: value is None,
        description="Hidden for this sender while the authority has yet to confirm. No re-edit deadline.",
    )


class UserMessage(MessageEntry, FormattedBody):
    sender_account: Account
    kind: Literal["body", "attachment"]
    content: list[MessagePart] | None = None
    attachment: Media | None = None
    reply_to: ReplyQuote | None = None
    status: Literal["recalled"] | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    recall: RecallInfo | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    recall_state: Literal["pending", "failed"] | None = Field(
        default=None,
        exclude_if=lambda value: value is None,
        description="Sender-local recall attempt. A failed attempt carries content only if history access still permits it.",
    )
    recall_error: str | None = Field(
        default=None, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def recalled_projection(self):
        if self.status == "recalled" and (
            self.recall is None
            or self.content
            or self.attachment
            or self.reply_to
            or self.body_format
        ):
            raise ValueError("recalled messages carry metadata only")
        return self

    @model_serializer(mode="wrap")
    def omit_unused_reply(self, handler):
        value = handler(self)
        if self.reply_to is None:
            value.pop("reply_to", None)
        if value.get("mention_spans") is None:
            value.pop("mention_spans", None)
        return value


class Message(UserMessage):
    target_account: Account


class GroupMessage(UserMessage):
    conversation: GroupConversationRef
    sender_username: str
    mention_spans: MessageMentionSpans | None = None


class MemberJoined(Wire):
    type: Literal["member.joined"]
    account: Account
    username: str


class GroupRenamed(Wire):
    type: Literal["group.renamed"]
    old_name: str
    new_name: str


class GroupAnnouncementPublished(Wire):
    type: Literal["group.announcement_published"]
    announcement_id: OpaqueId


class SystemMessage(MessageEntry):
    kind: Literal["system"]
    conversation: ConversationRef
    system: Annotated[
        MemberJoined | GroupRenamed | GroupAnnouncementPublished,
        Field(discriminator="type"),
    ]
    text: str


ChatMessage = Message | GroupMessage | SystemMessage


class MessagePage(Wire):
    items: list[ChatMessage]
    next_position: int
    has_more: bool


class Operation(Wire):
    operation_id: OperationId
    kind: Literal["message", "download"]
    status: Literal["pending", "succeeded", "failed"]
    message: ChatMessage | None = None
    task_id: str | None = None
    error_code: str | None = None


class Event(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["message.available"] = "message.available"
    occurred_at: str
    message_id: str
    peer_account: Account
    position: int


class GroupMessageEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["message.available"] = "message.available"
    occurred_at: str
    message_id: str
    conversation: GroupConversationRef
    position: int
    membership_revision: int


class ConversationAccessEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["conversation.access_changed"] = "conversation.access_changed"
    occurred_at: str
    conversation: GroupConversationRef
    active: bool
    membership_revision: int
    history_through: int


class NotificationEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["notification.available"] = "notification.available"
    occurred_at: str
    notification_id: OpaqueId


class NotificationChangedEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["notification.changed"] = "notification.changed"
    occurred_at: str
    notification_id: OpaqueId


class MessageRecalledEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["message.recalled"] = "message.recalled"
    occurred_at: str
    message_id: OpaqueId
    conversation: AppConversationRef


class MessageRecallAttemptEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["message.recall_pending", "message.recall_failed"]
    occurred_at: str
    message_id: OpaqueId
    conversation: AppConversationRef
    error_code: str | None = Field(default=None, exclude_if=lambda value: value is None)


class AnnouncementChangedEvent(Wire):
    version: Literal[1] = 1
    event_id: int
    type: Literal["group.announcement_changed"] = "group.announcement_changed"
    occurred_at: str
    conversation: GroupConversationRef
    announcement_id: OpaqueId
    action: Literal["publish", "update", "delete"]


ChatReplayEvent = (
    Event
    | GroupMessageEvent
    | ConversationAccessEvent
    | NotificationEvent
    | NotificationChangedEvent
    | MessageRecalledEvent
    | MessageRecallAttemptEvent
    | AnnouncementChangedEvent
)


class EventPage(Wire):
    items: list[ChatReplayEvent | CallEvent]
    next_event_id: int
    has_more: bool


class Preview(Wire):
    id: str
    sender_account: Account
    sender_username: str
    preview_body: str


class User(Wire):
    account: Account
    username: str
    avatar_url: str
    avatar_version: str
    presence: Literal["online", "offline"]
    last_contact_at: str | None
    last_message: Preview | None


class UserPage(Wire):
    items: list[User]
    next_cursor: str | None


class Users(Wire):
    after_account: str = ""
    limit: int = Field(default=50, ge=1, le=100)


class Source(Wire):
    base64: str | None = None
    path: str | None = None
    url: str | None = None
    mime_type: str
    filename: str

    @model_validator(mode="after")
    def one_source(self):
        if sum(x is not None for x in (self.base64, self.path, self.url)) != 1:
            raise ValueError("Exactly one file source is required")
        return self


class LocalImage(Wire):
    type: Literal["image"]
    source: Source
    markdown_source: MarkdownSource | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    timeout_fallback: MarkdownSource | None = Field(
        default=None, exclude_if=lambda value: value is None
    )

    @model_validator(mode="after")
    def fallback_requires_source(self):
        if self.timeout_fallback is not None and self.markdown_source is None:
            raise ValueError("image fallback requires Markdown source")
        return self


LocalPart = Annotated[Text | LocalImage | InlineMention, Field(discriminator="type")]


class LocalBody(FormattedBody):
    content: list[LocalPart] = Field(min_length=1, max_length=100)

    def group_target(self):
        return self.conversation is not None and self.conversation.type == "group"

    @model_validator(mode="after")
    def part_formats(self):
        if self.body_format is None and any(
            isinstance(part, LocalImage) and part.markdown_source is not None
            for part in self.content
        ):
            raise ValueError("image Markdown source requires Markdown body format")
        if not self.group_target() and any(
            isinstance(part, InlineMention) for part in self.content
        ):
            raise ValueError("mentions require a group conversation")
        return self


class LocalSend(SendTarget, LocalBody):
    operation_id: OperationId


class LocalAttachment(SendTarget):
    operation_id: OperationId
    source: Source
    cover: Source | None = None


class AckResult(Wire):
    consumed_through: int


class VisibleImage(Wire):
    type: Literal["image"]
    data: str
    mime_type: Literal["image/png", "image/jpeg", "image/webp"]


class Presentation(Wire):
    receipt_id: str = Field(min_length=1)
    content_digest: str = Field(min_length=1)


class VisibleMessage(Wire):
    message: ChatMessage
    presentation: Presentation | None = None
    blocks: list[Annotated[RenderedText | VisibleImage, Field(discriminator="type")]]


class ReadResult(Wire):
    items: list[VisibleMessage]
    next_position: int
    has_more: bool


class OperationGet(Wire):
    operation_id: OperationId


class ConfirmedPresentation(Wire):
    confirmed_receipt_ids: list[str]
