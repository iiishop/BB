"""Business profiles on the management origin, backed by the live BB database."""

from contextlib import contextmanager, nullcontext
from pathlib import Path
from typing import Annotated

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.admin import (
    PREFIX,
    AdminGroup,
    AdminGroupEdit,
    AdminGroupMemberPage,
    AdminGroupPage,
    AdminProfilePageQuery,
    AdminUser,
    AdminUserEdit,
    AdminUserPage,
)
from bb_auth_contract.chat import Account
from bb_auth_contract.conversation import GroupNumber
from bb_auth_contract.deletion import (
    ConfirmAccountDeletion,
    ConfirmGroupDissolution,
    require_confirmation,
)
from fastapi import Query, Request, Response

from . import avatars, chat_media_gc, chat_store, groups
from .account_deletion import delete_account
from .storage import connection

USERS = PREFIX + "/users"
GROUPS = PREFIX + "/groups"

USER_SELECT = """SELECT u.account, u.username, u.registered_at, u.avatar_version,
    (SELECT MAX(m.created_at) FROM messages m
     WHERE m.sender=u.account AND m.sender IS NOT NULL) AS last_spoke_at
    FROM users u"""
GROUP_SELECT = """SELECT g.group_number, g.name, g.status, g.avatar_version,
    c.created_at, u.account AS creator, u.username AS creator_name,
    (SELECT MAX(m.created_at) FROM messages m
     WHERE m.conversation_id=g.conversation_id AND m.sender IS NOT NULL) AS last_spoke_at
    FROM chat_groups g
    JOIN chat_conversations c ON c.id=g.conversation_id
    JOIN users u ON u.account=g.creator"""


def require_row(row, message):
    if row is None:
        raise ContractError(404, "not_found", message)
    return row


def avatar_fields(row, path, identifier):
    return {
        "avatar_url": f"{path}/{identifier}/avatar",
        "avatar_version": row["avatar_version"] or avatars.default_version(identifier),
    }


def user_view(row):
    return {
        **dict(row),
        **avatar_fields(row, USERS, row["account"]),
    }


def group_view(row):
    return {
        "group_number": row["group_number"],
        "name": row["name"],
        "status": row["status"],
        "creator": {"account": row["creator"], "username": row["creator_name"]},
        "created_at": row["created_at"],
        "last_spoke_at": row["last_spoke_at"],
        **avatar_fields(row, GROUPS, row["group_number"]),
    }


def member_view(row):
    return {**dict(row), **avatar_fields(row, USERS, row["account"])}


def page(rows, limit, identifier, view):
    return {
        "items": [view(row) for row in rows[:limit]],
        "next_cursor": rows[limit - 1][identifier] if len(rows) > limit else None,
    }


class AdminProfiles:
    def __init__(self, path: Path, avatar_directory: Path, clock):
        self.path = path
        self.avatar_directory = avatar_directory
        self.group_avatars = avatar_directory / "groups"
        self.clock = clock

    def users(self, query):
        with connection(self.path, existing=True) as db:
            rows = db.execute(
                USER_SELECT
                + " WHERE u.deleted_at IS NULL AND u.account>? ORDER BY u.account LIMIT ?",
                (query.after or "", query.limit + 1),
            ).fetchall()
            return page(rows, query.limit, "account", user_view)

    def groups(self, query):
        with connection(self.path, existing=True) as db:
            rows = db.execute(
                GROUP_SELECT
                + " WHERE g.group_number>? ORDER BY g.group_number LIMIT ?",
                (query.after or "", query.limit + 1),
            ).fetchall()
            return page(rows, query.limit, "group_number", group_view)

    def members(self, group_number, query):
        with connection(self.path, existing=True) as db:
            group = require_row(
                db.execute(
                    "SELECT conversation_id,owner FROM chat_groups WHERE group_number=?",
                    (group_number,),
                ).fetchone(),
                "群不存在",
            )
            rows = db.execute(
                """SELECT u.account,u.username,u.avatar_version,
                   CASE WHEN u.account=? THEN 'owner' ELSE 'member' END AS role
                   FROM chat_group_members m JOIN users u ON u.account=m.account
                   WHERE m.conversation_id=? AND m.active=1 AND m.account>?
                   ORDER BY m.account LIMIT ?""",
                (
                    group["owner"],
                    group["conversation_id"],
                    query.after or "",
                    query.limit + 1,
                ),
            ).fetchall()
            return page(rows, query.limit, "account", member_view)

    def edit_user(self, account, body, png):
        with (
            avatars.avatar_write(self.avatar_directory) as stage,
            connection(self.path, write=True, existing=True) as db,
        ):
            user = require_row(
                db.execute(
                    "SELECT avatar_path FROM users WHERE account=? AND deleted_at IS NULL",
                    (account,),
                ).fetchone(),
                "用户不存在",
            )
            if body.username is not None:
                db.execute(
                    "UPDATE users SET username=? WHERE account=?",
                    (body.username, account),
                )
            if png is not None or body.reset_avatar:
                path, version = stage(user["avatar_path"], png)
                db.execute(
                    "UPDATE users SET avatar_path=?,avatar_version=? WHERE account=?",
                    (path, version, account),
                )
            return user_view(
                db.execute(USER_SELECT + " WHERE u.account=?", (account,)).fetchone()
            )

    def edit_group(self, group_number, body, png):
        with (
            avatars.avatar_write(self.group_avatars) as stage,
            connection(self.path, write=True, existing=True) as db,
        ):
            group = require_row(
                db.execute(
                    "SELECT * FROM chat_groups WHERE group_number=?",
                    (group_number,),
                ).fetchone(),
                "群不存在",
            )
            groups.active(group)
            if body.name is not None:
                groups.update_group_fields(db, group, self.clock, name=body.name)
            if png is not None or body.reset_avatar:
                path, version = stage(group["avatar_path"], png)
                groups.set_avatar(db, group["conversation_id"], path, version)
            return group_view(
                db.execute(
                    GROUP_SELECT + " WHERE g.group_number=?", (group_number,)
                ).fetchone()
            )

    def user_avatar(self, account):
        with connection(self.path, write=True, existing=True) as db:
            row = require_row(
                db.execute(
                    "SELECT avatar_path,avatar_version FROM users WHERE account=? AND deleted_at IS NULL",
                    (account,),
                ).fetchone(),
                "用户不存在",
            )
            return avatars.avatar_bytes(row, self.avatar_directory, account, "thumb")

    def group_avatar(self, group_number):
        with connection(self.path, write=True, existing=True) as db:
            row = require_row(
                db.execute(
                    "SELECT avatar_path,avatar_version FROM chat_groups WHERE group_number=?",
                    (group_number,),
                ).fetchone(),
                "群不存在",
            )
            return avatars.avatar_bytes(row, self.group_avatars, group_number, "thumb")

    def delete_user(self, account):
        delete_account(self.path, self.avatar_directory, account, self.clock)

    def dissolve_group(self, group_number):
        with connection(self.path, write=True, existing=True) as db:
            group = require_row(
                db.execute(
                    "SELECT * FROM chat_groups WHERE group_number=?", (group_number,)
                ).fetchone(),
                "群不存在",
            )
            if groups.dissolve(db, group, "管理员", chat_store.timestamp(self.clock)):
                chat_media_gc.release(db)


def register_profile_routes(app, identity, configured_profiles, *, business_access=None):
    access = business_access or nullcontext

    @contextmanager
    def service():
        if configured_profiles is None:
            raise ContractError(
                503, "profiles_unconfigured", "请为管理入口配置 BB 业务数据库及头像目录"
            )
        with access():
            yield configured_profiles

    pagination = Annotated[AdminProfilePageQuery, Query()]
    errors = {404: {"model": ErrorResponse}}
    image_response = {
        200: {
            "content": {
                mime: {"schema": {"type": "string", "format": "binary"}}
                for mime in ("image/png", "image/jpeg")
            }
        },
        **errors,
    }

    @app.get(USERS, response_model=AdminUserPage)
    def list_users(query: pagination):
        with service() as profiles:
            return profiles.users(query)

    @app.get(GROUPS, response_model=AdminGroupPage)
    def list_groups(query: pagination):
        with service() as profiles:
            return profiles.groups(query)

    @app.get(
        GROUPS + "/{group_number}/members",
        response_model=AdminGroupMemberPage,
        responses=errors,
    )
    def list_members(group_number: GroupNumber, query: pagination):
        with service() as profiles:
            return profiles.members(group_number, query)

    @app.patch(USERS + "/{account}", response_model=AdminUser, responses=errors)
    def edit_user(account: Account, body: AdminUserEdit, request: Request):
        with service() as profiles:
            png = groups.decode_avatar(body.avatar) if body.avatar is not None else None
            with identity.profile_edit(
                request.state.admin_token, request.headers["x-csrf-token"]
            ):
                return profiles.edit_user(account, body, png)

    @app.patch(GROUPS + "/{group_number}", response_model=AdminGroup, responses=errors)
    def edit_group(group_number: GroupNumber, body: AdminGroupEdit, request: Request):
        with service() as profiles:
            png = groups.decode_avatar(body.avatar) if body.avatar is not None else None
            with identity.profile_edit(
                request.state.admin_token, request.headers["x-csrf-token"]
            ):
                return profiles.edit_group(group_number, body, png)

    @app.post(USERS + "/{account}/delete", status_code=204, responses=errors)
    def delete_user(account: Account, body: ConfirmAccountDeletion, request: Request):
        require_confirmation("confirm_account", body.confirm_account, account)
        with (
            service() as profiles,
            identity.profile_edit(
                request.state.admin_token, request.headers["x-csrf-token"]
            ),
        ):
            profiles.delete_user(account)
        return Response(status_code=204)

    @app.post(GROUPS + "/{group_number}/dissolve", status_code=204, responses=errors)
    def dissolve_group(
        group_number: GroupNumber, body: ConfirmGroupDissolution, request: Request
    ):
        require_confirmation(
            "confirm_group_number", body.confirm_group_number, group_number
        )
        with (
            service() as profiles,
            identity.profile_edit(
                request.state.admin_token, request.headers["x-csrf-token"]
            ),
        ):
            profiles.dissolve_group(group_number)
        return Response(status_code=204)

    @app.get(
        USERS + "/{account}/avatar", response_class=Response, responses=image_response
    )
    def user_avatar(account: Account):
        with service() as profiles:
            data, _, mime = profiles.user_avatar(account)
        return Response(data, media_type=mime)

    @app.get(
        GROUPS + "/{group_number}/avatar",
        response_class=Response,
        responses=image_response,
    )
    def group_avatar(group_number: GroupNumber):
        with service() as profiles:
            data, _, mime = profiles.group_avatar(group_number)
        return Response(data, media_type=mime)
