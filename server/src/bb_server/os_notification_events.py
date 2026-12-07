"""Publish recipient-addressed OS notification changes in the business write."""

from . import space_queries
from .chat_store import next_event_id


def publish(db, account, source, notice_id, action, timestamp):
    event_id = next_event_id(db)
    db.execute(
        """INSERT INTO os_notification_events VALUES (?,?,?,?,?,?,?,?)
           ON CONFLICT(account,source,notice_id) DO UPDATE SET event_id=excluded.event_id,
               action=excluded.action, occurred_at=excluded.occurred_at,
               first_event_id=CASE WHEN excluded.action='show' THEN excluded.event_id ELSE first_event_id END,
               first_occurred_at=CASE WHEN excluded.action='show' THEN excluded.occurred_at ELSE first_occurred_at END""",
        (event_id, account, source, notice_id, action, timestamp, event_id, timestamp),
    )


def project(db, row, account, local, pairs, after):
    source = row["source"]
    notice_id = row["notice_id"]
    item = {
        "notice_id": notice_id,
        "revision": row["event_id"],
        "action": row["action"],
    }
    if item["action"] == "update" and after < row["first_event_id"]:
        # A subscriber that has not seen the original still gets one alert.
        item.update(action="show", occurred_at=row["first_occurred_at"])
    if source == "enrollment":
        notice = db.execute(
            """SELECT n.*,m.group_instance,m.group_id,g.status AS group_status
               FROM bb_notices n LEFT JOIN chat_app_enrollment m ON m.notice_id=n.id
               LEFT JOIN chat_groups g ON g.conversation_id=n.enrollment_target
               WHERE n.id=? AND n.recipient=?""",
            (notice_id, account),
        ).fetchone()
        state = notice["enrollment_decision"] or notice["state"]
        if notice["is_read"]:
            state = "read"
        if notice["group_status"] == "dissolved" or (
            notice["group_instance"]
            and notice["group_instance"] != local
            and (
                notice["group_instance"] not in pairs
                or db.execute(
                    """SELECT 1 FROM federation_dissolved_groups
                   WHERE (instance_id,group_id)=(?,?)""",
                    (notice["group_instance"], notice["group_id"]),
                ).fetchone()
            )
        ):
            state = "invalidated"
        return {
            **item,
            "type": "group.enrollment_notice",
            "request_id": notice["enrollment_request_id"],
            "kind": notice["kind"],
            "state": state,
            "action": item["action"]
            if state in ("pending", "accepted", "rejected")
            else "cancel",
            "target": {"type": "group", "id": notice["enrollment_target"]},
        }

    if source == "remote_space":
        notice = db.execute(
            "SELECT * FROM space_remote_notices WHERE notice_id=? AND account=?",
            (notice_id, account),
        ).fetchone()
        instance = notice["instance_id"]
        active = (
            item["action"] != "cancel"
            and notice["active"]
            and pairs.get(instance) == notice["generation"]
        )
        post_ref = {"instance_id": instance, "post_id": notice["post_id"]}
        return {
            **item,
            "type": "space.interaction_notice",
            "interaction_kind": notice["kind"],
            "action": item["action"] if active else "cancel",
            "post_ref": post_ref if active else None,
            "comment_ref": {**post_ref, "comment_id": notice["comment_id"]}
            if active and notice["comment_id"]
            else None,
            "actor_ref": None,
        }

    if source == "follow":
        notice = db.execute(
            "SELECT * FROM space_follow_notifications WHERE id=? AND recipient=?",
            (notice_id, account),
        ).fetchone()
        actor = notice["actor_instance"]
        active = notice["active"]
        if actor:
            active = (
                active
                and pairs.get(actor) == notice["generation"]
                and not db.execute(
                    "SELECT 1 FROM federation_retired_users WHERE instance_id=? AND user_id=?",
                    (actor, notice["actor_id"]),
                ).fetchone()
            )
        else:
            active = (
                active
                and db.execute(
                    "SELECT 1 FROM users WHERE federation_id=? AND deleted_at IS NULL",
                    (notice["actor_id"],),
                ).fetchone()
            )
        return {
            **item,
            "type": "space.interaction_notice",
            "interaction_kind": "follow",
            "action": item["action"] if active else "cancel",
            "post_ref": None,
            "comment_ref": None,
            "actor_ref": {"instance_id": actor or local, "user_id": notice["actor_id"]}
            if active
            else None,
        }

    notice = db.execute(
        "SELECT * FROM space_notifications WHERE id=? AND recipient=?",
        (notice_id, account),
    ).fetchone()
    live = item["action"] != "cancel" and notice["ack_version"] < notice["version"]
    if live:
        detail = space_queries.notification(db, notice, local)
        live = detail["accessible"] and (
            notice["kind"] != "like" or detail["actor_count"] > 0
        )
    return {
        **item,
        "type": "space.interaction_notice",
        "interaction_kind": notice["kind"],
        "action": item["action"] if live else "cancel",
        "post_ref": {"instance_id": local, "post_id": notice["target_post_id"]}
        if live
        else None,
        "comment_ref": {
            "instance_id": local,
            "post_id": notice["post_id"],
            "comment_id": notice["comment_id"],
        }
        if live and notice["comment_id"]
        else None,
        "actor_ref": None,
    }
