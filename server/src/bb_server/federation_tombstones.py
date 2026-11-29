"""Durable origin events and local write fences, in the business database."""

from bb_auth_contract import ContractError
from bb_auth_contract.federation_lifecycle import (
    AccountDeleted,
    GroupDissolved,
    GroupOwnerTransferred,
)

from .chat_store import missing


def append(db, recipient, event):
    db.execute(
        "INSERT INTO federation_lifecycle_events(recipient_instance,payload) VALUES (?,?)",
        (recipient, event.model_dump_json()),
    )


def require_local_user(db, user_id):
    if not db.execute(
        "SELECT 1 FROM users WHERE federation_id=? AND deleted_at IS NULL", (user_id,)
    ).fetchone():
        missing()


def require_remote_user(db, user):
    if db.execute(
        "SELECT 1 FROM federation_retired_users WHERE instance_id=? AND user_id=?",
        (user.instance_id, user.user_id),
    ).fetchone():
        raise ContractError(404, "federation_peer_deleted", "对方账号已注销")


def require_remote_group(db, group):
    if db.execute(
        "SELECT 1 FROM federation_dissolved_groups WHERE instance_id=? AND group_id=?",
        (group.instance_id, group.group_id),
    ).fetchone():
        missing()


def account_deleted(db, user_id):
    append(db, "", AccountDeleted(user_id=user_id))
    db.execute(
        "DELETE FROM federation_direct_sessions WHERE local_user_id=?", (user_id,)
    )
    db.execute(
        "DELETE FROM federation_group_cache_grants WHERE viewer_id=?", (user_id,)
    )
    db.execute("DELETE FROM federation_outbox WHERE viewer_id=?", (user_id,))
    db.execute("DELETE FROM chat_app_alerts WHERE viewer_id=?", (user_id,))
    db.execute("DELETE FROM chat_app_group_pending WHERE viewer_id=?", (user_id,))
    db.execute("DELETE FROM chat_app_uploads WHERE viewer_id=?", (user_id,))
    db.execute("DELETE FROM chat_app_dm_uploads WHERE viewer_id=?", (user_id,))


def group_dissolved(db, group):
    group_id = group["conversation_id"]
    recipients = db.execute(
        """SELECT user_instance,CASE WHEN active=1 THEN user_id END FROM federation_group_members WHERE group_id=?
           UNION SELECT user_instance,NULL FROM federation_group_requests
                 WHERE group_id=? AND user_instance NOT IN (
                   SELECT user_instance FROM federation_group_members WHERE group_id=?
                 )""",
        (group_id, group_id, group_id),
    )
    for instance, viewer in recipients:
        append(
            db,
            instance,
            GroupDissolved(
                group_id=group_id,
                group_name=group["name"] if viewer else None,
                viewer_id=viewer,
            ),
        )
    db.execute("DELETE FROM federation_group_messages WHERE group_id=?", (group_id,))
    db.execute("DELETE FROM chat_app_peer_uploads WHERE group_id=?", (group_id,))
    db.execute(
        """UPDATE federation_group_members SET active=0,revision=revision+1
           WHERE group_id=? AND active=1""",
        (group_id,),
    )
    db.execute(
        """UPDATE federation_group_requests SET state='superseded'
           WHERE group_id=? AND state='pending'""",
        (group_id,),
    )
    db.execute(
        """DELETE FROM federation_outbox
           WHERE kind='group' AND generation='local' AND target_id=?""",
        (group_id,),
    )


def group_transferred(db, group, successor):
    for instance, viewer in db.execute(
        """SELECT user_instance,user_id FROM federation_group_members
           WHERE group_id=? AND active=1""",
        (group["conversation_id"],),
    ):
        append(
            db,
            instance,
            GroupOwnerTransferred(
                group_id=group["conversation_id"],
                group_name=group["name"],
                group_number=group["group_number"],
                viewer_id=viewer,
                successor_account=successor["account"],
                successor_name=successor["username"],
            ),
        )
