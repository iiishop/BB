"""Authoritative call transactions and transient media negotiation data."""

from collections import defaultdict
from dataclasses import dataclass, field
from hashlib import sha256
from threading import RLock
from uuid import uuid4

from bb_auth_contract.calls import (
    LEASE_SECONDS,
    CallInvite,
    CallOperation,
    CallSignal,
    CallSignalPage,
)

from . import call_records, chat_store
from .call_state import (
    account,
    expires,
    fail,
    online,
    participants,
    require_invite_session,
    role,
    status,
)
from .federation_direct_chat import conversation_id
from .storage import connection

_FIELDS = (
    "id",
    "pair_id",
    "caller_instance",
    "callee_instance",
    "pair_generation",
    "caller_id",
    "callee_id",
    "caller_session",
    "callee_session",
    "caller_deadline",
    "callee_deadline",
    "state",
    "version",
    "ice_generation",
    "offered",
    "answered",
    "caller_connected",
    "callee_connected",
    "connected_at",
    "ended_at",
    "end_reason",
)
_MAX_SIGNALS = 128
_MAX_SIGNAL_PAGE = 8


@dataclass
class SignalBuffer:
    cursor: int = 0
    signals: list[tuple[str, CallSignal]] = field(default_factory=list)
    restart_requested: bool = False


class CallStore:
    def __init__(self, path, clock, federation):
        self.path = path
        self.clock = clock
        self.federation = federation
        self.lock = RLock()
        self.buffers = defaultdict(SignalBuffer)

    def _status(self, row, local, actor, session):
        return status(
            row, actor, session, lambda peer: self.federation.origin(local, peer)
        )

    def event(self, db, local, row, *, incoming=False):
        for side, ref in zip(("caller", "callee"), participants(row), strict=True):
            if ref.instance_id != local or not (owner := account(db, ref.user_id)):
                continue
            kind = "call.incoming" if incoming and side == "callee" else "call.changed"
            db.execute(
                "INSERT INTO audio_call_events VALUES (?,?,?,?,?)",
                (
                    chat_store.next_event_id(db),
                    owner,
                    row["id"],
                    kind,
                    chat_store.timestamp(self.clock),
                ),
            )

    def row(self, db, call_id, actor, peer, generation):
        row = db.execute("SELECT * FROM audio_calls WHERE id=?", (call_id,)).fetchone()
        if (
            not row
            or actor == peer
            or actor not in participants(row)
            or peer not in participants(row)
        ):
            fail(404, "call_not_found")
        if row["pair_generation"] != generation:
            fail(409, "pairing_changed")
        return dict(row)

    def wrote(self, db, local, row):
        values = tuple(row[name] for name in _FIELDS if name != "id")
        assignments = ",".join(name + "=?" for name in _FIELDS if name != "id")
        db.execute(
            f"UPDATE audio_calls SET {assignments} WHERE id=?", (*values, row["id"])
        )
        self.event(db, local, row)

    def end(self, db, local, row, reason, *, suppress_history=False):
        row["state"] = "ended"
        row["version"] += 1
        now = self.clock()
        row["ended_at"] = min(now, expires(row)) if reason == "missed" else now
        row["end_reason"] = "completed" if row["connected_at"] is not None else reason
        self.wrote(db, local, row)
        caller, callee = participants(row)
        if suppress_history:
            # A deleted local account or revoked pairing cannot be a new message target.
            return
        if row["pair_generation"] is None:
            first, second = account(db, caller.user_id), account(db, callee.user_id)
            if first and second:
                call_records.native(db, row, first, second)
        else:
            record = call_records.authoritative(db, local, row)
            db.execute(
                "UPDATE audio_calls SET record=? WHERE id=?", (record, row["id"])
            )
            row["record"] = record

    def expire(self, db, local, row, *, revoked=False):
        if row["state"] == "ended":
            return False
        now = self.clock()
        retired = any(
            ref.instance_id != local
            and db.execute(
                "SELECT 1 FROM federation_retired_users WHERE instance_id=? AND user_id=?",
                (ref.instance_id, ref.user_id),
            ).fetchone()
            for ref in participants(row)
        )
        disconnected = any(
            ref.instance_id == local
            and (side == "caller" or row["callee_session"] is not None)
            and not online(db, row, ref, side, now)
            for side, ref in zip(("caller", "callee"), participants(row), strict=True)
        )
        if revoked or retired or now >= expires(row) or disconnected:
            deleted = any(
                ref.instance_id == local and account(db, ref.user_id) is None
                for ref in participants(row)
            )
            self.end(
                db, local, row, "missed", suppress_history=revoked or retired or deleted
            )
            return True
        return False

    @staticmethod
    def _receipt(db, actor, session, operation_id):
        return db.execute(
            """SELECT call_id,intent_hash,collision FROM audio_call_operations
            WHERE actor_instance=? AND actor_id=? AND actor_session=? AND operation_id=?""",
            (actor.instance_id, actor.user_id, session, operation_id),
        ).fetchone()

    def needs_remote_reach(self, actor, session, body, identity):
        """Only new local invites require liveness checks before remote reach."""
        with connection(self.path) as db:
            if self._receipt(db, actor, session, body.operation_id):
                return False
            require_invite_session(db, identity, self.clock())
        return True

    def operate(self, local, actor, session, body, generation, *, identity=None):
        """Persist the op and metadata atomically, then publish to memory under the same lock."""
        intent = sha256(body.model_dump_json().encode()).hexdigest()
        key = (actor.instance_id, actor.user_id, session, body.operation_id)
        with self.lock:
            signal = None
            expired = False
            with connection(self.path, write=True) as db:
                prior = self._receipt(db, actor, session, body.operation_id)
                if prior:
                    if prior["intent_hash"] != intent:
                        fail(409, "call_idempotency_conflict")
                    row = self.row(db, prior["call_id"], actor, body.peer, generation)
                    self.expire(db, local, row)
                    collision = bool(prior["collision"])
                elif isinstance(body, CallInvite):
                    row, collision = self.invite(
                        db, local, actor, session, body.peer, generation, identity
                    )
                else:
                    row = self.row(db, body.call_id, actor, body.peer, generation)
                    if self.expire(db, local, row):
                        expired = True
                    else:
                        signal = self.change(db, local, row, actor, session, body)
                    collision = False
                if not prior and not expired:
                    db.execute(
                        "INSERT INTO audio_call_operations VALUES (?,?,?,?,?,?,?)",
                        (*key, intent, row["id"], collision),
                    )
            if row["state"] == "ended" or (
                not prior
                and signal is None
                and getattr(body, "action", None) == "ice_restart"
            ):
                self.buffers.pop(row["id"], None)
            if signal is not None:
                side, packet = signal
                buffer = self.buffers[row["id"]]
                buffer.cursor = packet.cursor
                buffer.signals.append((side, packet))
                if packet.kind == "ice_restart_request":
                    buffer.restart_requested = True
            if expired:
                fail(409, "call_expired")
            return CallOperation(
                operation_id=body.operation_id,
                call=self._status(row, local, actor, session),
                collision=collision,
            )

    def invite(self, db, local, actor, session, peer, generation, identity):
        if actor == peer:
            fail(422, "self_call")
        now = self.clock()
        if actor.instance_id == local:
            require_invite_session(db, identity, now)
        pair = conversation_id(actor, peer)
        existing = db.execute(
            "SELECT * FROM audio_calls WHERE pair_id=? AND state!='ended'", (pair,)
        ).fetchone()
        if existing:
            row = dict(existing)
            ended = self.expire(
                db, local, row, revoked=row["pair_generation"] != generation
            )
            if not ended:
                return row, True
        row = {
            "id": uuid4().hex,
            "pair_id": pair,
            "pair_generation": generation,
            "caller_instance": actor.instance_id,
            "callee_instance": peer.instance_id,
            "caller_id": actor.user_id,
            "callee_id": peer.user_id,
            "caller_session": session,
            "callee_session": None,
            "caller_deadline": now + LEASE_SECONDS,
            "callee_deadline": None,
            "state": "ringing",
            "version": 1,
            "ice_generation": 0,
            "offered": 0,
            "answered": 0,
            "caller_connected": 0,
            "callee_connected": 0,
            "connected_at": None,
            "ended_at": None,
            "end_reason": None,
        }
        if peer.instance_id == local and not online(db, row, peer, "callee", now):
            fail(409, "call_peer_offline")
        db.execute(
            f"INSERT INTO audio_calls ({','.join(_FIELDS)}) VALUES ({','.join('?' for _ in _FIELDS)})",
            tuple(row[name] for name in _FIELDS),
        )
        self.event(db, local, row, incoming=True)
        return row, False

    def change(self, db, local, row, actor, session, body):
        if row["state"] == "ended":
            fail(409, "call_ended")
        if (
            row["version"] != body.state_version
            or row["ice_generation"] != body.ice_generation
        ):
            fail(409, "call_stale")
        side = role(row, actor)
        action = body.action
        ringing = row["state"] == "ringing"
        if row[side + "_session"] != session and not (ringing and side == "callee"):
            fail(403, "call_device_not_selected")
        now = self.clock()
        if body.expires_at <= now:
            fail(409, "call_expired")
        if actor.instance_id == local and not online(
            db, {**row, side + "_session": session}, actor, side, now
        ):
            fail(403, "call_device_not_selected")
        if ringing:
            if side == "caller" and action == "cancel":
                self.end(db, local, row, "cancelled")
            elif side == "callee" and action in ("reject", "busy"):
                self.end(db, local, row, "rejected")
            elif side == "callee" and action == "accept":
                row.update(
                    state="connecting",
                    callee_session=session,
                    callee_deadline=now + LEASE_SECONDS,
                    version=row["version"] + 1,
                )
                self.wrote(db, local, row)
            else:
                fail(409, "call_action_conflict")
            return None
        if action == "hangup":
            self.end(db, local, row, "cancelled")
            return None
        if action == "renew":
            deadline = side + "_deadline"
            confirmed = side + "_connected"
            if body.media_connected and not row["answered"]:
                fail(409, "call_action_conflict")
            row[deadline] = now + LEASE_SECONDS
            row[confirmed] = int(body.media_connected or row[confirmed] or False)
            if (
                row["state"] == "connecting"
                and row["caller_connected"]
                and row["callee_connected"]
            ):
                row.update(
                    state="active",
                    version=row["version"] + 1,
                    connected_at=row["connected_at"] or now,
                )
                self.wrote(db, local, row)
            else:
                db.execute(
                    f"UPDATE audio_calls SET {deadline}=?,{confirmed}=? WHERE id=?",
                    (row[deadline], row[confirmed], row["id"]),
                )
            return None
        if action == "ice_restart" and side == "caller":
            row.update(
                state="connecting",
                offered=0,
                answered=0,
                caller_connected=0,
                callee_connected=0,
                version=row["version"] + 1,
                ice_generation=row["ice_generation"] + 1,
            )
            self.wrote(db, local, row)
            return None
        buffer = self.buffers.get(row["id"], SignalBuffer())
        if action == "ice_restart_request":
            if side != "callee":
                fail(409, "call_action_conflict")
            if body.expires_at > expires(row):
                fail(409, "call_stale")
            if buffer.restart_requested:
                return None
            # A full SDP/candidate buffer must still allow the callee to request recovery.
            return side, CallSignal(
                cursor=buffer.cursor + 1,
                kind=action,
                ice_generation=row["ice_generation"],
            )
        if (
            action == "offer"
            and side == "caller"
            and row["state"] == "connecting"
            and not row["offered"]
        ):
            db.execute("UPDATE audio_calls SET offered=1 WHERE id=?", (row["id"],))
        elif (
            action == "answer"
            and side == "callee"
            and row["state"] == "connecting"
            and row["offered"]
            and not row["answered"]
        ):
            db.execute("UPDATE audio_calls SET answered=1 WHERE id=?", (row["id"],))
        elif action != "candidate":
            fail(409, "call_action_conflict")
        if len(buffer.signals) >= _MAX_SIGNALS + buffer.restart_requested:
            fail(409, "call_signal_limit")
        return side, CallSignal(
            cursor=buffer.cursor + 1,
            kind=action,
            ice_generation=row["ice_generation"],
            sdp=body.sdp,
            candidate=body.candidate,
            sdp_mid=body.sdp_mid,
            sdp_mline_index=body.sdp_mline_index,
        )

    def read(self, local, actor, session, body, generation):
        with self.lock:
            with connection(self.path, write=True) as db:
                row = self.row(db, body.call_id, actor, body.peer, generation)
                ended = self.expire(db, local, row)
            if ended:
                self.buffers.pop(row["id"], None)
        return self._status(row, local, actor, session)

    def operation(self, local, actor, session, body, generation):
        with self.lock, connection(self.path, write=True) as db:
            prior = self._receipt(db, actor, session, body.operation_id)
            if not prior:
                fail(404, "call_operation_not_found")
            row = self.row(db, prior["call_id"], actor, body.peer, generation)
            self.expire(db, local, row)
            if row["state"] == "ended":
                self.buffers.pop(row["id"], None)
        return CallOperation(
            operation_id=body.operation_id,
            call=self._status(row, local, actor, session),
            collision=bool(prior["collision"]),
        )

    def signals(self, local, actor, session, body, generation):
        with self.lock:
            state = self.read(local, actor, session, body, generation)
            if not state.selected:
                fail(403, "call_device_not_selected")
            if state.state == "ended":
                return CallSignalPage(
                    call=state, items=[], next_cursor=body.after_cursor
                )
            if state.ice_generation != body.ice_generation:
                fail(409, "call_stale")
            if state.state_version < body.state_version:
                fail(409, "call_stale")
            side = "caller" if actor == state.caller else "callee"
            buffer = self.buffers.get(body.call_id, SignalBuffer())
            items = [
                signal
                for sender, signal in buffer.signals
                if sender != side
                and signal.cursor > body.after_cursor
                and (
                    signal.kind != "ice_restart_request"
                    or body.include_ice_restart_requests
                )
            ][:_MAX_SIGNAL_PAGE]
            return CallSignalPage(
                call=state,
                items=items,
                next_cursor=items[-1].cursor if items else body.after_cursor,
            )

    def maintain(self, local, get_generation, *, restart=False):
        with self.lock, connection(self.path) as db:
            active = db.execute(
                """SELECT * FROM audio_calls WHERE state!='ended'
                AND min(caller_instance,callee_instance)=?""",
                (local,),
            ).fetchall()
        # Pairing reads use a separate database. Keep them out of call write transactions.
        for snapshot in active:
            remote = max(snapshot["caller_instance"], snapshot["callee_instance"])
            revoked = (
                remote != local
                and get_generation(remote) != snapshot["pair_generation"]
            )
            with self.lock, connection(self.path, write=True) as db:
                row = db.execute(
                    "SELECT * FROM audio_calls WHERE id=?", (snapshot["id"],)
                ).fetchone()
                if self.expire(db, local, dict(row), revoked=revoked):
                    self.buffers.pop(row["id"], None)
                elif restart and row["state"] in ("connecting", "active"):
                    self.end(db, local, dict(row), "cancelled")
