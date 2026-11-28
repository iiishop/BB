"""Client and direct-peer endpoints for authorized federation chat."""

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.federation import Signed
from bb_auth_contract.federation_chat import (
    CLIENT,
    PEER,
    PEER_PREFIX,
    REPLY_LIMIT,
    ChatDenial,
    ChatPeerAnswer,
    DirectResult,
    GroupViewer,
    PeerDirectSend,
    PeerEnrollmentDecision,
    PeerGroupHistory,
    PeerGroupMembers,
    PeerGroupSend,
)
from bb_auth_contract.federation_directory import CLIENT_PREFIX, PeerCall, PeerResult
from fastapi import Depends, Response

from .chat import fail
from .federation_direct_chat import DirectChat, conversation_id
from .federation_directory_store import DirectoryStore
from .federation_group_chat import GroupChat
from .federation_store import wrong_identity
from .storage import connection

_AUTHORIZED_ERRORS = {403, 404, 409, 422}


class FederationChat:
    def __init__(self, directory):
        self.directory = directory
        self.federation = directory.federation
        self.exchange = directory.exchange
        self.group = GroupChat(self.federation.database, self.federation.clock)
        self.direct = DirectChat(self.federation.database, self.federation.clock)

    def _local(self):
        _, identity, _ = self.federation.store.local()
        return identity.instance_id

    def _viewer(self, local, account):
        with connection(self.federation.database) as db:
            return DirectoryStore.viewer_card(db, local, account)

    def _peer(self, instance_id):
        return self.federation.store.peer(instance_id)

    def _call(self, instance_id, operation, body):
        answer = self.exchange.call(
            self._peer(instance_id),
            "chat/" + operation,
            body,
            ChatPeerAnswer[PEER[operation][1]],
            REPLY_LIMIT,
        )
        if answer.error:
            fail(answer.error.status, answer.error.code)
        return answer.body

    def _group_call(self, local, operation, body):
        target = body.group.instance_id
        if local == target:
            return getattr(self.group, operation.removeprefix("group-"))(local, body)
        return self._call(target, operation, body)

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
            or result.request.user != actor.user
            or result.request.request_id != body.request_id
        ):
            raise wrong_identity()
        return result

    def group_send(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        message = self._group_call(
            local, "group-send", PeerGroupSend(**body.model_dump(), viewer=viewer)
        )
        if message.author != viewer or message.kind != "text" or message.position == 0:
            raise wrong_identity()
        return message

    def group_history(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        page = self._group_call(
            local, "group-history", PeerGroupHistory(**body.model_dump(), viewer=viewer)
        )
        if body.group.instance_id != local:
            self.group.cache(viewer, body.group, page.grant, page.items)
        if not page.grant.active:
            fail(404, "not_found")
        return page

    def group_members(self, account, body):
        local = self._local()
        viewer = self._viewer(local, account).user
        return self._group_call(
            local, "group-members", PeerGroupMembers(**body.model_dump(), viewer=viewer)
        )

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
        if body.group.instance_id != local:
            fail(403, "group_owner_instance_required")
        return self.group.leave(local, body.group, body.user, owner=account)

    @staticmethod
    def _check_direct_message(message, body):
        if (
            message.sender != body.sender
            or message.recipient != body.recipient
            or message.text != body.text
            or message.position == 0
            or message.conversation_id != conversation_id(body.sender, body.recipient)
        ):
            raise wrong_identity()

    def direct_send(self, account, body):
        local = self._local()
        remote = body.peer.instance_id
        if remote == local:
            fail(409, "local_direct_operation")
        peer = self._peer(remote)
        viewer = self._viewer(local, account).user
        draft = PeerDirectSend(
            text=body.text,
            client_nonce=body.client_nonce,
            sender=viewer,
            recipient=body.peer,
        )
        if local < remote:
            self.directory.lookup_user(peer, body.peer)
            message, confirmed = self.direct.order(local, draft)
            if not confirmed:
                result = self._call(remote, "direct-replica", message)
                if result.message != message:
                    raise wrong_identity()
                self.direct.confirm(message)
        else:
            message = self._call(remote, "direct-send", draft).message
            self._check_direct_message(message, draft)
            self.direct.copy(local, message)
        return DirectResult(message=message)

    def direct_history(self, account, body):
        local = self._local()
        if body.peer.instance_id == local:
            fail(409, "local_direct_operation")
        self._peer(body.peer.instance_id)
        return self.direct.history(self._viewer(local, account).user, body)

    def direct_sessions(self, account, body):
        return self.direct.sessions(self._viewer(self._local(), account).user, body)

    def _perform(self, operation, local, sender, body):
        if operation in ("direct-send", "direct-replica"):
            if body.sender.instance_id != sender or body.recipient.instance_id != local:
                raise wrong_identity()
            if operation == "direct-send" and local < sender:
                message, _ = self.direct.order(local, body)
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
            return self.group.decide(local, body, card=body.actor)
        if body.viewer.instance_id != sender:
            raise wrong_identity()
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
                body=self._perform(operation, local, call.sender, call.body)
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
            return getattr(service, name)(identity["account"], body)

        endpoint.__name__ = "federated_" + name
        return endpoint

    def peer_handler(operation, body_type):
        def endpoint(body: body_type, response: Response):
            response.headers["Cache-Control"] = "no-store"
            return service.receive(operation, body)

        endpoint.__name__ = "peer_chat_" + operation.replace("-", "_")
        return endpoint

    for path, (name, input_type, output_type) in CLIENT.items():
        app.add_api_route(
            CLIENT_PREFIX + path,
            client_handler(name, input_type),
            methods=["POST"],
            response_model=output_type,
            responses=errors,
            dependencies=[Depends(no_query)],
        )
    for operation, (input_type, output_type) in PEER.items():
        app.add_api_route(
            PEER_PREFIX + "/" + operation,
            peer_handler(operation, Signed[PeerCall[input_type]]),
            methods=["POST"],
            response_model=Signed[PeerResult[ChatPeerAnswer[output_type]]],
            responses=errors,
            openapi_extra={"security": []},
            dependencies=[Depends(no_query)],
        )
