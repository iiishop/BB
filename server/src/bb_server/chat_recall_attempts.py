"""Local recall visibility and reconciliation state, keyed by the initiating account."""

from bb_auth_contract import ContractError
from bb_auth_contract.chat import RecallInfo, RecallReceipt

from . import chat_recall, chat_store
from .storage import connection


class SignedRecallDenial(ContractError):
    """An authenticated business response, as opposed to a failed exchange."""


def pair_generation(store, instance_id):
    try:
        return store.generation(instance_id)
    except ContractError as error:
        if error.body["error"]["code"] != "peer_required":
            raise
        return None


_GROUP_SCOPE = """
    g.group_instance=a.target_instance AND g.group_id=a.target_id
    AND g.active=1 AND g.verified_generation=a.generation AND a.position>g.visible_after
"""


def group_readers(db, cid, mid, generation):
    return db.execute(
        f"""SELECT DISTINCT u.account,u.federation_id FROM chat_recall_attempts a
            JOIN federation_group_cache_grants g ON {_GROUP_SCOPE}
            JOIN users u ON u.federation_id=g.viewer_id AND u.deleted_at IS NULL
            WHERE a.kind='group' AND a.conversation_id=? AND a.message_id=?
            AND a.generation=? AND a.error_code IS NULL""",
        (cid, mid, generation),
    ).fetchall()


def _visible_attempt(db, account, cid, mid, generation):
    own = get(db, account, cid, mid)
    if own is not None or generation is None:
        return own
    return db.execute(
        f"""SELECT a.* FROM chat_recall_attempts a
            JOIN federation_group_cache_grants g ON {_GROUP_SCOPE}
            JOIN users u ON u.federation_id=g.viewer_id AND u.deleted_at IS NULL
            WHERE a.kind='group' AND a.conversation_id=? AND a.message_id=?
            AND a.generation=? AND a.error_code IS NULL AND u.account=?
            ORDER BY a.account LIMIT 1""",
        (cid, mid, generation, account),
    ).fetchone()


def get(db, account, conversation_id, message_id):
    return db.execute(
        """SELECT * FROM chat_recall_attempts
           WHERE (account,conversation_id,message_id)=(?,?,?)""",
        (account, conversation_id, message_id),
    ).fetchone()


def finish(db, account, conversation_id, message_id):
    db.execute(
        """DELETE FROM chat_recall_attempts
           WHERE (account,conversation_id,message_id)=(?,?,?)""",
        (account, conversation_id, message_id),
    )


def _event(db, account, cid, mid, now, error=None):
    db.execute(
        "INSERT INTO chat_recall_attempt_events VALUES (?,?,?,?,?,?)",
        (
            chat_store.next_event_id(db),
            account,
            cid,
            mid,
            chat_recall.timestamp(now),
            error,
        ),
    )


def enqueue(db, actor, cid, item, kind, target, generation, revision, now):
    prior = get(db, actor.account, cid, item.id)
    if prior and (prior["error_code"] is None or prior["hidden"]):
        if prior["error_code"] is not None:
            chat_recall.fail(409, prior["error_code"])
        return pending_receipt(prior)
    info = chat_recall.recall_info(actor, now)
    db.execute(
        """INSERT INTO chat_recall_attempts
           (account,conversation_id,message_id,position,kind,target_instance,target_id,
            generation,membership_revision,recall,retry_at)
           VALUES (?,?,?,?,?,?,?,?,?,?,?)
           ON CONFLICT(account,conversation_id,message_id) DO UPDATE SET
               generation=excluded.generation,membership_revision=excluded.membership_revision,
               recall=excluded.recall,retry_at=excluded.retry_at,error_code=NULL,hidden=1""",
        (
            actor.account,
            cid,
            item.id,
            item.position,
            kind,
            target.instance_id,
            target.group_id if kind == "group" else target.user_id,
            generation,
            revision,
            info.model_dump_json(),
            now,
        ),
    )
    _event(db, actor.account, cid, item.id, now)
    if kind == "group":
        for reader in group_readers(db, cid, item.id, generation):
            if reader["account"] != actor.account:
                _event(db, reader["account"], cid, item.id, now)
    return RecallReceipt(message_id=item.id, recall=info, pending=True)


def pending_receipt(row):
    return RecallReceipt(
        message_id=row["message_id"],
        recall=RecallInfo.model_validate_json(row["recall"]),
        pending=True,
    )


def claim(db, now):
    return db.execute(
        """UPDATE chat_recall_attempts SET retry_at=? WHERE rowid=(
               SELECT rowid FROM chat_recall_attempts WHERE error_code IS NULL AND retry_at<=?
               ORDER BY retry_at,rowid LIMIT 1) RETURNING *""",
        (now + 5, now),
    ).fetchone()


def due(db, now):
    return (
        db.execute(
            "SELECT 1 FROM chat_recall_attempts WHERE error_code IS NULL AND retry_at<=? LIMIT 1",
            (now,),
        ).fetchone()
        is not None
    )


def reject(db, row, code, *, restore, now, generation=None):
    readers = (
        group_readers(db, row["conversation_id"], row["message_id"], generation)
        if row["kind"] == "group" and generation == row["generation"]
        else ()
    )

    if db.execute(
        """UPDATE chat_recall_attempts SET error_code=?,hidden=?
           WHERE (account,conversation_id,message_id)=(?,?,?) AND error_code IS NULL
           AND retry_at=?""",
        (
            code,
            int(not restore),
            row["account"],
            row["conversation_id"],
            row["message_id"],
            row["retry_at"],
        ),
    ).rowcount:
        _event(db, row["account"], row["conversation_id"], row["message_id"], now, code)
        for reader in readers:
            if reader["account"] != row["account"]:
                _event(
                    db,
                    reader["account"],
                    row["conversation_id"],
                    row["message_id"],
                    now,
                    code,
                )


def _confirmed(db, account, cid, mid):
    return db.execute(
        """SELECT a.recall FROM chat_recall_audit a JOIN chat_recall_events e
           USING(conversation_id,message_id)
           WHERE (e.account,e.conversation_id,e.message_id)=(?,?,?)""",
        (account, cid, mid),
    ).fetchone()


def projected(path, account, cid, mid, generation=None):
    with connection(path) as db:
        return projected_in_snapshot(db, account, cid, mid, generation)


def projected_in_snapshot(db, account, cid, mid, generation=None):
    final = _confirmed(db, account, cid, mid)
    if final:
        return RecallInfo.model_validate_json(final["recall"]), {}
    row = _visible_attempt(db, account, cid, mid, generation)
    if row is None:
        return None, {}
    info = RecallInfo.model_validate_json(row["recall"]) if row["hidden"] else None
    if row["error_code"] is None:
        return info, {"recall_state": "pending"}
    return info, {"recall_state": "failed", "recall_error": row["error_code"]}


def hidden(db, account, cid, mid, generation=None):
    row = _visible_attempt(db, account, cid, mid, generation)
    return bool((row and row["hidden"]) or _confirmed(db, account, cid, mid))
