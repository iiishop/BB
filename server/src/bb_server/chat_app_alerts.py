"""Transport-neutral mention and reply alerts for the shared application."""

import json

from bb_auth_contract.federation_directory import UserRef

from . import chat_alerts
from .chat_app_ids import group_address
from .chat_store import authorize
from .storage import connection


def record(db, viewer, conversation, item, *, mention=False, reply=False):
    if mention or reply:
        db.execute(
            """INSERT INTO chat_app_alerts VALUES (?,?,?,?,?,?)
               ON CONFLICT(viewer_id,conversation_id,message_id) DO UPDATE SET
                 mention=max(mention,excluded.mention), reply=max(reply,excluded.reply)""",
            (
                viewer.user_id,
                conversation,
                item.id,
                item.position,
                int(mention),
                int(reply),
            ),
        )


def group_reply_author(db, local, ref, id):
    if not id:
        return None
    row = db.execute(
        """SELECT author_instance,author_id FROM federation_group_messages WHERE group_id=? AND id=?
           UNION ALL SELECT ?,u.federation_id FROM messages m JOIN users u ON u.account=m.sender
           WHERE m.conversation_id=? AND m.id=?""",
        (ref.group_id, id, local, ref.group_id, id),
    ).fetchone()
    if row:
        return UserRef(instance_id=row[0], user_id=row[1])


def record_home_group_alerts(db, local, body, item):
    reply_to = group_reply_author(db, local, body.group, item.reply_to)
    recipients = {
        target.user_id: target
        for target in body.mentions
        if target.instance_id == local
    }
    if reply_to and reply_to.instance_id == local:
        recipients[reply_to.user_id] = reply_to
    for target in recipients.values():
        if target == item.author:
            continue
        if not db.execute(
            """SELECT 1 FROM chat_group_members m JOIN users u ON u.account=m.account
               WHERE m.conversation_id=? AND m.active=1 AND u.federation_id=?""",
            (body.group.group_id, target.user_id),
        ).fetchone():
            continue
        record(
            db,
            target,
            body.group.group_id,
            item,
            mention=target in body.mentions,
            reply=target == reply_to,
        )


def record_copied_group_alert(db, viewer, ref, item):
    if viewer == item.author:
        return
    reply = False
    if item.reply_to:
        row = db.execute(
            """SELECT json_extract(payload,'$.author') AS author FROM federation_group_cache
               WHERE (viewer_id,group_instance,group_id)=(?,?,?)
               AND json_extract(payload,'$.id')=?""",
            (viewer.user_id, ref.instance_id, ref.group_id, item.reply_to),
        ).fetchone()
        if row and row["author"]:
            reply = UserRef.model_validate_json(row["author"]) == viewer
    record(
        db,
        viewer,
        group_address(viewer.instance_id, ref),
        item,
        mention=viewer in item.mentions,
        reply=reply,
    )


def record_direct_alert(db, viewer, item):
    if item.recipient != viewer or not item.reply_to:
        return
    row = db.execute(
        """SELECT json_extract(payload,'$.sender') AS sender FROM federation_direct_messages
           WHERE session_id=? AND id=? AND confirmed=1""",
        (item.conversation_id, item.reply_to),
    ).fetchone()
    if row and json.loads(row["sender"]) == viewer.model_dump():
        record(db, viewer, "dm:" + item.conversation_id, item, reply=True)


class AppAlerts:
    def __init__(self, directory, messages):
        self.directory = directory
        self.messages = messages
        self.path = directory.path

    def summary(self, account, body):
        viewer = self.directory.viewer(account)
        native = chat_alerts.summary(self.path, account, body)
        with connection(self.path) as db:
            rows = db.execute(
                f"""WITH totals AS (
                    SELECT conversation_id,{chat_alerts.COUNTS},max(position) AS latest
                    FROM chat_app_alerts u WHERE viewer_id=? AND conversation_id>?
                    GROUP BY conversation_id ORDER BY conversation_id LIMIT ?
                )
                SELECT totals.*,u.message_id,u.position,u.mention,u.reply
                FROM totals JOIN chat_app_alerts u ON u.conversation_id=totals.conversation_id
                AND u.position=totals.latest AND u.viewer_id=?
                ORDER BY totals.conversation_id""",
                (
                    viewer.user.user_id,
                    body.after_conversation_id or "",
                    body.limit + 1,
                    viewer.user.user_id,
                ),
            ).fetchall()
        items = {item["conversation_id"]: item for item in native["items"]}
        for row in rows:
            id = row["conversation_id"]
            if id in items:
                original = items[id]
                for name in ("unread_mention_count", "unread_reply_count"):
                    original[name] += row[name]
                if row["position"] > original["latest_alert"]["position"]:
                    original["latest_alert"] = chat_alerts.alert_item(row)
                continue
            if id.startswith("group:"):
                ref = self.directory.resolve_group(viewer, id)
                name = self.directory.group_profile(viewer, ref)["name"]
            else:
                peer = self.messages.direct_peer(viewer, id)
                _, name = self.messages.display_author(viewer, peer)
            items[id] = {
                "conversation_id": id,
                "display_name": name,
                "unread_mention_count": row["unread_mention_count"],
                "unread_reply_count": row["unread_reply_count"],
                "latest_alert": chat_alerts.alert_item(row),
            }
        ids = sorted(items)
        more = native["next_cursor"] is not None or len(ids) > body.limit
        return {
            "items": [items[id] for id in ids[: body.limit]],
            "next_cursor": ids[body.limit - 1] if more else None,
        }

    def _native_address(self, viewer, id):
        if id.startswith("group:"):
            ref = self.directory.resolve_group(viewer, id)
            if ref.instance_id != viewer.user.instance_id:
                return False
        elif id.count(":") == 1:
            self.messages.direct_peer(viewer, id)
            return False
        with connection(self.path) as db:
            authorize(db, viewer.account, id)
        return True

    def details(self, account, body):
        viewer = self.directory.viewer(account)
        id = body.conversation_id
        native = self._native_address(viewer, id)
        legacy = (
            chat_alerts.details(self.path, account, body)
            if native
            else {"items": [], "next_cursor": None}
        )
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT * FROM chat_app_alerts WHERE (viewer_id,conversation_id)=(?,?)
                   AND position<? ORDER BY position DESC LIMIT ?""",
                (
                    viewer.user.user_id,
                    id,
                    body.before_position or 2**63 - 1,
                    body.limit + 1,
                ),
            ).fetchall()
        items = sorted(
            [*legacy["items"], *(chat_alerts.alert_item(row) for row in rows)],
            key=lambda item: item["position"],
            reverse=True,
        )
        more = legacy["next_cursor"] is not None or len(items) > body.limit
        return {
            "items": items[: body.limit],
            "next_cursor": items[body.limit - 1]["position"] if more else None,
        }

    def mark_seen(self, account, body):
        viewer = self.directory.viewer(account)
        id = body.conversation_id
        legacy = (
            chat_alerts.mark_seen(self.path, account, body)
            if self._native_address(viewer, id)
            else {"unread_mention_count": 0, "unread_reply_count": 0}
        )
        markers = ",".join("?" for _ in body.message_ids)
        with connection(self.path, write=True) as db:
            scope = (viewer.user.user_id, id)
            db.execute(
                f"""DELETE FROM chat_app_alerts WHERE (viewer_id,conversation_id)=(?,?)
                    AND message_id IN ({markers})""",
                (*scope, *body.message_ids),
            )
            counts = db.execute(
                f"SELECT {chat_alerts.COUNTS} FROM chat_app_alerts u WHERE (viewer_id,conversation_id)=(?,?)",
                scope,
            ).fetchone()
        return {name: count + counts[name] for name, count in legacy.items()}
