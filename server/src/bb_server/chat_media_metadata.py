"""Display fields shared by native and federated chat projections."""

import json


def media_view(row):
    result = {
        "media_id": row["id"],
        "media_type": row["kind"],
        "filename": row["filename"],
        "mime_type": row["mime"],
        "byte_size": row["size"],
        "cover_media_id": row["cover_id"],
    }
    if row["width"] is not None:
        result.update(width=row["width"], height=row["height"])
    return result


def image_display(media):
    return {
        key: media[key]
        for key in ("filename", "byte_size", "width", "height")
        if media.get(key) is not None
    }


def project_native_images(db, items):
    images = {}
    for item in items:
        if item.get("status") == "recalled" or item.get("recall_state") == "pending":
            continue
        for part in item.get("content") or ():
            if part["type"] == "image":
                images.setdefault(item["id"], {}).setdefault(
                    part["media_id"], []
                ).append(part)
    if not images:
        return
    for row in db.execute(
        """SELECT item.key AS message_id,m.* FROM json_each(?) item
           JOIN json_each(item.value) part
           JOIN messages msg ON msg.id=item.key
           JOIN chat_conversations c ON c.id=msg.conversation_id
           JOIN media m ON m.id=part.value
           WHERE m.kind='image' AND (
             (m.group_id=c.id AND EXISTS (
               SELECT 1 FROM chat_message_media r WHERE (r.message_id,r.media_id)=(msg.id,m.id)
             )) OR (m.group_id IS NULL AND (
                (m.owner,m.peer)=(c.direct_low,c.direct_high)
                OR (m.peer,m.owner)=(c.direct_low,c.direct_high)
             ))
           )""",
        (json.dumps({mid: list(parts) for mid, parts in images.items()}),),
    ):
        for part in images[row["message_id"]].get(row["id"], ()):
            part.update(image_display(media_view(row)))


def projected_metadata(media, cover, project_id):
    result = media.model_dump()
    result["media_id"] = project_id(media.media_id)
    cover_id = project_id(media.cover_media_id) if media.cover_media_id else None
    result["cover_media_id"] = cover_id
    cover_result = {**cover.model_dump(), "media_id": cover_id} if cover else None
    return result, cover_result


def segment_cover(media, segments):
    if media.cover_media_id:
        return next(
            (
                part.cover
                for part in segments
                if part.type == "media" and part.media == media
            ),
            None,
        )
    return None
