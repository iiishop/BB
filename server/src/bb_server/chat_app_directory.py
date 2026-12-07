"""User and group address projection over the local and authenticated directories."""

import re
from contextlib import nullcontext
from dataclasses import dataclass

from bb_auth_contract import ContractError
from bb_auth_contract.chat_app import SendUnavailable
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation_chat import GroupMemberQuery
from bb_auth_contract.federation_directory import (
    FederatedGroupInvite,
    FederatedGroupProfile,
    FederatedGroupTarget,
    GroupLookup,
    GroupRef,
    UserCard,
    UserPageQuery,
    UserRef,
)
from bb_auth_contract.group import GroupInvite, GroupRemove
from bb_auth_contract.profile import PRESENCE_WINDOW_SECONDS

from . import avatars, call_state, chat_queries, chat_store, groups
from .chat import fail
from .chat_app_ids import group_address, user_id
from .chat_app_numbers import resolve
from .federation_direct_chat import conversation_id
from .federation_tombstones import require_remote_user
from .storage import connection

AVAILABLE = {"can_send": True, "reason": None, "message": None}
DISABLED = {
    "unpaired": "当前连接已解除，暂时无法发送消息。",
    "not_member": "你已不在此群，无法发送消息。",
    "dissolved": "此群已解散，无法发送消息。",
}


def disabled(reason):
    return {"can_send": False, "reason": reason, "message": DISABLED[reason]}


class SendDenied(ContractError):
    def __init__(self, capability):
        super().__init__(409, "send_unavailable", capability["message"])
        self.body = SendUnavailable(
            error=self.body["error"], send_capability=capability
        ).model_dump()


def direct_address(viewer, peer):
    if viewer.user == peer.user:
        return None
    key = (
        direct_id(viewer.account, peer.account)
        if viewer.user.instance_id == peer.user.instance_id
        else "dm:" + conversation_id(viewer.user, peer.user)
    )
    return {"type": "direct", "id": key}


@dataclass(frozen=True)
class GroupAccess:
    target: GroupRef
    grant: object | None
    state: str

    @property
    def capability(self):
        if self.state in ("available", "offline", "checking"):
            return AVAILABLE
        return disabled(self.state)

    def require_send(self):
        capability = self.capability
        if not capability["can_send"]:
            raise SendDenied(capability)
        if self.state == "checking":
            retry_send()


def retry_send():
    raise ContractError(503, "upstream_unavailable", "服务暂不可用，请稍后重试")


class AppDirectory:
    def __init__(self, chat, recovery, native):
        self.chat = chat
        self.recovery = recovery
        self.native = native
        self.remote = chat.directory
        self.path = self.remote.federation.database
        self.clock = self.remote.federation.clock

    def viewer(self, account):
        return self.chat._viewer(self.chat._local(), account)

    def resolve_number(self, account, query):
        return resolve(self, account, query, direct_address)

    def resolve_ref(self, account, query):
        viewer = self.viewer(account)
        local = viewer.user.instance_id
        ref = query.target_ref
        if isinstance(ref, UserRef):
            if ref.instance_id == local:
                card = self.remote.data.user(local, ref)
                if card is None:
                    fail(404, "not_found")
            else:
                with connection(self.path) as db:
                    require_remote_user(db, ref)
                card = self.remote.lookup_user(self.chat._peer(ref.instance_id), ref)
            conversation = direct_address(viewer, card)
            if conversation is None:
                fail(422, "validation_error")
            self.remember_people([card])
            return {"conversation": conversation, "user_id": user_id(ref)}
        profile = self.remote.profile(account, FederatedGroupTarget(group=ref))
        return {
            "conversation": chat_store.group_ref(
                self.remember_group(local, ref, profile)
            ),
            "user_id": None,
        }

    def remember_people(self, cards):
        values = [
            (
                user_id(card.user),
                card.user.instance_id,
                card.user.user_id,
                card.account,
                card.username,
            )
            for card in cards
        ]
        if values:
            with connection(self.path, write=True) as db:
                db.executemany(
                    """INSERT INTO chat_app_people VALUES (?,?,?,?,?)
                       ON CONFLICT(id) DO UPDATE SET account=excluded.account,
                         username=excluded.username
                       WHERE account!=excluded.account OR username!=excluded.username""",
                    values,
                )

    def stored_user(self, id):
        with connection(self.path) as db:
            row = db.execute(
                "SELECT * FROM chat_app_people WHERE id=?", (id,)
            ).fetchone()
        if row:
            return UserCard(
                user=UserRef(instance_id=row["instance_id"], user_id=row["user_id"]),
                account=row["account"],
                username=row["username"],
            )

    def call_peer(
        self,
        viewer,
        *,
        app_id=None,
        pair_id=None,
        connection_db=None,
        generation_for=None,
    ):
        actor = viewer.user
        generation_for = generation_for or self.recovery._generation
        with (
            connection(self.path)
            if connection_db is None
            else nullcontext(connection_db)
        ) as db:
            sql = """SELECT caller_instance, caller_id, callee_instance, callee_id, pair_generation
                     FROM audio_calls
                     WHERE ((caller_instance=? AND caller_id=?) OR
                            (callee_instance=? AND callee_id=?))"""
            args = (actor.instance_id, actor.user_id) * 2
            if pair_id is not None:
                sql += " AND pair_id=? AND pair_generation IS NOT NULL"
                args += (pair_id,)
            for row in db.execute(sql, args):
                caller, callee = call_state.participants(row)
                peer = callee if actor == caller else caller
                if app_id is not None and user_id(peer) != app_id:
                    continue
                if peer.instance_id == actor.instance_id:
                    if call_state.account(db, peer.user_id) is not None:
                        return peer
                elif (
                    row["pair_generation"]
                    and generation_for(peer.instance_id) == row["pair_generation"]
                ):
                    require_remote_user(db, peer)
                    return peer
        return None

    def selected_user(self, viewer, id):
        card = self.stored_user(id)
        if card is None:
            peer = self.call_peer(viewer, app_id=id)
            card = self.user_card(viewer.user.instance_id, peer)
            if card is None:
                fail(404, "not_found")
        if card.user.instance_id == viewer.user.instance_id:
            # Resolve the immutable user ID again before an account-based native write.
            card = self.remote.data.user(viewer.user.instance_id, card.user)
            if card is None:
                fail(404, "not_found")
        else:
            with connection(self.path) as db:
                require_remote_user(db, card.user)
        return card

    def user_card(self, local, ref, *, resolve=True):
        if ref is None:
            return None
        if ref.instance_id == local:
            return self.remote.data.user(local, ref)
        cached = self.stored_user(user_id(ref))
        if cached or not resolve:
            return cached
        try:
            card = self.remote.lookup_user(self.chat._peer(ref.instance_id), ref)
        except ContractError:
            return None
        self.remember_people([card])
        return card

    def display_card(self, card, local, *, directory_presence=False):
        if card.user.instance_id == local:
            with connection(self.path) as db:
                now = self.clock()
                row = db.execute(
                    f"""SELECT a.*,{chat_queries.ACCOUNT_LAST_SEEN} AS presence_last_seen
                       FROM users a WHERE a.federation_id=? AND a.deleted_at IS NULL""",
                    (now - PRESENCE_WINDOW_SECONDS, card.user.user_id),
                ).fetchone()
            if row is not None:
                return chat_queries.app_user_card(
                    row, now, directory_presence=directory_presence
                )
        return {
            "account": card.account,
            "username": card.username,
            "avatar_url": "",
            "avatar_version": avatars.default_version(card.account),
            "presence": "unknown" if directory_presence else "offline",
        }

    def search_users(self, account, body):
        viewer = self.viewer(account)
        query = body.query.strip()
        if not query:
            fail(422, "validation_error")
        after = body.cursor or ""
        if after and not re.fullmatch(r"[1-9][0-9]{7}_[a-f0-9]{64}", after):
            fail(422, "invalid_cursor")
        # Start just below the previous account to include any same-number
        # collision that fell on the other side of the page boundary.
        previous = int(after[:8]) - 1 if after else 0
        first = str(previous) if previous >= 10_000_000 else None
        local, sources = self.remote._sources()
        hits = {}
        for origin, peer in sources:
            start = first
            accepted = 0
            while accepted <= body.limit:
                request = UserPageQuery(query=query, after_account=start)
                try:
                    page = (
                        self.remote._call(peer, "users", request)
                        if peer
                        else self.remote.data.users(local, request)
                    )
                except ContractError:
                    if peer is None:
                        raise
                    break
                if any(
                    entry.user.instance_id != origin.instance_id for entry in page.items
                ):
                    break
                for card in page.items:
                    key = card.account + "_" + user_id(card.user)
                    if key > after:
                        hits[key] = card
                        accepted += 1
                following = page.next_after_account
                if not following or (start and following <= start):
                    break
                start = following
        keys = sorted(hits)
        selected = [hits[key] for key in keys[: body.limit]]
        self.remember_people(selected)
        return {
            "items": [
                {
                    **self.display_card(card, local, directory_presence=True),
                    "user_id": user_id(card.user),
                    **({"user_ref": card.user} if body.include_refs else {}),
                    "conversation": direct_address(viewer, card),
                }
                for card in selected
            ],
            "next_cursor": keys[body.limit - 1] if len(keys) > body.limit else None,
        }

    def remember_group(self, local, ref, profile=None):
        id = group_address(local, ref)
        if ref.instance_id != local:
            with connection(self.path, write=True) as db:
                db.execute(
                    """INSERT INTO chat_app_groups VALUES (?,?,?,?)
                       ON CONFLICT(instance_id,group_id) DO UPDATE
                       SET profile=excluded.profile WHERE excluded.profile IS NOT NULL
                         AND profile IS NOT excluded.profile""",
                    (
                        id,
                        ref.instance_id,
                        ref.group_id,
                        profile.model_dump_json(
                            include=set(FederatedGroupProfile.model_fields)
                        )
                        if profile
                        else None,
                    ),
                )
        return id

    def resolve_group(self, viewer, id):
        with connection(self.path) as db:
            return self.resolve_group_in_snapshot(db, viewer, id)

    @staticmethod
    def resolve_group_in_snapshot(db, viewer, id):
        local = viewer.user.instance_id
        native = db.execute(
            "SELECT 1 FROM chat_groups WHERE conversation_id=?", (id,)
        ).fetchone()
        if native:
            return GroupRef(instance_id=local, group_id=id)
        remote = db.execute(
            "SELECT instance_id,group_id FROM chat_app_groups WHERE id=?", (id,)
        ).fetchone()
        if remote:
            return GroupRef(**dict(remote))
        # Existing installs may have bookmarks created before the projection.
        rows = db.execute(
            """SELECT group_instance,group_id FROM federation_group_cache_grants
               WHERE viewer_id=?""",
            (viewer.user.user_id,),
        ).fetchall()
        for row in rows:
            ref = GroupRef(instance_id=row["group_instance"], group_id=row["group_id"])
            if group_address(local, ref) == id:
                return ref
        fail(404, "not_found")

    def group_access(self, viewer, ref):
        local = viewer.user.instance_id
        with connection(self.path) as db:
            if ref.instance_id == local:
                row = db.execute(
                    """SELECT g.status,m.active FROM chat_groups g LEFT JOIN chat_group_members m
                       ON g.conversation_id=m.conversation_id AND m.account=?
                       WHERE g.conversation_id=?""",
                    (viewer.account, ref.group_id),
                ).fetchone()
                if row is None:
                    fail(404, "not_found")
                state = (
                    "dissolved"
                    if row["status"] == "dissolved"
                    else "available"
                    if row["active"]
                    else "not_member"
                )
                return GroupAccess(ref, None, state)
            grant = self.recovery._group_row(db, viewer.user, ref)
            deleted = db.execute(
                "SELECT 1 FROM federation_dissolved_groups WHERE instance_id=? AND group_id=?",
                (ref.instance_id, ref.group_id),
            ).fetchone()
        if deleted:
            return GroupAccess(ref, None, "dissolved")
        state = self.recovery._link_group(grant) if grant is not None else "not_member"
        return GroupAccess(ref, grant, state)

    def profile(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        return self.group_profile(viewer, ref, refresh=True, include_revision=True)

    def group_profile(
        self,
        viewer,
        ref,
        *,
        profile=None,
        refresh=False,
        include_revision=False,
        include_invite_access=False,
    ):
        local = viewer.user.instance_id
        access = self.group_access(viewer, ref)
        if ref.instance_id == local:
            with connection(self.path) as db:
                data = groups.profile(
                    db, groups.by_id(db, ref.group_id), viewer.account
                )
                if not include_revision:
                    data.pop("profile_revision")
            return {**data, "send_capability": access.capability}
        with connection(self.path) as db:
            saved = db.execute(
                "SELECT profile FROM chat_app_groups WHERE instance_id=? AND group_id=?",
                (ref.instance_id, ref.group_id),
            ).fetchone()
        if refresh and access.state != "dissolved":
            try:
                profile = self.remote.profile(
                    viewer.account, FederatedGroupTarget(group=ref)
                )
            except ContractError as error:
                if error.status not in (403, 404, 409, 502, 503, 504):
                    raise
        if profile:
            id = self.remember_group(local, ref, profile)
        else:
            id = group_address(local, ref)
            if saved and saved["profile"]:
                profile = FederatedGroupProfile.model_validate_json(saved["profile"])
        grant = access.grant
        if profile is None and grant is None:
            fail(404, "not_found")
        policy = {
            "role": "member" if grant and grant["active"] else None,
            "can_invite": False,
            "allow_member_invites": None,
        }
        if (
            (refresh or include_invite_access)
            and profile
            and access.state != "dissolved"
        ):
            try:
                policy = self.chat.group_invitation_access(
                    viewer.user, ref
                ).model_dump()
            except ContractError as error:
                if error.status not in (403, 404, 409, 502, 503, 504):
                    raise
        return {
            "conversation": chat_store.group_ref(id),
            "group_number": profile.group_number if profile else "10000000",
            "name": (grant["name"] if grant and grant["name"] else None)
            or (profile.name if profile else "群聊"),
            "description": profile.description if profile else "",
            "avatar_url": f"/chat/app/groups/{id}/avatar" if profile else "",
            "avatar_version": profile.avatar_version
            if profile
            else avatars.default_version(id),
            "status": "dissolved" if access.state == "dissolved" else "active",
            **policy,
            "send_capability": access.capability,
        }

    def search_groups(self, account, body):
        viewer = self.viewer(account)
        result = self.remote.search_groups(
            account, GroupLookup(group_number=body.group_number)
        )
        profiles = [result.profile] if result.profile else []
        for match in result.matches:
            try:
                profile = self.remote.profile(
                    account, FederatedGroupTarget(group=match.group)
                )
            except ContractError:
                if match.group.instance_id == viewer.user.instance_id:
                    raise
                continue
            profiles.append(profile)
        return {
            "items": [
                self.group_profile(
                    viewer, item.group, profile=item, include_invite_access=True
                )
                for item in profiles
            ]
        }

    def roster(self, viewer, ref, after=None):
        while True:
            page = self.chat.group_members(
                viewer.account, GroupMemberQuery(group=ref, after_user=after)
            )
            self.remember_people(page.items)
            yield from page.items
            if page.next_user is None:
                return
            after = page.next_user

    def members(self, account, body):
        viewer = self.viewer(account)
        ref = body.group_ref or self.resolve_group(viewer, body.conversation.id)
        after = self.selected_user(viewer, body.cursor).user if body.cursor else None
        rows = []
        counts = None
        if body.include_counts:
            counts = {"online": 0, "total": 0}
        after_key = (after.instance_id, after.user_id) if after else ("", "")
        for member in self.roster(viewer, ref, None if counts is not None else after):
            data = self.display_card(member, viewer.user.instance_id)
            if counts is not None:
                counts["online"] += data["presence"] == "online"
                counts["total"] += 1
            if (member.user.instance_id, member.user.user_id) > after_key and len(
                rows
            ) <= body.limit:
                rows.append(
                    {
                        **data,
                        "user_id": user_id(member.user),
                        "role": member.role,
                        **(
                            {"user_ref": member.user}
                            if body.include_refs or body.group_ref
                            else {}
                        ),
                    }
                )
            if counts is None and len(rows) > body.limit:
                break
        return {
            "items": rows[: body.limit],
            "next_cursor": rows[body.limit - 1]["user_id"]
            if len(rows) > body.limit
            else None,
            "counts": counts,
        }

    def invite(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        contacts = [
            self.selected_user(viewer, id) for id in dict.fromkeys(body.user_ids)
        ]
        if ref.instance_id != viewer.user.instance_id:
            return self.chat.group_invite(
                viewer.user, ref, [card.user for card in contacts]
            ).model_dump()
        local, remote = [], []
        for card in contacts:
            (local if card.user.instance_id == ref.instance_id else remote).append(card)
        native_ids = []
        if local:
            native_ids = self.native.invite_to_group(
                account,
                GroupInvite(
                    conversation=body.conversation,
                    accounts=[card.account for card in local],
                ),
            )["request_ids"]
        requests = [
            self.remote.invite(account, FederatedGroupInvite(group=ref, user=card.user))
            for card in remote
        ]
        return {"request_ids": [*native_ids, *(req.request_id for req in requests)]}

    def apply(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        if ref.instance_id == viewer.user.instance_id:
            return self.native.apply_to_group(account, body)
        request = self.remote.apply(account, FederatedGroupTarget(group=ref))
        with connection(self.path, write=True) as db:
            db.execute(
                """INSERT INTO chat_app_group_pending(viewer_id,group_instance,group_id)
                   VALUES (?,?,?) ON CONFLICT DO NOTHING""",
                (viewer.user.user_id, ref.instance_id, ref.group_id),
            )
        return {"request_ids": [request.request_id]}

    def remove(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        target = self.selected_user(viewer, body.user_id)
        if ref.instance_id == target.user.instance_id == viewer.user.instance_id:
            self.native.remove_group_member(
                account,
                GroupRemove(conversation=body.conversation, account=target.account),
            )
        else:
            self.chat.group_remove(
                account, FederatedGroupInvite(group=ref, user=target.user)
            )
        return self.group_profile(viewer, ref)

    def leave(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        if ref.instance_id == viewer.user.instance_id:
            self.native.leave_group(account, body)
        else:
            self.chat.group_leave(account, FederatedGroupTarget(group=ref))
        return self.group_profile(viewer, ref)

    def dissolve(self, account, body):
        viewer = self.viewer(account)
        ref = self.resolve_group(viewer, body.conversation.id)
        if ref.instance_id == viewer.user.instance_id:
            self.native.dissolve_group(account, body)
        else:
            self.chat.group_dissolve(account, FederatedGroupTarget(group=ref))
            self.chat.lifecycle.sync_from(ref.instance_id)
        return self.group_profile(viewer, ref)
