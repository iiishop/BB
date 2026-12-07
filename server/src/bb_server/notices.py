"""General BB notice persistence. Space uses its existing independent store."""

import uuid

from bb_auth_contract import ContractError

from .chat_store import missing
from .os_notification_events import publish

INVITATION = "group_invitation"
APPLICATION = "group_application"
ACTIONS = {
    INVITATION: {"accept": "接受", "reject": "拒绝"},
    APPLICATION: {"approve": "同意", "reject": "拒绝"},
}


def insert(
    db,
    recipient,
    kind,
    title,
    text,
    now,
    *,
    link=None,
    request_id=None,
    initiator=None,
    enrollment_request_id=None,
    enrollment_target=None,
    enrollment_decision=None,
    publish_legacy=True,
):
    notice_id = uuid.uuid4().hex
    link_type, link_id = link or (None, None)
    if kind == APPLICATION and enrollment_request_id is None:
        enrollment_request_id = request_id
    db.execute(
        """INSERT INTO bb_notices
        (id,recipient,kind,title,text,created_at,link_type,link_id,request_id,initiator,state,
         enrollment_request_id,enrollment_target,enrollment_decision)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
        (
            notice_id,
            recipient,
            kind,
            title,
            text,
            now,
            link_type,
            link_id,
            request_id,
            initiator,
            "pending" if kind in ACTIONS else "informational",
            enrollment_request_id,
            enrollment_target,
            enrollment_decision,
        ),
    )
    if publish_legacy:
        db.execute(
            "INSERT INTO events(account,occurred_at,notification_id) VALUES (?,?,?)",
            (recipient, now, notice_id),
        )
    if enrollment_target and (
        kind == APPLICATION and enrollment_request_id or enrollment_decision
    ):
        publish(db, recipient, "enrollment", notice_id, "show", now)
    return notice_id


def get(db, recipient, notice_id):
    row = db.execute(
        "SELECT * FROM bb_notices WHERE recipient=? AND id=?", (recipient, notice_id)
    ).fetchone()
    if row is None:
        missing()
    return row


def view(row):
    actions = (
        [
            {"id": action_id, "label": label, "available": True}
            for action_id, label in ACTIONS.get(row["kind"], {}).items()
        ]
        if row["state"] == "pending"
        else []
    )
    text = row["text"]
    if row["state"] == "processed":
        outcome = ACTIONS[row["kind"]][row["chosen_action"]]
        text += f"\n处理结果：已{outcome}"
    return {
        "id": row["id"],
        "type": row["kind"],
        "title": row["title"],
        "text": text,
        "created_at": row["created_at"],
        "read": bool(row["is_read"]),
        "state": row["state"],
        "actions": actions,
        "link": {"type": row["link_type"], "id": row["link_id"]}
        if row["link_type"] is not None
        else None,
    }


def page(db, recipient, body):
    before = get(db, recipient, body.cursor)["sequence"] if body.cursor else None
    bounds = " AND sequence<?" if before is not None else ""
    pending = " AND state='pending'" if body.filter == "pending" else ""
    params = (
        (recipient, before, body.limit + 1) if bounds else (recipient, body.limit + 1)
    )
    rows = db.execute(
        "SELECT * FROM bb_notices WHERE recipient=?"
        + bounds
        + pending
        + " ORDER BY sequence DESC LIMIT ?",
        params,
    ).fetchall()
    items = [view(row) for row in rows[: body.limit]]
    return {
        "items": items,
        "next_cursor": items[-1]["id"] if len(rows) > body.limit else None,
        "unread_count": db.execute(
            "SELECT count(*) FROM bb_notices WHERE recipient=? AND is_read=0",
            (recipient,),
        ).fetchone()[0],
        "pending_count": db.execute(
            "SELECT count(*) FROM bb_notices WHERE recipient=? AND state='pending'",
            (recipient,),
        ).fetchone()[0],
    }


def mark_read(db, recipient, notice_id, now):
    changed = db.execute(
        "UPDATE bb_notices SET is_read=1 WHERE id=? AND recipient=? AND is_read=0",
        (notice_id, recipient),
    ).rowcount
    row = get(db, recipient, notice_id)
    if changed and row["enrollment_request_id"]:
        publish(db, recipient, "enrollment", notice_id, "cancel", now)
    return view(row)


def publish_changes(db, rows, now):
    db.executemany(
        """INSERT INTO events(account,occurred_at,notification_id,notification_changed)
        VALUES (?,?,?,1)""",
        ((row["recipient"], now, row["id"]) for row in rows),
    )

    for row in rows:
        _cancel_enrollment(db, row, now)


def _cancel_enrollment(db, row, now):
    if db.execute(
        "SELECT enrollment_request_id FROM bb_notices WHERE id=?",
        (row["id"],),
    ).fetchone()[0]:
        publish(db, row["recipient"], "enrollment", row["id"], "cancel", now)


def process(db, row, action_id, now):
    db.execute(
        "UPDATE bb_notices SET state='processed',chosen_action=? WHERE id=?",
        (action_id, row["id"]),
    )
    publish_changes(db, (row,), now)


def invalidate_for_request(db, request_id, now):
    rows = db.execute(
        """UPDATE bb_notices SET state='invalidated'
        WHERE request_id=? AND state='pending' RETURNING recipient,id""",
        (request_id,),
    ).fetchall()
    publish_changes(db, rows, now)


def invalidate_for_group(db, conversation_id, now):
    rows = db.execute(
        """UPDATE bb_notices SET state='invalidated' WHERE state='pending'
        AND request_id IN (SELECT id FROM chat_group_join_requests
            WHERE conversation_id=? AND state='pending') RETURNING recipient,id""",
        (conversation_id,),
    ).fetchall()
    publish_changes(db, rows, now)


def forward_group_applications(db, group, new_owner, now):
    rows = db.execute(
        """UPDATE bb_notices
        SET state='invalidated'
        WHERE recipient=? AND kind=? AND state='pending'
        AND request_id IN (SELECT id FROM chat_group_join_requests
            WHERE conversation_id=? AND state='pending')
        RETURNING *""",
        (group["owner"], APPLICATION, group["conversation_id"]),
    ).fetchall()
    publish_changes(db, rows, now)
    for row in rows:
        db.execute("UPDATE bb_notices SET request_id=NULL WHERE id=?", (row["id"],))
        if new_owner is None:
            continue
        insert(
            db,
            new_owner,
            APPLICATION,
            row["title"],
            row["text"],
            now,
            link=(row["link_type"], row["link_id"]),
            request_id=row["request_id"],
            enrollment_target=row["enrollment_target"],
            initiator=row["initiator"],
        )


def invalidate_account_applications(db, account, now):
    rows = db.execute(
        """UPDATE chat_group_join_requests SET state='invalidated'
        WHERE account=? AND state='pending' RETURNING id""",
        (account,),
    ).fetchall()
    for row in rows:
        invalidate_for_request(db, row["id"], now)


def check_action(row, action_id):
    if row["state"] == "processed" and row["chosen_action"] == action_id:
        return False
    if row["state"] != "pending" or action_id not in ACTIONS.get(row["kind"], {}):
        raise ContractError(409, "action_unavailable", "action_unavailable")
    return True
