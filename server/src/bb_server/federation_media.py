"""Reads source files by authenticated message scope. No copies at a relay."""

import base64
import hashlib

from bb_auth_contract.federation_media import CHUNK_BYTES, FederationMediaChunk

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
        fail(404, "not_found")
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
