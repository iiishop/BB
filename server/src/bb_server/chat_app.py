"""Application-facing chat endpoints backed by local and peer chat services."""

import base64
from typing import Annotated

from bb_auth_contract import ErrorResponse, announcements
from bb_auth_contract.chat import Account, Media, OpaqueId, RecallReceipt
from bb_auth_contract.chat_alerts import AlertCounts, AlertPage
from bb_auth_contract.chat_app import (
    APP_CONVERSATION_PATTERN,
    FEDERATION_CAPABILITIES,
    POST,
    PREFIX,
    AppAlertQuery,
    AppAlertSummaryPage,
    AppAlertSummaryQuery,
    AppConversationId,
    AppConversationPage,
    AppHistoryPage,
    ApplicationCapabilities,
    AppMarkAlertsSeen,
    AppMessageContext,
    AppMissedCallSeen,
    AppMissedCallSeenReceipt,
    AppRecallMessage,
    AppSendAttachment,
    AppSendMessage,
    AppUserPage,
    HistoryMessage,
    Message,
    SendUnavailable,
    UserIdentity,
)
from bb_auth_contract.chat_association import HEADER, VERSION
from bb_auth_contract.chat_query import MessageId
from bb_auth_contract.conversation import GroupConversationId
from bb_auth_contract.federation_directory import FederatedGroupTarget
from bb_auth_contract.group import PROFILE_REVISION_HEADER, PROFILE_REVISION_PATTERN
from bb_auth_contract.media import MediaVariant
from bb_auth_contract.notification_preferences import (
    NotificationPreference,
    NotificationPreferenceConflict,
    NotificationPreferencePut,
    NotificationPreferenceSnapshot,
)
from fastapi import Depends, File, Form, Header, Query, Request, Response, UploadFile

from . import call_records, chat_announcements, chat_recall, federation_recall
from .chat_app_alerts import AppAlerts
from .chat_app_directory import SendDenied
from .chat_app_ids import user_id
from .chat_app_media import AppMedia
from .chat_app_messages import AppMessages, is_projected_direct
from .chat_media_gc import collect_committed
from .storage import connection


def install(
    app, current_session, no_query, directory, notices, native_media, preferences
):
    media = AppMedia(directory, *native_media)
    messages = AppMessages(directory, media)
    alerts = AppAlerts(directory, messages)
    auth = Depends(current_session)
    errors = {
        code: {"model": ErrorResponse} for code in (401, 403, 404, 409, 415, 422, 503)
    }
    send_errors = {**errors, 409: {"model": ErrorResponse | SendUnavailable}}

    def association_format(
        response: Response,
        version: Annotated[str | None, Header(alias=HEADER)] = None,
    ):
        enabled = version == VERSION
        if enabled:
            response.headers[HEADER] = VERSION
        return enabled

    association = Depends(association_format)

    @app.get(
        PREFIX + "/capabilities",
        response_model=ApplicationCapabilities,
        responses=errors,
    )
    def capabilities(identity=auth):
        return {"capabilities": list(FEDERATION_CAPABILITIES)}

    preference_path = (
        PREFIX + "/conversations/{conversation_id}/notification-preference"
    )

    @app.get(
        PREFIX + "/conversations/notification-preferences",
        response_model=NotificationPreferenceSnapshot,
        responses=errors,
    )
    def notification_preferences(response: Response, identity=auth):
        response.headers["Cache-Control"] = "private, no-store"
        return preferences.snapshot(identity["account"])

    @app.get(preference_path, response_model=NotificationPreference, responses=errors)
    def notification_preference(
        conversation_id: AppConversationId, response: Response, identity=auth
    ):
        response.headers["Cache-Control"] = "private, no-store"
        return preferences.get(identity["account"], conversation_id)

    @app.put(
        preference_path,
        response_model=NotificationPreference,
        responses={
            **errors,
            409: {"model": NotificationPreferenceConflict | ErrorResponse},
        },
        dependencies=[Depends(no_query)],
    )
    def set_notification_preference(
        conversation_id: AppConversationId,
        body: NotificationPreferencePut,
        response: Response,
        identity=auth,
    ):
        response.headers["Cache-Control"] = "private, no-store"
        return preferences.put(identity["account"], conversation_id, body)

    @app.get(PREFIX + "/me", response_model=UserIdentity, responses=errors)
    def me(identity=auth):
        viewer = directory.viewer(identity["account"])
        directory.remember_people([viewer])
        return {"user_id": user_id(viewer.user)}

    @app.get(
        PREFIX + "/conversations", response_model=AppConversationPage, responses=errors
    )
    def conversations(
        include_calls: bool = False,
        after_id: str = Query("", pattern=APP_CONVERSATION_PATTERN[:-1] + "?$"),
        limit: int = Query(50, ge=1, le=100),
        include_refs: bool = False,
        identity=auth,
        associated=association,
    ):
        account = identity["account"]
        notices.refresh_pending(account)
        page = messages.conversations(
            account, after_id, limit, associated, include_refs=include_refs
        )
        if include_calls:
            items = [
                item["last_message"] for item in page["items"] if item["last_message"]
            ]
            projected = call_records.project(
                directory.path, items, directory.viewer(account).user
            )
            by_id = {item["id"]: item for item in projected}
            for item in page["items"]:
                if item["last_message"]:
                    item["last_message"] = by_id[item["last_message"]["id"]]
        return page

    @app.post(
        PREFIX + "/conversations/missed-calls/seen",
        response_model=AppMissedCallSeenReceipt,
        responses=errors,
    )
    def mark_missed_seen(body: AppMissedCallSeen, identity=auth):
        return messages.mark_missed_seen(
            identity["account"], body.conversation_id, body.position
        )

    @app.get(
        PREFIX + "/conversations/{conversation_id}/messages",
        response_model=AppHistoryPage,
        responses=errors,
    )
    def history(
        conversation_id: AppConversationId,
        include_calls: bool = False,
        after_position: int | None = Query(None, ge=0, le=9007199254740991),
        before_position: int | None = Query(None, ge=1, le=9007199254740991),
        limit: int = Query(50, ge=1, le=100),
        identity=auth,
        associated=association,
    ):
        page = messages.history(
            identity["account"],
            conversation_id,
            after_position,
            before_position,
            limit,
            associated,
        )
        if include_calls:
            actor = directory.viewer(identity["account"]).user
            page["items"] = call_records.project(directory.path, page["items"], actor)
        return page

    @app.get(PREFIX + "/users", response_model=AppUserPage, responses=errors)
    def contacts(
        cursor: OpaqueId | None = None,
        limit: int = Query(50, ge=1, le=100),
        include_refs: bool = False,
        identity=auth,
    ):
        return messages.contacts(
            identity["account"], cursor, limit, include_refs=include_refs
        )

    @app.post(PREFIX + "/messages", response_model=Message, responses=send_errors)
    def send(body: AppSendMessage, identity=auth, associated=association):
        return messages.send(identity["account"], body, associated)

    @app.post(
        PREFIX + "/messages/attachments", response_model=Message, responses=send_errors
    )
    def attach(body: AppSendAttachment, identity=auth, associated=association):
        return messages.send(identity["account"], body, associated)

    @app.get(
        PREFIX + "/messages/{message_id}",
        response_model=HistoryMessage,
        responses=errors,
    )
    def message(
        message_id: MessageId,
        include_calls: bool = False,
        identity=auth,
        associated=association,
    ):
        item = messages.message(identity["account"], message_id, associated)
        if include_calls:
            actor = directory.viewer(identity["account"]).user
            return call_records.project(directory.path, [item], actor)[0]
        return item

    @app.post(
        PREFIX + "/messages/{message_id}/recall",
        response_model=RecallReceipt,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def recall_message(
        message_id: MessageId, body: AppRecallMessage, response: Response, identity=auth
    ):
        actor = directory.viewer(identity["account"])
        cid = body.conversation.id
        response.headers["Cache-Control"] = "no-store"
        if body.conversation.type == "group":
            return federation_recall.client_group_recall(
                messages.chat,
                actor,
                directory.resolve_group(actor, cid),
                message_id,
            )
        if is_projected_direct(cid):
            return federation_recall.client_direct_recall(
                messages.chat,
                actor,
                messages.direct_peer(actor, cid),
                message_id,
            )
        with connection(messages.path, write=True) as db:
            result = chat_recall.local_direct(
                db, actor, cid, message_id, messages.clock
            )
        collect_committed(messages.path, messages.chat.group.media_root)
        return result

    @app.post(
        PREFIX + "/groups/announcements",
        response_model=announcements.Result,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def group_announcements(
        body: announcements.AppAnnouncementRequest, response: Response, identity=auth
    ):
        actor = directory.viewer(identity["account"])
        group = directory.resolve_group(actor, body.conversation.id)
        response.headers["Cache-Control"] = "no-store"
        return chat_announcements.client_command(
            messages.chat, media, actor, group, body.command
        )

    @app.post(
        PREFIX + announcements.IMAGE_STAGE_PATH,
        response_model=Media,
        responses={**errors, 413: {"model": ErrorResponse}},
        dependencies=[Depends(no_query)],
    )
    def stage_announcement_image(
        body: announcements.AnnouncementImageUpload, response: Response, identity=auth
    ):
        actor = directory.viewer(identity["account"])
        group = directory.resolve_group(actor, body.conversation.id)
        response.headers["Cache-Control"] = "private, no-store"
        return chat_announcements.stage_image(messages.chat, media, actor, group, body)

    @app.post(
        PREFIX + "/groups/announcements/images/read",
        response_model=announcements.AnnouncementImageData,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def read_announcement_image(
        body: announcements.AnnouncementImageRead, response: Response, identity=auth
    ):
        actor = directory.viewer(identity["account"])
        group = directory.resolve_group(actor, body.conversation.id)
        mime, data = chat_announcements.client_image_data(
            messages.chat,
            actor,
            group,
            body.announcement_id,
            body.media_id,
            body.variant,
        )
        response.headers["Cache-Control"] = "private, no-store"
        return {"mime_type": mime, "base64": base64.b64encode(data).decode("ascii")}

    @app.get(
        PREFIX
        + "/groups/{conversation_id}/announcements/{announcement_id}/images/{media_id}",
        response_class=Response,
        responses={
            **errors,
            200: {
                "content": {
                    mime: {"schema": {"type": "string", "format": "binary"}}
                    for mime in (
                        "image/png",
                        "image/jpeg",
                        "image/webp",
                        "image/gif",
                        "image/bmp",
                    )
                }
            },
        },
    )
    def announcement_image(
        conversation_id: GroupConversationId,
        announcement_id: OpaqueId,
        media_id: OpaqueId,
        variant: MediaVariant = "original",
        identity=auth,
    ):
        actor = directory.viewer(identity["account"])
        group = directory.resolve_group(actor, conversation_id)
        return chat_announcements.client_image(
            messages.chat, actor, group, announcement_id, media_id, variant
        )

    @app.get(
        PREFIX + "/messages/{message_id}/context",
        response_model=AppMessageContext,
        responses=errors,
    )
    def context(
        message_id: MessageId,
        include_calls: bool = False,
        before_limit: int = Query(10, ge=0, le=49),
        after_limit: int = Query(10, ge=0, le=49),
        conversation_id: AppConversationId | None = None,
        identity=auth,
        associated=association,
    ):
        page = messages.context(
            identity["account"],
            message_id,
            before_limit,
            after_limit,
            associated,
            expected_conversation=conversation_id,
        )
        if include_calls:
            actor = directory.viewer(identity["account"]).user
            page["items"] = call_records.project(directory.path, page["items"], actor)
        return page

    @app.post(
        PREFIX + "/media",
        response_model=Media,
        responses={**send_errors, 413: {"model": ErrorResponse}},
    )
    def upload(
        file: Annotated[UploadFile, File()],
        target_account: Annotated[Account | None, Form()] = None,
        conversation_id: Annotated[AppConversationId | None, Form()] = None,
        cover_media_id: Annotated[OpaqueId | None, Form()] = None,
        identity=auth,
    ):
        viewer = directory.viewer(identity["account"])
        if (
            conversation_id
            and is_projected_direct(conversation_id)
            and target_account is None
        ):
            peer = messages.direct_peer(viewer, conversation_id)
            capability = messages.direct_capability(peer)
            if not capability["can_send"]:
                raise SendDenied(capability)
            return media.direct.upload(
                viewer, file, conversation_id[3:], cover_media_id
            )
        return media.upload(
            viewer, file, conversation_id, target_account, cover_media_id
        )

    @app.get(
        PREFIX + "/media/{media_id}/metadata", response_model=Media, responses=errors
    )
    def metadata(media_id: OpaqueId, response: Response, identity=auth):
        return media.metadata(identity["account"], media_id, response)

    @app.get(PREFIX + "/media/{media_id}", response_class=Response, responses=errors)
    def download(
        media_id: OpaqueId,
        request: Request,
        variant: MediaVariant = "original",
        identity=auth,
    ):
        return media.download(identity["account"], media_id, request, variant)

    @app.get(
        PREFIX + "/groups/{conversation_id}/avatar",
        response_class=Response,
        responses=errors,
    )
    def avatar(conversation_id: GroupConversationId, request: Request, identity=auth):
        viewer = directory.viewer(identity["account"])
        ref = directory.resolve_group(viewer, conversation_id)
        data = directory.remote.avatar(viewer.account, FederatedGroupTarget(group=ref))
        etag = '"' + data.avatar_version + '"'
        headers = {
            "ETag": etag,
            "Cache-Control": "private, no-cache",
            "Vary": "Authorization",
        }
        if request.headers.get("if-none-match") == etag:
            return Response(status_code=304, headers=headers)
        return Response(
            base64.b64decode(data.base64, validate=True),
            media_type=data.mime_type,
            headers=headers,
        )

    @app.post(
        PREFIX + "/alerts/summary",
        response_model=AppAlertSummaryPage,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def alert_summary(body: AppAlertSummaryQuery, identity=auth):
        return alerts.summary(identity["account"], body)

    @app.post(
        PREFIX + "/alerts/list",
        response_model=AlertPage,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def list_alerts(body: AppAlertQuery, identity=auth):
        return alerts.details(identity["account"], body)

    @app.post(
        PREFIX + "/alerts/mark_seen",
        response_model=AlertCounts,
        responses=errors,
        dependencies=[Depends(no_query)],
    )
    def mark_alerts_seen(body: AppMarkAlertsSeen, identity=auth):
        return alerts.mark_seen(identity["account"], body)

    def bind(name, request_model):
        handler = getattr(directory, name)

        def endpoint(body: request_model, response: Response, identity=auth):
            result = handler(identity["account"], body)
            if name == "profile" and (revision := result.pop("profile_revision", None)):
                response.headers[PROFILE_REVISION_HEADER] = revision
            return result

        endpoint.__name__ = "app_" + name
        return endpoint

    for suffix, (name, request_model, response_model) in POST.items():
        responses = errors
        if name == "profile":
            responses = {
                **errors,
                200: {
                    "headers": {
                        PROFILE_REVISION_HEADER: {
                            "description": "Ordered profile snapshot revision when supplied by the profile authority.",
                            "schema": {
                                "type": "string",
                                "pattern": PROFILE_REVISION_PATTERN,
                            },
                        }
                    }
                },
            }
        app.add_api_route(
            PREFIX + suffix,
            bind(name, request_model),
            methods=["POST"],
            response_model=response_model,
            dependencies=[Depends(no_query)],
            responses=responses,
        )
