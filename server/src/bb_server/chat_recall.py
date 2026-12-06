"""Recall receipts, redacted chat projections, and durable invalidations."""

import json
from datetime import UTC, datetime

from bb_auth_contract import ContractError
from bb_auth_contract.chat import RecallInfo, RecallReceipt

from . import chat_store
from .chat_app_ids import user_id

RECALLED = "消息已撤回"
RECALLED_QUOTE = "引用消息已撤回"


def fail(status, code):
    raise ContractError(status, code, code)


def timestamp(seconds):
    return (
        datetime.fromtimestamp(seconds, UTC)
        .isoformat(timespec="microseconds")
        .replace("+00:00", "Z")
    )


def recall_info(actor, now):
    return RecallInfo(
        recalled_by=user_id(actor.user),
        recalled_by_name=actor.username,
        recalled_at=timestamp(now),
    )


def authorize_recall(viewer, sender, created_at, now, *, can_moderate=False):
    if can_moderate:
        return
    if viewer != sender:
        fail(403, "forbidden")
    if now - datetime.fromisoformat(created_at).timestamp() > 120:
        fail(409, "recall_window_elapsed")


def receipt(row, actor, now):
    info = RecallInfo.model_validate_json(row["recall"])
    if info.recalled_by != user_id(actor):
        fail(409, "message_already_recalled")
    deadline = row["reedit_until"]
    return RecallReceipt(
        message_id=row["message_id"],
        recall=info,
        reedit_until=deadline
        if deadline is not None and timestamp(now) < deadline
        else None,
    )


def audited(db, conversation_id, message_id):
    return db.execute(
        "SELECT * FROM chat_recall_audit WHERE conversation_id=? AND message_id=?",
        (conversation_id, message_id),
    ).fetchone()


def audit(db, conversation_id, item, info, *, original=None, reedit_until=None):
    db.execute(
        """INSERT INTO chat_recall_audit(conversation_id,message_id,position,recall,original_payload,reedit_until)
           VALUES (?,?,?,?,?,?)
           ON CONFLICT(conversation_id,message_id) DO UPDATE SET
             original_payload=coalesce(chat_recall_audit.original_payload,excluded.original_payload),
             reedit_until=coalesce(chat_recall_audit.reedit_until,excluded.reedit_until)""",
        (
            conversation_id,
            item["id"],
            item["position"],
            info.model_dump_json(),
            original,
            reedit_until,
        ),
    )


def record_event(db, account, conversation_id, message_id, info):
    if db.execute(
        """SELECT 1 FROM chat_recall_events WHERE account=? AND conversation_id=? AND message_id=?""",
        (account, conversation_id, message_id),
    ).fetchone():
        return
    event_id = chat_store.next_event_id(db)
    db.execute(
        "INSERT INTO chat_recall_events VALUES (?,?,?,?,?)",
        (event_id, account, conversation_id, message_id, info.recalled_at),
    )


def group_events(db, conversation_id, item, info, *, native=False):
    for row in db.execute(
        """SELECT account FROM chat_group_members
           WHERE conversation_id=? AND active=1 AND (? OR history_through<?)""",
        (conversation_id, native, item["position"]),
    ):
        record_event(db, row["account"], conversation_id, item["id"], info)


def media_ids(item):
    ids = [p["media_id"] for p in item.get("content") or () if p["type"] == "image"]
    attachment = item.get("attachment")
    if attachment:
        ids.append(attachment["media_id"])
    return ids


def retire_media(db, ids):
    """Unlink unused media transactionally; the existing GC removes the bytes."""
    removed = db.execute(
        """WITH RECURSIVE candidates(id) AS (
             SELECT value FROM json_each(?)
             UNION SELECT m.cover_id FROM media m JOIN candidates c ON c.id=m.id
             WHERE m.cover_id IS NOT NULL
           ), kept(id) AS (
             SELECT c.id FROM candidates c WHERE
                 EXISTS(SELECT 1 FROM chat_message_media r WHERE r.media_id=c.id)
                 OR EXISTS(SELECT 1 FROM chat_announcement_media r WHERE r.media_id=c.id AND r.peer_bytes IS NULL)
                 OR EXISTS(SELECT 1 FROM media m WHERE m.cover_id=c.id
                           AND m.id NOT IN (SELECT id FROM candidates))
                 OR EXISTS(
                   SELECT 1 FROM media m JOIN chat_conversations d
                       ON d.kind='direct' AND (m.owner,m.peer) IN
                            ((d.direct_low,d.direct_high),(d.direct_high,d.direct_low))
                     JOIN messages x ON x.conversation_id=d.id
                     WHERE m.id=c.id AND (
                         json_extract(CASE WHEN json_valid(x.payload) THEN x.payload END,'$.attachment.media_id')=m.id
                         OR EXISTS(SELECT 1 FROM json_each(CASE WHEN json_valid(x.payload)
                                   THEN x.payload END,'$.content') j WHERE json_extract(j.value,'$.media_id')=m.id)
                     )
                 )
             UNION SELECT m.cover_id FROM media m JOIN kept k ON k.id=m.id
                   WHERE m.cover_id IS NOT NULL
           ) DELETE FROM media WHERE id IN (SELECT id FROM candidates)
                   AND id NOT IN (SELECT id FROM kept) RETURNING id""",
        (json.dumps(ids),),
    ).fetchall()
    db.executemany("INSERT OR IGNORE INTO chat_media_gc(media_id) VALUES (?)", removed)


def native_tombstone(item, info):
    keep = {
        "id",
        "position",
        "created_at",
        "kind",
        "conversation",
        "sender_account",
        "sender_username",
        "target_account",
    }
    return {
        **{key: value for key, value in item.items() if key in keep},
        "status": "recalled",
        "recall": info.model_dump(),
        "content": None,
        "attachment": None,
    }


def recall_native(db, conversation_id, row, actor, now, *, sender, can_moderate):
    if actor.user != sender and not can_moderate:
        fail(403, "forbidden")
    if prior := audited(db, conversation_id, row["id"]):
        return receipt(prior, actor.user, now)
    item = json.loads(row["payload"])
    if item["kind"] == "system":
        fail(403, "forbidden")
    authorize_recall(
        actor.user, sender, row["created_at"], now, can_moderate=can_moderate
    )
    info = recall_info(actor, now)
    pure_text = item["kind"] == "body" and all(
        part["type"] == "text" for part in item["content"]
    )
    deadline = timestamp(now + 60) if pure_text and actor.user == sender else None
    audit(
        db, conversation_id, item, info, original=row["payload"], reedit_until=deadline
    )
    db.execute(
        "UPDATE messages SET payload=? WHERE id=?",
        (json.dumps(native_tombstone(item, info), ensure_ascii=False), item["id"]),
    )
    db.execute(
        """UPDATE messages SET payload=json_set(payload,
             '$.reply_to.preview', ?, '$.reply_to.recalled', json('true'))
           WHERE conversation_id=? AND json_valid(payload)
              AND json_extract(payload,'$.reply_to.message_id')=?""",
        (RECALLED_QUOTE, conversation_id, item["id"]),
    )
    db.execute("DELETE FROM chat_message_media WHERE message_id=?", (item["id"],))
    db.execute(
        "DELETE FROM chat_unread_alerts WHERE conversation_id=? AND position=?",
        (conversation_id, item["position"]),
    )
    ids = media_ids(item)
    if ids:
        retire_media(db, ids)
    if conversation_id.startswith("group:"):
        group_events(db, conversation_id, item, info, native=True)
    else:
        for account in (item["sender_account"], item["target_account"]):
            record_event(db, account, conversation_id, item["id"], info)
    return RecallReceipt(message_id=item["id"], recall=info, reedit_until=deadline)


def local_direct(db, actor, conversation_id, message_id, clock):
    from bb_auth_contract.federation_directory import UserRef

    chat_store.direct_peer(db, actor.account, conversation_id)
    row = db.execute(
        """SELECT m.*,u.federation_id FROM messages m JOIN users u ON u.account=m.sender
           WHERE m.id=? AND m.conversation_id=?""",
        (message_id, conversation_id),
    ).fetchone()
    if row is None:
        chat_store.missing()
    sender = UserRef(instance_id=actor.user.instance_id, user_id=row["federation_id"])
    return recall_native(
        db, conversation_id, row, actor, clock(), sender=sender, can_moderate=False
    )
