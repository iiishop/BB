"""Shared participant and state projections for private voice calls."""

from hashlib import sha256

from bb_auth_contract import ContractError
from bb_auth_contract.calls import CallStatus
from bb_auth_contract.federation_directory import UserRef

from .chat_app_ids import user_id


def fail(status, code):
    raise ContractError(status, code, code)


def session_id(token_digest):
    return sha256(("bb-audio-v1:" + token_digest).encode("ascii")).hexdigest()


def participants(row):
    return tuple(
        UserRef(instance_id=row[side + "_instance"], user_id=row[side + "_id"])
        for side in ("caller", "callee")
    )


def role(state, actor):
    caller, callee = participants(state)
    if actor == caller:
        return "caller"
    if actor == callee:
        return "callee"
    fail(404, "call_not_found")


def expires(state):
    return min(
        state["caller_deadline"], state["callee_deadline"] or state["caller_deadline"]
    )


def status(row, actor, session, origin_for):
    side = role(row, actor)
    caller, callee = participants(row)
    peer = callee if side == "caller" else caller
    return CallStatus(
        call_id=row["id"],
        caller=caller,
        callee=callee,
        peer_user_id=user_id(peer),
        peer_origin=origin_for(peer.instance_id),
        state=row["state"],
        state_version=row["version"],
        ice_generation=row["ice_generation"],
        expires_at=expires(row),
        selected=row[side + "_session"] == session,
        accepted_here=side == "callee" and row["callee_session"] == session,
        connected_at=row["connected_at"],
        ended_at=row["ended_at"],
        end_reason=row["end_reason"],
    )


def account(db, user_id):
    row = db.execute(
        "SELECT account FROM users WHERE federation_id=? AND deleted_at IS NULL",
        (user_id,),
    ).fetchone()
    return row[0] if row else None


def online(db, state, ref, side, now):
    rows = db.execute(
        """SELECT s.token_hash FROM sessions s JOIN users u ON u.account=s.account
        WHERE u.federation_id=? AND u.deleted_at IS NULL AND s.last_seen_at>?""",
        (ref.user_id, now - 90),
    ).fetchall()
    selected = state[side + "_session"]
    return (
        bool(rows)
        if selected is None
        else any(session_id(row[0]) == selected for row in rows)
    )
