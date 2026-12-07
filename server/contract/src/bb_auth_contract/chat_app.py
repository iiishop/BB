"""Authenticated application chat. Peer protocol types do not cross this boundary."""

from typing import Annotated, Literal

from pydantic import Field, model_serializer, model_validator

from . import chat, chat_alerts, chat_query, conversation, group
from .calls import CallRecord
from .chat_association import AssociatedGroupMessage, AssociatedMessage
from .conversation import AppConversationId, AppConversationRef, GroupConversationRef
from .federation_directory import GroupRef, Origin, UserRef
from .profile import PRESENCE_WINDOW_SECONDS, ProfileResponse
from .wire import Wire

PREFIX = "/chat/app"
FEDERATION_CAPABILITIES = (
    "directory_refs",
    "space_federation",
    "group_media_resume",
    "federation_events",
)
APP_CONVERSATION_PATTERN = conversation.APP_CONVERSATION_PATTERN
UserId = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]


class UserIdentity(Wire):
    user_id: UserId


class DirectoryNumber(Wire):
    kind: Literal["user", "group"]
    number: chat.Account


class DirectoryCandidate(Wire):
    ref: UserRef | GroupRef
    number: chat.Account
    name: str
    conversation: AppConversationRef | None
    origin: Origin
    source_label: str
    short_instance_id: str
    stale: bool


class DirectoryResolution(Wire):
    candidates: list[DirectoryCandidate]
    multiple: bool
    incomplete: bool
    unavailable: list[Origin]


class DirectoryRef(Wire):
    target_ref: UserRef | GroupRef


class DirectoryAddress(Wire):
    conversation: AppConversationRef
    user_id: UserId | None


class ApplicationCapabilities(Wire):
    capabilities: list[
        Literal[
            "directory_refs",
            "space_federation",
            "group_media_resume",
            "federation_events",
        ]
    ]


class AppUserProfile(ProfileResponse):
    avatar_url: str = Field(pattern=r"^(?:/avatars/[1-9][0-9]{7}\.png)?$")


class SendCapability(Wire):
    can_send: bool
    reason: str | None
    message: str | None


class AppAddress(chat.SendTarget):
    conversation: AppConversationRef | None = None


class AppMention(chat.InlineMention):
    user_id: UserId | None = Field(default=None, exclude_if=lambda value: value is None)


class AppMentionRange(chat.MentionRange):
    user_id: UserId | None = Field(default=None, exclude_if=lambda value: value is None)


class AppText(chat.ComposerText):
    mentions: list[AppMentionRange] | None = Field(default=None, min_length=1)


class AppSendMessage(AppAddress, chat.SendMessage):
    content: list[
        Annotated[AppText | chat.Image | AppMention, Field(discriminator="type")]
    ] = Field(min_length=1, max_length=100)


class AppSendAttachment(AppAddress, chat.SendAttachment):
    pass


class AppRecallMessage(Wire):
    conversation: AppConversationRef


class AppReplyQuote(chat.ReplyQuote):
    sender_id: UserId | None = Field(
        default=None, exclude_if=lambda value: value is None
    )


class AppDirectMessage(AssociatedMessage):
    reply_to: AppReplyQuote | None = None
    sender_id: UserId | None = None
    sender_username: str | None = None
    target_user_id: UserId | None = None


class AppGroupMessage(AssociatedGroupMessage):
    reply_to: AppReplyQuote | None = None
    sender_id: UserId | None = None


class PlainSystem(Wire):
    type: Literal["text"] = "text"


class AppSystemMessage(chat.SystemMessage):
    system: Annotated[
        chat.MemberJoined
        | chat.GroupRenamed
        | chat.GroupAnnouncementPublished
        | PlainSystem,
        Field(discriminator="type"),
    ]


class AppCallRecordMessage(AppDirectMessage):
    kind: Literal["call_record"]
    call_record: CallRecord


Message = AppDirectMessage | AppGroupMessage | AppSystemMessage
HistoryMessage = Message | AppCallRecordMessage


class AppHistoryPage(chat.MessagePage):
    items: list[HistoryMessage]
    send_capability: SendCapability


class AppMessageContext(chat_query.MessageContext):
    conversation: AppConversationRef | None = None
    items: list[HistoryMessage]


class AppMissedCallSeen(chat_query.MissedCallMarker):
    conversation_id: AppConversationId


class AppMissedCallSeenReceipt(Wire):
    seen_through_position: Annotated[int, Field(ge=1, le=9007199254740991)]


class AppGroupConversation(chat_query.GroupConversation):
    last_message: Message | None
    preview_message: Message | None = Field(
        default=None,
        description="Latest visible content, or null if none. Omitted on legacy rows or while pending.",
    )
    preview_pending: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )
    send_capability: SendCapability
    group_ref: GroupRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_serializer(mode="wrap")
    def serialize_preview(self, handler):
        output = handler(self)
        if self.preview_pending or "preview_message" not in self.model_fields_set:
            output.pop("preview_message", None)
        return output


class AppDirectConversation(chat_query.DirectConversation):
    conversation: AppConversationRef
    last_message: AppDirectMessage | AppCallRecordMessage
    preview_message: AppDirectMessage | AppCallRecordMessage | None = Field(
        default=None,
        description="Latest visible content, or null if none. Omitted on legacy rows.",
    )
    missed_call_unread: chat_query.MissedCallMarker | None = Field(
        default=None, exclude_if=lambda v: v is None
    )
    fallback_preview: AppDirectMessage | AppCallRecordMessage | None = Field(
        default=None,
        description="Latest visible content before the newest unread missed call, skipping missed calls for this viewer. Null if none, omitted without a missed call marker.",
    )
    peer_user_id: UserId
    avatar_url: str
    avatar_version: str
    send_capability: SendCapability
    peer_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_serializer(mode="wrap")
    def serialize_preview(self, handler):
        output = handler(self)
        if "preview_message" not in self.model_fields_set:
            output.pop("preview_message", None)
        if self.missed_call_unread is None:
            output.pop("fallback_preview", None)
        return output


class AppConversationPage(Wire):
    items: list[AppDirectConversation | AppGroupConversation]
    next_cursor: AppConversationId | None


AppPresence = Literal["online", "offline", "unknown"]
PresenceTTL = Annotated[
    int | None,
    Field(
        ge=0,
        le=PRESENCE_WINDOW_SECONDS,
        exclude_if=lambda value: value is None,
        description=(
            "Whole seconds remaining when observed for a locally confirmed online user. "
            "Zero expires immediately. Omitted for offline users and unobservable peers."
        ),
    ),
]


class AppDirectoryUser(group.DirectoryUser, UserIdentity):
    conversation: AppConversationRef | None
    presence: AppPresence
    presence_ttl_seconds: PresenceTTL = None
    user_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)


class AppContactPreview(chat.Preview):
    sender_id: UserId | None = None


class AppContact(chat.User, UserIdentity):
    conversation: AppConversationRef | None
    presence: AppPresence
    presence_ttl_seconds: PresenceTTL = None
    last_message: AppContactPreview | None
    preview_message: AppContactPreview | None = None
    missed_call_unread: chat_query.MissedCallMarker | None = Field(
        default=None, exclude_if=lambda v: v is None
    )
    fallback_preview: AppContactPreview | None = Field(
        default=None,
        description="Latest visible content before the newest unread missed call, skipping missed calls for this viewer. Null if none, omitted without a missed call marker.",
    )
    user_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_serializer(mode="wrap")
    def serialize_preview(self, handler):
        output = handler(self)
        if "preview_message" not in self.model_fields_set:
            output.pop("preview_message", None)
        if self.missed_call_unread is None:
            output.pop("fallback_preview", None)
        return output


class CursorQuery(Wire):
    cursor: chat.OpaqueId | None = None
    limit: int = Field(default=50, ge=1, le=100)


class AppUserSearch(CursorQuery):
    query: Annotated[str, Field(min_length=1, max_length=24)]
    include_refs: bool = False


class AppDirectoryPage(Wire):
    items: list[AppDirectoryUser]
    next_cursor: chat.OpaqueId | None


class AppUserPage(Wire):
    items: list[AppContact]
    next_cursor: chat.OpaqueId | None


class AppGroupProfile(group.GroupProfile):
    send_capability: SendCapability


class AppGroupSearchResult(Wire):
    items: list[AppGroupProfile]


class AppGroupMembers(group.GroupTarget, CursorQuery):
    conversation: GroupConversationRef | None = None
    group_ref: GroupRef | None = None
    include_counts: bool = False
    include_refs: bool = False

    @model_validator(mode="after")
    def one_group(self):
        if (self.conversation is None) == (self.group_ref is None):
            raise ValueError("select one conversation or group_ref")
        return self


class AppGroupMember(group.GroupMember, UserIdentity):
    user_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)


class AppGroupMemberPage(Wire):
    items: list[AppGroupMember]
    next_cursor: chat.OpaqueId | None
    counts: group.GroupMemberCounts | None = None


class AppGroupInvite(group.GroupTarget):
    user_ids: list[UserId] = Field(min_length=1, max_length=100)


class AppGroupRemove(group.GroupTarget, UserIdentity):
    pass


class SendUnavailableDetail(Wire):
    code: Literal["send_unavailable"]
    message: str
    fields: list = Field(max_length=0)


class SendUnavailable(Wire):
    error: SendUnavailableDetail
    send_capability: SendCapability


POST = {
    "/users/search": ("search_users", AppUserSearch, AppDirectoryPage),
    "/groups/search": ("search_groups", group.GroupNumberRequest, AppGroupSearchResult),
    "/groups/profile": ("profile", group.GroupTarget, AppGroupProfile),
    "/directory/resolve-number": (
        "resolve_number",
        DirectoryNumber,
        DirectoryResolution,
    ),
    "/directory/resolve-ref": ("resolve_ref", DirectoryRef, DirectoryAddress),
    "/groups/members": ("members", AppGroupMembers, AppGroupMemberPage),
    "/groups/invite": ("invite", AppGroupInvite, group.GroupRequests),
    "/groups/apply": ("apply", group.GroupTarget, group.GroupRequests),
    "/groups/remove_member": ("remove", AppGroupRemove, AppGroupProfile),
    "/groups/leave": ("leave", group.GroupTarget, AppGroupProfile),
    "/groups/dissolve": ("dissolve", group.GroupTarget, AppGroupProfile),
}


class AppAlertSummaryQuery(chat_alerts.AlertSummaryQuery):
    after_conversation_id: AppConversationId | None = None


class AppAlertSummary(chat_alerts.ClientAlertSummary):
    conversation_id: AppConversationId


class AppAlertSummaryPage(chat_alerts.ClientAlertSummaryPage):
    items: list[AppAlertSummary]
    next_cursor: AppConversationId | None


class AppAlertQuery(chat_alerts.AlertQuery):
    conversation_id: AppConversationId


class AppMarkAlertsSeen(chat_alerts.MarkAlertsSeen):
    conversation_id: AppConversationId
