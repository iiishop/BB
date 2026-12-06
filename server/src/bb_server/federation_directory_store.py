"""Discovery projections and pending group requests owned by the group's database."""

import base64
from uuid import uuid4

from bb_auth_contract.federation_directory import (
    DirectoryChanges,
    FederatedGroupProfile,
    FederatedUserPage,
    GroupAvatar,
    GroupRef,
    GroupRequest,
    RequestPage,
    UserAvatarData,
    UserCard,
    UserCoverData,
    UserProfileData,
    UserRef,
)
from bb_auth_contract.media import THUMB_MAX_BYTES

from . import avatars, chat_store, groups
from .chat import fail
from .covers import read_cover
from .federation_tombstones import require_remote_user
from .storage import connection, get_profile


def user_card(instance_id, row):
    return UserCard(
        user=UserRef(instance_id=instance_id, user_id=row["federation_id"]),
        account=row["account"],
        username=row["username"],
    )


def _group_profile(instance_id, row):
    return FederatedGroupProfile(
        group=GroupRef(instance_id=instance_id, group_id=row["conversation_id"]),
        group_number=row["group_number"],
        name=row["name"],
        description=row["description"],
        avatar_version=row["avatar_version"]
        or avatars.default_version(row["group_number"]),
    )


def group_request(instance_id, row):
    return GroupRequest(
        request_id=row["id"],
        group=GroupRef(instance_id=instance_id, group_id=row["group_id"]),
        user=UserRef(instance_id=row["user_instance"], user_id=row["user_id"]),
        actor=UserRef(instance_id=row["actor_instance"], user_id=row["actor_user_id"]),
        kind=row["kind"],
        created_at=row["created_at"],
        group_name=row["name"],
    )


def record_group_request(db, instance_id, group, user, actor, kind, now):
    require_remote_user(db, user)
    if db.execute(
        """SELECT 1 FROM federation_group_members
           WHERE group_id=? AND user_instance=? AND user_id=? AND active=1""",
        (group["conversation_id"], user.instance_id, user.user_id),
    ).fetchone():
        fail(409, "already_member")
    db.execute(
        """INSERT INTO federation_group_requests
           (id,group_id,user_instance,user_id,actor_instance,actor_user_id,kind,created_at)
           VALUES (?,?,?,?,?,?,?,?)
           ON CONFLICT(group_id,user_instance,user_id,kind) WHERE state='pending' DO NOTHING""",
        (
            uuid4().hex,
            group["conversation_id"],
            user.instance_id,
            user.user_id,
            actor.instance_id,
            actor.user_id,
            kind,
            now,
        ),
    )
    row = db.execute(
        """SELECT * FROM federation_group_requests
           WHERE group_id=? AND user_instance=? AND user_id=? AND kind=? AND state='pending'""",
        (group["conversation_id"], user.instance_id, user.user_id, kind),
    ).fetchone()
    return group_request(instance_id, dict(row) | {"name": group["name"]})


class DirectoryStore:
    def __init__(self, path, group_avatars, clock):
        self.path = path
        self.group_avatars = group_avatars
        self.clock = clock

    @staticmethod
    def _viewer(db, instance_id, account):
        return DirectoryStore.viewer_card(db, instance_id, account).user

    @staticmethod
    def viewer_card(db, instance_id, account):
        row = db.execute(
            "SELECT account,username,federation_id FROM users WHERE account=? AND deleted_at IS NULL",
            (account,),
        ).fetchone()
        if row is None:
            fail(404, "not_found")
        return user_card(instance_id, row)

    def viewer(self, instance_id, account):
        with connection(self.path) as db:
            return self._viewer(db, instance_id, account)

    def users(self, instance_id, body):
        with connection(self.path) as db:
            db.create_function("bb_casefold", 1, str.casefold, deterministic=True)
            rows = db.execute(
                """SELECT account,username,federation_id FROM users
                   WHERE deleted_at IS NULL AND account>? AND (account=? OR instr(bb_casefold(username),?)>0)
                   ORDER BY account LIMIT ?""",
                (
                    body.after_account or "",
                    body.query,
                    body.query.casefold(),
                    body.limit + 1,
                ),
            ).fetchall()
        return FederatedUserPage(
            items=[user_card(instance_id, row) for row in rows[: body.limit]],
            next_after_account=rows[body.limit - 1]["account"]
            if len(rows) > body.limit
            else None,
        )

    def user(self, instance_id, body):
        with connection(self.path) as db:
            row = db.execute(
                "SELECT account,username,federation_id FROM users WHERE federation_id=? AND deleted_at IS NULL",
                (body.user_id,),
            ).fetchone()
        return user_card(instance_id, row) if row else None

    def user_number(self, instance_id, body):
        with connection(self.path) as db:
            row = db.execute(
                """SELECT account,username,federation_id FROM users
                   WHERE account=? AND deleted_at IS NULL""",
                (body.account,),
            ).fetchone()
        return user_card(instance_id, row) if row else None

    def _profile_target(self, instance_id, body):
        with connection(self.path) as db:
            require_remote_user(db, body.viewer)
        card = self.user(instance_id, body.user)
        if card is None:
            fail(404, "not_found")
        return card

    def user_profile(self, instance_id, body):
        card = self._profile_target(instance_id, body)
        row = get_profile(self.path, card.account, identity_id=card.user.user_id)
        if row is None:
            fail(404, "not_found")
        return UserProfileData(
            user=card.user,
            account=row["account"],
            username=row["username"],
            signature=row["signature"],
        )

    def user_cover(self, instance_id, body):
        card = self._profile_target(instance_id, body)
        display = read_cover(self.path, card.account, identity_id=card.user.user_id)
        return UserCoverData(
            user=card.user,
            mime_type=display.mime_type,
            version=display.version,
            is_default=display.is_default,
            data=base64.b64encode(display.data).decode("ascii"),
        )

    def user_avatar(self, instance_id, body):
        card = self._profile_target(instance_id, body)
        data, _, mime = avatars.read_avatar(
            self.path,
            self.group_avatars.parent,
            card.account,
            body.variant,
        )
        return UserAvatarData(
            user=card.user,
            variant=body.variant,
            mime_type=mime,
            data=base64.b64encode(data).decode("ascii"),
        )

    def profile_changes(self, instance_id, body):
        with connection(self.path) as db:
            rows = db.execute(
                "SELECT seq,user_id,kind FROM profile_federation_stream WHERE seq>? ORDER BY seq LIMIT 100",
                (body.after,),
            ).fetchall()
        return DirectoryChanges(
            items=[dict(row) for row in rows],
            scanned_through=rows[-1]["seq"] if rows else body.after,
        )

    def group_number(self, instance_id, body):
        with connection(self.path) as db:
            row = db.execute(
                "SELECT * FROM chat_groups WHERE group_number=? AND status='active'",
                (body.group_number,),
            ).fetchone()
        return _group_profile(instance_id, row) if row else None

    def group_profile(self, instance_id, target):
        with connection(self.path) as db:
            row = db.execute(
                "SELECT * FROM chat_groups WHERE conversation_id=? AND status='active'",
                (target.group.group_id,),
            ).fetchone()
        return _group_profile(instance_id, row) if row else None

    def group_avatar(self, instance_id, target):
        with connection(self.path, write=True) as db:
            row = db.execute(
                "SELECT * FROM chat_groups WHERE conversation_id=? AND status='active'",
                (target.group.group_id,),
            ).fetchone()
            if row is None:
                return None
            data, _, mime = avatars.avatar_bytes(
                row, self.group_avatars, row["group_number"], "thumb"
            )
            if mime != "image/jpeg" or len(data) > THUMB_MAX_BYTES:
                data = avatars.thumbnail(data)
            return GroupAvatar(
                mime_type="image/jpeg",
                base64=base64.b64encode(data).decode("ascii"),
                avatar_version=_group_profile(instance_id, row).avatar_version,
            )

    def find_invitation(self, instance_id, account, body):
        with connection(self.path) as db:
            group = groups.by_id(db, body.group.group_id)
            groups.require_inviter(db, group, account)
            row = db.execute(
                """SELECT * FROM federation_group_requests
                   WHERE group_id=? AND user_instance=? AND user_id=? AND kind='invitation' AND state='pending'""",
                (body.group.group_id, body.user.instance_id, body.user.user_id),
            ).fetchone()
        if row:
            return group_request(instance_id, dict(row) | {"name": group["name"]})
        return None

    def invite(self, instance_id, account, body):
        with connection(self.path, write=True) as db:
            group = groups.by_id(db, body.group.group_id)
            groups.require_inviter(db, group, account)
            actor = self._viewer(db, instance_id, account)
            return record_group_request(
                db,
                instance_id,
                group,
                body.user,
                actor,
                "invitation",
                chat_store.timestamp(self.clock),
            )

    def apply(self, instance_id, body):
        with connection(self.path, write=True) as db:
            group = db.execute(
                "SELECT * FROM chat_groups WHERE conversation_id=? AND status='active'",
                (body.group.group_id,),
            ).fetchone()
            if group is None:
                return None
            return record_group_request(
                db,
                instance_id,
                group,
                body.user,
                body.user,
                "application",
                chat_store.timestamp(self.clock),
            )

    @staticmethod
    def _page(db, instance_id, body, filter_sql, parameters):
        rows = db.execute(
            """SELECT r.*,g.name FROM federation_group_requests r
               JOIN chat_groups g ON g.conversation_id=r.group_id
               WHERE g.status='active' AND r.state='pending' AND r.id<? AND """
            + filter_sql
            + " ORDER BY r.id DESC LIMIT ?",
            (body.before_request_id or "g", *parameters, body.limit + 1),
        ).fetchall()
        return RequestPage(
            items=[group_request(instance_id, row) for row in rows[: body.limit]],
            next_before_request_id=rows[body.limit - 1]["id"]
            if len(rows) > body.limit
            else None,
        )

    def applications(self, instance_id, account, body):
        with connection(self.path) as db:
            return self._page(
                db,
                instance_id,
                body,
                "r.kind='application' AND g.owner=? AND g.federation_owner_instance IS NULL",
                (account,),
            )

    def invitations(self, instance_id, body):
        with connection(self.path) as db:
            return self._page(
                db,
                instance_id,
                body,
                "r.kind='invitation' AND r.user_instance=? AND r.user_id=?",
                (body.user.instance_id, body.user.user_id),
            )
