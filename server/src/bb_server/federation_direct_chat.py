"""Durable per-pair sessions and an ordered message copy at both homes."""

import hashlib
from uuid import uuid4

from bb_auth_contract.federation import signing_bytes
from bb_auth_contract.federation_chat import (
    DirectHistoryPage,
    DirectMessage,
    DirectSession,
    DirectSessionPage,
)

from . import chat_store
from .chat import fail
from .federation import payload_digest
from .federation_tombstones import require_local_user, require_remote_user
from .storage import connection


def conversation_id(first, second):
    refs = sorted((first, second), key=lambda ref: (ref.instance_id, ref.user_id))
    return hashlib.sha256(
        signing_bytes("direct-session", {"users": [ref.model_dump() for ref in refs]})
    ).hexdigest()


def _session(db, local_user, peer, sid):
    require_local_user(db, local_user.user_id)
    require_remote_user(db, peer)
    db.execute(
        """INSERT INTO federation_direct_sessions(id,local_user_id,peer_instance,peer_user_id)
           VALUES (?,?,?,?) ON CONFLICT(id) DO NOTHING""",
        (sid, local_user.user_id, peer.instance_id, peer.user_id),
    )


class DirectChat:
    def __init__(self, path, clock):
        self.path = path
        self.clock = clock

    def order(self, local, body, generation):
        sender, recipient = body.sender, body.recipient
        sid = conversation_id(sender, recipient)
        outgoing = sender.instance_id == local
        home, remote = (sender, recipient) if outgoing else (recipient, sender)
        digest = payload_digest("direct-message", body)
        with connection(self.path, write=True) as db:
            _session(db, home, remote, sid)
            prior = db.execute(
                """SELECT digest,payload,confirmed,generation FROM federation_direct_messages
                   WHERE session_id=? AND author_instance=? AND client_nonce=?""",
                (sid, sender.instance_id, body.client_nonce),
            ).fetchone()
            if prior:
                if prior["digest"] != digest:
                    fail(409, "conflict")
                if not prior["confirmed"] and prior["generation"] != generation:
                    fail(409, "pairing_changed")
                return DirectMessage.model_validate_json(prior["payload"]), bool(
                    prior["confirmed"]
                )
            position = db.execute(
                """UPDATE federation_direct_sessions SET last_position=last_position+1
                   WHERE id=? RETURNING last_position""",
                (sid,),
            ).fetchone()[0]
            message = DirectMessage(
                id=uuid4().hex,
                conversation_id=sid,
                position=position,
                created_at=chat_store.timestamp(self.clock),
                sender=sender,
                recipient=recipient,
                text=body.text,
            )
            db.execute(
                """INSERT INTO federation_direct_messages
                   (session_id,position,id,author_instance,client_nonce,digest,confirmed,payload,generation)
                   VALUES (?,?,?,?,?,?,?,?,?)""",
                (
                    sid,
                    position,
                    message.id,
                    sender.instance_id,
                    body.client_nonce,
                    digest,
                    int(not outgoing),
                    message.model_dump_json(),
                    generation,
                ),
            )
            return message, not outgoing

    def copy(self, local, message):
        sender, recipient = message.sender, message.recipient
        sid = conversation_id(sender, recipient)
        if sid != message.conversation_id or message.position == 0:
            fail(409, "invalid_direct_message")
        home, remote = (
            (sender, recipient) if sender.instance_id == local else (recipient, sender)
        )
        with connection(self.path, write=True) as db:
            _session(db, home, remote, sid)
            prior = db.execute(
                "SELECT payload FROM federation_direct_messages WHERE session_id=? AND position=?",
                (sid, message.position),
            ).fetchone()
            if prior:
                if DirectMessage.model_validate_json(prior["payload"]) != message:
                    fail(409, "conflict")
                return
            db.execute(
                """INSERT INTO federation_direct_messages
                   (session_id,position,id,author_instance,confirmed,payload)
                   VALUES (?,?,?,?,1,?)""",
                (
                    sid,
                    message.position,
                    message.id,
                    sender.instance_id,
                    message.model_dump_json(),
                ),
            )
            db.execute(
                "UPDATE federation_direct_sessions SET last_position=max(last_position,?) WHERE id=?",
                (message.position, sid),
            )

    def confirm(self, message):
        with connection(self.path, write=True) as db:
            updated = db.execute(
                "UPDATE federation_direct_messages SET confirmed=1 WHERE session_id=? AND id=?",
                (message.conversation_id, message.id),
            )
            if updated.rowcount != 1:
                fail(409, "pairing_changed")

    def history(self, viewer, body):
        sid = conversation_id(viewer, body.peer)
        with connection(self.path) as db:
            require_remote_user(db, body.peer)
            if not db.execute(
                "SELECT 1 FROM federation_direct_sessions WHERE id=? AND local_user_id=?",
                (sid, viewer.user_id),
            ).fetchone():
                fail(404, "not_found")
            rows = db.execute(
                """SELECT payload FROM federation_direct_messages WHERE session_id=? AND confirmed=1
                   AND (? IS NULL OR position<?) ORDER BY position DESC LIMIT ?""",
                (sid, body.before_position, body.before_position, body.limit + 1),
            ).fetchall()
        items = [
            DirectMessage.model_validate_json(row["payload"])
            for row in reversed(rows[: body.limit])
        ]
        return DirectHistoryPage(
            peer=body.peer,
            conversation_id=sid,
            items=items,
            next_before_position=items[0].position if len(rows) > body.limit else None,
        )

    def sessions(self, viewer, body):
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT s.id,s.peer_instance,s.peer_user_id,max(m.position) AS latest
                   FROM federation_direct_sessions s JOIN federation_direct_messages m
                   ON m.session_id=s.id AND m.confirmed=1
                   WHERE s.local_user_id=? AND s.id>? GROUP BY s.id ORDER BY s.id LIMIT ?""",
                (viewer.user_id, body.after_conversation_id or "", body.limit + 1),
            ).fetchall()
        items = [
            DirectSession(
                conversation_id=row["id"],
                last_position=row["latest"],
                peer={
                    "instance_id": row["peer_instance"],
                    "user_id": row["peer_user_id"],
                },
            )
            for row in rows[: body.limit]
        ]
        return DirectSessionPage(
            items=items,
            next_after_conversation_id=items[-1].conversation_id
            if len(rows) > body.limit
            else None,
        )
