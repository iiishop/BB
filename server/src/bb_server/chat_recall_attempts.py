"""Local recall visibility and reconciliation state, keyed by the initiating account."""

from bb_auth_contract import ContractError
from bb_auth_contract.chat import RecallInfo, RecallReceipt

from . import chat_recall, chat_store
from .storage import connection


class SignedRecallDenial(ContractError):
    """An authenticated business response, as opposed to a failed exchange."""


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


def reject(db, row, code, *, restore, now):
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


def _confirmed(db, account, cid, mid):
    return db.execute(
        """SELECT a.recall FROM chat_recall_audit a JOIN chat_recall_events e
           USING(conversation_id,message_id)
           WHERE (e.account,e.conversation_id,e.message_id)=(?,?,?)""",
        (account, cid, mid),
    ).fetchone()


def projected(path, account, cid, mid):
    with connection(path) as db:
        final = _confirmed(db, account, cid, mid)
        if final:
            return RecallInfo.model_validate_json(final["recall"]), {}
        row = get(db, account, cid, mid)
    if row is None:
        return None, {}
    info = RecallInfo.model_validate_json(row["recall"]) if row["hidden"] else None
    if row["error_code"] is None:
        return info, {"recall_state": "pending"}
    return info, {"recall_state": "failed", "recall_error": row["error_code"]}


def hidden(db, account, cid, mid):
    row = get(db, account, cid, mid)
    return bool((row and row["hidden"]) or _confirmed(db, account, cid, mid))
