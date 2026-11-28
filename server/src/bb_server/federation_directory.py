"""Signed, one-hop discovery and group enrollment requests."""

from secrets import token_hex

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.federation import Signed
from bb_auth_contract.federation_directory import (
    AVATAR_REPLY_LIMIT,
    CLIENT_PREFIX,
    PEER,
    PEER_PREFIX,
    FederatedGroupInvite,
    FederatedGroupTarget,
    GroupAvatar,
    GroupHit,
    GroupLookup,
    GroupRequest,
    GroupSearchResult,
    Inbox,
    InboxResult,
    InvitationQuery,
    LocatedGroup,
    Origin,
    OriginRequests,
    OriginUsers,
    PeerCall,
    PeerResult,
    UserPageQuery,
    UserSearch,
    UserSearchResult,
)
from fastapi import Depends, Response

from .chat import fail
from .federation import payload_digest, sign_payload, verify_signature
from .federation_directory_store import DirectoryStore
from .federation_store import wrong_identity

_PEER_TTL = 60
_DIRECTORY_REPLY_LIMIT = 32 * 1024


class Directory:
    def __init__(self, federation, group_avatars):
        self.federation = federation
        self.data = DirectoryStore(federation.database, group_avatars, federation.clock)

    def _call(self, peer, operation, body):
        key, local, _ = self.federation.store.local()
        identity = peer.identity
        domain = peer.domain
        self.federation.https.prove(domain, identity.instance_id)
        input_type, output_type = PEER[operation]
        call = PeerCall[input_type](
            sender=local.instance_id,
            recipient=identity.instance_id,
            nonce=token_hex(32),
            expires_at=int(self.federation.clock()) + _PEER_TTL,
            body=body,
        )
        purpose = "directory/" + operation
        signed = self.federation.https.post(
            domain,
            PEER_PREFIX + "/" + operation,
            sign_payload(key, purpose, call),
            Signed[PeerResult[output_type]],
            response_limit=AVATAR_REPLY_LIMIT
            if operation == "group-avatar"
            else _DIRECTORY_REPLY_LIMIT,
        )
        verify_signature(
            identity, purpose + "-reply", signed.payload.model_dump(), signed.signature
        )
        if signed.payload.request_digest != payload_digest(purpose, call):
            raise wrong_identity()
        return signed.payload.body

    def receive(self, operation, signed):
        key, local, binding = self.federation.store.local()
        call = signed.payload
        now = self.federation.clock()
        if (
            binding is None
            or call.recipient != local.instance_id
            or not now < call.expires_at <= now + _PEER_TTL * 2
        ):
            raise ContractError(
                403, "peer_call_rejected", "实例请求的接收方或有效期不符"
            )
        peer = self.federation.store.peer(call.sender)
        purpose = "directory/" + operation
        verify_signature(peer.identity, purpose, call.model_dump(), signed.signature)

        body = call.body
        if (
            operation in ("apply", "invitations")
            and body.user.instance_id != call.sender
        ):
            raise wrong_identity()
        if (
            operation in ("group-profile", "group-avatar", "apply")
            and body.group.instance_id != local.instance_id
        ):
            raise wrong_identity()
        if operation == "user" and body.instance_id != local.instance_id:
            raise wrong_identity()

        # Peer routes only call the destination's database. They never fan out.
        result_type = PEER[operation][1]
        handler = getattr(self.data, operation.replace("-", "_"))
        result = PeerResult[result_type](
            request_digest=payload_digest(purpose, call),
            body=handler(local.instance_id, body),
        )
        return sign_payload(key, purpose + "-reply", result)

    def _sources(self, instance_id=None):
        state = self.federation.store.status()
        local_id = state.identity.instance_id
        domain = state.binding.domain if state.binding else None
        sources = [
            (Origin(instance_id=local_id, domain=domain), None),
            *[
                (
                    Origin(instance_id=peer.identity.instance_id, domain=peer.domain),
                    peer,
                )
                for peer in state.peers
            ],
        ]
        if instance_id is not None:
            sources = [
                (origin, peer)
                for origin, peer in sources
                if origin.instance_id == instance_id
            ]
            if not sources:
                raise ContractError(403, "peer_required", "该实例尚未配对")
        return local_id, sources

    def search_users(self, account, body):
        if body.after_account is not None and body.instance_id is None:
            raise ContractError(422, "origin_required", "分页必须指明来源实例")
        local, sources = self._sources(body.instance_id)
        query = UserPageQuery(**body.model_dump(exclude={"instance_id"}))
        pages, unavailable = [], []
        for origin, peer in sources:
            try:
                page = (
                    self._call(peer, "users", query)
                    if peer
                    else self.data.users(local, query)
                )
                if any(
                    item.user.instance_id != origin.instance_id for item in page.items
                ):
                    raise wrong_identity()
            except ContractError:
                if peer is None:
                    raise
                unavailable.append(origin)
                continue
            pages.append(OriginUsers(origin=origin, **page.model_dump()))
        return UserSearchResult(
            local_instance_id=local, pages=pages, unavailable=unavailable
        )

    def search_groups(self, account, body):
        local, sources = self._sources()
        profiles, unavailable = [], []
        for origin, peer in sources:
            try:
                profile = (
                    self._call(peer, "group-number", body)
                    if peer
                    else self.data.group_number(local, body)
                )
                if profile is None:
                    continue
                if (
                    profile.group.instance_id != origin.instance_id
                    or profile.group_number != body.group_number
                ):
                    raise wrong_identity()
                profiles.append(LocatedGroup(origin=origin, **profile.model_dump()))
            except ContractError:
                if peer is None:
                    raise
                unavailable.append(origin)
        match, profile = "none", None
        if unavailable:
            match = "incomplete"
        elif len(profiles) == 1:
            match, profile = "unique", profiles[0]
        elif profiles:
            match = "multiple"
        return GroupSearchResult(
            local_instance_id=local,
            match=match,
            profile=profile,
            matches=[
                GroupHit(**item.model_dump(exclude={"description"}))
                for item in profiles
            ]
            if profile is None
            else [],
            unavailable=unavailable,
        )

    def _group(self, operation, body):
        local, sources = self._sources(body.group.instance_id)
        origin, peer = sources[0]
        handler = getattr(self.data, operation.replace("-", "_"))
        result = self._call(peer, operation, body) if peer else handler(local, body)
        if result is None:
            fail(404, "not_found")
        return origin, result

    def profile(self, account, body):
        origin, profile = self._group("group-profile", body)
        if profile.group != body.group:
            raise wrong_identity()
        return LocatedGroup(origin=origin, **profile.model_dump())

    def avatar(self, account, body):
        _, avatar = self._group("group-avatar", body)
        return avatar

    def invite(self, account, body):
        _, identity, _ = self.federation.store.local()
        local = identity.instance_id
        if body.group.instance_id != local:
            raise ContractError(
                403, "group_owner_instance_required", "请在群所属实例发起邀请"
            )
        if body.user.instance_id == local:
            raise ContractError(409, "local_group_operation", "同服邀请使用单服入口")
        peer = self.federation.store.peer(body.user.instance_id)
        existing = self.data.find_invitation(local, account, body)
        if existing is not None:
            return existing
        recipient = self._call(peer, "user", body.user)
        if recipient is None:
            fail(404, "not_found")
        if recipient.user != body.user:
            raise wrong_identity()
        # Recheck the permission in the write transaction after the network call.
        return self.data.invite(local, account, body)

    def apply(self, account, body):
        _, identity, _ = self.federation.store.local()
        local = identity.instance_id
        if body.group.instance_id == local:
            raise ContractError(409, "local_group_operation", "同服申请使用单服入口")
        peer = self.federation.store.peer(body.group.instance_id)
        actor = self.data.viewer(local, account)
        result = self._call(
            peer, "apply", FederatedGroupInvite(group=body.group, user=actor)
        )
        if result is None:
            fail(404, "not_found")
        if (
            result.group != body.group
            or result.user != actor
            or result.actor != actor
            or result.kind != "application"
        ):
            raise wrong_identity()
        return result

    def inbox(self, account, body):
        if body.before_request_id is not None and body.instance_id is None:
            raise ContractError(422, "origin_required", "分页必须指明来源实例")
        local, sources = self._sources(body.instance_id)
        viewer = self.data.viewer(local, account)
        request = InvitationQuery(
            user=viewer, before_request_id=body.before_request_id, limit=body.limit
        )
        pages, unavailable = [], []
        for origin, peer in sources:
            try:
                if peer:
                    page = self._call(peer, "invitations", request)
                    if any(
                        item.user != viewer
                        or item.group.instance_id != origin.instance_id
                        or item.actor.instance_id != origin.instance_id
                        or item.kind != "invitation"
                        for item in page.items
                    ):
                        raise wrong_identity()
                else:
                    page = self.data.applications(local, account, body)
            except ContractError:
                if peer is None:
                    raise
                unavailable.append(origin)
                continue
            pages.append(OriginRequests(origin=origin, **page.model_dump()))
        return InboxResult(
            local_instance_id=local, pages=pages, unavailable=unavailable
        )


_CLIENT = {
    "/users/search": ("search_users", UserSearch, UserSearchResult),
    "/groups/search": ("search_groups", GroupLookup, GroupSearchResult),
    "/groups/profile": ("profile", FederatedGroupTarget, LocatedGroup),
    "/groups/avatar": ("avatar", FederatedGroupTarget, GroupAvatar),
    "/groups/invite": ("invite", FederatedGroupInvite, GroupRequest),
    "/groups/apply": ("apply", FederatedGroupTarget, GroupRequest),
    "/groups/inbox": ("inbox", Inbox, InboxResult),
}


def install(app, directory, current_session, no_query):
    auth = Depends(current_session)
    errors = {
        code: {"model": ErrorResponse}
        for code in (401, 403, 404, 409, 413, 422, 502, 503)
    }

    def client_handler(name, body_type):
        def endpoint(body: body_type, response: Response, identity=auth):
            response.headers["Cache-Control"] = "no-store"
            return getattr(directory, name)(identity["account"], body)

        endpoint.__name__ = "federated_" + name
        return endpoint

    def peer_handler(operation, body_type):
        def endpoint(body: body_type, response: Response):
            response.headers["Cache-Control"] = "no-store"
            return directory.receive(operation, body)

        endpoint.__name__ = "peer_directory_" + operation.replace("-", "_")
        return endpoint

    for path, (name, input_type, output_type) in _CLIENT.items():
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
            response_model=Signed[PeerResult[output_type]],
            responses=errors,
            openapi_extra={"security": []},
            dependencies=[Depends(no_query)],
        )
