"""Reads source files by authenticated message scope. No copies at a relay."""

import base64
import hashlib
from uuid import uuid4

from bb_auth_contract.chat import Media
from bb_auth_contract.federation_media import (
    CHUNK_BYTES,
    MAX_BYTES,
    FederationMediaChunk,
    GroupMediaProgress,
    GroupMediaStaged,
)

from .chat import fail, media_view


def read_chunk(db, directory, body, visible_after):
    row = db.execute(
        """SELECT m.* FROM messages message
           JOIN chat_message_media relation ON relation.message_id=message.id
           JOIN media attached ON attached.id=relation.media_id
           JOIN media m ON m.id=attached.id OR m.id=attached.cover_id
           WHERE message.id=? AND message.conversation_id=? AND message.position>?
           AND m.group_id=message.conversation_id AND m.id=?""",
        (body.message_id, body.group.group_id, visible_after, body.media_id),
    ).fetchone()
    if not row:
        return staged_chunk(db, body, visible_after)
    size = row["size"]
    if body.offset >= size:
        fail(416, "federation_media_range")
    expected = min(CHUNK_BYTES, size - body.offset)
    try:
        with (directory / row["id"]).open("rb") as stream:
            stream.seek(0, 2)
            if stream.tell() != size:
                fail(503, "federation_media_incomplete")
            stream.seek(body.offset)
            contents = stream.read(expected)
    except FileNotFoundError:
        fail(503, "federation_media_unavailable")
    if len(contents) != expected:
        fail(503, "federation_media_incomplete")
    return FederationMediaChunk(
        media=media_view(row),
        offset=body.offset,
        base64=base64.b64encode(contents).decode("ascii"),
        sha256=hashlib.sha256(contents).hexdigest(),
        complete=body.offset + expected == size,
    )


def check_chunk(body, result):
    try:
        contents = base64.b64decode(result.base64, validate=True)
    except ValueError:
        fail(502, "invalid_federation_media")
    end = result.offset + len(contents)
    if (
        result.media.media_id != body.media_id
        or result.offset != body.offset
        or not 0
        < len(contents)
        == min(CHUNK_BYTES, result.media.byte_size - result.offset)
        or result.complete != (end == result.media.byte_size)
        or hashlib.sha256(contents).hexdigest() != result.sha256
    ):
        fail(502, "invalid_federation_media")


def peer_media_row(db, body, mid):
    return db.execute(
        """SELECT rowid,revision,generation,metadata,received,message_id,
                  content_sha256,verified_sha256,upload_revision FROM chat_app_peer_uploads
           WHERE (group_id,user_instance,user_id,id)=(?,?,?,?)""",
        (body.group.group_id, body.viewer.instance_id, body.viewer.user_id, mid),
    ).fetchone()


def decode_group_chunk(body):
    from .chat import MIMES

    media = body.media
    try:
        data = base64.b64decode(body.base64, validate=True)
    except ValueError:
        fail(422, "invalid_upload")
    length = len(data)
    if (
        len(media.media_id) != 32
        or any(c not in "0123456789abcdef" for c in media.media_id)
        or not 0 < media.byte_size <= MAX_BYTES
        or length != min(CHUNK_BYTES, media.byte_size - body.offset)
        or body.offset % CHUNK_BYTES
        or hashlib.sha256(data).hexdigest() != body.sha256
        or MIMES.get(media.mime_type) != media.media_type
        or not 1 <= len(media.filename) <= 200
        or (media.media_type == "video") != bool(media.cover_media_id)
    ):
        fail(422, "invalid_upload")
    return data


def stage_group_chunk(db, body, data, generation, now):
    media = body.media
    length = len(data)
    key = (
        body.group.group_id,
        body.viewer.instance_id,
        body.viewer.user_id,
        media.media_id,
    )
    row = peer_media_row(db, body, media.media_id)
    if row is None:
        if body.offset != 0:
            fail(409, "upload_offset_changed")
        row = db.execute(
            """INSERT INTO chat_app_peer_uploads
               (group_id,user_instance,user_id,id,revision,generation,metadata,bytes,received,uploaded_at,
                content_sha256,upload_revision)
               VALUES (?,?,?,?,?,?,?,zeroblob(?),0,?,?,?)
               RETURNING rowid,received,message_id""",
            (
                *key,
                body.membership_revision,
                generation,
                media.model_dump_json(),
                media.byte_size,
                now,
                body.content_sha256,
                uuid4().hex,
            ),
        ).fetchone()
    elif (
        row["revision"] != body.membership_revision
        or row["generation"] != generation
        or row["content_sha256"] != body.content_sha256
        or Media.model_validate_json(row["metadata"]) != media
    ):
        fail(409, "upload_changed")
    end = body.offset + length
    if end <= row["received"]:
        with db.blobopen(
            "chat_app_peer_uploads", "bytes", row["rowid"], readonly=True
        ) as blob:
            blob.seek(body.offset)
            if blob.read(length) != data:
                fail(409, "upload_changed")
    elif body.offset == row["received"] and row["message_id"] is None:
        with db.blobopen("chat_app_peer_uploads", "bytes", row["rowid"]) as blob:
            blob.seek(body.offset)
            blob.write(data)
        db.execute(
            "UPDATE chat_app_peer_uploads SET received=?,uploaded_at=? WHERE rowid=?",
            (end, now, row["rowid"]),
        )
    else:
        fail(409, "upload_offset_changed")
    return GroupMediaStaged(next_offset=body.offset + length)


def manifest_row(db, body, generation):
    row = peer_media_row(db, body, body.media.media_id)
    if row is not None and (
        row["revision"] != body.membership_revision
        or row["generation"] != generation
        or row["content_sha256"] != body.content_sha256
        or Media.model_validate_json(row["metadata"]) != body.media
    ):
        fail(409, "upload_changed")
    return row


def progress(row):
    return GroupMediaProgress(
        next_offset=row["received"] if row else 0,
        verified=bool(row and row["verified_sha256"]),
    )


def validate_presentation(db, body, grant, generation):
    presentation = body.presentation
    if presentation is None:
        return []
    ids = set()
    for part in presentation.segments:
        if part.type != "media":
            if (
                not part.text
                or len(part.text) > 20_000
                or (
                    part.mention
                    and (
                        part.mention not in body.mentions
                        or not part.text.startswith("@")
                    )
                )
            ):
                fail(422, "validation_error")
            continue
        media = part.media
        row = peer_media_row(db, body, media.media_id)
        if (
            row is None
            or row["revision"] != grant.revision
            or row["generation"] != generation
        ):
            fail(404, "not_found")
        saved = Media.model_validate_json(row["metadata"])
        if (
            row["message_id"] is not None
            or row["received"] != saved.byte_size
            or row["content_sha256"] != row["verified_sha256"]
            or saved != media
            or (presentation.kind == "text") != (media.media_type == "image")
        ):
            fail(422, "invalid_upload")
        ids.add(media.media_id)
        if media.cover_media_id:
            cover = peer_media_row(db, body, media.cover_media_id)
            if (
                cover is None
                or cover["revision"] != grant.revision
                or cover["generation"] != generation
                or cover["message_id"] is not None
            ):
                fail(404, "not_found")
            metadata = Media.model_validate_json(cover["metadata"])
            if (
                cover["received"] != metadata.byte_size
                or cover["content_sha256"] != cover["verified_sha256"]
                or metadata.media_type != "image"
                or (part.cover is not None and metadata != part.cover)
            ):
                fail(422, "invalid_upload")
            ids.add(media.cover_media_id)
    if presentation.kind == "attachment" and (
        len(presentation.segments) != 1 or not ids
    ):
        fail(422, "validation_error")
    return sorted(ids)


def staged_chunk(db, body, visible_after):
    row = db.execute(
        """SELECT u.metadata,substr(u.bytes,?,?) AS bytes,length(u.bytes) AS size
           FROM chat_app_peer_uploads u
           JOIN federation_group_messages m ON m.id=u.message_id
           WHERE u.group_id=? AND m.id=? AND u.id=? AND m.position>?""",
        (
            body.offset + 1,
            CHUNK_BYTES,
            body.group.group_id,
            body.message_id,
            body.media_id,
            visible_after,
        ),
    ).fetchone()
    return chunk_from_upload(row, body.offset)


def media_ids(presentation):
    if presentation:
        yield from segment_media_ids(presentation.segments)


def segment_media_ids(segments):
    for part in segments or ():
        if part.type == "media":
            yield part.media.media_id
            if part.media.cover_media_id:
                yield part.media.cover_media_id


def chunk_from_upload(row, offset):
    from bb_auth_contract.chat import Media

    if row is None:
        fail(404, "not_found")
    data = row["bytes"]
    if not data:
        fail(416, "federation_media_range")
    return FederationMediaChunk(
        media=Media.model_validate_json(row["metadata"]),
        offset=offset,
        base64=base64.b64encode(data).decode("ascii"),
        sha256=hashlib.sha256(data).hexdigest(),
        complete=offset + len(data) == row["size"],
    )
