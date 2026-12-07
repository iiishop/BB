"""Serialized business writes and durable invalidation receipts in one database."""

import hashlib
import json
import re
import uuid
from datetime import UTC, datetime
from pathlib import PurePosixPath

from . import os_notification_events, space_media
from .chat_store import next_event_id
from .space_queries import (
    can_view,
    fail,
    follow_state,
    interaction_account,
    live_post,
    own_draft,
)


def now(clock):
    return (
        datetime.fromtimestamp(clock(), UTC)
        .isoformat(timespec="microseconds")
        .replace("+00:00", "Z")
    )


def set_follow(db, account, body, timestamp):
    prior = follow_state(db, account, body.target_account)
    if account == body.target_account:
        fail(422, "validation_error")
    if prior["following"] != body.following:
        if body.following:
            db.execute(
                "INSERT INTO space_follows VALUES (?,?)", (account, body.target_account)
            )
        else:
            db.execute(
                "DELETE FROM space_follows WHERE account=? AND target_account=?",
                (account, body.target_account),
            )
            db.execute(
                """INSERT INTO space_events(recipient,type,post_id,occurred_at)
                   SELECT ?, 'post.access_revoked', id, ? FROM space_posts
                   WHERE author=? AND deleted=0 AND visibility='followers'""",
                (account, timestamp, body.target_account),
            )
        db.execute(
            "INSERT INTO space_follow_versions VALUES (?,1) "
            "ON CONFLICT(account) DO UPDATE SET revision=revision+1",
            (account,),
        )
        event(db, timestamp, "follow.changed", recipient=account)
        actor = db.execute(
            "SELECT federation_id FROM users WHERE account=?", (account,)
        ).fetchone()[0]
        follow_notification(
            db, timestamp, body.target_account, "", actor, "local", body.following
        )
        if not body.following:
            for row in db.execute(
                """SELECT n.id FROM space_notifications n JOIN space_posts p
                   ON p.id IN (n.post_id,n.target_post_id)
                   WHERE n.recipient=? AND p.author=? AND p.visibility='followers'""",
                (account, body.target_account),
            ).fetchall():
                os_notification_events.publish(
                    db, account, "space", row["id"], "cancel", timestamp
                )
    return {"target_account": body.target_account, "following": body.following}


def follow_notification(
    db, timestamp, recipient, instance, actor, generation, following
):
    row = db.execute(
        """INSERT INTO space_follow_notifications VALUES (?,?,?,?,?,?)
           ON CONFLICT(recipient,actor_instance,actor_id) DO UPDATE SET
              generation=excluded.generation, active=excluded.active
           RETURNING id""",
        (uuid.uuid4().hex, recipient, instance, actor, generation, following),
    ).fetchone()
    os_notification_events.publish(
        db, recipient, "follow", row["id"], "show" if following else "cancel", timestamp
    )


def event(
    db,
    timestamp,
    kind,
    *,
    recipient=None,
    post_id=None,
    comment_id=None,
    notification_id=None,
    notification_action=None,
):
    db.execute(
        "INSERT INTO space_events(recipient,type,post_id,comment_id,notification_id,occurred_at) VALUES (?,?,?,?,?,?)",
        (recipient, kind, post_id, comment_id, notification_id, timestamp),
    )
    if notification_action:
        os_notification_events.publish(
            db, recipient, "space", notification_id, notification_action, timestamp
        )


def post_event(db, timestamp, post, kind="post.changed", comment_id=None):
    if kind in ("post.deleted", "comment.deleted"):
        cancel_notifications(db, timestamp, post["id"], comment_id)
    visibility = post["visibility"]
    if visibility == "public":
        event(db, timestamp, kind, post_id=post["id"], comment_id=comment_id)
        return
    event(
        db,
        timestamp,
        kind,
        recipient=post["author"],
        post_id=post["id"],
        comment_id=comment_id,
    )
    if visibility == "followers":
        db.execute(
            """INSERT INTO space_events(recipient,type,post_id,comment_id,occurred_at)
               SELECT account, ?, ?, ?, ? FROM space_follows WHERE target_account=?""",
            (kind, post["id"], comment_id, timestamp, post["author"]),
        )


def cancel_notifications(
    db, timestamp, post_id, comment_id=None, *, restricted_only=False
):
    if comment_id is None:
        predicate = "post_id=? OR target_post_id=?"
        args = (post_id, post_id)
    else:
        predicate = "comment_id=?"
        args = (comment_id,)
    for row in db.execute(
        "SELECT id,recipient FROM space_notifications WHERE " + predicate, args
    ).fetchall():
        if restricted_only:
            post = db.execute(
                "SELECT * FROM space_posts WHERE id=?", (post_id,)
            ).fetchone()
            if can_view(db, post, row["recipient"]):
                continue
        os_notification_events.publish(
            db, row["recipient"], "space", row["id"], "cancel", timestamp
        )

    if comment_id is None and not restricted_only:
        for row in db.execute(
            "SELECT notice_id,account FROM space_remote_notices WHERE original_post_id=?",
            (post_id,),
        ).fetchall():
            os_notification_events.publish(
                db,
                row["account"],
                "remote_space",
                row["notice_id"],
                "cancel",
                timestamp,
            )
    if comment_id is None:
        _refresh_peer_notices(db, timestamp, post_id)
    else:
        rows = db.execute(
            "SELECT id FROM space_peer_notices WHERE kind='reply' AND (id=? OR parent_id=?)",
            (comment_id, comment_id),
        ).fetchall()
        _advance_peer_notices(db, timestamp, rows)


def _refresh_peer_notices(db, timestamp, post_id):
    rows = db.execute(
        "SELECT id FROM space_peer_notices WHERE post_id=?", (post_id,)
    ).fetchall()
    _advance_peer_notices(db, timestamp, rows)


def _advance_peer_notices(db, timestamp, rows):
    for (notice_id,) in rows:
        db.execute(
            "UPDATE space_peer_notices SET sequence=?,occurred_at=? WHERE id=?",
            (next_event_id(db), timestamp, notice_id),
        )


def visibility_events(db, timestamp, post, new_visibility):
    order = ("private", "followers", "public")
    previous = post["visibility"]
    if order.index(new_visibility) < order.index(previous):
        cancel_notifications(db, timestamp, post["id"], restricted_only=True)
        db.execute(
            """INSERT INTO space_events(recipient,type,post_id,occurred_at)
               SELECT u.account, 'post.access_revoked', ?, ? FROM users u
               LEFT JOIN space_follows f ON f.account=u.account AND f.target_account=?
               WHERE u.deleted_at IS NULL AND u.account<>?
                 AND (?='public' OR f.account IS NOT NULL)
                 AND (?='private' OR f.account IS NULL)""",
            (
                post["id"],
                timestamp,
                post["author"],
                post["author"],
                previous,
                new_visibility,
            ),
        )
    post_event(db, timestamp, {**dict(post), "visibility": new_visibility})
    for repost in db.execute(
        "SELECT * FROM space_posts WHERE reference_id=? AND deleted=0", (post["id"],)
    ):
        post_event(db, timestamp, repost)


def notify(
    db,
    timestamp,
    kind,
    actor,
    recipient,
    post_id,
    *,
    comment_id=None,
    target_post_id=None,
    remote_actor=None,
    actor_name=None,
):
    if recipient is None or actor == recipient:
        return
    for target_id in {post_id, target_post_id or post_id}:
        target = db.execute(
            "SELECT * FROM space_posts WHERE id=?", (target_id,)
        ).fetchone()
        if target is not None and not can_view(db, target, recipient):
            return
    target_post_id = target_post_id or post_id
    actor_instance, actor_user_id = remote_actor or (None, None)
    nid = uuid.uuid4().hex
    row = None
    if kind == "like":
        row = db.execute(
            "SELECT id FROM space_notifications WHERE kind='like' AND post_id=? AND recipient=?",
            (post_id, recipient),
        ).fetchone()
        if row:
            nid = row[0]
            db.execute(
                "UPDATE space_notifications SET version=version+1 WHERE id=?", (nid,)
            )
    if row is None:
        db.execute(
            """INSERT INTO space_notifications(
                 id,recipient,kind,post_id,comment_id,target_post_id,actor,version,created_at,
                 actor_instance,actor_user_id,actor_name
               ) VALUES (?,?,?,?,?,?,?,1,?,?,?,?)""",
            (
                nid,
                recipient,
                kind,
                post_id,
                comment_id,
                target_post_id,
                actor,
                timestamp,
                actor_instance,
                actor_user_id,
                actor_name,
            ),
        )
    event(
        db,
        timestamp,
        "notification.changed",
        recipient=recipient,
        post_id=post_id,
        notification_id=nid,
        notification_action="show" if row is None else "update",
    )


def comment_notification(
    db,
    timestamp,
    local,
    post,
    comment_id,
    parent,
    actor,
    *,
    remote_actor=None,
    actor_name=None,
):
    if parent and parent["instance_id"] and parent["instance_id"] != local:
        recipient = (parent["instance_id"], parent["user_id"])
        if remote_actor != recipient:
            peer_notice(
                db,
                timestamp,
                "reply",
                comment_id,
                post["id"],
                recipient,
                parent_id=parent["id"],
            )
        return
    recipient = interaction_account(db, parent, local) if parent else post["author"]
    notify(
        db,
        timestamp,
        "reply" if parent else "comment",
        actor,
        recipient,
        post["id"],
        comment_id=comment_id,
        remote_actor=remote_actor,
        actor_name=actor_name,
    )


def peer_notice(
    db,
    timestamp,
    kind,
    notice_id,
    post_id,
    recipient,
    *,
    parent_id=None,
    original_post_id=None,
):
    db.execute(
        "INSERT INTO space_peer_notices VALUES (?,?,?,?,?,?,?,?,?)",
        (
            notice_id,
            kind,
            post_id,
            parent_id,
            original_post_id,
            *recipient,
            next_event_id(db),
            timestamp,
        ),
    )


def like_changed(db, timestamp, post, actor, *, new, remote_actor=None):
    if new:
        notify(
            db,
            timestamp,
            "like",
            actor,
            post["author"],
            post["id"],
            remote_actor=remote_actor,
        )
    elif actor != post["author"]:
        notice = db.execute(
            "SELECT id FROM space_notifications WHERE kind='like' AND post_id=? AND recipient=?",
            (post["id"], post["author"]),
        ).fetchone()
        if notice:
            event(
                db,
                timestamp,
                "notification.changed",
                recipient=post["author"],
                post_id=post["id"],
                notification_id=notice["id"],
                notification_action="update",
            )
    post_event(db, timestamp, post)


def set_like(db, timestamp, post, account, liked):
    prior = db.execute(
        "SELECT active FROM space_likes WHERE post_id=? AND account=?",
        (post["id"], account),
    ).fetchone()
    if bool(prior and prior[0]) == liked:
        return
    db.execute(
        """INSERT INTO space_likes VALUES (?,?,?)
           ON CONFLICT(post_id,account) DO UPDATE SET active=excluded.active""",
        (post["id"], account, int(liked)),
    )
    like_changed(db, timestamp, post, account, new=liked and prior is None)


def comment_parent(db, post_id, parent_id):
    if parent_id is None:
        return None
    parent = db.execute(
        "SELECT * FROM space_comment_rows WHERE id=? AND post_id=? AND deleted=0",
        (parent_id, post_id),
    ).fetchone()
    if parent is None:
        fail(404, "not_found")
    return parent


def editable(db, account, body):
    draft = own_draft(db, account, body.draft_id)
    if draft["state"] != "draft":
        fail(409, "invalid_state")
    if draft["version"] != body.expected_version:
        fail(409, "version_conflict")
    return draft


def source(db, account, reference_id):
    if reference_id is not None:
        row = db.execute(
            "SELECT * FROM space_posts WHERE id=? AND deleted=0", (reference_id,)
        ).fetchone()
        if row is None or not can_view(db, row, account):
            fail(409, "source_deleted")
        if row["visibility"] != "public" and row["author"] != account:
            fail(409, "source_unavailable")
        return row
    return None


def mutate(db, directory, account, action, body, timestamp, upload=None, *, instance):
    """No network/filesystem side effect is replayed after a receipt is found."""
    payload = body.model_dump()
    # Preserve the fingerprints of existing public draft mutations.
    if action == "create_draft" and payload["visibility"] == "public":
        del payload["visibility"]
    if action == "update_draft" and payload["visibility"] is None:
        del payload["visibility"]
    digest = hashlib.sha256(
        json.dumps(
            [action, payload],
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode()
    ).hexdigest()
    previous = db.execute(
        "SELECT * FROM space_operations WHERE account=? AND operation_id=?",
        (account, body.operation_id),
    ).fetchone()
    if previous:
        if previous["request_hash"] != digest:
            fail(409, "idempotency_conflict")
        return {
            "operation_id": body.operation_id,
            "status": "succeeded",
            "action": action,
            "resource_id": previous["resource_id"],
            "resource_version": previous["resource_version"],
        }
    resource_id, version = None, None
    if action == "create_draft":
        source(db, account, body.reference_id)
        resource_id, version = uuid.uuid4().hex, 1
        db.execute(
            "INSERT INTO space_drafts VALUES (?,?,?,?,?,?,?,?,?)",
            (
                resource_id,
                account,
                timestamp,
                1,
                "draft",
                body.text,
                body.reference_id,
                None,
                body.visibility,
            ),
        )
        event(db, timestamp, "draft.changed", recipient=account)
    elif action in ("update_draft", "add_image", "publish_draft", "delete_draft"):
        draft = editable(db, account, body)
        resource_id, version = draft["id"], draft["version"] + 1
        if action == "update_draft":
            source(db, account, body.reference_id)
            owned = {
                r[0]
                for r in db.execute(
                    "SELECT id FROM space_images WHERE draft_id=?", (draft["id"],)
                )
            }
            if not set(body.image_ids) <= owned:
                fail(422, "attachments_not_ready")
            space_media.release(db, "draft_id", draft["id"], body.image_ids)
            for position, mid in enumerate(body.image_ids):
                db.execute(
                    "UPDATE space_images SET position=? WHERE id=?", (position, mid)
                )
            db.execute(
                "UPDATE space_drafts SET text=?,reference_id=?,visibility=coalesce(?,visibility) WHERE id=?",
                (body.text, body.reference_id, body.visibility, draft["id"]),
            )
        elif action == "add_image":
            data, mime, blob = upload
            space_media.store(directory, data, blob)
            resource_id = uuid.uuid4().hex
            position = db.execute(
                "SELECT coalesce(max(position),-1)+1 FROM space_images WHERE draft_id=?",
                (draft["id"],),
            ).fetchone()[0]
            filename = (
                re.sub(
                    r"[\x00-\x1f\x7f]",
                    "_",
                    PurePosixPath(body.filename.replace("\\", "/")).name,
                )
                or "image"
            )
            db.execute(
                "INSERT INTO space_images VALUES (?,?,?,?,?,?,?,?)",
                (
                    resource_id,
                    blob,
                    filename,
                    mime,
                    len(data),
                    draft["id"],
                    None,
                    position,
                ),
            )
        elif action == "publish_draft":
            ref = source(db, account, draft["reference_id"])
            rows = db.execute(
                "SELECT blob FROM space_images WHERE draft_id=?", (draft["id"],)
            ).fetchall()
            if any(not (directory / r[0]).is_file() for r in rows):
                fail(422, "attachments_not_ready")
            if not draft["text"].strip() and not rows and ref is None:
                fail(422, "validation_error")
            resource_id = uuid.uuid4().hex
            db.execute(
                """INSERT INTO space_posts(id,author,created_at,text,reference_id,seq,visibility)
                   VALUES (?,?,?,?,?,(SELECT coalesce(max(seq),0)+1 FROM space_posts),?)""",
                (
                    resource_id,
                    account,
                    timestamp,
                    draft["text"],
                    draft["reference_id"],
                    draft["visibility"],
                ),
            )
            db.execute(
                "UPDATE space_images SET post_id=?,draft_id=NULL WHERE draft_id=?",
                (resource_id, draft["id"]),
            )
            db.execute(
                "UPDATE space_drafts SET state='published',text='',reference_id=NULL,post_id=? WHERE id=?",
                (resource_id, draft["id"]),
            )
            post_event(
                db,
                timestamp,
                {
                    "id": resource_id,
                    "author": account,
                    "visibility": draft["visibility"],
                },
            )
            if ref:
                notify(
                    db,
                    timestamp,
                    "repost",
                    account,
                    ref["author"],
                    ref["id"],
                    target_post_id=resource_id,
                )
                post_event(db, timestamp, ref)
        else:
            space_media.release(db, "draft_id", draft["id"])
            db.execute(
                "UPDATE space_drafts SET state='deleted',text='',reference_id=NULL WHERE id=?",
                (draft["id"],),
            )
        db.execute(
            "UPDATE space_drafts SET version=? WHERE id=?", (version, draft["id"])
        )
        event(db, timestamp, "draft.changed", recipient=account)
    elif action == "update_post_visibility":
        post = live_post(db, body.post_id, account)
        if post["author"] != account:
            fail(403, "forbidden")
        if post["version"] != body.expected_version:
            fail(409, "version_conflict")
        resource_id, version = post["id"], post["version"]
        if post["visibility"] != body.visibility:
            version += 1
            db.execute(
                "UPDATE space_posts SET visibility=?,version=? WHERE id=?",
                (body.visibility, version, resource_id),
            )
            visibility_events(db, timestamp, post, body.visibility)
    elif action == "delete_post":
        post = live_post(db, body.post_id, account)
        if post["author"] != account:
            fail(403, "forbidden")
        resource_id = post["id"]
        space_media.release(db, "post_id", post["id"])
        for table in (
            "space_comments",
            "space_likes",
            "space_reads",
            "space_visits",
            "space_visitors",
        ):
            db.execute(f"DELETE FROM {table} WHERE post_id=?", (post["id"],))
        db.execute("UPDATE space_posts SET deleted=1,text='' WHERE id=?", (post["id"],))
        post_event(db, timestamp, post, "post.deleted")
        # Source's repost count changed; existing references resolve tombstones.
        if post["reference_id"]:
            ref = db.execute(
                "SELECT * FROM space_posts WHERE id=? AND deleted=0",
                (post["reference_id"],),
            ).fetchone()
            if ref:
                post_event(db, timestamp, ref)
    elif action == "set_like":
        post = live_post(db, body.post_id, account)
        resource_id = post["id"]
        set_like(db, timestamp, post, account, body.liked)
    elif action == "create_comment":
        post = live_post(db, body.post_id, account)
        parent = comment_parent(db, post["id"], body.reply_to_id)
        resource_id = uuid.uuid4().hex
        db.execute(
            "INSERT INTO space_comments VALUES (?,?,?,?,?,?,?,0)",
            (
                resource_id,
                post["id"],
                account,
                timestamp,
                body.text,
                parent["root_id"] if parent else resource_id,
                body.reply_to_id,
            ),
        )
        comment_notification(
            db, timestamp, instance, post, resource_id, parent, account
        )
        post_event(db, timestamp, post)
    elif action == "delete_comment":
        comment = db.execute(
            "SELECT * FROM space_comment_rows WHERE id=? AND deleted=0",
            (body.comment_id,),
        ).fetchone()
        if comment is None:
            fail(404, "not_found")
        post = live_post(db, comment["post_id"], account)
        if interaction_account(db, comment, instance) != account:
            fail(403, "forbidden")
        resource_id = comment["id"]
        if comment["instance_id"] is None:
            db.execute(
                "UPDATE space_comments SET deleted=1,text=NULL WHERE id=?",
                (resource_id,),
            )
        else:
            db.execute(
                "UPDATE space_federation_comments SET deleted=1,text='' WHERE id=?",
                (resource_id,),
            )
        post_event(
            db,
            timestamp,
            post,
            "comment.deleted",
            comment_id=comment["id"],
        )
    elif action == "mark_read":
        for pid in set(body.post_ids):
            live_post(db, pid, account)
            if db.execute(
                "INSERT OR IGNORE INTO space_reads VALUES (?,?)", (pid, account)
            ).rowcount:
                event(db, timestamp, "read.changed", recipient=account, post_id=pid)
    elif action == "ack_notifications":
        for item in body.items:
            row = db.execute(
                "SELECT * FROM space_notifications WHERE id=? AND recipient=?",
                (item.notification_id, account),
            ).fetchone()
            if row is None:
                fail(404, "not_found")
            if item.version > row["version"]:
                fail(409, "version_conflict")
            if item.version > row["ack_version"]:
                db.execute(
                    "UPDATE space_notifications SET ack_version=? WHERE id=?",
                    (item.version, row["id"]),
                )
                event(
                    db,
                    timestamp,
                    "notification.changed",
                    recipient=account,
                    notification_id=row["id"],
                    post_id=row["post_id"],
                )
    else:
        raise AssertionError("unhandled space mutation")
    db.execute(
        "INSERT INTO space_operations VALUES (?,?,?,?,?,?)",
        (account, body.operation_id, digest, action, resource_id, version),
    )
    return {
        "operation_id": body.operation_id,
        "status": "succeeded",
        "action": action,
        "resource_id": resource_id,
        "resource_version": version,
    }


def visit(db, account, body, timestamp):
    post = live_post(db, body.post_id, account)
    prior = db.execute(
        "SELECT post_id FROM space_visits WHERE account=? AND visit_id=?",
        (account, body.visit_id),
    ).fetchone()
    if prior:
        if prior[0] != body.post_id:
            fail(409, "idempotency_conflict")
        return
    db.execute(
        "INSERT INTO space_visits VALUES (?,?,?)",
        (account, body.visit_id, body.post_id),
    )
    db.execute(
        "INSERT INTO space_visitors VALUES (?,?,1,?) ON CONFLICT(post_id,account) DO UPDATE SET count=count+1,last_visited_at=excluded.last_visited_at",
        (body.post_id, account, timestamp),
    )
    post_event(db, timestamp, post)
