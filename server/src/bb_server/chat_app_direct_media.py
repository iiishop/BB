"""Bilateral attachment storage scoped to a confirmed conversation and sender."""

import base64
import json
from uuid import uuid4

from bb_auth_contract import ContractError
from bb_auth_contract.chat import Media, RecallInfo
from bb_auth_contract.federation_chat import DirectMessage
from bb_auth_contract.federation_media import (
    MAX_BYTES,
    FederationMediaSegment,
    PeerDirectMedia,
)

from .chat import fail, validated_upload
from .chat_app_ids import opaque_id
from .chat_media_metadata import projected_metadata, segment_cover
from .chat_recall_attempts import hidden, projected_in_snapshot
from .federation_media import check_chunk
from .storage import connection


def collect_chunks(fetch, *, unavailable="media_unavailable"):
    collected = bytearray()
    expected = None
    while True:
        try:
            chunk = fetch(len(collected))
        except ContractError as error:
            if (
                error.status in (502, 503, 504)
                and error.body["error"]["code"] != "invalid_federation_media"
            ):
                code = (
                    unavailable
                    if error.body["error"]["code"] == "federation_https_unverified"
                    else "media_unavailable"
                )
                fail(503, code)
            raise
        if chunk.media.byte_size > MAX_BYTES:
            fail(413, "payload_too_large")
        if expected is not None and chunk.media != expected:
            fail(502, "media_unavailable")
        expected = chunk.media
        collected.extend(base64.b64decode(chunk.base64, validate=True))
        if chunk.complete:
            return chunk.media.model_dump(), bytes(collected)


class MissingDirectMessage(ContractError):
    def __init__(self):
        super().__init__(404, "not_found", "not_found")


class DirectMessageRecalled(Exception):
    """A recall became visible after the caller selected the message."""

    def __init__(self, info: RecallInfo, fields: dict[str, str]):
        self.info = info
        self.fields = fields


class DirectAppMedia:
    def __init__(self, directory):
        self.chat = directory.chat
        self.path = directory.path
        self.clock = directory.clock

    @staticmethod
    def _id(message, source):
        return opaque_id(message.conversation_id, message.id + "/" + source)[:32]

    def project(self, viewer, item, media):
        cover = segment_cover(
            media, item.presentation.segments if item.presentation else ()
        )
        result, display_cover = projected_metadata(
            media, cover, lambda source: self._id(item, source)
        )
        with connection(self.path, write=True) as db:
            row = db.execute(
                """SELECT json_extract(m.payload,'$.recall') AS recall
                   FROM federation_direct_messages m JOIN federation_direct_sessions s
                   ON s.id=m.session_id WHERE m.session_id=? AND m.id=?
                   AND m.confirmed=1 AND s.local_user_id=?""",
                (item.conversation_id, item.id, viewer.user.user_id),
            ).fetchone()
            if row is None:
                raise MissingDirectMessage()
            if row["recall"] is not None:
                raise DirectMessageRecalled(
                    RecallInfo.model_validate_json(row["recall"]), {}
                )
            info, fields = projected_in_snapshot(
                db, viewer.account, "dm:" + item.conversation_id, item.id
            )
            if info is not None:
                raise DirectMessageRecalled(info, fields)
            for id, source, metadata in (
                (result["media_id"], media.media_id, result),
                (result["cover_media_id"], media.cover_media_id, display_cover),
            ):
                if id:
                    db.execute(
                        """INSERT INTO chat_app_dm_media
                           (id,session_id,message_id,source_id,metadata) VALUES (?,?,?,?,?)
                           ON CONFLICT(id,session_id) DO UPDATE SET metadata=excluded.metadata
                           WHERE chat_app_dm_media.metadata IS NULL
                             AND excluded.metadata IS NOT NULL""",
                        (
                            id,
                            item.conversation_id,
                            item.id,
                            source,
                            json.dumps(metadata) if metadata is not None else None,
                        ),
                    )
        return result

    def record(self, viewer, mid):
        with connection(self.path) as db:
            row = db.execute(
                """SELECT d.*,m.payload FROM chat_app_dm_media d
                   JOIN federation_direct_messages m ON m.id=d.message_id
                   JOIN federation_direct_sessions s ON s.id=d.session_id
                   WHERE s.local_user_id=? AND m.confirmed=1 AND d.id=?
                   AND json_extract(m.payload,'$.recall') IS NULL""",
                (viewer.user.user_id, mid),
            ).fetchone()
            if row and hidden(
                db, viewer.account, "dm:" + row["session_id"], row["message_id"]
            ):
                fail(404, "not_found")
            return row

    def fetch(self, viewer, row):
        if row["bytes"] is not None:
            return json.loads(row["metadata"]), row["bytes"]
        item = DirectMessage.model_validate_json(row["payload"])
        outgoing = item.sender == viewer.user
        if outgoing:
            with connection(self.path) as db:
                source = self._upload_row(
                    db, viewer, item.conversation_id, row["source_id"]
                )
            if source["message_id"] != item.id:
                fail(404, "not_found")
            metadata, data = json.loads(source["metadata"]), source["bytes"]
        else:

            def fetch(offset):
                query = PeerDirectMedia(
                    viewer=viewer.user,
                    conversation_id=item.conversation_id,
                    message_id=item.id,
                    media_id=row["source_id"],
                    offset=offset,
                )
                chunk = self.chat._call(item.sender.instance_id, "direct-media", query)
                check_chunk(query, chunk)
                return chunk

            metadata, data = collect_chunks(fetch, unavailable="sender_server_offline")
        metadata["media_id"] = row["id"]
        cover = metadata["cover_media_id"]
        metadata["cover_media_id"] = self._id(item, cover) if cover else None
        if row["metadata"] and metadata != json.loads(row["metadata"]):
            fail(502, "media_unavailable")
        if not outgoing:
            with connection(self.path, write=True) as db:
                if not db.execute(
                    "UPDATE chat_app_dm_media SET metadata=?, bytes=? WHERE id=? AND session_id=?",
                    (json.dumps(metadata), data, row["id"], row["session_id"]),
                ).rowcount:
                    fail(404, "not_found")
        return metadata, data

    @staticmethod
    def _upload_row(db, viewer, sid, mid):
        row = db.execute(
            "SELECT * FROM chat_app_dm_uploads WHERE id=? AND viewer_id=? AND session_id=?",
            (mid, viewer.user.user_id, sid),
        ).fetchone()
        if row is None:
            fail(404, "not_found")
        return row

    def upload(self, viewer, file, sid, cover_media_id):
        kind, mime, filename, data, width, height = validated_upload(file)
        if (kind == "video") != bool(cover_media_id):
            fail(422, "validation_error")
        metadata = Media(
            media_id=uuid4().hex,
            media_type=kind,
            filename=filename,
            mime_type=mime,
            byte_size=len(data),
            cover_media_id=cover_media_id,
            width=width,
            height=height,
        )
        with connection(self.path, write=True) as db:
            if cover_media_id:
                cover = self._upload_row(db, viewer, sid, cover_media_id)
                if Media.model_validate_json(cover["metadata"]).media_type != "image":
                    fail(422, "validation_error")
            db.execute(
                """INSERT INTO chat_app_dm_uploads
                   (id,viewer_id,session_id,metadata,bytes,uploaded_at) VALUES (?,?,?,?,?,?)""",
                (
                    metadata.media_id,
                    viewer.user.user_id,
                    sid,
                    metadata.model_dump_json(),
                    data,
                    self.clock(),
                ),
            )
        return metadata

    def outgoing(self, viewer, sid, mid):
        with connection(self.path) as db:
            row = self._upload_row(db, viewer, sid, mid)
            if row["message_id"] and hidden(
                db, viewer.account, "dm:" + sid, row["message_id"]
            ):
                fail(404, "not_found")
            media = Media.model_validate_json(row["metadata"])
            cover = None
            if media.cover_media_id:
                saved = self._upload_row(db, viewer, sid, media.cover_media_id)
                cover = Media.model_validate_json(saved["metadata"])
            # Old uploads serialize exactly as before when a send is retried.
            return FederationMediaSegment(
                media=media, cover=cover if cover and cover.width is not None else None
            )
