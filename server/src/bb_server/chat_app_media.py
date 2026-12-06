"""Read and cache authorized media carried by a projected group message."""

import base64
import hashlib
import io
import json
import re
from urllib.parse import quote
from uuid import uuid4

from bb_auth_contract.chat import Media
from bb_auth_contract.federation_chat import FederatedGroupMessage
from bb_auth_contract.federation_directory import GroupRef
from bb_auth_contract.federation_media import (
    CHUNK_BYTES,
    FederationMediaSegment,
    GroupMediaManifest,
    GroupMediaQuery,
    GroupMediaStage,
)
from bb_auth_contract.media import THUMB_MIME
from fastapi.responses import Response

from .chat import fail, media_view, readable_media, validated_upload
from .chat_app_direct_media import DirectAppMedia, collect_chunks
from .chat_app_ids import group_address, opaque_id
from .chat_media_metadata import projected_metadata, segment_cover
from .chat_recall_attempts import hidden
from .chat_store import active_membership
from .media_thumbnails import encode_stream
from .storage import connection


class AppMedia:
    def __init__(self, directory, native_upload, native_metadata, native_download):
        self.directory = directory
        self.chat = directory.chat
        self.path = directory.path
        self.direct = DirectAppMedia(directory)
        self.native_upload = native_upload
        self.native_metadata = native_metadata
        self.native_download = native_download

    @staticmethod
    def _id(ref, message_id, source):
        return opaque_id(
            ref.instance_id, ref.group_id + "/" + message_id + "/" + source
        )[:32]

    def project(self, viewer, ref, item, media):
        cover = segment_cover(media, item.segments or ())
        result, display_cover = projected_metadata(
            media, cover, lambda source: self._id(ref, item.id, source)
        )
        if ref.instance_id == viewer.user.instance_id:
            return result
        scope = (viewer.user.user_id, ref.instance_id, ref.group_id, item.position)
        with connection(self.path, write=True) as db:
            if hidden(
                db,
                viewer.account,
                group_address(viewer.user.instance_id, ref),
                item.id,
                self.directory.recovery._generation(ref.instance_id),
            ):
                fail(404, "not_found")
            conditions = """WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)
                              AND json_extract(payload,'$.recall') IS NULL"""
            if db.execute(
                "SELECT 1 FROM federation_group_cache " + conditions, scope
            ).fetchone():
                table = "chat_app_group_media"
            elif db.execute(
                "SELECT 1 FROM chat_app_group_archive " + conditions, scope
            ).fetchone():
                table = "chat_app_archive_media"
            else:
                fail(404, "not_found")
            for id, source_id, metadata in (
                (result["media_id"], media.media_id, result),
                (result["cover_media_id"], media.cover_media_id, display_cover),
            ):
                if id:
                    db.execute(
                        f"""INSERT INTO {table}
                           (id,viewer_id,group_instance,group_id,position,source_id,metadata)
                           VALUES (?,?,?,?,?,?,?)
                           ON CONFLICT(id,viewer_id,group_instance,group_id,position)
                           DO UPDATE SET metadata=excluded.metadata
                           WHERE {table}.metadata='null' AND excluded.metadata!='null'""",
                        (id, *scope, source_id, json.dumps(metadata)),
                    )
        return result

    def _record(self, viewer, mid):
        with connection(self.path) as db:
            row = db.execute(
                """SELECT m.*,c.payload,0 AS archived FROM chat_app_group_media m
                   JOIN federation_group_cache c USING(viewer_id,group_instance,group_id,position)
                   JOIN federation_group_cache_grants g USING(viewer_id,group_instance,group_id)
                   WHERE m.id=? AND m.viewer_id=? AND g.active=1 ORDER BY m.position DESC LIMIT 1""",
                (mid, viewer.user.user_id),
            ).fetchone()
            if row is None:
                row = db.execute(
                    """SELECT m.*,a.payload,1 AS archived FROM chat_app_archive_media m
                       JOIN chat_app_group_archive a USING(viewer_id,group_instance,group_id,position)
                       JOIN federation_group_cache_grants g USING(viewer_id,group_instance,group_id)
                       WHERE m.id=? AND m.viewer_id=? AND g.active=0 ORDER BY m.position DESC LIMIT 1""",
                    (mid, viewer.user.user_id),
                ).fetchone()
            if row is None:
                return None, None
            ref = GroupRef(instance_id=row["group_instance"], group_id=row["group_id"])
            item = FederatedGroupMessage.model_validate_json(row["payload"])
            if item.recall or hidden(
                db,
                viewer.account,
                group_address(viewer.user.instance_id, ref),
                item.id,
                self.directory.recovery._generation(ref.instance_id),
            ):
                fail(404, "not_found")
        access = self.directory.group_access(viewer, ref)
        allowed = (
            ("not_member",) if row["archived"] else ("available", "unpaired", "offline")
        )
        if access.state not in allowed:
            fail(404, "not_found")
        if access.grant is None or row["position"] <= access.grant["visible_after"]:
            fail(404, "not_found")
        return row, ref

    def _fetch(self, viewer, row, ref):
        metadata = json.loads(row["metadata"])
        if row["bytes"] is not None:
            return metadata, row["bytes"]
        if row["archived"]:
            fail(503, "media_unavailable")
        item = FederatedGroupMessage.model_validate_json(row["payload"])

        def fetch(offset):
            return self.chat.group_media(
                viewer.account,
                GroupMediaQuery(
                    group=ref,
                    message_id=item.id,
                    media_id=row["source_id"],
                    offset=offset,
                ),
            )

        fetched, result = collect_chunks(fetch)
        fetched["media_id"] = row["id"]
        if fetched["cover_media_id"]:
            fetched["cover_media_id"] = self._id(
                ref, item.id, fetched["cover_media_id"]
            )
        if metadata and fetched != metadata:
            fail(502, "media_unavailable")
        # Recheck after transport before caching the bytes. The cache row is
        # deleted with the granted message range on revoke/rejoin/dissolution.
        latest, _ = self._record(viewer, row["id"])
        if latest is None or latest["position"] != row["position"]:
            fail(404, "not_found")
        with connection(self.path, write=True) as db:
            if not db.execute(
                """UPDATE chat_app_group_media SET bytes=?,metadata=?
                   WHERE (id,viewer_id,group_instance,group_id,position)=(?,?,?,?,?)""",
                (
                    result,
                    json.dumps(fetched),
                    row["id"],
                    row["viewer_id"],
                    row["group_instance"],
                    row["group_id"],
                    row["position"],
                ),
            ).rowcount:
                fail(404, "not_found")
        return fetched, result

    def metadata(self, account, mid, response):
        viewer = self.directory.viewer(account)
        row, ref = self._record(viewer, mid)
        if row is None:
            home = self._home_record(viewer, mid)
            if home is None:
                direct = self.direct.record(viewer, mid)
                if direct is None:
                    return self.native_metadata(mid, response, {"account": account})
                response.headers["Cache-Control"] = "private, no-store"
                return (
                    json.loads(direct["metadata"])
                    if direct["metadata"]
                    else self.direct.fetch(viewer, direct)[0]
                )
            response.headers["Cache-Control"] = "private, no-store"
            return home[0]
        response.headers["Cache-Control"] = "private, no-store"
        record = json.loads(row["metadata"])
        return record if record is not None else self._fetch(viewer, row, ref)[0]

    def download(self, account, mid, request, variant):
        viewer = self.directory.viewer(account)
        row, ref = self._record(viewer, mid)
        if row is None:
            home = self._home_record(viewer, mid)
            if home is None:
                direct = self.direct.record(viewer, mid)
                if direct is None:
                    return self.native_download(
                        mid, request, variant, {"account": account}
                    )
                home = self.direct.fetch(viewer, direct)
            raw, data = home
        else:
            raw, data = self._fetch(viewer, row, ref)
        metadata = Media.model_validate(raw)
        headers = {
            "Cache-Control": "private, no-store",
            "X-Content-Type-Options": "nosniff",
        }
        if variant == "thumb":
            if metadata.media_type != "image":
                fail(415, "unsupported_media_type")
            data = encode_stream(io.BytesIO(data))
            etag = '"' + hashlib.sha256(data).hexdigest() + '"'
            headers["ETag"] = etag
            if request.headers.get("if-none-match") == etag:
                return Response(status_code=304, headers=headers)
            return Response(data, media_type=THUMB_MIME, headers=headers)
        headers["Content-Disposition"] = "attachment; filename*=UTF-8''" + quote(
            metadata.filename, safe=""
        )
        headers["Accept-Ranges"] = "bytes"
        value = request.headers.get("range")
        if not value:
            return Response(data, media_type=metadata.mime_type, headers=headers)
        match = re.fullmatch(r"bytes=(\d{0,16})-(\d{0,16})", value)
        if match is None or not any(match.groups()):
            return Response(status_code=400, headers=headers)
        first, last = match.groups()
        if first:
            start, end = (
                int(first),
                min(int(last) + 1, len(data)) if last else len(data),
            )
        else:
            start, end = max(0, len(data) - int(last)), len(data)
        if start >= end:
            return Response(
                status_code=416,
                headers={**headers, "Content-Range": f"bytes */{len(data)}"},
            )
        headers["Content-Range"] = f"bytes {start}-{end - 1}/{len(data)}"
        return Response(
            data[start:end],
            media_type=metadata.mime_type,
            status_code=206,
            headers=headers,
        )

    def _home_record(self, viewer, mid):
        local = viewer.user.instance_id
        with connection(self.path) as db:
            db.create_function(
                "project_media_id",
                3,
                lambda group, message, media: opaque_id(
                    local, f"{group}/{message}/{media}"
                )[:32],
                deterministic=True,
            )
            row = db.execute(
                """SELECT u.* FROM chat_app_peer_uploads u
                   JOIN federation_group_messages m ON m.id=u.message_id
                   JOIN chat_group_members cm ON cm.conversation_id=u.group_id
                   JOIN chat_groups g ON g.conversation_id=u.group_id
                   WHERE cm.account=? AND cm.active=1 AND g.status='active'
                   AND m.position>cm.history_through AND project_media_id(u.group_id,m.id,u.id)=?""",
                (viewer.account, mid),
            ).fetchone()
        if row:
            metadata = json.loads(row["metadata"])
            metadata["media_id"] = mid
            if metadata["cover_media_id"]:
                ref = GroupRef(instance_id=local, group_id=row["group_id"])
                metadata["cover_media_id"] = self._id(
                    ref, row["message_id"], metadata["cover_media_id"]
                )
            return metadata, row["bytes"]

    def upload(self, viewer, file, conversation_id, target_account, cover_media_id):
        if (target_account is None) == (conversation_id is None):
            fail(422, "validation_error")
        if not conversation_id or not conversation_id.startswith("group:"):
            return self.native_upload(
                file,
                target_account,
                conversation_id,
                cover_media_id,
                {"account": viewer.account},
            )
        ref = self.directory.resolve_group(viewer, conversation_id)
        access = self.directory.group_access(viewer, ref)
        access.require_send()
        if ref.instance_id == viewer.user.instance_id:
            return self.native_upload(
                file,
                target_account,
                conversation_id,
                cover_media_id,
                {"account": viewer.account},
            )
        kind, mime, filename, data, width, height = validated_upload(file)
        if (kind == "video") != bool(cover_media_id):
            fail(422, "validation_error")
        generation = access.grant["verified_generation"]
        scope = (
            viewer.user.user_id,
            ref.instance_id,
            ref.group_id,
            access.grant["revision"],
            generation,
        )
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
                cover = self._outgoing(db, scope, cover_media_id)
                if Media.model_validate_json(cover["metadata"]).media_type != "image":
                    fail(422, "validation_error")
            db.execute(
                """INSERT INTO chat_app_uploads
                   (id,viewer_id,group_instance,group_id,revision,generation,metadata,bytes,uploaded_at)
                   VALUES (?,?,?,?,?,?,?,?,?)""",
                (
                    metadata.media_id,
                    *scope,
                    metadata.model_dump_json(),
                    data,
                    self.directory.clock(),
                ),
            )
        return metadata

    @staticmethod
    def _outgoing(db, scope, mid):
        row = db.execute(
            """SELECT * FROM chat_app_uploads WHERE
               (viewer_id,group_instance,group_id,revision,generation,id)=(?,?,?,?,?,?)""",
            (*scope, mid),
        ).fetchone()
        if row is None:
            fail(404, "not_found")
        return row

    def outgoing(self, viewer, access, mid):
        ref = access.target
        if access.grant is None:
            with connection(self.path) as db:
                membership = active_membership(db, viewer.account, ref.group_id)
                row = readable_media(db, mid, viewer.account, group_id=ref.group_id)
                metadata = Media.model_validate(media_view(row))
                cover = (
                    Media.model_validate(
                        media_view(
                            readable_media(
                                db,
                                metadata.cover_media_id,
                                viewer.account,
                                group_id=ref.group_id,
                            )
                        )
                    )
                    if metadata.cover_media_id
                    else None
                )
            for media in (cover, metadata):
                if media:
                    data = (self.chat.group.media_root / media.media_id).read_bytes()
                    self._stage(
                        viewer,
                        ref,
                        membership["membership_revision"],
                        "local",
                        media,
                        data,
                    )
            return FederationMediaSegment(
                media=metadata,
                cover=cover if cover and cover.width is not None else None,
            )
        generation = access.grant["verified_generation"]
        revision = access.grant["revision"]
        scope = (
            viewer.user.user_id,
            ref.instance_id,
            ref.group_id,
            revision,
            generation,
        )
        with connection(self.path) as db:
            row = self._outgoing(db, scope, mid)
            metadata = Media.model_validate_json(row["metadata"])
            cover = (
                self._outgoing(db, scope, metadata.cover_media_id)
                if metadata.cover_media_id
                else None
            )
        cover_metadata = Media.model_validate_json(cover["metadata"]) if cover else None
        if cover_metadata:
            self._stage(
                viewer,
                ref,
                revision,
                generation,
                cover_metadata,
                cover["bytes"],
            )
        self._stage(viewer, ref, revision, generation, metadata, row["bytes"])
        return FederationMediaSegment(
            media=metadata,
            cover=cover_metadata
            if cover_metadata and cover_metadata.width is not None
            else None,
        )

    def _stage(self, viewer, ref, revision, generation, metadata, data):
        def call(action, body):
            if generation == "local":
                handler = getattr(self.chat.group, "media_" + action)
                return handler(viewer.user.instance_id, body, generation)
            return self.chat._call(
                ref.instance_id, "group-media-" + action, body, generation=generation
            )

        manifest = GroupMediaManifest(
            group=ref,
            viewer=viewer.user,
            membership_revision=revision,
            media=metadata,
            content_sha256=hashlib.sha256(data).hexdigest(),
        )
        progress = call("status", manifest)
        start = progress.next_offset
        if start > len(data) or (start != len(data) and start % CHUNK_BYTES):
            fail(502, "media_unavailable")
        if progress.verified:
            if start != len(data):
                fail(502, "media_unavailable")
            return
        for offset in range(start, len(data), CHUNK_BYTES):
            chunk = data[offset : offset + CHUNK_BYTES]
            body = GroupMediaStage(
                group=ref,
                viewer=viewer.user,
                membership_revision=revision,
                media=metadata,
                offset=offset,
                base64=base64.b64encode(chunk).decode("ascii"),
                sha256=hashlib.sha256(chunk).hexdigest(),
                content_sha256=manifest.content_sha256,
            )
            result = call("stage", body)
            if result.next_offset != offset + len(chunk):
                fail(502, "media_unavailable")
        completed = call("complete", manifest)
        if not completed.verified or completed.next_offset != len(data):
            fail(502, "media_unavailable")
