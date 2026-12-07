"""Client and direct-peer endpoints for authorized federation chat."""

from bb_auth_contract import ContractError, ErrorResponse, announcements
from bb_auth_contract.federation import Signed
from bb_auth_contract.federation_chat import (
    CLIENT as CHAT_CLIENT,
)
from bb_auth_contract.federation_chat import (
    PEER as CHAT_PEER,
)
from bb_auth_contract.federation_chat import (
    PEER_PREFIX,
    REPLY_LIMIT,
    ChatDenial,
    ChatPeerAnswer,
    DirectHistoryPage,
    DirectResult,
    FederatedGroupMessage,
    GroupHistoryPage,
    GroupViewer,
    PeerDirectSend,
    PeerEnrollmentDecision,
    PeerGroupHistory,
    PeerGroupInvitations,
    PeerGroupMembers,
    PeerGroupSend,
)
from bb_auth_contract.federation_directory import (
    CLIENT_PREFIX,
    PeerCall,
    PeerResult,
)
from bb_auth_contract.federation_lifecycle import (
    LIFECYCLE_CLIENT,
    LIFECYCLE_PEER,
    GroupOwnerRemoval,
    PeerGroupApplications,
)
from bb_auth_contract.federation_media import PeerGroupMedia
from bb_auth_contract.federation_recovery import (
    RECOVERY_PEER,
    QueuedGroupSend,
    SyncedGroup,
)
from fastapi import Depends, Response

from . import chat_announcements, federation_recall
from .chat import fail
from .chat_app_ids import group_address
from .chat_recall_attempts import SignedRecallDenial, hidden, pair_generation
from .federation_direct_chat import DirectChat, conversation_id
from .federation_directory_store import DirectoryStore
from .federation_group_chat import GroupChat
from .federation_lifecycle import Lifecycle
from .federation_media import check_chunk
from .federation_store import wrong_identity
from .federation_tombstones import require_remote_group, require_remote_user
from .storage import connection

_AUTHORIZED_ERRORS = {403, 404, 409, 416, 422}
PEER = CHAT_PEER | RECOVERY_PEER | LIFECYCLE_PEER | announcements.PEER
CLIENT = CHAT_CLIENT | LIFECYCLE_CLIENT


class FederationChat:
    def __init__(self, directory, media_root=None):
        self.directory = directory
        self.federation = directory.federation
        self.exchange = directory.exchange
        self.group = GroupChat(
            self.federation.database, self.federation.clock, media_root
        )
        self.direct = DirectChat(self.federation.database, self.federation.clock)
        self.lifecycle = Lifecycle(self)

    def _local(self):
        _, identity, _ = self.federation.store.local()
        return identity.instance_id

    def _viewer(self, local, account):
        with connection(self.federation.database) as db:
            return DirectoryStore.viewer_card(db, local, account)

    def _peer(self, instance_id):
        return self.federation.store.peer(instance_id)

    def _call(self, instance_id, operation, body, *, generation=None):
        answer = self.exchange.call(
            self._peer(instance_id),
            "chat/" + operation,
            body,
            ChatPeerAnswer[PEER[operation][1]],
            REPLY_LIMIT,
            generation=generation,
        )
        if answer.error:
            if operation in ("direct-recall", "group-recall"):
                raise SignedRecallDenial(
                    answer.error.status, answer.error.code, answer.error.code
                )
            fail(answer.error.status, answer.error.code)
        return answer.body

    def _group_call(self, local, operation, body):
        target = body.group.instance_id
        if local == target:
            return getattr(self.group, operation.removeprefix("group-"))(local, body)
        with connection(self.federation.database) as db:
            require_remote_group(db, body.group)
        result = self._call(target, operation, body)
        with connection(self.federation.database) as db:
            require_remote_group(db, body.group)
        return result

    def decide(self, account, body):
        local = self._local()
        target = body.group.instance_id
        if target == local:
            user = self.group.approval_target(local, account, body)
            card = (
                self.directory.lookup_user(self._peer(user.instance_id), user)
                if user
                else None
            )
            return self.group.decide(local, body, owner=account, card=card)
        actor = self._viewer(local, account)
        result = self._call(
            target,
            "enrollment",
            PeerEnrollmentDecision(**body.model_dump(), actor=actor),
        )
        if (
            result.request.group != body.group
            or (
                result.request.kind == "invitation"
                and result.request.user != actor.user
            )
            or result.request.request_id != body.request_id
        ):
            raise wrong_identity()
        return result

    def group_send(self, account, body):
        return self.group_delivery(account, body)

    def group_delivery(self, account, body, expected_revision=None, *, generation=None):
        local = self._local()
        viewer = self._viewer(local, account).user
        submission = PeerGroupSend(**body.model_dump(), viewer=viewer)
        if expected_revision is None:
            message = self._group_call(local, "group-send", submission)
        elif body.group.instance_id == local:
            message = self.group.send(
                local, submission, expected_revision=expected_revision
            )
        else:
            queued = QueuedGroupSend(
                **submission.model_dump(), expected_revision=expected_revision
            )
            message = self._call(
                body.group.instance_id,
                "group-queued-send",
                queued,
                generation=generation,
            )
        if (
            message.author != viewer
            or message.position == 0
            or (
                not message.recall
                and message.kind
                != (body.presentation.kind if body.presentation else "text")
            )
        ):
            raise wrong_identity()
        return message

    def group_history(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        target = body.group.instance_id
        generation = (
            self.federation.store.generation(target) if target != local else None
        )
        page = self._group_call(
            local, "group-history", PeerGroupHistory(**body.model_dump(), viewer=viewer)
        )
        if generation is not None:
            if self.federation.store.generation(target) != generation:
                fail(409, "pairing_changed")
            items = self.group.cache(
                viewer, body.group, page.grant, page.items, generation=generation
            )
            page = page.model_copy(update={"items": items})
        if not page.grant.active:
            fail(404, "not_found")
        return page

    def group_members(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        return self._group_call(
            local, "group-members", PeerGroupMembers(**body.model_dump(), viewer=viewer)
        )

    def group_invitation_access(self, viewer, group):
        return self._call(
            group.instance_id,
            "group-invitation-access",
            GroupViewer(group=group, viewer=viewer),
        )

    def group_invite(self, viewer, group, users):
        request = PeerGroupInvitations(group=group, viewer=viewer, users=users)
        # A successful response is bound to the signed request by PeerExchange.
        return self._call(group.instance_id, "group-invite", request)

    def group_media(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        with connection(self.federation.database) as db:
            if hidden(
                db,
                account,
                group_address(local, body.group),
                body.message_id,
                pair_generation(self.federation.store, body.group.instance_id)
                if local != body.group.instance_id
                else None,
            ):
                fail(404, "not_found")
        request = PeerGroupMedia(**body.model_dump(), viewer=viewer)
        try:
            chunk = self._group_call(local, "group-media", request)
        except ContractError as error:
            if error.status == 502:
                fail(502, "federation_media_unavailable")
            raise
        check_chunk(body, chunk)
        return chunk

    def group_leave(self, account, body):
        local = self._local()
        target = body.group.instance_id
        if target == local:
            fail(409, "local_group_operation")
        viewer = self._viewer(local, account).user
        grant = self._call(
            target, "group-leave", GroupViewer(group=body.group, viewer=viewer)
        )
        if grant.active:
            raise wrong_identity()
        self.group.cache(viewer, body.group, grant)
        return grant

    def group_remove(self, account, body):
        local = self._local()
        if body.group.instance_id == local:
            return self.group.leave(local, body.group, body.user, owner=account)
        viewer = self._viewer(local, account).user
        return self._call(
            body.group.instance_id,
            "group-remove",
            GroupOwnerRemoval(group=body.group, user=body.user, viewer=viewer),
        )

    def group_applications(self, account, body):
        local = self._local()
        if body.group.instance_id == local:
            return self.group.applications(local, body, account)
        viewer = self._viewer(local, account).user
        result = self._call(
            body.group.instance_id,
            "group-applications",
            PeerGroupApplications(**body.model_dump(), viewer=viewer),
        )
        if any(
            row.group != body.group or row.kind != "application" for row in result.items
        ):
            raise wrong_identity()
        return result

    def group_dissolve(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        request = GroupViewer(group=body.group, viewer=viewer)
        if body.group.instance_id == local:
            return self.group.dissolve(local, request, owner=account)
        result = self._call(body.group.instance_id, "group-dissolve", request)
        if result.group != body.group:
            raise wrong_identity()
        return result

    @staticmethod
    def _check_direct_message(message, body):
        if (
            message.sender != body.sender
            or message.recipient != body.recipient
            or (
                not message.recall
                and (
                    message.text != body.text
                    or message.reply_to != body.reply_to
                    or message.presentation != body.presentation
                )
            )
            or message.position == 0
            or message.conversation_id != conversation_id(body.sender, body.recipient)
        ):
            raise wrong_identity()

    def direct_send(self, account, body):
        return self.direct_delivery(account, body)

    def direct_delivery(self, account, body, *, generation=None):
        local = self._local()
        remote = body.peer.instance_id
        if remote == local:
            fail(409, "local_direct_operation")
        with connection(self.federation.database) as db:
            require_remote_user(db, body.peer)
        peer = self._peer(remote)
        current = self.federation.store.generation(remote)
        if generation is not None and generation != current:
            fail(409, "pairing_changed")
        generation = current
        viewer = self._viewer(local, account).user
        draft = PeerDirectSend(
            text=body.text,
            client_nonce=body.client_nonce,
            sender=viewer,
            recipient=body.peer,
            reply_to=body.reply_to,
            presentation=body.presentation,
        )
        if local < remote:
            self.directory.lookup_user(peer, body.peer)
            message, confirmed = self.direct.order(local, draft, generation)
            if not confirmed:
                result = self._call(
                    remote, "direct-replica", message, generation=generation
                )
                if result.message != message:
                    raise wrong_identity()
                self.direct.confirm(message)
        else:
            message = self._call(
                remote, "direct-send", draft, generation=generation
            ).message
            self._check_direct_message(message, draft)
            self.direct.copy(local, message)
        return DirectResult(message=message)

    def direct_history(self, account, body):
        local = self._local()
        if body.peer.instance_id == local:
            fail(409, "local_direct_operation")
        return self.direct.history(self._viewer(local, account).user, body)

    def direct_sessions(self, account, body):
        return self.direct.sessions(self._viewer(self._local(), account).user, body)

    def _perform(self, operation, local, sender, body, generation):
        if operation == "lifecycle":
            return self.lifecycle.page(sender, body)
        if operation == "direct-recall":
            if body.actor.user.instance_id != sender or body.peer.instance_id != local:
                raise wrong_identity()
            return federation_recall.direct_commit(
                self.federation.database, local, body, self.federation.clock
            )
        if operation == "direct-recalls":
            if body.viewer.instance_id != sender:
                raise wrong_identity()
            return federation_recall.direct_changes(
                self.federation.database, local, body
            )
        if operation == "direct-media":
            if body.viewer.instance_id != sender:
                raise wrong_identity()
            return self.direct.media(local, body)
        if operation in ("direct-send", "direct-replica"):
            if body.sender.instance_id != sender or body.recipient.instance_id != local:
                raise wrong_identity()
            if operation == "direct-send" and local < sender:
                message, _ = self.direct.order(local, body, generation)
                return DirectResult(message=message)
            if operation == "direct-replica" and sender < local:
                self.direct.copy(local, body)
                return DirectResult(message=body)
            raise wrong_identity()

        if body.group.instance_id != local:
            raise wrong_identity()
        if operation == "enrollment":
            if body.actor.user.instance_id != sender:
                raise wrong_identity()
            row = self.group.enrollment_kind(local, body)
            if row == "invitation":
                return self.group.decide(local, body, card=body.actor)
            user = self.group.approval_target(local, body.actor.user, body)
            card = (
                self.directory.lookup_user(self._peer(user.instance_id), user)
                if user
                else None
            )
            return self.group.decide(local, body, owner=body.actor.user, card=card)
        if body.viewer.instance_id != sender:
            raise wrong_identity()
        if operation == "enrollment-status":
            return self.group.enrollment_status(local, body)
        if operation == "group-recall":
            return federation_recall.group_commit(
                self.federation.database,
                self.group.media_root,
                local,
                body,
                self.federation.clock,
            )
        if operation == "group-recalls":
            return federation_recall.group_changes(
                self.federation.database, local, body
            )
        if operation == "group-announcements":
            return chat_announcements.execute(
                self.federation.database,
                self.group.media_root,
                local,
                body,
                generation,
                self.federation.clock,
            )
        if operation == "group-announcement-image":
            return chat_announcements.image_chunk(
                self.federation.database, self.group.media_root, local, body
            )
        if operation == "group-announcement-changes":
            return chat_announcements.changes(self.federation.database, local, body)
        if operation == "group-invitation-access":
            return self.group.invitation_access(local, body)
        if operation == "group-invite":
            if not self.group.invitation_access(local, body).can_invite:
                fail(403, "forbidden")
            users = {
                (user.instance_id, user.user_id): user for user in body.users
            }.values()
            for user in users:
                if user.instance_id != local:
                    self.directory.lookup_user(self._peer(user.instance_id), user)
            # The lookup can cross an unpair or a policy update before commit.
            if self.federation.store.generation(sender) != generation:
                fail(409, "pairing_changed")
            return self.group.invite(local, body, users)
        if operation == "group-dissolve":
            return self.group.dissolve(local, body)
        if operation == "group-applications":
            return self.group.applications(local, body, body.viewer)
        if operation == "group-remove":
            return self.group.leave(local, body.group, body.user, owner=body.viewer)
        if operation == "group-media-stage":
            return self.group.media_stage(local, body, generation)
        if operation == "group-media-status":
            return self.group.media_status(local, body, generation)
        if operation == "group-media-complete":
            return self.group.media_complete(local, body, generation)
        if operation == "group-send":
            return self.group.send(local, body, generation=generation)
        if operation == "group-queued-send":
            original = PeerGroupSend(**body.model_dump(exclude={"expected_revision"}))
            return self.group.send(
                local,
                original,
                expected_revision=body.expected_revision,
                generation=generation,
            )
        if operation == "group-sync":
            page = self.group.history(local, body)
            profile = (
                self.directory.data.group_profile(local, body)
                if page.grant.active
                else None
            )
            return SyncedGroup(page=page, name=profile.name if profile else None)
        if operation == "group-leave":
            return self.group.leave(local, body.group, body.viewer)
        return getattr(self.group, operation.removeprefix("group-"))(local, body)

    def receive(self, operation, signed):
        purpose = "chat/" + operation
        key, local = self.exchange.authenticate(purpose, signed)
        call = signed.payload
        answer_type = ChatPeerAnswer[PEER[operation][1]]
        try:
            answer = answer_type(
                body=self._perform(
                    operation, local, call.sender, call.body, call.generation
                )
            )
        except ContractError as error:
            if error.status not in _AUTHORIZED_ERRORS:
                raise
            # A signed denial distinguishes the group home's decision from a transport failure.
            answer = answer_type(
                error=ChatDenial(status=error.status, code=error.body["error"]["code"])
            )
        return self.exchange.reply(key, purpose, call, answer, answer_type)


def install(app, service, current_session, no_query):
    auth = Depends(current_session)
    errors = {
        code: {"model": ErrorResponse}
        for code in (401, 403, 404, 409, 413, 422, 502, 503)
    }

    def client_handler(name, body_type):
        def endpoint(body: body_type, response: Response, identity=auth):
            response.headers["Cache-Control"] = "no-store"
            account = identity["account"]
            result = getattr(service, name)(account, body)
            project = federation_recall.client_projection
            path = service.federation.database
            if isinstance(result, DirectResult):
                return DirectResult(
                    message=project(
                        path,
                        account,
                        "dm:" + result.message.conversation_id,
                        result.message,
                    )
                )
            generation = None
            if isinstance(result, (GroupHistoryPage, FederatedGroupMessage)):
                local = service._local()
                cid = group_address(local, body.group)
                if body.group.instance_id != local:
                    generation = pair_generation(
                        service.federation.store, body.group.instance_id
                    )
                if isinstance(result, FederatedGroupMessage):
                    return project(path, account, cid, result, generation)
            elif isinstance(result, DirectHistoryPage):
                cid = "dm:" + result.conversation_id
            else:
                return result
            return result.model_copy(
                update={
                    "items": [
                        project(path, account, cid, item, generation)
                        for item in result.items
                    ]
                }
            )

        endpoint.__name__ = "federated_" + name
        return endpoint

    def peer_handler(operation, body_type):
        def endpoint(body: body_type, response: Response):
            response.headers["Cache-Control"] = "no-store"
            return service.receive(operation, body)

        endpoint.__name__ = "peer_chat_" + operation.replace("-", "_")
        return endpoint

    for path, (name, input_type, output_type) in CLIENT.items():
        responses = (
            errors | {416: {"model": ErrorResponse}}
            if name == "group_media"
            else errors
        )
        app.add_api_route(
            CLIENT_PREFIX + path,
            client_handler(name, input_type),
            methods=["POST"],
            response_model=output_type,
            responses=responses,
            dependencies=[Depends(no_query)],
        )
    for operation, (input_type, output_type) in PEER.items():
        responses = (
            errors | {416: {"model": ErrorResponse}}
            if operation in ("group-media", "group-announcement-image")
            else errors
        )
        app.add_api_route(
            PEER_PREFIX + "/" + operation,
            peer_handler(operation, Signed[PeerCall[input_type]]),
            methods=["POST"],
            response_model=Signed[PeerResult[ChatPeerAnswer[output_type]]],
            responses=responses,
            openapi_extra={"security": []},
            dependencies=[Depends(no_query)],
        )
