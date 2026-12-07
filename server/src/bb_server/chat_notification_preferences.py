"""Account-private preferences, with the same authorization for reads and replay."""

import json
from dataclasses import dataclass
from functools import cache

from bb_auth_contract import ContractError
from bb_auth_contract.conversation import AppConversationRef
from bb_auth_contract.notification_preferences import NotificationPreferenceConflict

from . import chat_store
from .chat_app_ids import group_address
from .chat_app_messages import AppMessages, is_projected_direct
from .federation_directory_store import DirectoryStore
from .federation_tombstones import require_remote_group
from .storage import connection


@dataclass(frozen=True)
class Conversation:
    ref: AppConversationRef
    authority: str
    membership_revision: int = 0


class NotificationPreferences:
    def __init__(self, directory, pairs):
        self.directory = directory
        self.pairs = pairs

    def resolver(self, db, account, pairs):
        viewer = DirectoryStore.viewer_card(db, self.directory.chat._local(), account)
        local = viewer.user.instance_id

        @cache
        def resolve(cid):
            try:
                if cid.startswith("group:"):
                    group = self.directory.resolve_group_in_snapshot(db, viewer, cid)
                    if group.instance_id == local:
                        member = chat_store.active_membership(
                            db, account, group.group_id
                        )
                        authority = "local"
                        revision = member["membership_revision"]
                    else:
                        require_remote_group(db, group)
                        grant = self.directory.recovery._group_row(
                            db, viewer.user, group
                        )
                        authority = pairs.get(group.instance_id)
                        if (
                            not authority
                            or not grant
                            or not grant["active"]
                            or grant["verified_generation"] != authority
                        ):
                            return None
                        revision = grant["revision"]
                    ref = AppConversationRef(
                        type="group", id=group_address(local, group)
                    )
                    return Conversation(ref, authority, revision)
                if is_projected_direct(cid):
                    peer = AppMessages.resolve_direct_peer(
                        db, self.directory, viewer, cid, generation_for=pairs.get
                    )
                    authority = pairs.get(peer.instance_id)
                    if not authority:
                        return None
                else:
                    chat_store.direct_peer(db, account, cid)
                    authority = "local"
                return Conversation(
                    AppConversationRef(type="direct", id=cid), authority
                )
            except ContractError as error:
                if error.status == 404:
                    return None
                raise

        return resolve

    def replay_filter(self, db, account, pairs):
        try:
            resolve = self.resolver(db, account, pairs)
        except ContractError as error:
            if error.status != 404:
                raise
            resolve = lambda cid: None

        def allowed(cid, authority, membership_revision):
            current = resolve(cid)
            return bool(
                current
                and current.authority == authority
                and current.membership_revision == membership_revision
            )

        db.create_function("notification_preference_visible", 3, allowed)

    def get(self, account, cid):
        with connection(self.directory.path) as db:
            conversation = self._require(db, account, cid)
            return _state(db, account, conversation)

    def snapshot(self, account):
        with connection(self.directory.path) as db:
            resolve = self.resolver(db, account, self.pairs())
            rows = db.execute(
                """SELECT * FROM conversation_notification_preferences
                   WHERE account=? ORDER BY conversation_id""",
                (account,),
            ).fetchall()
            items = []
            for row in rows:
                conversation = resolve(row["conversation_id"])
                if conversation and conversation.authority == row["authority"]:
                    items.append(_view(conversation, row))
            head = db.execute(
                "SELECT seq FROM sqlite_sequence WHERE name='events'"
            ).fetchone()
            return {"items": items, "event_id": head[0] if head else 0}

    def _require(self, db, account, cid):
        conversation = self.resolver(db, account, self.pairs())(cid)
        if conversation is None:
            chat_store.missing()
        return conversation

    def put(self, account, cid, body):
        with connection(self.directory.path, write=True) as db:
            conversation = self._require(db, account, cid)
            cid = conversation.ref.id
            intent = (cid, conversation.authority, body.expected_revision, body.muted)
            operation = db.execute(
                """SELECT conversation_id,authority,expected_revision,requested_muted,receipt
                   FROM conversation_notification_operations WHERE account=? AND operation_id=?""",
                (account, body.operation_id),
            ).fetchone()
            if operation:
                if tuple(operation)[:-1] != intent:
                    raise ContractError(
                        409, "idempotency_conflict", "idempotency_conflict"
                    )
                return json.loads(operation["receipt"])

            current = _state(db, account, conversation)
            if current["revision"] != body.expected_revision:
                error = ContractError(409, "revision_conflict", "revision_conflict")
                error.body = NotificationPreferenceConflict(
                    error=error.body["error"], current=current
                ).model_dump()
                raise error

            if current["muted"] != body.muted:
                current.update(muted=body.muted, revision=current["revision"] + 1)
                self._commit_change(db, account, conversation, current)
            db.execute(
                "INSERT INTO conversation_notification_operations VALUES (?,?,?,?,?,?,?)",
                (account, body.operation_id, *intent, json.dumps(current)),
            )
            return current

    def _commit_change(self, db, account, conversation, state):
        cid = conversation.ref.id
        now = chat_store.timestamp(self.directory.clock)
        db.execute(
            """INSERT INTO conversation_notification_preferences VALUES (?,?,?,?,?,?)
               ON CONFLICT(account,conversation_id) DO UPDATE SET
                   muted=excluded.muted, revision=excluded.revision,
                   updated_at=excluded.updated_at, authority=excluded.authority""",
            (
                account,
                cid,
                state["muted"],
                state["revision"],
                now,
                conversation.authority,
            ),
        )
        db.execute(
            "INSERT INTO conversation_notification_events VALUES (?,?,?,?,?,?,?,?)",
            (
                chat_store.next_event_id(db),
                account,
                cid,
                conversation.authority,
                conversation.membership_revision,
                state["muted"],
                state["revision"],
                now,
            ),
        )


def _view(conversation, row):
    return {
        "conversation": conversation.ref.model_dump(),
        "muted": bool(row["muted"]) if row else False,
        "revision": row["revision"] if row else 0,
    }


def _state(db, account, conversation):
    row = db.execute(
        """SELECT muted,revision FROM conversation_notification_preferences
           WHERE account=? AND conversation_id=? AND authority=?""",
        (account, conversation.ref.id, conversation.authority),
    ).fetchone()
    return _view(conversation, row)
