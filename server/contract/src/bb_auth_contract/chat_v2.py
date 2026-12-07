"""DEA-467 local-client v2 wire authority; no runtime or authentication implementation.

Export with contract/export_chat_v2.py. This is the sole local business protocol.
"""

from typing import Annotated, Generic, Literal, TypeVar

from pydantic import ConfigDict, Field, model_serializer, model_validator

from . import (
    announcements,
    calls,
    chat_alerts,
    chat_app,
    cover,
    group,
    mentions,
    profile,
    replies,
)
from . import chat as v1
from . import chat_query as query
from .conversation import (  # noqa: F401 - preserve the existing export
    AppConversationRef,
    GroupConversationRef,
    LocalConversationRef,
)
from .federation import Hex32
from .federation_directory import GroupRef, UserRef
from .resource_refs import MediaRef, SpacePostRef

VERSION = "dea467-local-v2"
Opaque = Annotated[
    str, Field(min_length=1, max_length=200, pattern=r"^[A-Za-z0-9_-]+$")
]
Revision = Annotated[int, Field(ge=1, le=9007199254740991)]
Position = Annotated[int, Field(ge=0, le=9007199254740991)]
OwnerKey = Annotated[str, Field(pattern=r"^[A-Za-z0-9_-]{43}$")]
OWNER_HEADER = "X-BB-Consumer-Key"


class AuthIdentity(v1.Wire):
    account: v1.Account
    auth_generation: Opaque


class ExpectedIdentity(AuthIdentity):
    consumer_id: Opaque
    binding_revision: Revision


class Empty(v1.Wire):
    pass


class Negotiate(v1.Wire):
    supported_versions: list[int] = Field(min_length=1, max_length=8)
    want_features: list[Opaque] | None = Field(
        default=None,
        description="Optional feature names. Ignore names that are not supported.",
        max_length=16,
        exclude_if=lambda v: v is None,
    )


class Negotiated(v1.Wire):
    selected_version: Literal[2]
    contract: Literal[VERSION]
    owner_header: Literal[OWNER_HEADER]
    features: list[Opaque] | None = Field(
        default=None,
        description="Negotiated optional features. Consumers ignore unknown names.",
        max_length=16,
        exclude_if=lambda v: v is None,
    )


SERVER_READINESS_FEATURE = "server_readiness"
SERVER_READINESS_PATH = "/health/schema"
BRIDGE_CONTRACT_VERSION = 1


class ServerReadiness(v1.Wire):
    bridge_contract_version: Annotated[int, Field(ge=1)] = Field(
        description="Version of the server contract required by the v2 bridge."
    )
    current_schema_version: Position | None
    expected_schema_version: Position
    state: Literal[
        "ready", "migration_pending", "migration_in_progress",
        "schema_version_ahead", "storage_busy", "storage_unavailable",
    ]


class StatusRequest(v1.Wire):
    include_server_readiness: bool = Field(
        default=False,
        description="Request the remote readiness passthrough after negotiating server_readiness.",
    )


class Status(v1.Wire):
    protocol_version: Literal[2]
    auth: AuthIdentity | None
    server_readiness: ServerReadiness | None = Field(
        default=None,
        description=(
            "When server_readiness was negotiated, pass through GET /health/schema. "
            "Use null only for an older server without that route (404). "
            "On transport failure surface the local upstream error with retry semantics. "
            "Legacy v2 clients may omit the field."
        ),
    )


class CreateConsumer(v1.Wire):
    expected_auth: AuthIdentity
    session_id: Opaque


class GetConsumer(v1.Wire):
    expected_auth: AuthIdentity
    consumer_id: Opaque


class BindConsumer(GetConsumer):
    expected_binding_revision: Revision
    session_id: Opaque


class Binding(v1.Wire):
    identity: ExpectedIdentity
    session_id: Opaque
    active: bool


class Protected(v1.Wire):
    expected_identity: ExpectedIdentity


class ProfileView(Protected):
    account: v1.Account | None = None
    user_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_validator(mode="after")
    def unambiguous_target(self):
        if self.account is not None and self.user_ref is not None:
            raise ValueError("select one account or user_ref")
        return self


class ProfileCover(Protected, cover.CoverUpload):
    pass


class ProfileNickname(Protected, profile.NicknameUpdate):
    @model_validator(mode="after")
    def normalized(self):
        self.value = profile.nickname(self.value)
        return self


class ProfileSignature(Protected, profile.SignatureUpdate):
    @model_validator(mode="after")
    def normalized(self):
        self.value = profile.signature(self.value)
        return self


class ProfileAvatar(Protected, profile.AvatarUpdate):
    model_config = ConfigDict(
        strict=True,
        extra="forbid",
        hide_input_in_errors=True,
        json_schema_extra={
            "minProperties": 2,
            "maxProperties": 2,
            "oneOf": [{"required": [name]} for name in ("path", "url", "base64")],
        },
    )

    @model_validator(mode="after")
    def one_source(self):
        profile.parse_profile_tool(
            "update_avatar",
            {
                key: getattr(self, key)
                for key in self.model_fields_set
                if key != "expected_identity"
            },
        )
        return self


class Users(Protected, v1.Users):
    number: v1.Account | None = Field(default=None, exclude_if=lambda v: v is None)
    federation: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def exact_lookup_has_no_cursor(self):
        if self.number is not None and self.after_account:
            raise ValueError("an exact number lookup has no cursor")
        return self


class Send(Protected, v1.LocalSend):
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    def group_target(self):
        return isinstance(self.target_ref, GroupRef) or super().group_target()

    @model_validator(mode="after")
    def one_target(self):
        if (
            sum(
                v is not None
                for v in (self.target_ref, self.target_account, self.conversation)
            )
            != 1
        ):
            raise ValueError("select one target")
        return self


class Attachment(Protected, v1.LocalAttachment):
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def one_target(self):
        if (
            sum(
                v is not None
                for v in (self.target_ref, self.target_account, self.conversation)
            )
            != 1
        ):
            raise ValueError("select one target")
        return self


class ListUnreadReplies(Protected, replies.UnreadRepliesQuery):
    pass


class ListDirectReplies(Protected, replies.DirectRepliesQuery):
    pass


class SendReply(Protected, replies.SendReply):
    pass


class Peer(Protected):
    account: v1.Account | None = None  # Legacy peer selector.
    conversation: LocalConversationRef | None = None
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def one_conversation(self):
        if (
            sum(
                v is not None
                for v in (self.account, self.conversation, self.target_ref)
            )
            != 1
        ):
            raise ValueError("select one peer account, conversation or target_ref")
        return self


class Read(Peer, query.HistoryQuery):
    unread_only: bool = False


class Conversations(Protected, query.ConsumerConversationQuery):
    federation: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class ConversationPreview(v1.Wire):
    preview_message: chat_app.HistoryMessage | None = None

    @model_serializer(mode="wrap")
    def serialize_preview(self, handler):
        output = handler(self)
        if "preview_message" not in self.model_fields_set:
            output.pop("preview_message", None)
        return output


class DirectConversationDiscovery(query.ConsumerConversation, ConversationPreview):
    conversation: LocalConversationRef
    last_message: chat_app.AppDirectMessage
    peer_user_id: chat_app.UserId | None = Field(
        default=None, exclude_if=lambda value: value is None
    )
    peer_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)
    missed_call_unread: query.MissedCallMarker | None = Field(
        default=None, exclude_if=lambda v: v is None
    )
    fallback_preview: (
        chat_app.AppDirectMessage | chat_app.AppCallRecordMessage | None
    ) = Field(
        default=None,
        description="Latest visible content before the newest unread missed call, skipping missed calls for this viewer. Null if none, omitted without a missed call marker.",
    )

    @model_serializer(mode="wrap")
    def serialize_preview(self, handler):
        output = super().serialize_preview(handler)
        if self.missed_call_unread is None:
            output.pop("fallback_preview", None)
        return output


class GroupConversationDiscovery(query.ConsumerGroupConversation, ConversationPreview):
    last_message: chat_app.Message | None
    group_ref: GroupRef | None = Field(default=None, exclude_if=lambda v: v is None)
    preview_pending: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class ConversationDiscoveryPage(query.ConsumerConversationPage):
    items: list[DirectConversationDiscovery | GroupConversationDiscovery]


class ListMentionGroups(Protected, chat_alerts.AlertSummaryQuery):
    pass


class ListMentions(Protected, mentions.MentionQuery):
    pass


class SendGroupMention(Protected, mentions.GroupMentionSend):
    pass


class GetMessage(Protected, query.MessageQuery):
    pass


class GetContext(Protected, query.ContextQuery):
    conversation: LocalConversationRef | None = None


class LocalVisibleMessage(v1.VisibleMessage):
    message: chat_app.Message


class LocalVisibleQueryMessage(query.VisibleQueryMessage):
    item: LocalVisibleMessage


class LocalVisibleContext(query.VisibleContext):
    conversation: LocalConversationRef | None = None
    items: list[LocalVisibleMessage] = Field(min_length=1, max_length=99)


class LocalReadResult(v1.ReadResult):
    items: list[LocalVisibleMessage]


class Wait(Peer):
    seen_position: Position
    timeout: Literal[30, 60, 120] = 60


class Ack(Peer):
    through_position: Position


class Consumption(v1.Wire):
    consumed_through: Position


class ConsumptionKey(v1.Wire):
    home_instance_id: Hex32
    identity: ExpectedIdentity
    conversation: LocalConversationRef
    target_ref: UserRef | GroupRef
    membership_revision: Revision | None

    @model_validator(mode="after")
    def check_membership(self):
        is_group = isinstance(self.target_ref, GroupRef)
        if is_group != (self.conversation.type == "group") or is_group != (
            self.membership_revision is not None
        ):
            raise ValueError("only group consumption keys have a membership revision")
        return self


class ScopedConsumption(Consumption):
    consumption_key: ConsumptionKey


class Confirm(Protected):
    attempt_id: Opaque
    request_digest: str = Field(pattern=r"^[a-f0-9]{64}$")
    receipt_ids: list[Opaque] = Field(min_length=1, max_length=100)


class OperationGet(Protected, v1.OperationGet):
    pass


class Operation(v1.Operation):
    status: Literal["pending", "uncertain", "succeeded", "failed"]
    message: v1.ChatMessage | chat_app.Message | None = None
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def outcome(self):
        if self.status in ("pending", "uncertain") and (
            self.message is not None or self.error_code is not None
        ):
            raise ValueError("unknown outcome cannot claim success or terminal failure")
        if (
            self.status == "succeeded"
            and self.kind == "message"
            and self.message is None
        ):
            raise ValueError("successful message needs durable result")
        if (
            self.status == "succeeded"
            and self.kind == "download"
            and self.task_id is None
        ):
            raise ValueError("successful download plan needs task ID")
        if self.status == "failed" and not self.error_code:
            raise ValueError("terminal failure needs a code")
        return self


class DownloadStart(Protected):
    operation_id: v1.OperationId
    media_id: str = Field(min_length=1, max_length=200)
    directory: str | None = None
    source_ref: MediaRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_validator(mode="after")
    def matching_media(self):
        if self.source_ref and self.source_ref.media_id != self.media_id:
            raise ValueError("media identifiers must agree")
        return self


class DownloadGet(Protected):
    task_id: Opaque


class Download(v1.Wire):
    task_id: Opaque
    operation_id: v1.OperationId
    origin_identity: ExpectedIdentity
    status: Literal["pending", "running", "uncertain", "succeeded", "failed"]
    planned_path: str
    actual_path: str | None = None
    error_code: str | None = None
    source_ref: MediaRef | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_validator(mode="after")
    def paths(self):
        if (self.actual_path is not None) != (self.status == "succeeded"):
            raise ValueError("actual_path only on success")
        return self


class Subscribe(Protected):
    peer_account: v1.Account | None = None
    conversation: LocalConversationRef | None = None
    discover: bool = False
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def selection(self):
        if (
            sum(
                (
                    self.peer_account is not None,
                    self.conversation is not None,
                    self.target_ref is not None,
                    self.discover,
                )
            )
            != 1
        ):
            raise ValueError("select one peer, conversation or discovery")
        if self.peer_account == self.expected_identity.account:
            raise ValueError("self conversation is unsupported")
        if (
            self.conversation
            and self.conversation.type == "direct"
            and self.conversation.id.count(":") == 2
            and self.expected_identity.account
            not in self.conversation.id.split(":")[1:]
        ):
            raise ValueError("conversation does not belong to the current account")
        return self


class Subscription(v1.Wire):
    peer_account: v1.Account | None
    conversation: LocalConversationRef | None
    discover: bool
    target_ref: UserRef | GroupRef | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class NotificationSettings(v1.Wire):
    enabled: bool
    revision: Revision
    skip_source_through: Position


class SetNotifications(Protected):
    enabled: bool


class NotificationChanges(Protected):
    retry_cursors: list[Annotated[int, Field(ge=1, le=9007199254740991)]] = Field(
        default_factory=list, max_length=100
    )
    after_cursor: Position = 0
    through_cursor: Position | None = None
    limit: int = Field(default=100, ge=1, le=100)
    federation: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class NotificationSummary(v1.Wire):
    conversation: LocalConversationRef
    peer_account: v1.Account
    display_name: str
    new_count: int = Field(ge=1)
    incoming_unread: Position
    last_message: query.MessagePreview
    peer_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)


class DeferredNotification(v1.Wire):
    cursor: int = Field(ge=1, le=9007199254740991)
    peer_account: v1.Account
    error_code: Literal[
        "not_found", "upstream_unavailable", "upstream_timeout", "network_error"
    ]
    peer_ref: UserRef | None = Field(default=None, exclude_if=lambda v: v is None)


class GroupNotificationSummary(v1.Wire):
    conversation: GroupConversationRef
    display_name: str
    membership_revision: Revision
    new_count: int = Field(ge=1)
    incoming_unread: Position
    last_message: query.MessagePreview
    group_ref: GroupRef | None = Field(default=None, exclude_if=lambda v: v is None)


class DeferredGroupNotification(v1.Wire):
    cursor: int = Field(ge=1, le=9007199254740991)
    conversation: GroupConversationRef
    membership_revision: Revision
    error_code: Literal[
        "not_found", "upstream_unavailable", "upstream_timeout", "network_error"
    ]
    group_ref: GroupRef | None = Field(default=None, exclude_if=lambda v: v is None)


class BusinessNoticePreview(v1.Wire):
    notification_id: group.OpaqueId
    type: group.OpaqueId
    text: str = Field(max_length=160)
    truncated: bool


class BusinessNoticeSummary(v1.Wire):
    new_count: int = Field(ge=1)
    unread_count: Position
    pending_count: Position
    last_notice: BusinessNoticePreview


class NotificationPage(v1.Wire):
    deferred: list[DeferredNotification | DeferredGroupNotification]
    settings: NotificationSettings
    items: list[NotificationSummary | GroupNotificationSummary]
    business_notices: BusinessNoticeSummary | None = None
    next_cursor: Position
    through_cursor: Position
    has_more: bool


class EventsRead(Protected):
    after_cursor: Position = 0
    limit: int = Field(default=50, ge=1, le=100)
    federation: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class EventsWait(EventsRead):
    timeout: Literal[30, 60, 120] = 60


class EventBase(v1.Wire):
    version: Literal[2]
    event_id: Opaque
    origin_identity: ExpectedIdentity


class MessageEvent(EventBase):
    conversation: LocalConversationRef
    type: Literal["message.available"]
    peer_account: v1.Account
    position: int = Field(ge=1, le=9007199254740991)


class GroupMessageEvent(EventBase):
    conversation: GroupConversationRef
    type: Literal["message.available"]
    membership_revision: Revision
    position: int = Field(ge=1, le=9007199254740991)


class FederatedMessageEvent(EventBase):
    type: Literal["federation.message_available"]
    conversation: LocalConversationRef
    target_ref: UserRef | GroupRef
    message_id: v1.OpaqueId
    position: int = Field(ge=1, le=9007199254740991)
    membership_revision: Revision | None


class AccessChangedEvent(EventBase):
    conversation: GroupConversationRef
    type: Literal["conversation.access_changed"]
    active: bool
    membership_revision: Revision
    history_through: Position


class BusinessNoticeEvent(EventBase):
    type: Literal["notification.available"]
    notification_id: group.OpaqueId


class MessageRecalledEvent(EventBase):
    type: Literal["message.recalled"]
    conversation: LocalConversationRef
    message_id: v1.OpaqueId


class MessageRecallAttemptEvent(EventBase):
    type: Literal["message.recall_pending", "message.recall_failed"]
    conversation: LocalConversationRef
    message_id: v1.OpaqueId
    error_code: str | None = Field(default=None, exclude_if=lambda value: value is None)


class AnnouncementChangedEvent(EventBase):
    type: Literal["group.announcement_changed"]
    conversation: GroupConversationRef
    announcement_id: v1.OpaqueId
    action: Literal["publish", "update", "delete"]


class DownloadSucceeded(EventBase):
    type: Literal["download.succeeded"]
    task_id: Opaque
    operation_id: v1.OperationId
    actual_path: str = Field(min_length=1)


class DownloadFailed(EventBase):
    type: Literal["download.failed"]
    task_id: Opaque
    operation_id: v1.OperationId
    error_code: Opaque


class VoiceCallEvent(EventBase, calls.CallEventAddress):
    type: Literal["call.incoming", "call.changed"]
    call: calls.CallStatus


class ReadVoiceCall(Protected, calls.CallLookup):
    pass


class ControlVoiceCall(Protected, calls.CallControl):
    pass


class ReadVoiceCallOperation(Protected, calls.CallOperationQuery):
    pass


class ResourceChangedEvent(EventBase):
    type: Literal[
        "profile.changed",
        "profile.access_revoked",
        "space.changed",
        "space.access_revoked",
        "space.follow_changed",
        "media.revoked",
    ]
    resource: UserRef | MediaRef | SpacePostRef
    revision: Position


LocalEvent = (
    MessageEvent
    | GroupMessageEvent
    | FederatedMessageEvent
    | AccessChangedEvent
    | BusinessNoticeEvent
    | MessageRecalledEvent
    | MessageRecallAttemptEvent
    | AnnouncementChangedEvent
    | DownloadSucceeded
    | DownloadFailed
    | ResourceChangedEvent
)


class EventEntry(v1.Wire):
    cursor: int = Field(ge=1, le=9007199254740991)
    event: LocalEvent


class EventPage(v1.Wire):
    items: list[EventEntry]
    next_cursor: Position
    has_more: bool


class EventWait(EventPage):
    reason: Literal["events", "timeout", "cancelled", "disconnected"]


class VoiceEventsRead(EventsRead):
    """A supplied selector defines this pull even with other active subscriptions.

    Advance the cursor past unmatched calls. Preserve consumer events such as
    download.* regardless of the call selector.
    """

    include_calls: Literal[True]
    peer_account: v1.Account | None = Field(
        default=None,
        description="Match only same-server voice events for this local peer account.",
    )
    conversation: LocalConversationRef | None = Field(
        default=None,
        description="Match the exact direct conversation ID, local or cross-server.",
    )

    @model_validator(mode="after")
    def voice_selection(self):
        viewer = self.expected_identity.account
        if self.peer_account is not None and self.conversation is not None:
            raise ValueError("select at most one peer account or conversation")
        if self.peer_account == viewer:
            raise ValueError("self conversation is unsupported")
        if self.conversation is not None:
            if self.conversation.type != "direct":
                raise ValueError("voice selection requires a direct conversation")
            accounts = self.conversation.id.split(":")[1:]
            if len(accounts) == 2 and viewer not in accounts:
                raise ValueError("conversation does not belong to the current account")
        return self


class VoiceEventsWait(VoiceEventsRead, EventsWait):
    """Continue the same wait after advancing past a page of only unmatched calls."""


class VoiceEventEntry(EventEntry):
    event: LocalEvent | VoiceCallEvent


class VoiceEventPage(EventPage):
    items: list[VoiceEventEntry]


class VoiceEventWait(EventWait):
    items: list[VoiceEventEntry]


class WaitResult(LocalReadResult):
    reason: Literal["messages", "timeout", "cancelled", "disconnected"]


T = TypeVar("T")


class Reply(v1.Wire, Generic[T]):
    identity: ExpectedIdentity
    result: T


class RecallMessage(Protected):
    conversation: LocalConversationRef
    message_id: v1.OpaqueId


class ReadGroupAnnouncements(Protected):
    conversation: GroupConversationRef
    command: Annotated[
        announcements.ListAnnouncements | announcements.GetAnnouncement,
        Field(discriminator="action"),
    ]


class GroupAnnouncementsReply(
    Reply[announcements.AnnouncementsPage | announcements.AnnouncementDetail]
):
    pass


class PublishGroupAnnouncement(Protected):
    conversation: GroupConversationRef
    command: announcements.PublishAnnouncement


class UpdateGroupAnnouncement(Protected):
    conversation: GroupConversationRef
    command: announcements.UpdateAnnouncement


class DeleteGroupAnnouncement(Protected):
    conversation: GroupConversationRef
    command: announcements.DeleteAnnouncement


class StageGroupAnnouncementImage(Protected, announcements.AnnouncementImageUpload):
    pass


class ReadGroupAnnouncementImage(Protected, announcements.AnnouncementImageRead):
    pass


class Error(v1.Wire):
    code: str = Field(pattern=r"^[a-z_]+$", max_length=80)
    message: str = Field(max_length=200)
    fields: list[str] = Field(max_length=20)


class ErrorEnvelope(v1.Wire):
    error: Error


# (route, request, response, success status, requires owner capability)
BOOTSTRAP = {
    "negotiate": ("/v2/protocol/negotiate", Negotiate, Negotiated, 200, False),
    "status": ("/v2/status", StatusRequest, Status, 200, False),
    "consumer_create": ("/v2/consumers/create", CreateConsumer, Binding, 200, True),
    "consumer_get": ("/v2/consumers/get", GetConsumer, Binding, 200, True),
    "consumer_bind": ("/v2/consumers/bind", BindConsumer, Binding, 200, True),
}
BUSINESS = {
    "view_cover": (
        "/v2/profile/view_cover",
        ProfileView,
        Reply[cover.CoverImageResponse],
        200,
        True,
    ),
    "update_cover": (
        "/v2/profile/update_cover",
        ProfileCover,
        Reply[cover.CoverResponse],
        200,
        True,
    ),
    "view_avatar": (
        "/v2/profile/view_avatar",
        ProfileView,
        Reply[profile.AvatarImageResponse],
        200,
        True,
    ),
    "update_avatar": (
        "/v2/profile/update_avatar",
        ProfileAvatar,
        Reply[profile.AvatarResponse],
        200,
        True,
    ),
    "view_nickname": (
        "/v2/profile/view_nickname",
        ProfileView,
        Reply[profile.AccountResponse],
        200,
        True,
    ),
    "update_nickname": (
        "/v2/profile/update_nickname",
        ProfileNickname,
        Reply[profile.AccountResponse],
        200,
        True,
    ),
    "view_signature": (
        "/v2/profile/view_signature",
        ProfileView,
        Reply[profile.SignatureResponse],
        200,
        True,
    ),
    "update_signature": (
        "/v2/profile/update_signature",
        ProfileSignature,
        Reply[profile.SignatureResponse],
        200,
        True,
    ),
    "get_notifications": (
        "/v2/notifications/get",
        Protected,
        Reply[NotificationSettings],
        200,
        True,
    ),
    "set_notifications": (
        "/v2/notifications/set",
        SetNotifications,
        Reply[NotificationSettings],
        200,
        True,
    ),
    "notification_changes": (
        "/v2/notifications/changes",
        NotificationChanges,
        Reply[NotificationPage],
        200,
        True,
    ),
    "list_conversations": (
        "/v2/chat/list_conversations",
        Conversations,
        Reply[ConversationDiscoveryPage],
        200,
        True,
    ),
    "get_message": (
        "/v2/chat/get_message",
        GetMessage,
        Reply[LocalVisibleQueryMessage],
        200,
        True,
    ),
    "get_context": (
        "/v2/chat/get_context",
        GetContext,
        Reply[LocalVisibleContext],
        200,
        True,
    ),
    "list_users": (
        "/v2/chat/list_users",
        Users,
        Reply[v1.UserPage | chat_app.AppUserPage | chat_app.DirectoryResolution],
        200,
        True,
    ),
    "list_unread_replies": (
        "/v2/chat/list_unread_replies",
        ListUnreadReplies,
        Reply[replies.UnreadReplyPage],
        200,
        True,
    ),
    "list_direct_replies": (
        "/v2/chat/list_direct_replies",
        ListDirectReplies,
        Reply[replies.DirectReplyPage],
        200,
        True,
    ),
    "send_reply": ("/v2/chat/send_reply", SendReply, Reply[v1.ChatMessage], 200, True),
    "send_message": (
        "/v2/chat/send_message",
        Send,
        Reply[v1.ChatMessage | chat_app.Message],
        200,
        True,
    ),
    "send_attachment": (
        "/v2/chat/send_attachment",
        Attachment,
        Reply[v1.ChatMessage | chat_app.Message],
        200,
        True,
    ),
    "read_messages": (
        "/v2/chat/read_messages",
        Read,
        Reply[LocalReadResult],
        200,
        True,
    ),
    "wait_messages": ("/v2/chat/wait_messages", Wait, Reply[WaitResult], 200, True),
    "ack_messages": (
        "/v2/chat/ack_messages",
        Ack,
        Reply[v1.AckResult | ScopedConsumption],
        200,
        True,
    ),
    "get_consumption": (
        "/v2/chat/consumption",
        Peer,
        Reply[ScopedConsumption | Consumption],
        200,
        True,
    ),
    "confirm_presentation": (
        "/v2/chat/confirm_presentation",
        Confirm,
        Reply[v1.ConfirmedPresentation],
        200,
        True,
    ),
    "start_download": (
        "/v2/downloads/start",
        DownloadStart,
        Reply[Download],
        202,
        True,
    ),
    "get_download": ("/v2/downloads/get", DownloadGet, Reply[Download], 200, True),
    "get_operation": ("/v2/operations/get", OperationGet, Reply[Operation], 200, True),
    "events_subscribe": (
        "/v2/events/subscribe",
        Subscribe,
        Reply[Subscription],
        200,
        True,
    ),
    "events_read": ("/v2/events/read", EventsRead, Reply[EventPage], 200, True),
    "events_wait": ("/v2/events/wait", EventsWait, Reply[EventWait], 200, True),
    "list_unread_mention_groups": (
        "/v2/chat/list_unread_mention_groups",
        ListMentionGroups,
        Reply[chat_alerts.AlertSummaryPage],
        200,
        True,
    ),
    "list_unread_mentions": (
        "/v2/chat/list_unread_mentions",
        ListMentions,
        Reply[mentions.MentionPage],
        200,
        True,
    ),
    "send_group_mention": (
        "/v2/chat/send_group_mention",
        SendGroupMention,
        Reply[v1.GroupMessage],
        200,
        True,
    ),
}


# Release with the corresponding Dart handlers and MCP registration in DEA-503.
class CreateGroup(Protected, group.GroupCreate):
    pass


class FindGroup(Protected, group.GroupNumberRequest):
    federation: Literal[True] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )


class UpdateGroup(Protected, group.GroupUpdate):
    pass


class Directory(Protected, group.DirectoryQuery):
    pass


class ListMembers(Protected, group.GroupMembers):
    conversation: GroupConversationRef | None = None
    group_ref: GroupRef | None = Field(default=None, exclude_if=lambda v: v is None)
    cursor: Opaque | None = Field(default=None, exclude_if=lambda v: v is None)

    @model_validator(mode="after")
    def one_group(self):
        if (self.conversation is None) == (self.group_ref is None):
            raise ValueError("select one conversation or group_ref")
        if self.cursor is not None and self.after_account:
            raise ValueError("select one cursor")
        return self


class GroupInvite(Protected, group.GroupInvite):
    pass


class GroupTarget(Protected, group.GroupTarget):
    pass


class GroupRemove(Protected, group.GroupRemove):
    pass


class ListNotices(Protected, group.Notices):
    pass


class NoticeId(Protected, group.NoticeId):
    pass


class ExecuteNoticeAction(Protected, group.NoticeActionRequest):
    pass


GROUP_BUSINESS = {
    "create_group": (
        "/v2/groups/create",
        CreateGroup,
        Reply[group.GroupProfile],
        200,
        True,
    ),
    "find_group": (
        "/v2/groups/find",
        FindGroup,
        Reply[group.GroupProfile | chat_app.DirectoryResolution],
        200,
        True,
    ),
    "update_group": (
        "/v2/groups/update",
        UpdateGroup,
        Reply[group.GroupProfile],
        200,
        True,
    ),
    "list_directory": (
        "/v2/directory/list",
        Directory,
        Reply[group.DirectoryPage],
        200,
        True,
    ),
    "list_group_members": (
        "/v2/groups/members",
        ListMembers,
        Reply[group.GroupMemberPage | chat_app.AppGroupMemberPage],
        200,
        True,
    ),
    "invite_to_group": (
        "/v2/groups/invite",
        GroupInvite,
        Reply[group.GroupRequests],
        200,
        True,
    ),
    "apply_to_group": (
        "/v2/groups/apply",
        GroupTarget,
        Reply[group.GroupRequests],
        200,
        True,
    ),
    "leave_group": (
        "/v2/groups/leave",
        GroupTarget,
        Reply[group.GroupProfile],
        200,
        True,
    ),
    "remove_group_member": (
        "/v2/groups/remove_member",
        GroupRemove,
        Reply[group.GroupProfile],
        200,
        True,
    ),
    "dissolve_group": (
        "/v2/groups/dissolve",
        GroupTarget,
        Reply[group.GroupProfile],
        200,
        True,
    ),
    "list_notices": (
        "/v2/notices/list",
        ListNotices,
        Reply[group.NoticePage],
        200,
        True,
    ),
    "mark_notice_read": (
        "/v2/notices/mark_read",
        NoticeId,
        Reply[group.Notice],
        200,
        True,
    ),
    "execute_notice_action": (
        "/v2/notices/execute_action",
        ExecuteNoticeAction,
        Reply[group.Notice],
        200,
        True,
    ),
}
BUSINESS.update(
    {
        "recall_message": (
            "/v2/chat/recall_message",
            RecallMessage,
            Reply[v1.RecallReceipt],
            200,
            True,
        ),
        "read_group_announcements": (
            "/v2/groups/announcements",
            ReadGroupAnnouncements,
            GroupAnnouncementsReply,
            200,
            True,
        ),
        "publish_group_announcement": (
            "/v2/groups/announcements/publish",
            PublishGroupAnnouncement,
            Reply[announcements.AnnouncementDetail],
            200,
            True,
        ),
        "update_group_announcement": (
            "/v2/groups/announcements/update",
            UpdateGroupAnnouncement,
            Reply[announcements.AnnouncementDetail],
            200,
            True,
        ),
        "stage_group_announcement_image": (
            "/v2" + announcements.IMAGE_STAGE_PATH,
            StageGroupAnnouncementImage,
            Reply[v1.Media],
            200,
            True,
        ),
        "read_group_announcement_image": (
            "/v2/groups/announcements/images/read",
            ReadGroupAnnouncementImage,
            Reply[announcements.AnnouncementImageData],
            200,
            True,
        ),
        "delete_group_announcement": (
            "/v2/groups/announcements/delete",
            DeleteGroupAnnouncement,
            Reply[announcements.AnnouncementRemoved],
            200,
            True,
        ),
    }
)
# Exported as an opt-in overlay until the local client implements voice.
VOICE_BUSINESS = {
    "read_voice_call": (
        "/v2/calls/status",
        ReadVoiceCall,
        Reply[calls.CallStatus],
        200,
        True,
    ),
    "control_voice_call": (
        "/v2/calls/control",
        ControlVoiceCall,
        Reply[calls.CallOperation],
        200,
        True,
    ),
    "read_voice_call_operation": (
        "/v2/calls/operation",
        ReadVoiceCallOperation,
        Reply[calls.CallOperation],
        200,
        True,
    ),
    "voice_events_read": (
        "/v2/events/read",
        VoiceEventsRead,
        Reply[VoiceEventPage],
        200,
        True,
    ),
    "voice_events_wait": (
        "/v2/events/wait",
        VoiceEventsWait,
        Reply[VoiceEventWait],
        200,
        True,
    ),
}
OPERATIONS = BOOTSTRAP | BUSINESS | GROUP_BUSINESS
VOICE_ERRORS = {
    "call_protocol_unsupported": (
        426,
        "Voice calls are unavailable on the peer instance.",
    ),
    "call_not_found": (404, "The call is absent or outside this identity's scope."),
    "call_operation_not_found": (
        404,
        "No operation is visible under this session and peer.",
    ),
    "call_stale": (
        409,
        "Read current state and ICE generation before attempting a new operation.",
    ),
    "call_ended": (409, "The call has reached a terminal state."),
    "call_expired": (409, "The signaling lease expired."),
    "call_action_conflict": (
        409,
        "The current role or state does not allow this action.",
    ),
    "call_device_not_selected": (403, "The call belongs to another device session."),
    "call_idempotency_conflict": (
        409,
        "Reuse only the original intent with this operation ID.",
    ),
    "pairing_changed": (409, "The direct pair generation changed."),
}

ERRORS = {
    "validation_error": (
        422,
        "Fix the request; never echo input values or unknown field names.",
    ),
    "unsupported_version": (426, "No shared version; never fall back to unguarded v1."),
    "unauthenticated": (401, "Use existing login MCP; no token in this protocol."),
    "forbidden": (403, "Role lacks permission; refresh the resource."),
    "stale_identity": (
        409,
        "Refresh auth state; reconcile old operations under original account.",
    ),
    "stale_binding": (
        409,
        "Missing/wrong owner capability or CAS conflict; explicit rebind, no replay.",
    ),
    "consumption_gap": (
        409,
        "Read and confirm this consumer's missing contiguous receipts.",
    ),
    "idempotency_conflict": (
        409,
        "Same operation/attempt ID with different intent; do not send.",
    ),
    "not_found": (
        404,
        "Absent or outside caller scope; not proof an uncertain operation never ran.",
    ),
    "storage_unavailable": (
        503,
        "No success/ACK unless durable; reconcile after recovery.",
    ),
    "upstream_unavailable": (
        502,
        "Outcome may be uncertain; query original operation ID.",
    ),
    "upstream_timeout": (504, "Outcome may be uncertain; query original operation ID."),
    "sender_server_offline": (
        503,
        "If no authorized copy exists, retry when the sender's server is reachable.",
    ),
    "payload_too_large": (413, "Reduce input; never echo input."),
    "unsupported_media_type": (415, "Use a supported media type."),
}

GROUP_ERRORS = {
    "message_already_recalled": (409, "Refresh the message projection."),
    "recall_window_elapsed": (
        409,
        "The sender's recall window expired at the conversation authority.",
    ),
    "group_receipt_expired": (
        404,
        "Group membership for this presentation receipt ended; retire it without ACK.",
    ),
    "action_unavailable": (
        409,
        "Resolve current notification state before taking another action.",
    ),
    "group_unavailable": (
        409,
        "Group is dissolved; its basic profile is still readable.",
    ),
}
