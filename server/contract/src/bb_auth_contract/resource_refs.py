"""Federation resource keys independent of display numbers."""

from .chat import OpaqueId
from .conversation import AppConversationRef
from .federation import Hex32
from .wire import Wire


class SpacePostRef(Wire):
    instance_id: Hex32
    post_id: OpaqueId


class SpaceCommentRef(SpacePostRef):
    comment_id: OpaqueId


class MediaRef(Wire):
    instance_id: Hex32
    conversation: AppConversationRef
    message_id: OpaqueId
    media_id: OpaqueId
