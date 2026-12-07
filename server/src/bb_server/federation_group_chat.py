"""Group-home authority and the viewer-scoped cache at a participant's home."""

import hashlib
import json
from uuid import uuid4

from bb_auth_contract.federation_chat import (
    REPLY_LIMIT,
    EnrollmentResult,
    EnrollmentStatus,
    FederatedGroupMember,
    FederatedGroupMessage,
    GroupGrant,
    GroupHistoryPage,
    GroupInvitationAccess,
    GroupRoster,
)
from bb_auth_contract.federation_directory import RequestPage, UserRef
from bb_auth_contract.federation_lifecycle import GroupDissolution
from bb_auth_contract.group import GroupRequests

from . import chat_media_gc, chat_store, groups, notices
from .chat import fail, media_view
from .chat_app_alerts import record_copied_group_alert, record_home_group_alerts
from .chat_app_ids import group_address
from .federation import payload_digest
from .federation_directory_store import group_request, record_group_request
from .federation_media import (
    CHUNK_BYTES,
    decode_group_chunk,
    manifest_row,
    progress,
    read_chunk,
    stage_group_chunk,
    validate_presentation,
)
from .federation_tombstones import (
    require_local_user,
    require_remote_group,
    require_remote_user,
)
from .storage import connection


def _ref_key(ref):
    return ref.instance_id, ref.user_id


def _grant(db, local, target, viewer):
    if viewer.instance_id == local:
        row = db.execute(
            """SELECT m.active, m.membership_revision AS revision, m.history_through AS visible_after
                 FROM chat_group_members m JOIN users u USING(account)
                 WHERE m.conversation_id=? AND u.federation_id=?""",
            (target, viewer.user_id),
        ).fetchone()
    else:
        row = db.execute(
            """SELECT active,revision,visible_after FROM federation_group_members
                 WHERE group_id=? AND user_instance=? AND user_id=?""",
            (target, *_ref_key(viewer)),
        ).fetchone()
    group = db.execute(
        "SELECT status FROM chat_groups WHERE conversation_id=?", (target,)
    ).fetchone()
    return GroupGrant(
        active=bool(row and row["active"] and group and group["status"] == "active"),
        revision=row["revision"] if row else 0,
        visible_after=row["visible_after"] if row else 0,
    )


def _require_grant(db, local, group_id, viewer):
    grant = _grant(db, local, group_id, viewer)
    if not grant.active:
        fail(404, "not_found")
    return grant


_APPLICATIONS = """
    SELECT r.*,NULL AS native_account,g.name,g.owner,g.status,
           g.federation_owner_instance,g.federation_owner_user_id
    FROM federation_group_requests r JOIN chat_groups g ON g.conversation_id=r.group_id
    WHERE r.group_id=?
    UNION ALL
    SELECT r.id,r.conversation_id,?,u.federation_id,?,u.federation_id,'application',
           r.application_at,r.state,r.account,g.name,g.owner,g.status,
           g.federation_owner_instance,g.federation_owner_user_id
    FROM chat_group_join_requests r JOIN chat_groups g ON g.conversation_id=r.conversation_id
    JOIN users u ON u.account=r.account
    WHERE r.conversation_id=? AND r.application_at IS NOT NULL
      AND g.federation_owner_instance IS NOT NULL
"""


def _enrollment(db, local, group_id, request_id):
    row = db.execute(
        f"SELECT * FROM ({_APPLICATIONS}) WHERE id=?",
        (group_id, local, local, group_id, request_id),
    ).fetchone()
    if row is None:
        fail(404, "not_found")
    if row["status"] != "active":
        fail(409, "group_unavailable")
    return row


def _remote_owner(group, viewer):
    return viewer is not None and _ref_key(viewer) == (
        group["federation_owner_instance"],
        group["federation_owner_user_id"],
    )


def _authorize_decision(row, owner, target):
    if row["kind"] == "application":
        authorized = (
            _remote_owner(row, owner)
            if isinstance(owner, UserRef)
            else owner is not None and groups.local_owner(row) == owner
        )
        if not authorized:
            fail(403, "forbidden")
    elif (
        owner is not None
        or target is None
        or _ref_key(target) != (row["user_instance"], row["user_id"])
    ):
        fail(403, "forbidden")


def _join(db, group_id, card):
    require_remote_user(db, card.user)
    db.execute(
        """INSERT INTO federation_group_members
           (group_id,user_instance,user_id,account,username,active,revision,visible_after,joined_after_event,join_order)
           VALUES (?,?,?,?,?,1,1,(SELECT last_position FROM chat_conversations WHERE id=?),
                   coalesce((SELECT seq FROM sqlite_sequence WHERE name='events'),0),
                   (SELECT coalesce(max(join_order),0)+1 FROM federation_group_members))
           ON CONFLICT(group_id,user_instance,user_id) DO UPDATE SET
             account=excluded.account,username=excluded.username,active=1,
             revision=federation_group_members.revision+1,visible_after=excluded.visible_after,
             joined_after_event=excluded.joined_after_event,join_order=excluded.join_order
           WHERE federation_group_members.active=0""",
        (group_id, *_ref_key(card.user), card.account, card.username, group_id),
    )


def _reply_position(db, group_id, message_id):
    row = db.execute(
        """SELECT position FROM federation_group_messages WHERE group_id=? AND id=?
           UNION ALL
           SELECT position FROM messages WHERE conversation_id=? AND id=?""",
        (group_id, message_id, group_id, message_id),
    ).fetchone()
    return row[0] if row else None


def _legacy_segments(db, payload):
    if payload["kind"] == "system" or payload.get("recall"):
        return None
    if payload["kind"] == "attachment":
        content = [{"type": "image", "media_id": payload["attachment"]["media_id"]}]
    else:
        content = payload["content"]
    if not any(part["type"] == "image" for part in content):
        return None
    linked = {
        row["id"]: media_view(row)
        for row in db.execute(
            """SELECT m.* FROM chat_message_media relation
               JOIN media attached ON attached.id=relation.media_id
               JOIN media m ON m.id=attached.id OR m.id=attached.cover_id
               WHERE relation.message_id=?""",
            (payload["id"],),
        )
    }
    segments = []
    for part in content:
        if part["type"] != "image":
            # A native mention already carries the display text saved at send time.
            segments.append({"type": "text", "text": part["text"]})
        elif part["media_id"] in linked:
            media = linked[part["media_id"]]
            segments.append(
                {
                    "type": "media",
                    "media": media,
                    "cover": linked.get(media["cover_media_id"]),
                    "markdown_source": part.get("markdown_source"),
                }
            )
        else:
            segments.append({"type": "text", "text": "[附件]"})
    return segments


def _legacy_message(db, local, row):
    payload = json.loads(row["payload"])
    kind = payload["kind"]
    text = (
        ""
        if payload.get("recall")
        else payload["text"]
        if kind == "system"
        else "[附件]"
        if kind == "attachment"
        else "".join(
            "[图片]" if part["type"] == "image" else part["text"]
            for part in payload["content"]
        )
    )
    return FederatedGroupMessage(
        id=payload["id"],
        position=payload["position"],
        created_at=payload["created_at"],
        author=UserRef(instance_id=local, user_id=row["local_author"])
        if row["local_author"]
        else None,
        kind="text" if kind == "body" else kind,
        text=text,
        reply_to=(payload.get("reply_to") or {}).get("message_id"),
        body_format=payload.get("body_format"),
        segments=_legacy_segments(db, payload),
        recall=payload.get("recall"),
        announcement_id=(payload.get("system") or {}).get("announcement_id"),
    )


class GroupChat:
    def __init__(self, path, clock, media_root=None):
        self.path = path
        self.clock = clock
        self.media_root = media_root

    @staticmethod
    def _invitation_access(db, local, group, viewer):
        require_remote_user(db, viewer)
        grant = _grant(db, local, group["conversation_id"], viewer)
        role = None
        if grant.active:
            role = "owner" if _remote_owner(group, viewer) else "member"
        return GroupInvitationAccess(
            role=role,
            can_invite=groups.can_invite(group, role),
            allow_member_invites=bool(group["allow_member_invites"])
            if role == "owner"
            else None,
        )

    def invitation_access(self, local, body):
        with connection(self.path) as db:
            group = groups.by_id(db, body.group.group_id)
            return self._invitation_access(db, local, group, body.viewer)

    def invite(self, local, body, users):
        now = chat_store.timestamp(self.clock)
        with connection(self.path, write=True) as db:
            group = groups.by_id(db, body.group.group_id)
            if not self._invitation_access(db, local, group, body.viewer).can_invite:
                fail(403, "forbidden")
            inviter_name = db.execute(
                """SELECT username FROM federation_group_members
                   WHERE group_id=? AND user_instance=? AND user_id=? AND active=1""",
                (group["conversation_id"], *_ref_key(body.viewer)),
            ).fetchone()[0]
            ids = []
            for user in users:
                if user.instance_id == local:
                    target = db.execute(
                        "SELECT account FROM users WHERE federation_id=? AND deleted_at IS NULL",
                        (user.user_id,),
                    ).fetchone()
                    if target is None:
                        fail(404, "not_found")
                    request_id = groups.start_request(
                        db,
                        group,
                        target["account"],
                        None,
                        notices.INVITATION,
                        now,
                        inviter_name=inviter_name,
                    )
                    if request_id is not None:
                        ids.append(request_id)
                else:
                    request = record_group_request(
                        db, local, group, user, body.viewer, "invitation", now
                    )
                    ids.append(request.request_id)
            return GroupRequests(request_ids=ids)

    def applications(self, local, body, owner):
        group_id = body.group.group_id
        with connection(self.path) as db:
            group = groups.by_id(db, group_id)
            groups.active(group)
            if isinstance(owner, UserRef):
                if not _remote_owner(group, owner):
                    fail(403, "forbidden")
            else:
                groups.require_owner(group, owner)
            rows = db.execute(
                f"""SELECT * FROM ({_APPLICATIONS})
                    WHERE kind='application' AND state='pending' AND id<?
                    ORDER BY id DESC LIMIT ?""",
                (
                    group_id,
                    local,
                    local,
                    group_id,
                    body.before_request_id or "g",
                    body.limit + 1,
                ),
            ).fetchall()
        return RequestPage(
            items=[group_request(local, row) for row in rows[: body.limit]],
            next_before_request_id=rows[body.limit - 1]["id"]
            if len(rows) > body.limit
            else None,
        )

    def enrollment_status(self, local, body):
        with connection(self.path) as db:
            row = db.execute(
                """SELECT r.state,g.status FROM federation_group_requests r JOIN chat_groups g
                   ON r.group_id=g.conversation_id
                   WHERE (r.id,r.group_id,r.user_instance,r.user_id)= (?,?,?,?)
                     AND r.kind='application'""",
                (body.request_id, body.group.group_id, *_ref_key(body.viewer)),
            ).fetchone()
        if row is None:
            fail(404, "not_found")
        return EnrollmentStatus(
            state=row["state"] if row["status"] == "active" else "superseded"
        )

    def enrollment_kind(self, local, body):
        with connection(self.path) as db:
            return _enrollment(db, local, body.group.group_id, body.request_id)["kind"]

    def approval_target(self, local, owner, body):
        """Check owner and state before contacting the applicant's home."""
        with connection(self.path) as db:
            row = _enrollment(db, local, body.group.group_id, body.request_id)
            _authorize_decision(row, owner, None)
            if row["state"] != "pending" or not body.accept or row["native_account"]:
                return None
            if row["user_instance"] == local:
                fail(409, "local_group_operation")
            return UserRef(instance_id=row["user_instance"], user_id=row["user_id"])

    def decide(self, local, body, *, owner=None, card=None):
        group_id = body.group.group_id
        state = "accepted" if body.accept else "rejected"
        with connection(self.path, write=True) as db:
            row = _enrollment(db, local, group_id, body.request_id)
            _authorize_decision(row, owner, card.user if card else None)
            if row["state"] == state:
                return EnrollmentResult(request=group_request(local, row), state=state)
            if row["state"] != "pending":
                fail(409, "decision_conflict")
            if row["native_account"] is not None:
                now = chat_store.timestamp(self.clock)
                if body.accept:
                    groups.join_member(db, group_id, row["native_account"], now)
                db.execute(
                    "UPDATE chat_group_join_requests SET state=? WHERE id=?",
                    (state, row["id"]),
                )
                notices.invalidate_for_request(db, row["id"], now)
                groups.application_result(
                    db,
                    groups.by_id(db, group_id),
                    row["native_account"],
                    body.accept,
                    now,
                    row["id"],
                )
                return EnrollmentResult(request=group_request(local, row), state=state)
            if body.accept:
                if card is None or _ref_key(card.user) != (
                    row["user_instance"],
                    row["user_id"],
                ):
                    fail(409, "enrollment_target_changed")
                _join(db, group_id, card)
                db.execute(
                    """UPDATE federation_group_requests SET state='superseded'
                       WHERE group_id=? AND user_instance=? AND user_id=? AND id<>? AND state='pending'""",
                    (group_id, *_ref_key(card.user), row["id"]),
                )
            db.execute(
                "UPDATE federation_group_requests SET state=? WHERE id=?",
                (state, row["id"]),
            )
            return EnrollmentResult(request=group_request(local, row), state=state)

    def leave(self, local, group, viewer, *, owner=None):
        with connection(self.path, write=True) as db:
            row = groups.by_id(db, group.group_id)
            groups.active(row)
            if isinstance(owner, UserRef):
                if not _remote_owner(row, owner):
                    fail(403, "forbidden")
            elif owner is not None:
                groups.require_owner(row, owner)
            if _remote_owner(row, viewer):
                fail(409, "group_owner_required")
            before = _grant(db, local, group.group_id, viewer)
            if before.revision == 0:
                fail(404, "not_found")
            if viewer.instance_id == local:
                if not isinstance(owner, UserRef):
                    fail(409, "local_group_operation")
                account = db.execute(
                    "SELECT account FROM users WHERE federation_id=?", (viewer.user_id,)
                ).fetchone()[0]
                now = chat_store.timestamp(self.clock)
                if chat_store.set_group_membership(
                    db, group.group_id, account, False, now
                ):
                    notices.insert(
                        db,
                        account,
                        "group_member_removed",
                        "移出群聊",
                        f"你已被移出「{row['name']}」",
                        now,
                        link=groups.link(row),
                    )
            else:
                db.execute(
                    """UPDATE federation_group_members SET active=0,revision=revision+1
                       WHERE group_id=? AND user_instance=? AND user_id=? AND active=1""",
                    (group.group_id, *_ref_key(viewer)),
                )
            return _grant(db, local, group.group_id, viewer)

    def dissolve(self, local, body, *, owner=None):
        with connection(self.path, write=True) as db:
            group = groups.by_id(db, body.group.group_id)
            if owner is None:
                if not _remote_owner(group, body.viewer):
                    fail(403, "forbidden")
                actor = db.execute(
                    """SELECT username FROM federation_group_members
                       WHERE group_id=? AND user_instance=? AND user_id=?""",
                    (body.group.group_id, *_ref_key(body.viewer)),
                ).fetchone()[0]
            else:
                groups.require_owner(group, owner)
                actor = groups.username(db, owner)
            if groups.dissolve(db, group, actor, chat_store.timestamp(self.clock)):
                chat_media_gc.release(db)
        return GroupDissolution(group=body.group)

    def send(self, local, body, *, expected_revision=None, generation="local"):
        group_id, viewer = body.group.group_id, body.viewer
        key = (group_id, *_ref_key(viewer), body.client_nonce)
        digest = payload_digest("group-message", body)
        with connection(self.path, write=True) as db:
            grant = _require_grant(db, local, group_id, viewer)
            if expected_revision is not None and grant.revision != expected_revision:
                fail(409, "group_grant_changed")
            prior = db.execute(
                """SELECT digest,payload,position FROM federation_group_messages
                   WHERE group_id=? AND author_instance=? AND author_id=? AND client_nonce=?""",
                key,
            ).fetchone()
            if prior:
                if prior["digest"] != digest:
                    fail(409, "conflict")
                if prior["position"] <= grant.visible_after:
                    fail(404, "not_found")
                return FederatedGroupMessage.model_validate_json(prior["payload"])
            if (
                viewer.instance_id == local
                and db.execute(
                    """SELECT 1 FROM operations
                   WHERE account=(SELECT account FROM users WHERE federation_id=?)
                   AND operation_id=?""",
                    (viewer.user_id, body.client_nonce),
                ).fetchone()
            ):
                fail(409, "conflict")

            reply_position = None
            if body.reply_to is not None:
                reply_position = _reply_position(db, group_id, body.reply_to)
                if reply_position is None or reply_position <= grant.visible_after:
                    fail(404, "not_found")
            for target in body.mentions:
                _require_grant(db, local, group_id, target)
            ids = validate_presentation(db, body, grant, generation)
            presentation = body.presentation
            item = FederatedGroupMessage(
                id=uuid4().hex,
                position=chat_store.next_position(db, group_id),
                created_at=chat_store.timestamp(self.clock),
                author=viewer,
                kind=presentation.kind if presentation else "text",
                text=body.text,
                body_format=presentation.body_format if presentation else None,
                segments=presentation.segments if presentation else None,
                reply_to=body.reply_to,
                mentions=body.mentions,
            )
            db.execute(
                """INSERT INTO federation_group_messages
                   (group_id,author_instance,author_id,client_nonce,position,id,digest,reply_position,payload)
                   VALUES (?,?,?,?,?,?,?,?,?)""",
                (
                    *key,
                    item.position,
                    item.id,
                    digest,
                    reply_position,
                    item.model_dump_json(),
                ),
            )
            db.executemany(
                """UPDATE chat_app_peer_uploads SET message_id=?
                   WHERE (group_id,user_instance,user_id,id)=(?,?,?,?)""",
                ((item.id, group_id, *_ref_key(viewer), id) for id in ids),
            )
            record_home_group_alerts(db, local, body, item)
            return item

    def media_stage(self, local, body, generation):
        data = decode_group_chunk(body)
        with connection(self.path, write=True) as db:
            self._require_media_grant(db, local, body)
            return stage_group_chunk(db, body, data, generation, self.clock())

    @staticmethod
    def _require_media_grant(db, local, body):
        grant = _require_grant(db, local, body.group.group_id, body.viewer)
        if grant.revision != body.membership_revision:
            fail(409, "group_grant_changed")

    def media_status(self, local, body, generation):
        with connection(self.path) as db:
            self._require_media_grant(db, local, body)
            return progress(manifest_row(db, body, generation))

    def media_complete(self, local, body, generation):
        digest = hashlib.sha256()
        with connection(self.path) as db:
            self._require_media_grant(db, local, body)
            row = manifest_row(db, body, generation)
            if row is None or row["received"] != body.media.byte_size:
                fail(409, "upload_incomplete")
            if row["verified_sha256"]:
                return progress(row)
            with db.blobopen(
                "chat_app_peer_uploads", "bytes", row["rowid"], readonly=True
            ) as blob:
                while chunk := blob.read(CHUNK_BYTES):
                    digest.update(chunk)
        if digest.hexdigest() != body.content_sha256:
            fail(422, "upload_checksum_mismatch")
        with connection(self.path, write=True) as db:
            self._require_media_grant(db, local, body)
            current = manifest_row(db, body, generation)
            if current is None or current["upload_revision"] != row["upload_revision"]:
                fail(409, "upload_changed")
            db.execute(
                "UPDATE chat_app_peer_uploads SET verified_sha256=? WHERE rowid=?",
                (body.content_sha256, current["rowid"]),
            )
            return progress(manifest_row(db, body, generation))

    def history(self, local, body):
        group_id = body.group.group_id
        with connection(self.path) as db:
            grant = _grant(db, local, group_id, body.viewer)
            after = max(body.after_position or 0, grant.visible_after)
            cursor = body.before_position or after
            if not grant.active:
                return GroupHistoryPage(
                    grant=grant, items=[], next_position=cursor, has_more=False
                )
            backward = body.before_position is not None
            boundary = "AND position<?" if backward else ""
            direction = "DESC" if backward else "ASC"
            args = (group_id, group_id, after)
            if backward:
                args += (body.before_position,)
            rows = db.execute(
                """SELECT * FROM (
                    SELECT f.position,f.payload,f.reply_position,NULL AS local_author,1 AS federated
                    FROM federation_group_messages f WHERE f.group_id=?
                    UNION ALL
                    SELECT m.position,m.payload,p.position,u.federation_id,0
                    FROM messages m LEFT JOIN users u ON u.account=m.sender
                    LEFT JOIN messages p ON p.conversation_id=m.conversation_id
                         AND p.id=json_extract(m.payload,'$.reply_to.message_id')
                    WHERE m.conversation_id=?
                ) WHERE position>? """
                + boundary
                + " ORDER BY position "
                + direction
                + " LIMIT ?",
                (*args, body.limit + 1),
            )
            items, used, more = [], 0, False
            for row in rows:
                if len(items) == body.limit:
                    more = True
                    break
                item = (
                    FederatedGroupMessage.model_validate_json(row["payload"])
                    if row["federated"]
                    else _legacy_message(db, local, row)
                )
                if (
                    item.reply_to
                    and (row["reply_position"] or 0) <= grant.visible_after
                ):
                    item.reply_to = None
                used += len(item.model_dump_json().encode("utf-8")) + 1
                if items and used > REPLY_LIMIT - 4096:
                    more = True
                    break
                items.append(item)
            if items:
                cursor = items[-1].position
            if backward:
                items.reverse()
            return GroupHistoryPage(
                grant=grant, items=items, next_position=cursor, has_more=more
            )

    def members(self, local, body):
        group_id = body.group.group_id
        with connection(self.path) as db:
            _require_grant(db, local, group_id, body.viewer)
            rows = db.execute(
                """SELECT * FROM (
                    SELECT ? AS instance_id,u.federation_id AS user_id,m.account,u.username,
                           CASE WHEN m.account=g.owner AND g.federation_owner_instance IS NULL
                                THEN 'owner' ELSE 'member' END AS role
                    FROM chat_group_members m JOIN users u USING(account)
                    JOIN chat_groups g ON g.conversation_id=m.conversation_id
                    WHERE m.conversation_id=? AND m.active=1
                    UNION ALL
                    SELECT user_instance,user_id,account,username,
                           CASE WHEN user_instance=g.federation_owner_instance AND user_id=g.federation_owner_user_id
                                THEN 'owner' ELSE 'member' END
                    FROM federation_group_members JOIN chat_groups g ON g.conversation_id=group_id
                    WHERE group_id=? AND active=1
                ) WHERE (instance_id,user_id)>(?,?) ORDER BY instance_id,user_id LIMIT ?""",
                (
                    local,
                    group_id,
                    group_id,
                    *(_ref_key(body.after_user) if body.after_user else ("", "")),
                    body.limit + 1,
                ),
            ).fetchall()
        items = [
            FederatedGroupMember(
                user=UserRef(instance_id=row["instance_id"], user_id=row["user_id"]),
                account=row["account"],
                username=row["username"],
                role=row["role"],
            )
            for row in rows[: body.limit]
        ]
        return GroupRoster(
            items=items, next_user=items[-1].user if len(rows) > body.limit else None
        )

    def media(self, local, body):
        with connection(self.path, write=True) as db:
            grant = _require_grant(db, local, body.group.group_id, body.viewer)
            return read_chunk(db, self.media_root, body, grant.visible_after)

    def cache(
        self,
        viewer,
        group,
        grant,
        items=(),
        *,
        generation=None,
        synced_from=None,
        sync_complete=False,
        name=None,
    ):
        from bb_auth_contract.chat import RecallInfo
        from bb_auth_contract.federation_chat import RecallChange

        from .federation_recall import apply_group_change, group_tombstone

        scope = (viewer.user_id, group.instance_id, group.group_id)
        positions = [item.position for item in items]
        if positions != sorted(set(positions)) or any(
            not grant.active or item.position <= grant.visible_after for item in items
        ):
            fail(502, "invalid_group_history")
        with connection(self.path, write=True) as db:
            require_local_user(db, viewer.user_id)
            require_remote_group(db, group)
            prior = db.execute(
                """SELECT active,revision,visible_after,verified_generation,sync_after,summary_complete_through
                   FROM federation_group_cache_grants
                   WHERE viewer_id=? AND group_instance=? AND group_id=?""",
                scope,
            ).fetchone()
            if prior and (
                prior["revision"] > grant.revision
                or (
                    prior["revision"] == grant.revision
                    and (
                        prior["visible_after"] != grant.visible_after
                        or (not prior["active"] and grant.active)
                    )
                )
            ):
                fail(409, "stale_group_grant")
            generation_changed = (
                prior
                and prior["verified_generation"] is not None
                and generation is not None
                and prior["verified_generation"] != generation
            )
            if prior and (
                prior["revision"] != grant.revision
                or prior["visible_after"] != grant.visible_after
                or not grant.active
                or generation_changed
            ):
                db.execute(
                    "DELETE FROM chat_app_alerts WHERE viewer_id=? AND conversation_id=?",
                    (viewer.user_id, group_address(viewer.instance_id, group)),
                )
                if prior["active"] != grant.active or generation_changed:
                    db.execute(
                        "DELETE FROM chat_app_group_archive WHERE (viewer_id,group_instance,group_id)=(?,?,?)",
                        scope,
                    )
                if prior["active"] and not grant.active and not generation_changed:
                    # The application may show exactly the viewer's previously
                    # authenticated copy. The old live grant is still revoked below.
                    db.execute(
                        """INSERT INTO chat_app_group_archive
                           SELECT * FROM federation_group_cache
                           WHERE (viewer_id,group_instance,group_id)=(?,?,?)""",
                        scope,
                    )
                    db.execute(
                        """INSERT INTO chat_app_archive_media
                           SELECT * FROM chat_app_group_media
                           WHERE (viewer_id,group_instance,group_id)=(?,?,?)""",
                        scope,
                    )
                db.execute(
                    "DELETE FROM federation_group_cache WHERE viewer_id=? AND group_instance=? AND group_id=?",
                    scope,
                )
                db.execute(
                    """UPDATE federation_group_cache_grants SET recall_after=0,announcement_after=0
                       WHERE (viewer_id,group_instance,group_id)=(?,?,?)""",
                    scope,
                )
            cursor = grant.visible_after
            verified = generation
            complete_through = None
            if (
                prior
                and prior["revision"] == grant.revision
                and grant.active
                and not generation_changed
            ):
                cursor = (
                    prior["sync_after"] if prior["sync_after"] is not None else cursor
                )
                complete_through = prior["summary_complete_through"]
                verified = (
                    generation
                    if generation is not None
                    else prior["verified_generation"]
                )
            if synced_from is not None and synced_from <= cursor:
                if positions:
                    cursor = max(cursor, positions[-1])
                if sync_complete:
                    complete_through = cursor
            db.execute(
                """INSERT INTO federation_group_cache_grants
                   (viewer_id,group_instance,group_id,active,revision,visible_after,verified_generation,sync_after,reachable,name,summary_complete_through)
                   VALUES (?,?,?,?,?,?,?,?,1,?,?)
                   ON CONFLICT(viewer_id,group_instance,group_id) DO UPDATE SET
                   active=excluded.active,revision=excluded.revision,visible_after=excluded.visible_after,
                   verified_generation=excluded.verified_generation,sync_after=excluded.sync_after,
                   reachable=1,name=coalesce(excluded.name,federation_group_cache_grants.name),
                   summary_complete_through=excluded.summary_complete_through""",
                (
                    *scope,
                    int(grant.active),
                    grant.revision,
                    grant.visible_after,
                    verified,
                    cursor,
                    name,
                    complete_through,
                ),
            )
            inserted = []
            projected = []
            for item in items:
                if not item.recall:
                    # A history response started before a recall can arrive after
                    # the recall page committed. Never rehydrate the old body.
                    cached_recall = db.execute(
                        """SELECT a.recall FROM chat_recall_events e JOIN chat_recall_audit a
                           USING(conversation_id,message_id) JOIN users u ON u.account=e.account
                           WHERE u.federation_id=? AND e.conversation_id=? AND e.message_id=?""",
                        (
                            viewer.user_id,
                            group_address(viewer.instance_id, group),
                            item.id,
                        ),
                    ).fetchone()
                    if cached_recall:
                        item = group_tombstone(
                            item, RecallInfo.model_validate_json(cached_recall[0])
                        )
                if db.execute(
                    """INSERT INTO federation_group_cache VALUES (?,?,?,?,?)
                       ON CONFLICT(viewer_id,group_instance,group_id,position) DO NOTHING""",
                    (*scope, item.position, item.model_dump_json()),
                ).rowcount:
                    inserted.append(item)
                if item.recall:
                    apply_group_change(
                        db,
                        viewer,
                        group,
                        RecallChange(
                            message_id=item.id,
                            position=item.position,
                            recall=item.recall,
                        ),
                        generation=generation,
                    )
                projected.append(item)
            for item in inserted:
                if not item.recall:
                    record_copied_group_alert(db, viewer, group, item)
            return projected
