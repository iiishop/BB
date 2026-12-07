"""Conversation settings and opt-in OS notification facts on the business API."""

from typing import Annotated, Literal

from pydantic import Field

from . import ErrorResponse
from .calls import CallEvent
from .chat import Event, EventPage, GroupMessageEvent, OpaqueId, OperationId
from .conversation import AppConversationRef, GroupConversationRef
from .federation_directory import UserRef
from .resource_refs import SpaceCommentRef, SpacePostRef
from .space_federation import FederatedMessageAvailable, FederationReplayEvent
from .wire import Wire

QUERY_OPTION = "include_notification_preferences"
Revision = Annotated[int, Field(ge=0)]
Mention = Literal["none", "self"]


class NotificationPreference(Wire):
    conversation: AppConversationRef
    muted: bool
    revision: Revision


class NotificationPreferencePut(Wire):
    muted: bool
    expected_revision: Revision
    operation_id: OperationId


class NotificationPreferenceConflict(ErrorResponse):
    current: NotificationPreference


class NotificationPreferenceSnapshot(Wire):
    items: list[NotificationPreference]
    event_id: Revision


class NotificationPreferenceChanged(NotificationPreference):
    type: Literal["conversation.notification_preference_changed"]
    version: Literal[1]
    event_id: int
    occurred_at: str


MessageDirection = Literal["incoming", "outgoing", "system"]


class NotificationDirectMessage(Event):
    direction: MessageDirection


class NotificationGroupMessage(GroupMessageEvent):
    direction: MessageDirection
    mention: Mention


class NotificationFederatedMessage(FederatedMessageAvailable):
    direction: MessageDirection
    mention: Mention


class RecipientNotification(Wire):
    version: Literal[1]
    event_id: int
    occurred_at: str
    notice_id: OpaqueId
    revision: Annotated[int, Field(gt=0)]
    action: Literal["show", "update", "cancel"]


class EnrollmentNotification(RecipientNotification):
    type: Literal["group.enrollment_notice"]
    request_id: OpaqueId
    kind: Literal["group_application", "group_join_result"]
    state: Literal[
        "pending", "accepted", "rejected", "processed", "invalidated", "read"
    ]
    target: GroupConversationRef


class SpaceNotification(RecipientNotification):
    type: Literal["space.interaction_notice"]
    interaction_kind: Literal["like", "comment", "reply", "repost", "follow"]
    post_ref: SpacePostRef | None
    comment_ref: SpaceCommentRef | None
    actor_ref: UserRef | None


NotificationReplayEvent = (
    FederationReplayEvent
    | CallEvent
    | NotificationPreferenceChanged
    | NotificationDirectMessage
    | NotificationGroupMessage
    | NotificationFederatedMessage
    | EnrollmentNotification
    | SpaceNotification
)


class NotificationReplayPage(EventPage):
    items: list[NotificationReplayEvent]
