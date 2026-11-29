"""Synchronize authenticated deletions independently of chat delivery."""

import json

from bb_auth_contract import ContractError
from bb_auth_contract.federation_directory import GroupRef
from bb_auth_contract.federation_lifecycle import (
    PAGE_SIZE,
    AccountDeleted,
    GroupDissolved,
    LifecycleEntry,
    LifecyclePage,
    LifecycleQuery,
)

from . import chat_media_gc, chat_store, groups, notices
from .chat_app_ids import group_address
from .federation_store import wrong_identity
from .storage import connection


def _forget_target(db, kind, instance, target):
    db.execute(
        "DELETE FROM federation_outbox WHERE kind=? AND target_instance=? AND target_id=?",
        (kind, instance, target),
    )


def _retire_user(db, instance, user, now):
    key = instance, user
    db.execute("INSERT OR IGNORE INTO federation_retired_users VALUES (?,?)", key)
    db.execute(
        """DELETE FROM chat_app_alerts WHERE conversation_id IN (
           SELECT 'dm:'||id FROM federation_direct_sessions WHERE peer_instance=? AND peer_user_id=?)""",
        key,
    )
    db.execute(
        "DELETE FROM federation_direct_sessions WHERE peer_instance=? AND peer_user_id=?",
        key,
    )
    _forget_target(db, "direct", *key)
    db.execute(
        "DELETE FROM chat_app_peer_uploads WHERE user_instance=? AND user_id=? AND message_id IS NULL",
        key,
    )
    memberships = db.execute(
        """UPDATE federation_group_members SET active=0,revision=revision+1
           WHERE user_instance=? AND user_id=? AND active=1 RETURNING group_id,username""",
        key,
    ).fetchall()
    db.execute(
        """UPDATE federation_group_requests SET state='superseded' WHERE state='pending'
           AND ((user_instance,user_id)=(?,?) OR (actor_instance,actor_user_id)=(?,?))""",
        (*key, *key),
    )
    dissolved = False
    for group_id, username in memberships:
        group = groups.by_id(db, group_id)
        if group["status"] == "active" and key == (
            group["federation_owner_instance"],
            group["federation_owner_user_id"],
        ):
            dissolved = groups.end_ownership(db, group, username, now) or dissolved
    if dissolved:
        chat_media_gc.release(db)


def _dissolve_remote(db, local, instance, group):
    key = instance, group.group_id
    db.execute("INSERT OR IGNORE INTO federation_dissolved_groups VALUES (?,?)", key)
    db.execute(
        "DELETE FROM federation_group_cache_grants WHERE group_instance=? AND group_id=?",
        key,
    )
    _forget_target(db, "group", *key)
    target = GroupRef(instance_id=instance, group_id=group.group_id)
    db.execute(
        "DELETE FROM chat_app_alerts WHERE conversation_id=?",
        (group_address(local, target),),
    )
    db.execute("DELETE FROM chat_app_uploads WHERE (group_instance,group_id)=(?,?)", key)
    db.execute("DELETE FROM chat_app_group_pending WHERE (group_instance,group_id)=(?,?)", key)


def _inform(db, event, now):
    if event.viewer_id is None:
        return
    row = db.execute(
        "SELECT account FROM users WHERE federation_id=? AND deleted_at IS NULL",
        (event.viewer_id,),
    ).fetchone()
    if row is None:
        return
    if isinstance(event, GroupDissolved):
        title, text = "群已解散", f"「{event.group_name}」已解散"
    else:
        title = "群主已变更"
        text = groups.transfer_notice(
            event.group_name,
            event.group_number,
            event.successor_account,
            event.successor_name,
        )
    # A native group-number link could open a different group at this instance.
    notices.insert(db, row["account"], event.kind, title, text, now)


class Lifecycle:
    def __init__(self, chat):
        self.chat = chat
        self.federation = chat.federation
        self.path = self.federation.database
        self.due = {}

    def page(self, recipient, query):
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT sequence,payload FROM federation_lifecycle_events
                   WHERE recipient_instance IN ('',?) AND sequence>?
                   ORDER BY sequence LIMIT ?""",
                (recipient, query.after_sequence, PAGE_SIZE + 1),
            ).fetchall()
        return LifecyclePage(
            items=[
                LifecycleEntry(
                    sequence=row["sequence"], event=json.loads(row["payload"])
                )
                for row in rows[:PAGE_SIZE]
            ],
            has_more=len(rows) > PAGE_SIZE,
        )

    def _cursor(self, db, instance):
        row = db.execute(
            "SELECT last_sequence FROM federation_lifecycle_cursors WHERE instance_id=?",
            (instance,),
        ).fetchone()
        return row[0] if row else 0

    def _apply(self, instance, after, page):
        positions = [item.sequence for item in page.items]
        if (
            positions != sorted(set(positions))
            or (positions and positions[0] <= after)
            or (page.has_more and len(positions) != PAGE_SIZE)
        ):
            raise wrong_identity()
        if not positions:
            return
        now = chat_store.timestamp(self.federation.clock)
        local = self.chat._local()
        with connection(self.path, write=True) as db:
            if self._cursor(db, instance) != after:
                return
            for entry in page.items:
                event = entry.event
                if isinstance(event, AccountDeleted):
                    _retire_user(db, instance, event.user_id, now)
                    continue
                if isinstance(event, GroupDissolved):
                    _dissolve_remote(db, local, instance, event)
                elif db.execute(
                    "SELECT 1 FROM federation_dissolved_groups WHERE instance_id=? AND group_id=?",
                    (instance, event.group_id),
                ).fetchone():
                    continue
                _inform(db, event, now)
            db.execute(
                """INSERT INTO federation_lifecycle_cursors VALUES (?,?)
                   ON CONFLICT(instance_id) DO UPDATE SET last_sequence=excluded.last_sequence""",
                (instance, positions[-1]),
            )

    def sync_next(self):
        current = self.federation.clock()
        peers = self.federation.store.status().peers
        if not peers:
            self.due.clear()
            return
        instance = min(
            (peer.identity.instance_id for peer in peers),
            key=lambda target: (self.due.get(target, 0), target),
        )
        if self.due.get(instance, 0) > current:
            return
        self.due[instance] = current + 2
        self.sync_from(instance)

    def sync_from(self, instance):
        with connection(self.path) as db:
            after = self._cursor(db, instance)
        try:
            page = self.chat._call(
                instance, "lifecycle", LifecycleQuery(after_sequence=after)
            )
            self._apply(instance, after, page)
        except ContractError:
            return
        if page.has_more:
            # Move behind other already-due peers before fetching the next page.
            self.due[instance] = self.federation.clock()
