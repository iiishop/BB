"""Route authorized voice operations to the direct user pair's authority."""

from pathlib import Path
from typing import Annotated

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.call_federation import (
    CLIENT_RESPONSE_LIMIT,
    PEER_OPERATIONS,
    CallReachability,
    CallReplica,
    CallReplicaReceipt,
    IssuedTurn,
    PeerCallOperationQuery,
    PeerCallReach,
    PeerIssueTurn,
)
from bb_auth_contract.call_ice import CallIceServers, PeerIceServers
from bb_auth_contract.calls import (
    PEER_PREFIX,
    PREFIX,
    CallCommand,
    CallInvite,
    CallInviteByUser,
    CallLookup,
    CallOperation,
    CallOperationQuery,
    CallSignalPage,
    CallSignalQuery,
    CallStatus,
)
from bb_auth_contract.federation import PUBLIC_PREFIX, Signed
from bb_auth_contract.federation_chat import ChatDenial, ChatPeerAnswer, DirectMessage
from bb_auth_contract.federation_directory import PeerCall, PeerResult
from fastapi import Depends, Response

from . import call_ice_store, call_records
from .call_state import (
    CALL_LOCAL_HEARTBEAT_STALE,
    account,
    expires,
    fail,
    invite_session_fresh,
    online,
    participants,
    role,
    session_id,
)
from .call_store import _FIELDS, CallStore
from .federation_direct_chat import conversation_id
from .federation_tombstones import require_remote_user
from .storage import connection


def _snapshot(row):
    return CallReplica(
        **{name: row[name] for name in _FIELDS},
        record_message=DirectMessage.model_validate_json(row["record"])
        if row["record"]
        else None,
    )


class VoiceCalls:
    def __init__(self, directory, admin_database):
        self.federation = directory.federation
        self.exchange = directory.exchange
        self.clock = self.federation.clock
        self.path = self.federation.database
        self.store = CallStore(self.path, self.clock, self.federation.store)
        self.admin_path = Path(admin_database) if admin_database else None
        self.credentials = {}

    def generation(self, remote, *, required=True):
        try:
            return self.federation.store.generation(remote)
        except ContractError as error:
            if required or error.status != 403:
                raise
            return None

    def config(self):
        return call_ice_store.load(self.admin_path)

    def local(self):
        return self.federation.store.local()[1].instance_id

    def reach(self, local, body):
        if body.target.instance_id != local:
            fail(403, "call_peer_required")
        with connection(self.path) as db:
            require_remote_user(db, body.visitor)
            reachable = account(db, body.target.user_id) and online(
                db, {"callee_session": None}, body.target, "callee", self.clock()
            )
        return CallReachability(
            online=bool(reachable),
            allow_paired_relay=self.config().settings.allow_paired_relay,
        )

    def call_peer(self, remote, operation, body, generation):
        output = ChatPeerAnswer[PEER_OPERATIONS[operation][1]]
        answer = self.exchange.call(
            self.federation.store.peer(remote),
            PEER_PREFIX + operation,
            body,
            output,
            CLIENT_RESPONSE_LIMIT,
            generation=generation,
            missing_code="call_protocol_unsupported",
        )
        if answer.error:
            fail(answer.error.status, answer.error.code)
        return answer.body

    def _require_generation(self, remote, generation):
        if self.generation(remote, required=False) != generation:
            fail(409, "pairing_changed")

    def authoritatively(
        self, local, action, actor, session, request, generation, *, identity=None
    ):
        if min(actor.instance_id, request.peer.instance_id) != local:
            fail(403, "call_authority_mismatch")
        if generation:
            remote = max(actor.instance_id, request.peer.instance_id)
            self._require_generation(remote, generation)
            with connection(self.path) as db:
                require_remote_user(
                    db, actor if actor.instance_id == remote else request.peer
                )
        if (
            action == "operate"
            and isinstance(request, CallInvite)
            and request.peer.instance_id != local
            and self.store.needs_remote_reach(actor, session, request, identity)
        ):
            reach = self.call_peer(
                request.peer.instance_id,
                "reach",
                PeerCallReach(visitor=actor, target=request.peer),
                generation,
            )
            if not reach.online:
                fail(409, "call_peer_offline")
        if action == "ice":
            result = self._ice(local, actor, session, request, generation)
        elif action == "operate":
            result = self.store.operate(
                local, actor, session, request, generation, identity=identity
            )
        else:
            result = getattr(self.store, action)(
                local, actor, session, request, generation
            )
        if generation:
            self._require_generation(remote, generation)
        return result

    def require_remote_invite_receipt(self, remote, actor, session, invite, generation):
        # A stale local session may recover an existing receipt. Forward the
        # original operation afterwards so the authority checks the full intent.
        try:
            self.call_peer(
                remote,
                "operation",
                PeerCallOperationQuery(
                    actor=actor,
                    session=session,
                    request=CallOperationQuery(
                        peer=invite.peer, operation_id=invite.operation_id
                    ),
                ),
                generation,
            )
        except ContractError as error:
            if str(error) == "call_operation_not_found":
                fail(409, CALL_LOCAL_HEARTBEAT_STALE)
            if str(error) == "call_not_found":
                # The actor/session/operation key exists but names another peer.
                fail(409, "call_idempotency_conflict")
            raise

    def client(self, identity, action, request):
        local = self.local()
        actor = self.actor(local, identity)
        session = session_id(identity["digest"])
        remote = request.peer.instance_id
        generation = None if remote == local else self.generation(remote)
        if remote < local:
            with connection(self.path) as db:
                require_remote_user(db, request.peer)
                stale_inviter = isinstance(request, CallInvite) and not (
                    invite_session_fresh(db, identity, self.clock())
                )
            if stale_inviter:
                self.require_remote_invite_receipt(
                    remote, actor, session, request, generation
                )
            peer_model = PEER_OPERATIONS[action][0]
            result = self.call_peer(
                remote,
                action,
                peer_model(
                    actor=actor,
                    session=session,
                    request=request,
                ),
                generation,
            )
        else:
            result = self.authoritatively(
                local, action, actor, session, request, generation, identity=identity
            )
        if action == "ice":
            config = self.config()
            call_id = request.call_id
            return config.client_servers(
                [
                    self._credential(config, group, call_id, actor, session)
                    for group in config.managed()
                ],
                result.turn if config.settings.allow_paired_relay else None,
                [
                    self._credential(config, group, call_id, actor, session)
                    for group in config.public()
                ],
            )
        if generation and remote > local and action == "operate":
            # Fast path for the incoming ring. The persisted version is also retried
            # by the existing federation maintenance lifecycle if this reply is lost.
            self.push(local, result.call.call_id)
        return result

    def event_scope(self, identity):
        local = self.local()
        actor = self.actor(local, identity)
        generations = {}
        origins = {}

        def authorized(row):
            remote = next(
                (
                    ref.instance_id
                    for ref in participants(row)
                    if ref.instance_id != local
                ),
                None,
            )
            if remote is None:
                return True
            if remote not in generations:
                generations[remote] = self.generation(remote, required=False)
            return generations[remote] == row["pair_generation"]

        def origin_for(peer):
            if peer not in origins:
                origins[peer] = self.federation.store.origin(local, peer)
            return origins[peer]

        return (
            actor,
            session_id(identity["digest"]),
            self.clock(),
            authorized,
            origin_for,
        )

    def actor(self, local, identity):
        from bb_auth_contract.federation_directory import UserRef

        with connection(self.path) as db:
            row = db.execute(
                "SELECT federation_id FROM users WHERE account=? AND deleted_at IS NULL",
                (identity["account"],),
            ).fetchone()
        if row is None:
            fail(401, "unauthenticated")
        return UserRef(instance_id=local, user_id=row[0])

    def receive_replica(self, local, remote, generation, snapshot):
        row = snapshot.model_dump(exclude={"record_message"})
        caller, callee = participants(row)
        if (
            sorted((caller.instance_id, callee.instance_id)) != [remote, local]
            or snapshot.pair_generation != generation
            or snapshot.pair_id != conversation_id(caller, callee)
        ):
            fail(403, "call_authority_mismatch")
        self._require_generation(remote, generation)
        caller_home = caller.instance_id == local
        home, other = (caller, callee) if caller_home else (callee, caller)
        with self.store.lock, connection(self.path, write=True) as db:
            if not account(db, home.user_id):
                fail(404, "call_not_found")
            require_remote_user(db, other)
            current = db.execute(
                "SELECT * FROM audio_calls WHERE id=?", (snapshot.id,)
            ).fetchone()
            if current is None:
                db.execute(
                    f"""INSERT INTO audio_calls ({",".join(_FIELDS)},replica,record)
                    VALUES ({",".join("?" for _ in _FIELDS)},1,?)""",
                    (
                        *[row[name] for name in _FIELDS],
                        snapshot.record_message.model_dump_json()
                        if snapshot.record_message
                        else None,
                    ),
                )
                self.store.event(db, local, row, incoming=snapshot.state == "ringing")
            elif (
                current["replica"] != 1
                or current["pair_id"] != snapshot.pair_id
                or current["pair_generation"] != generation
            ):
                fail(409, "call_replica_conflict")
            elif current["version"] < snapshot.version and current["state"] != "ended":
                self.store.wrote(db, local, row)
            if snapshot.state == "ended" and snapshot.record_message:
                call_records.replicate(db, local, row, snapshot.record_message)
        return CallReplicaReceipt(id=snapshot.id, version=snapshot.version)

    def push(self, local, call_id):
        with connection(self.path) as db:
            row = db.execute(
                """SELECT * FROM audio_calls WHERE id=? AND replica=0
                AND pair_generation IS NOT NULL AND replica_version<version""",
                (call_id,),
            ).fetchone()
        if not row:
            return
        remote = max(row["caller_instance"], row["callee_instance"])
        if remote <= local:
            return
        if self.generation(remote, required=False) != row["pair_generation"]:
            with connection(self.path, write=True) as db:
                db.execute(
                    "UPDATE audio_calls SET replica_version=version WHERE id=?",
                    (call_id,),
                )
            return
        snapshot = _snapshot(row)
        with connection(self.path, write=True) as db:
            db.execute(
                "UPDATE audio_calls SET next_replica_attempt=? WHERE id=?",
                (self.clock() + 5, call_id),
            )
        try:
            reply = self.call_peer(remote, "push", snapshot, row["pair_generation"])
        except ContractError:
            # Durable metadata can be retried. Media negotiation data stays in memory.
            return
        if reply.id == call_id and reply.version == snapshot.version:
            with connection(self.path, write=True) as db:
                db.execute(
                    "UPDATE audio_calls SET replica_version=max(replica_version,?) WHERE id=?",
                    (reply.version, reply.id),
                )

    def maintain(self, *, restart=False):
        local = self.local()
        self.store.maintain(
            local,
            lambda remote: self.generation(remote, required=False),
            restart=restart,
        )
        if restart:
            return
        now = self.clock()
        with self.store.lock:
            self.credentials = {
                key: value
                for key, value in self.credentials.items()
                if value.expires_at > now
            }
        with connection(self.path) as db:
            pending = db.execute(
                """SELECT id FROM audio_calls WHERE replica=0 AND pair_generation IS NOT NULL
                AND replica_version<version AND next_replica_attempt<=?
                ORDER BY next_replica_attempt,rowid LIMIT 16""",
                (now,),
            ).fetchall()
        for row in pending:
            self.push(local, row["id"])

    def _credential(self, config, group, call_id, actor, session):
        key = (
            call_id,
            actor.instance_id,
            actor.user_id,
            session,
            config.revision,
            group.source,
            group.urls,
        )
        with self.store.lock:
            old = self.credentials.get(key)
            now = self.clock()
            if old and now < old.refresh_at:
                return old
            new = group.credential(now)
            self.credentials[key] = new
            return new

    def _ice_state(self, local, actor, session, request, generation):
        state = self.store.read(local, actor, session, request, generation)
        if not state.selected or state.state not in ("connecting", "active"):
            fail(403, "call_device_not_selected")
        return state

    def _ice(self, local, actor, session, request, generation):
        with self.store.lock:
            state = self._ice_state(local, actor, session, request, generation)
            config = self.config()
            managed = config.managed()
            if not generation or (actor.instance_id == local and managed):
                return PeerIceServers(stun_urls=config.stun_urls)
            if not config.settings.allow_paired_relay:
                return PeerIceServers(stun_urls=[])
            with connection(self.path) as db:
                row = db.execute(
                    "SELECT * FROM audio_calls WHERE id=?", (state.call_id,)
                ).fetchone()
        home = next(
            ref for ref in (state.caller, state.callee) if ref.instance_id == local
        )
        peer = state.callee if home == state.caller else state.caller
        reach = self.call_peer(
            peer.instance_id,
            "reach",
            PeerCallReach(visitor=home, target=peer),
            generation,
        )
        if not (reach.allow_paired_relay and reach.online):
            return PeerIceServers(stun_urls=[])
        with self.store.lock:
            state = self._ice_state(local, actor, session, request, generation)
            config = self.config()
            if not config.settings.allow_paired_relay:
                return PeerIceServers(stun_urls=[])
            managed = config.managed()
            if actor.instance_id != local:
                turn = (
                    self._credential(config, managed[0], state.call_id, actor, session)
                    if managed
                    else None
                )
                return PeerIceServers(stun_urls=[], turn=turn)
            if managed:
                return PeerIceServers(stun_urls=config.stun_urls)
        issued = self.call_peer(
            peer.instance_id,
            "issue-turn",
            PeerIssueTurn(actor=actor, session=session, call=_snapshot(row)),
            generation,
        )
        self._ice_state(local, actor, session, request, generation)
        turn = issued.credential if self.config().settings.allow_paired_relay else None
        return PeerIceServers(stun_urls=[], turn=turn)

    def issue_turn(self, local, remote, generation, body):
        snapshot = body.call
        row = snapshot.model_dump(exclude={"record_message"})
        if (
            sorted(ref.instance_id for ref in participants(row)) != [remote, local]
            or generation != snapshot.pair_generation
            or snapshot.state not in ("connecting", "active")
            or expires(row) <= self.clock()
            or row[role(row, body.actor) + "_session"] != body.session
        ):
            fail(403, "call_device_not_selected")
        config = self.config()
        if not config.settings.allow_paired_relay:
            return IssuedTurn(credential=None)
        self._require_generation(remote, generation)
        with self.store.lock, connection(self.path) as db:
            previous = db.execute(
                "SELECT * FROM audio_calls WHERE id=?", (snapshot.id,)
            ).fetchone()
            if previous and (
                previous["state"] == "ended" or previous["version"] > snapshot.version
            ):
                fail(409, "call_stale")
            home = next(ref for ref in participants(row) if ref.instance_id == local)
            home_side = role(row, home)
            if not online(db, row, home, home_side, self.clock()):
                fail(403, "call_device_not_selected")
            managed = config.managed()
            return IssuedTurn(
                credential=self._credential(
                    config, managed[0], snapshot.id, body.actor, body.session
                )
                if managed
                else None,
            )

    def receive(self, local, call, action):
        body = call.body
        remote = call.sender
        if action == "reach":
            if body.visitor.instance_id != remote:
                fail(403, "call_peer_required")
            return self.reach(local, body)
        if action in ("push", "issue-turn"):
            if remote >= local:
                fail(403, "call_authority_mismatch")
            if action == "push":
                return self.receive_replica(local, remote, call.generation, body)
            return self.issue_turn(local, remote, call.generation, body)
        if body.actor.instance_id != remote or body.request.peer.instance_id != local:
            fail(403, "call_peer_required")
        result = self.authoritatively(
            local, action, body.actor, body.session, body.request, call.generation
        )
        if action == "operate":
            self.push(local, result.call.call_id)
        return result


def install(app, service, current_session, no_query, app_directory):
    errors = {
        code: {"model": ErrorResponse}
        for code in (401, 403, 404, 409, 422, 426, 502, 503)
    }
    invite_errors = {
        **errors,
        409: {
            "model": ErrorResponse,
            "description": (
                "Call conflict. call_local_heartbeat_stale means the calling session "
                "is valid but its heartbeat is at least 90 seconds old. Confirm "
                "presence with POST /auth/heartbeat and retry with the same operation_id. "
                "call_peer_offline means the callee has no fresh session. A committed "
                "invitation can be replayed after presence expires."
            ),
        },
    }

    Identity = Annotated[dict, Depends(current_session)]

    def attach(path, action, input_type, output_type, responses=errors):
        def endpoint(body: input_type, response: Response, identity: Identity):
            response.headers["Cache-Control"] = "no-store"
            return service.client(identity, action, body)

        app.post(
            PREFIX + path,
            response_model=output_type,
            dependencies=[Depends(no_query)],
            responses=responses,
            name="voice_call_" + path.strip("/"),
        )(endpoint)

    @app.post(
        PREFIX + "/invite-user",
        response_model=CallOperation,
        dependencies=[Depends(no_query)],
        responses=invite_errors,
    )
    def invite_user(body: CallInviteByUser, response: Response, identity: Identity):
        viewer = app_directory.viewer(identity["account"])
        target = app_directory.selected_user(viewer, body.user_id)
        response.headers["Cache-Control"] = "no-store"
        return service.client(
            identity,
            "operate",
            CallInvite(
                peer=target.user,
                protocol=body.protocol,
                operation_id=body.operation_id,
            ),
        )

    attach("/invite", "operate", CallInvite, CallOperation, invite_errors)
    attach("/control", "operate", CallCommand, CallOperation)
    attach("/status", "read", CallLookup, CallStatus)
    attach("/operation", "operation", CallOperationQuery, CallOperation)
    attach("/signals", "signals", CallSignalQuery, CallSignalPage)
    attach("/ice", "ice", CallLookup, CallIceServers)

    def attach_peer(action, input_type, output):
        purpose = PEER_PREFIX + action
        input_model = Signed[PeerCall[input_type]]
        output_model = ChatPeerAnswer[output]

        def endpoint(envelope: input_model, response: Response):
            response.headers["Cache-Control"] = "no-store"
            key, local = service.exchange.authenticate(purpose, envelope)
            call = envelope.payload
            try:
                value = output_model(body=service.receive(local, call, action))
            except ContractError as error:
                if error.status not in (403, 404, 409, 416, 422):
                    raise
                value = output_model(
                    error=ChatDenial(status=error.status, code=str(error))
                )
            return service.exchange.reply(key, purpose, call, value, output_model)

        app.post(
            PUBLIC_PREFIX + "/" + purpose,
            response_model=Signed[PeerResult[output_model]],
            responses=errors,
            dependencies=[Depends(no_query)],
            openapi_extra={"security": []},
            name="peer_voice_" + action,
        )(endpoint)

    for action, (input_type, output) in PEER_OPERATIONS.items():
        attach_peer(action, input_type, output)
