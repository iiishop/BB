"""One business transaction for self-service and administrative deletion."""

from bb_auth_contract import ContractError

from . import avatars, chat_media_gc, chat_store, covers, groups, notices
from .storage import connection


def delete_account(path, avatar_directory, account, clock, *, session_digest=None):
    with (
        avatars.avatar_write(avatar_directory) as stage_avatar,
        connection(path, write=True, existing=True) as db,
    ):
        if (
            session_digest is not None
            and db.execute(
                "SELECT 1 FROM sessions WHERE account=? AND token_hash=?",
                (account, session_digest),
            ).fetchone()
            is None
        ):
            raise ContractError(401, "unauthenticated", "请重新登录")
        user = db.execute(
            "SELECT username,avatar_path,deleted_at FROM users WHERE account=?",
            (account,),
        ).fetchone()
        if user is None:
            raise ContractError(404, "not_found", "用户不存在")
        if user["deleted_at"] is not None:
            return

        now = chat_store.timestamp(clock)
        owned = db.execute(
            """SELECT * FROM chat_groups WHERE owner=? AND status='active'
            ORDER BY group_number""",
            (account,),
        ).fetchall()
        for group in owned:
            heir = groups.successor(db, group)
            if heir is None:
                groups.dissolve(db, group, user["username"], now)
            else:
                groups.transfer_ownership(db, group, heir, now)

        memberships = db.execute(
            """SELECT conversation_id FROM chat_group_members
            WHERE account=? AND active=1""",
            (account,),
        ).fetchall()
        for (conversation_id,) in memberships:
            chat_store.set_group_membership(db, conversation_id, account, False, now)
        notices.invalidate_account_applications(db, account, now)
        db.execute(
            """DELETE FROM messages WHERE conversation_id IN (
                SELECT id FROM chat_conversations WHERE direct_low=? OR direct_high=?
            )""",
            (account, account),
        )
        db.execute(
            "DELETE FROM chat_conversations WHERE direct_low=? OR direct_high=?",
            (account, account),
        )
        db.execute("DELETE FROM sessions WHERE account=?", (account,))
        covers.remove_account_cover(db, account)
        db.execute(
            """UPDATE users SET deleted_at=?,password='$argon2id$deleted',
            signature=NULL,avatar_path=NULL,avatar_version=NULL WHERE account=?""",
            (now, account),
        )
        chat_media_gc.release(db)
        stage_avatar(user["avatar_path"], None)
