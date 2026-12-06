"""Append a call's terminal record using the existing conversation sequence."""

from bb_auth_contract.calls import CallRecord
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation_chat import DirectMessage

from . import chat_store
from .call_state import participants
from .chat_app_alerts import record_direct_alert
from .federation_direct_chat import _session, conversation_id

_LABELS = {
    "completed": "语音通话",
    "missed": "未接听",
    "rejected": "已拒绝",
    "cancelled": "已取消",
}


def duration(state):
    if state["connected_at"] is None:
        return None
    return max(0, int(state["ended_at"] - state["connected_at"]))


def text(state):
    label = _LABELS[state["end_reason"]]
    seconds = duration(state)
    if seconds is None:
        return label
    minutes, remainder = divmod(seconds, 60)
    return f"{label} {minutes:02d}:{remainder:02d}"


def _record_missed(db, state, conversation, position):
    # callee_session is set on accept, survives ICE restarts, and is included
    # in terminal replicas. answered is SDP state and can be reset.
    if state["end_reason"] == "missed" and state["callee_session"] is None:
        db.execute(
            "INSERT INTO missed_call_messages VALUES (?,?,?,?)",
            (state["callee_id"], conversation, position, state["id"]),
        )


def missed_calls_by_position(db, viewer, conversation):
    rows = db.execute(
        """SELECT m.position,r.message_id,
           m.position > coalesce(s.seen_through_position, 0) AS unread
           FROM missed_call_messages m JOIN audio_call_records r USING (call_id)
           LEFT JOIN missed_call_seen s USING (viewer_id, conversation_id)
           WHERE m.viewer_id=? AND m.conversation_id=? AND NOT EXISTS (
               SELECT 1 FROM chat_recall_audit a
               WHERE a.conversation_id=m.conversation_id AND a.message_id=r.message_id
           )
           ORDER BY m.position DESC""",
        (viewer.user_id, conversation),
    )
    return {row["position"]: row for row in rows}


def mark_missed_seen(db, viewer, account, conversation, position, clock):
    marker = db.execute(
        """SELECT call_id FROM missed_call_messages
           WHERE viewer_id=? AND conversation_id=? AND position=?""",
        (viewer.user_id, conversation, position),
    ).fetchone()
    if marker is None:
        chat_store.missing()
    changed = db.execute(
        """INSERT INTO missed_call_seen VALUES (?,?,?)
           ON CONFLICT(viewer_id,conversation_id) DO UPDATE
           SET seen_through_position=excluded.seen_through_position
           WHERE excluded.seen_through_position > missed_call_seen.seen_through_position""",
        (viewer.user_id, conversation, position),
    ).rowcount
    if changed:
        # Reuse call replay for the affected account, including its other devices.
        db.execute(
            "INSERT INTO audio_call_events VALUES (?,?,?,?,?)",
            (
                chat_store.next_event_id(db),
                account,
                marker["call_id"],
                "call.changed",
                chat_store.timestamp(clock),
            ),
        )
    return db.execute(
        """SELECT seen_through_position FROM missed_call_seen
           WHERE viewer_id=? AND conversation_id=?""",
        (viewer.user_id, conversation),
    ).fetchone()[0]


def native(db, state, caller_account, callee_account):
    when = chat_store.timestamp(lambda: state["ended_at"])
    chat_store.ensure_direct(db, caller_account, callee_account, when)
    cid = direct_id(caller_account, callee_account)
    message = chat_store.append_entry(
        db,
        cid,
        {
            "kind": "body",
            "content": [{"type": "text", "text": text(state)}],
            "attachment": None,
            "sender_account": caller_account,
            "target_account": callee_account,
        },
        when,
        direct_accounts=(caller_account, callee_account),
    )
    db.execute(
        "INSERT INTO audio_call_records VALUES (?,?)", (message["id"], state["id"])
    )
    _record_missed(db, state, cid, message["position"])


def _participants(db, local, state):
    caller, callee = participants(state)
    home, remote = (caller, callee) if caller.instance_id == local else (callee, caller)
    sid = conversation_id(caller, callee)
    _session(db, home, remote, sid)
    return sid, caller, callee


def authoritative(db, local, state):
    sid, caller, callee = _participants(db, local, state)
    position = db.execute(
        """UPDATE federation_direct_sessions SET last_position=last_position+1
        WHERE id=? RETURNING last_position""",
        (sid,),
    ).fetchone()[0]
    message = DirectMessage(
        id=state["id"],
        conversation_id=sid,
        position=position,
        created_at=chat_store.timestamp(lambda: state["ended_at"]),
        sender=caller,
        recipient=callee,
        text=text(state),
    )
    replicate(db, local, state, message)
    return message.model_dump_json()


def replicate(db, local, state, message):
    sid, caller, callee = _participants(db, local, state)
    if (
        message.id,
        message.conversation_id,
        message.sender,
        message.recipient,
        message.text,
    ) != (state["id"], sid, caller, callee, text(state)):
        chat_store.missing()
    if (
        message.position < 1
        or message.presentation
        or message.reply_to
        or message.recall
    ):
        chat_store.missing()
    added = db.execute(
        """INSERT INTO federation_direct_messages
        (session_id, position, id, author_instance, confirmed, payload)
        VALUES (?,?,?,?,1,?) ON CONFLICT(session_id,position) DO NOTHING""",
        (
            sid,
            message.position,
            message.id,
            caller.instance_id,
            message.model_dump_json(),
        ),
    )
    if added.rowcount and caller.instance_id != local:
        record_direct_alert(db, callee, message)
    stored = db.execute(
        "SELECT id FROM federation_direct_messages WHERE session_id=? AND position=?",
        (sid, message.position),
    ).fetchone()[0]
    if stored != message.id:
        chat_store.missing()
    db.execute(
        "UPDATE federation_direct_sessions SET last_position=max(last_position,?) WHERE id=?",
        (message.position, sid),
    )
    linked = db.execute(
        "INSERT INTO audio_call_records VALUES (?,?) ON CONFLICT(call_id) DO NOTHING",
        (message.id, state["id"]),
    )
    if linked.rowcount and local == callee.instance_id:
        _record_missed(db, state, "dm:" + sid, message.position)


def project(path, items, viewer):
    if not items:
        return items
    ids = [item["id"] for item in items]
    from .storage import connection

    with connection(path) as db:
        rows = db.execute(
            f"""SELECT r.message_id,c.* FROM audio_call_records r JOIN audio_calls c ON c.id=r.call_id
            WHERE r.message_id IN ({",".join("?" for _ in ids)})""",
            ids,
        ).fetchall()
    records = {}
    for state in rows:
        caller, callee = participants(state)
        if viewer not in (caller, callee):
            continue
        records[state["message_id"]] = CallRecord(
            call_id=state["id"],
            caller=caller,
            callee=callee,
            direction="outgoing" if viewer == caller else "incoming",
            reason=state["end_reason"],
            duration_seconds=duration(state),
        ).model_dump()
    return [
        {**item, "kind": "call_record", "call_record": records[item["id"]]}
        if item["id"] in records and item.get("status") != "recalled"
        else item
        for item in items
    ]
