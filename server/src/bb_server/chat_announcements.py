"""Group-home announcements over the existing group media and peer boundaries."""

import base64
import binascii
import io
from uuid import uuid4

from bb_auth_contract import announcements as contract
from bb_auth_contract.chat import Media
from bb_auth_contract.federation_media import CHUNK_BYTES
from bb_auth_contract.media import THUMB_MIME
from fastapi import Response, UploadFile
from starlette.datastructures import Headers

from . import chat_recall, chat_store
from .chat import fail, media_view, readable_media
from .chat_app_direct_media import collect_chunks
from .chat_app_ids import group_address
from .chat_media_gc import collect_committed
from .federation import payload_digest
from .federation_group_chat import _require_grant
from .federation_media import check_chunk, chunk_from_upload, peer_media_row
from .federation_recall import group_role
from .media_thumbnails import encode_stream
from .storage import connection


def selected(db, gid, announcement_id):
    row = db.execute(
        "SELECT * FROM chat_announcements WHERE group_id=? AND id=?",
        (gid, announcement_id),
    ).fetchone()
    if row is None:
        fail(404, "not_found")
    return row


def project(db, row):
    images = db.execute(
        """SELECT metadata FROM chat_announcement_media
           WHERE group_id=? AND announcement_id=? ORDER BY position""",
        (row["group_id"], row["id"]),
    )
    return contract.Announcement(
        id=row["id"],
        markdown=row["markdown"],
        created_at=row["created_at"],
        updated_at=row["updated_at"],
        images=[Media.model_validate_json(image["metadata"]) for image in images],
    )


def announcements_page(db, gid, command):
    query = "SELECT * FROM chat_announcements WHERE group_id=?"
    values = [gid]
    if command.before:
        query += " AND (created_at,id)<(?,?)"
        values += [command.before.created_at, command.before.id]
    rows = db.execute(
        query + " ORDER BY created_at DESC,id DESC LIMIT ?",
        (*values, command.limit + 1),
    ).fetchall()
    return contract.AnnouncementsPage(
        items=[project(db, row) for row in rows[: command.limit]],
        next_cursor=contract.Cursor(
            created_at=rows[-2]["created_at"], id=rows[-2]["id"]
        )
        if len(rows) > command.limit
        else None,
    )


def attach(db, group, body, grant, generation, announcement_id, media_id, position):
    values = (group.group_id, announcement_id, media_id, position)
    if body.viewer.instance_id == group.instance_id:
        account = db.execute(
            "SELECT account FROM users WHERE federation_id=?", (body.viewer.user_id,)
        ).fetchone()["account"]
        row = readable_media(db, media_id, account, group_id=group.group_id)
        if row["owner"] != account or row["kind"] != "image":
            fail(422, "invalid_announcement_image")
        metadata = Media.model_validate(media_view(row)).model_dump_json()
        db.execute(
            """INSERT INTO chat_announcement_media
               (group_id,announcement_id,media_id,position,metadata) VALUES (?,?,?,?,?)""",
            (*values, metadata),
        )
        return
    stage = peer_media_row(db, body, media_id)
    if (
        not stage
        or stage["revision"] != grant.revision
        or stage["generation"] != generation
    ):
        fail(404, "not_found")
    media = Media.model_validate_json(stage["metadata"])
    if (
        media.media_type != "image"
        or stage["received"] != media.byte_size
        or stage["verified_sha256"] != stage["content_sha256"]
        or stage["message_id"] is not None
    ):
        fail(422, "invalid_announcement_image")
    db.execute(
        """INSERT INTO chat_announcement_media
           (group_id,announcement_id,media_id,position,metadata,peer_bytes)
           SELECT ?,?,?,?,metadata,bytes FROM chat_app_peer_uploads WHERE rowid=?""",
        (*values, stage["rowid"]),
    )
    db.execute("DELETE FROM chat_app_peer_uploads WHERE rowid=?", (stage["rowid"],))


def set_images(db, body, grant, generation, announcement_id):
    gid, ids = body.group.group_id, body.command.image_ids
    ordered = db.execute(
        """SELECT media_id, peer_bytes IS NULL AS native FROM chat_announcement_media
           WHERE group_id=? AND announcement_id=?""",
        (gid, announcement_id),
    ).fetchall()
    existing = {row["media_id"]: row["native"] for row in ordered}
    for position, mid in enumerate(ids):
        if mid in existing:
            db.execute(
                """UPDATE chat_announcement_media SET position=?
                   WHERE (group_id,announcement_id,media_id)=(?,?,?)""",
                (position, gid, announcement_id, mid),
            )
        else:
            attach(
                db, body.group, body, grant, generation, announcement_id, mid, position
            )
    removed = existing.keys() - set(ids)
    db.executemany(
        "DELETE FROM chat_announcement_media WHERE (group_id,announcement_id,media_id)=(?,?,?)",
        ((gid, announcement_id, mid) for mid in removed),
    )
    native = sorted(mid for mid in removed if existing[mid])
    if native:
        chat_recall.retire_media(db, native)


def record_event(db, account, cid, change):
    db.execute(
        """INSERT INTO chat_announcement_events
           (event_id,account,conversation_id,announcement_id,action,occurred_at,sequence)
           VALUES (?,?,?,?,?,?,?) ON CONFLICT(account,conversation_id,sequence) DO NOTHING""",
        (
            chat_store.next_event_id(db),
            account,
            cid,
            change.announcement_id,
            change.action,
            change.occurred_at,
            change.sequence,
        ),
    )


def record_change(db, gid, aid, action, now):
    sequence = db.execute(
        """INSERT INTO chat_announcement_changes(group_id,announcement_id,action,occurred_at)
           VALUES (?,?,?,?) RETURNING sequence""",
        (gid, aid, action, now),
    ).fetchone()[0]
    change = contract.AnnouncementChange(
        sequence=sequence,
        announcement_id=aid,
        action=action,
        occurred_at=now,
    )
    for row in db.execute(
        "SELECT account FROM chat_group_members WHERE conversation_id=? AND active=1",
        (gid,),
    ):
        record_event(db, row["account"], gid, change)


def changes(path, local, body):
    gid = body.group.group_id
    with connection(path) as db:
        grant = _require_grant(db, local, gid, body.viewer)
        rows = db.execute(
            """SELECT sequence,announcement_id,action,occurred_at FROM chat_announcement_changes
               WHERE group_id=? AND sequence>? ORDER BY sequence LIMIT 101""",
            (gid, body.after),
        ).fetchall()
    items = [
        contract.AnnouncementChange.model_validate(dict(row)) for row in rows[:100]
    ]
    return contract.AnnouncementChanges(
        items=items,
        grant=grant,
        next_after=items[-1].sequence if items else body.after,
        has_more=len(rows) > len(items),
    )


def sync(chat, viewer, group, generation):
    path = chat.federation.database
    scope = (viewer.user_id, group.instance_id, group.group_id)
    with connection(path) as db:
        row = db.execute(
            """SELECT grants.announcement_after,grants.revision,u.account
               FROM federation_group_cache_grants grants JOIN users u ON u.federation_id=grants.viewer_id
               WHERE (viewer_id,group_instance,group_id)=(?,?,?) AND active=1 AND verified_generation=?""",
            (*scope, generation),
        ).fetchone()
    if row is None:
        return False
    data = chat._call(
        group.instance_id,
        "group-announcement-changes",
        contract.PeerAnnouncementChanges(
            group=group, viewer=viewer, after=row["announcement_after"]
        ),
        generation=generation,
    )
    if not data.grant.active or data.grant.revision != row["revision"]:
        return False
    cid = group_address(viewer.instance_id, group)
    with connection(path, write=True) as db:
        if (
            chat.federation.store.generation(group.instance_id) != generation
            or not db.execute(
                """UPDATE federation_group_cache_grants SET announcement_after=?
               WHERE (viewer_id,group_instance,group_id)=(?,?,?) AND active=1
                 AND revision=? AND verified_generation=? AND announcement_after=?""",
                (
                    data.next_after,
                    *scope,
                    data.grant.revision,
                    generation,
                    row["announcement_after"],
                ),
            ).rowcount
        ):
            return False
        for change in data.items:
            record_event(db, row["account"], cid, change)
    return data.has_more


def execute(path, media_root, local, body, generation, clock):
    gid, cmd = body.group.group_id, body.command
    write = cmd.action in ("publish", "update", "delete")
    with connection(path, write=write) as db:
        grant, owner = group_role(db, local, gid, body.viewer)
        if cmd.action == "list":
            return announcements_page(db, gid, cmd)
        if cmd.action == "get":
            return contract.AnnouncementDetail(
                announcement=project(db, selected(db, gid, cmd.announcement_id))
            )
        if not owner:
            fail(403, "forbidden")
        db.execute("PRAGMA secure_delete=ON")
        key = (gid, body.viewer.instance_id, body.viewer.user_id, cmd.operation_id)
        digest = payload_digest("group-announcement", cmd)
        prior = db.execute(
            """SELECT request_hash,announcement_id FROM chat_announcement_operations
               WHERE (group_id,actor_instance,actor_user_id,operation_id)=(?,?,?,?)""",
            key,
        ).fetchone()
        if prior:
            if prior["request_hash"] != digest:
                fail(409, "conflict")
            aid = prior["announcement_id"]
        else:
            now = chat_recall.timestamp(clock())
            if cmd.action == "publish":
                aid = uuid4().hex
                db.execute(
                    "INSERT INTO chat_announcements VALUES (?,?,?,?,?)",
                    (gid, aid, cmd.markdown, now, now),
                )
                set_images(db, body, grant, generation, aid)
                chat_store.append_system_message(
                    db,
                    gid,
                    {"type": "group.announcement_published", "announcement_id": aid},
                    "群公告已更新",
                    now,
                )
            else:
                aid = selected(db, gid, cmd.announcement_id)["id"]
                if cmd.action == "update":
                    set_images(db, body, grant, generation, aid)
                    db.execute(
                        "UPDATE chat_announcements SET markdown=?,updated_at=? WHERE group_id=? AND id=?",
                        (cmd.markdown, now, gid, aid),
                    )
                else:
                    media_ids = [
                        r[0]
                        for r in db.execute(
                            """SELECT media_id FROM chat_announcement_media
                               WHERE group_id=? AND announcement_id=? AND peer_bytes IS NULL""",
                            (gid, aid),
                        )
                    ]
                    db.execute(
                        "DELETE FROM chat_announcements WHERE group_id=? AND id=?",
                        (gid, aid),
                    )
                    if media_ids:
                        chat_recall.retire_media(db, media_ids)
            db.execute(
                "INSERT INTO chat_announcement_operations VALUES (?,?,?,?,?,?)",
                (*key, digest, aid),
            )
            record_change(db, gid, aid, cmd.action, now)
        if cmd.action == "delete":
            result = contract.AnnouncementRemoved(announcement_id=aid)
        else:
            result = contract.AnnouncementDetail(
                announcement=project(db, selected(db, gid, aid))
            )
    if cmd.action in ("update", "delete"):
        collect_committed(path, media_root)
    return result


def image_chunk(path, media_root, local, body):
    gid = body.group.group_id
    with connection(path) as db:
        _require_grant(db, local, gid, body.viewer)
        row = db.execute(
            """SELECT metadata, peer_bytes IS NOT NULL AS peer,
                      substr(peer_bytes,?,?) AS bytes, length(peer_bytes) AS size
               FROM chat_announcement_media WHERE (group_id,announcement_id,media_id)=(?,?,?)""",
            (body.offset + 1, CHUNK_BYTES, gid, body.announcement_id, body.media_id),
        ).fetchone()
        if row is None or row["peer"]:
            return chunk_from_upload(row, body.offset)
        media = Media.model_validate_json(row["metadata"])
        try:
            with (media_root / media.media_id).open("rb") as stream:
                stream.seek(body.offset)
                data = stream.read(CHUNK_BYTES)
        except FileNotFoundError:
            fail(503, "media_unavailable")
        return chunk_from_upload(
            {"metadata": row["metadata"], "bytes": data, "size": media.byte_size},
            body.offset,
        )


def client_command(chat, media, actor, group, command):
    local, remote = actor.user.instance_id, group.instance_id
    path = chat.federation.database
    body = contract.PeerAnnouncementRequest(
        group=group, viewer=actor.user, command=command
    )
    if local == remote:
        return execute(
            path, chat.group.media_root, local, body, "local", chat.federation.clock
        )
    generation = chat.federation.store.generation(remote)
    staged = []
    if getattr(command, "image_ids", None):
        access = media.directory.group_access(actor, group)
        access.require_send()
        with connection(path) as db:
            for mid in command.image_ids:
                if db.execute(
                    """SELECT 1 FROM chat_app_uploads
                       WHERE (viewer_id,group_instance,group_id,id)=(?,?,?,?)""",
                    (actor.user.user_id, remote, group.group_id, mid),
                ).fetchone():
                    staged.append(mid)
        for mid in staged:
            media.outgoing(actor, access, mid)
    result = chat._call(remote, "group-announcements", body, generation=generation)
    if chat.federation.store.generation(remote) != generation:
        fail(409, "pairing_changed")
    if staged:
        with connection(path, write=True) as db:
            db.executemany(
                """DELETE FROM chat_app_uploads
                   WHERE (viewer_id,group_instance,group_id,id,generation)=(?,?,?,?,?)""",
                (
                    (actor.user.user_id, remote, group.group_id, mid, generation)
                    for mid in staged
                ),
            )
    return result


def stage_image(chat, media, actor, group, body):
    local = actor.user.instance_id
    if group.instance_id == local:
        with connection(chat.federation.database) as db:
            _, owner = group_role(db, local, group.group_id, actor.user)
    else:
        access = chat.group_invitation_access(actor.user, group)
        if access.role is None:
            fail(404, "not_found")
        owner = access.role == "owner"
    if not owner:
        fail(403, "forbidden")
    try:
        data = base64.b64decode(body.base64, validate=True)
    except binascii.Error:
        fail(422, "validation_error")
    with io.BytesIO(data) as stream:
        upload = UploadFile(
            stream,
            filename=body.filename,
            headers=Headers({"content-type": body.mime_type}),
        )
        return media.upload(actor, upload, body.conversation.id, None, None)


def client_image_data(chat, actor, group, announcement_id, media_id, variant):
    local, remote = actor.user.instance_id, group.instance_id
    generation = chat.federation.store.generation(remote) if local != remote else None

    def fetch(offset):
        query = contract.PeerAnnouncementImage(
            group=group,
            viewer=actor.user,
            announcement_id=announcement_id,
            media_id=media_id,
            offset=offset,
        )
        if local == remote:
            chunk = image_chunk(
                chat.federation.database, chat.group.media_root, local, query
            )
        else:
            chunk = chat._call(
                remote, "group-announcement-image", query, generation=generation
            )
        check_chunk(query, chunk)
        return chunk

    metadata, data = collect_chunks(fetch)
    if local != remote and chat.federation.store.generation(remote) != generation:
        fail(409, "pairing_changed")
    mime = metadata["mime_type"]
    if variant == "thumb":
        data, mime = encode_stream(io.BytesIO(data)), THUMB_MIME
    return mime, data


def client_image(chat, actor, group, announcement_id, media_id, variant):
    mime, data = client_image_data(
        chat, actor, group, announcement_id, media_id, variant
    )
    return Response(
        data,
        media_type=mime,
        headers={
            "Cache-Control": "private, no-store",
            "X-Content-Type-Options": "nosniff",
        },
    )
