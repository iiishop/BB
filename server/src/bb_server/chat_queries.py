"""ACL-filtered history, message lookup, context, listing and replay."""

import json
from itertools import pairwise

from bb_auth_contract import ContractError
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.profile import PRESENCE_WINDOW_SECONDS

from . import call_state, os_notification_events
from .avatars import default_version
from .chat_app_ids import projected_group_id
from .chat_media_metadata import project_native_images
from .chat_store import authorize, group_ref, missing
from .storage import FRESH_SESSION, connection


def project_messages(db, account, items, association=False):
    project_native_images(db, items)
    for item in items:
        item.pop("operation_id", None)
    own = {m["id"] for m in items if m.get("sender_account") == account}
    if not association or not own:
        return items
    markers = ",".join("?" for _ in own)
    rows = db.execute(
        f"SELECT message_id, operation_id FROM operations WHERE account=? AND message_id IN ({markers})",
        (account, *own),
    )
    operations = {}
    for row in rows:
        if row["message_id"] in operations:
            raise ContractError(503, "storage_unavailable", "ambiguous association")
        operations[row["message_id"]] = row["operation_id"]
    for item in items:
        if item["id"] in operations:
            item["operation_id"] = operations[item["id"]]
    return items


def find_message(db, account, message_id, association=False):
    row = db.execute(
        "SELECT conversation_id,payload FROM messages WHERE id=?", (message_id,)
    ).fetchone()
    if row is None:
        missing()
    peer = authorize(db, account, row["conversation_id"])
    item = project_messages(db, account, [json.loads(row["payload"])], association)[0]
    return item, row["conversation_id"], peer


def message(path, account, message_id, association=False):
    with connection(path) as db:
        return find_message(db, account, message_id, association)[0]


def select_history(
    db, account, conversation_id, after, before, limit, association=False
):
    if after is not None and before is not None:
        raise ContractError(422, "validation_error", "exclusive history boundaries")
    backward = before is not None
    rows = db.execute(
        "SELECT payload FROM messages WHERE conversation_id=? AND position "
        + ("<? ORDER BY position DESC" if backward else ">? ORDER BY position ASC")
        + " LIMIT ?",
        (conversation_id, before if backward else (after or 0), limit + 1),
    ).fetchall()
    items = [json.loads(row[0]) for row in rows[:limit]]
    project_messages(db, account, items, association)
    if backward:
        items.reverse()
    return {
        "items": items,
        "next_position": (
            items[0 if backward else -1]["position"]
            if items
            else before
            if backward
            else (after or 0)
        ),
        "has_more": len(rows) > limit,
    }


def summary_activity(db, source, parameters, fallback=None):
    """Use committed source payloads. Pending attempts live in a separate store."""
    row = db.execute(
        f"""WITH visible AS ({source})
        SELECT max(json_extract(payload, '$.created_at')) AS created,
               max(json_extract(payload, '$.recall.recalled_at')) AS recalled
        FROM visible""",
        parameters,
    ).fetchone()
    return max(
        (value for value in (row["created"], row["recalled"], fallback) if value),
        default=None,
    )


def summary_candidates(db, source, parameters):
    return db.execute(
        f"SELECT * FROM ({source}) ORDER BY position DESC",
        parameters,
    )


def history(path, account, conversation_id, after, before, limit, association=False):
    with connection(path) as db:
        authorize(db, account, conversation_id)
        return select_history(
            db, account, conversation_id, after, before, limit, association
        )


DIRECT_CONVERSATIONS = """
 SELECT id,direct_high AS peer,last_position,created_at FROM chat_conversations
 WHERE direct_low=:account AND direct_high!=:account
 UNION ALL
 SELECT id,direct_low,last_position,created_at FROM chat_conversations
 WHERE direct_high=:account AND direct_low!=:account
"""
DIRECT_LIST = """
 SELECT d.id,d.peer,u.username AS name,d.last_position,d.created_at,
        NULL AS group_number,NULL AS avatar_version,NULL AS history_through,
        NULL AS membership_revision
 FROM direct d JOIN users u ON u.account=d.peer
"""
GROUP_LIST = """
 SELECT c.id,NULL,g.name,c.last_position,c.created_at,g.group_number,
        g.avatar_version,m.history_through,m.membership_revision
 FROM chat_group_members m JOIN chat_groups g USING(conversation_id)
 JOIN chat_conversations c ON c.id=m.conversation_id
 WHERE m.account=:account AND m.active=1 AND g.status='active'
"""


def conversations(path, account, after, limit, association=False, *, shared=False):
    own = DIRECT_LIST + (" UNION ALL " + GROUP_LIST if shared else "")
    key = "id" if shared else "peer"
    with connection(path) as db:
        rows = db.execute(
            f"""WITH direct AS ({DIRECT_CONVERSATIONS}), own AS ({own}),
            page AS (SELECT * FROM own WHERE {key}>:after ORDER BY {key} LIMIT :limit)
            SELECT page.*,m.payload FROM page LEFT JOIN messages m
            ON m.conversation_id=page.id AND m.position=page.last_position
            ORDER BY page.{key}""",
            {"account": account, "after": after, "limit": limit + 1},
        ).fetchall()
        messages = {}
        for row in rows[:limit]:
            if row["payload"] is not None:
                messages[row["id"]] = json.loads(row["payload"])
        project_messages(db, account, messages.values(), association)
    items = []
    for row in rows[:limit]:
        item = messages.get(row["id"])
        entry = {
            "display_name": row["name"],
            "last_message": item,
            "last_activity_at": item["created_at"] if item else row["created_at"],
            "latest_position": row["last_position"],
        }
        if row["peer"] is not None:
            entry["peer_account"] = row["peer"]
            if shared:
                entry["conversation"] = {"type": "direct", "id": row["id"]}
        else:
            number = row["group_number"]
            entry.update(
                conversation=group_ref(row["id"]),
                group_number=number,
                avatar_url=f"/chat/groups/{number}/avatar",
                avatar_version=row["avatar_version"] or default_version(number),
                history_through=row["history_through"],
                membership_revision=row["membership_revision"],
            )
        items.append(entry)
    return {
        "items": items,
        "next_cursor": rows[limit - 1][key] if len(rows) > limit else None,
    }


def context(path, account, message_id, before_limit, after_limit, association=False):
    with connection(path) as db:
        anchor, conversation_id, peer = find_message(
            db, account, message_id, association
        )
        before = select_history(
            db,
            account,
            conversation_id,
            None,
            anchor["position"],
            before_limit,
            association,
        )
        after = select_history(
            db,
            account,
            conversation_id,
            anchor["position"],
            None,
            after_limit,
            association,
        )
        items = before["items"] + [anchor] + after["items"]
        gaps = []
        gap_count = 0
        for left, right in pairwise(items):
            start, end = left["position"] + 1, right["position"]
            gap_count += max(0, end - start)
            gaps.extend(range(start, min(end, start + 100 - len(gaps))))
    target = (
        {"peer_account": peer} if peer else {"conversation": group_ref(conversation_id)}
    )
    return {
        **target,
        "items": items,
        "anchor_message_id": message_id,
        "range": {
            "start_position": items[0]["position"],
            "end_position": items[-1]["position"],
        },
        "before_has_more": before["has_more"],
        "after_has_more": after["has_more"],
        "missing_positions": gaps,
        "missing_truncated": gap_count > len(gaps),
        "reply_relations": (
            "inline" if any(item.get("reply_to") for item in items) else "unsupported"
        ),
    }


_FRESH_ACCOUNT_SESSIONS = (
    f"FROM sessions s WHERE s.account=a.account AND {FRESH_SESSION}"
)
_ACCOUNT_ONLINE = f"EXISTS(SELECT 1 {_FRESH_ACCOUNT_SESSIONS})"
ACCOUNT_LAST_SEEN = f"(SELECT max(s.last_seen_at) {_FRESH_ACCOUNT_SESSIONS})"


def directory_rows(db, account, after, limit, now, *, conversation_id=None):
    scope = "a.account!=?"
    identity = account
    if conversation_id is not None:
        scope = """EXISTS(SELECT 1 FROM chat_group_members m
            WHERE m.account=a.account AND m.conversation_id=? AND m.active=1)"""
        identity = conversation_id
    return db.execute(
        f"""SELECT a.account,a.username,a.avatar_version,{_ACCOUNT_ONLINE} AS online
        FROM users a WHERE a.deleted_at IS NULL AND {scope} AND a.account>?
        ORDER BY a.account LIMIT ?""",
        (now - PRESENCE_WINDOW_SECONDS, identity, after, limit + 1),
    ).fetchall()


def group_member_counts(db, conversation_id, now):
    row = db.execute(
        f"""SELECT COALESCE(SUM({_ACCOUNT_ONLINE}),0) AS online, COUNT(*) AS total
        FROM chat_group_members a WHERE a.conversation_id=? AND a.active=1""",
        (now - PRESENCE_WINDOW_SECONDS, conversation_id),
    ).fetchone()
    return {"online": row["online"], "total": row["total"]}


def _user_card(row, online):
    account = row["account"]
    return {
        "account": account,
        "username": row["username"],
        "avatar_url": f"/avatars/{account}.png",
        "avatar_version": row["avatar_version"] or default_version(account),
        "presence": "online" if online else "offline",
    }


def user_card(row):
    return _user_card(row, row["online"])


def app_user_card(row, now, *, directory_presence=True):
    last_seen = row["presence_last_seen"]
    card = _user_card(row, last_seen is not None)
    if directory_presence and last_seen is not None:
        remaining = last_seen - (now - PRESENCE_WINDOW_SECONDS)
        card["presence_ttl_seconds"] = min(PRESENCE_WINDOW_SECONDS, int(remaining))
    return card


def latest_direct_message(db, account, peer):
    row = db.execute(
        "SELECT payload FROM messages WHERE conversation_id=? ORDER BY position DESC LIMIT 1",
        (direct_id(account, peer),),
    ).fetchone()
    return project_messages(db, account, [json.loads(row[0])])[0] if row else None


def _space_sources(db, pairs):
    if pairs is not None:
        db.create_function(
            "active_event_source",
            2,
            lambda i, g: int(i in pairs and (g is None or pairs[i] == g)),
            deterministic=True,
        )
        db.create_function(
            "federated_group_address", 2, projected_group_id, deterministic=True
        )


def event_head(
    db,
    account,
    *,
    include_groups,
    include_notice_changes=False,
    include_calls=False,
    pairs=None,
    include_notification_preferences=False,
):
    original = db.execute(
        "SELECT COALESCE(MAX(event_id),0) FROM events WHERE account=?"
        " AND (notification_changed=0 OR ?)"
        + ("" if include_groups else " AND peer IS NOT NULL"),
        (account, include_notice_changes),
    ).fetchone()[0]
    recalled = db.execute(
        "SELECT coalesce(max(event_id),0) FROM chat_recall_events WHERE account=?"
        + ("" if include_groups else " AND conversation_id LIKE 'dm:%'"),
        (account,),
    ).fetchone()[0]
    recall_attempt = db.execute(
        "SELECT coalesce(max(event_id),0) FROM chat_recall_attempt_events WHERE account=?"
        + ("" if include_groups else " AND conversation_id LIKE 'dm:%'"),
        (account,),
    ).fetchone()[0]
    announcement = (
        db.execute(
            "SELECT coalesce(max(event_id),0) FROM chat_announcement_events WHERE account=?",
            (account,),
        ).fetchone()[0]
        if include_groups
        else 0
    )
    calls = (
        db.execute(
            "SELECT coalesce(max(event_id),0) FROM audio_call_events WHERE account=?",
            (account,),
        ).fetchone()[0]
        if include_calls
        else 0
    )
    remote_head = 0
    if pairs is not None:
        _space_sources(db, pairs)
        remote_head = db.execute(
            """SELECT max(
                 (SELECT coalesce(max(event_id),0) FROM space_federation_events WHERE active_event_source(instance_id,generation)),
                 (SELECT coalesce(max(event_id),0) FROM profile_federation_events WHERE active_event_source(instance_id,generation)),
                 (SELECT coalesce(max(event_id),0) FROM federation_account_events WHERE account=?),
                 (SELECT coalesce(max(event_id),0) FROM federation_message_events e
                  JOIN users u ON u.federation_id=e.viewer_id WHERE u.account=?))""",
            (account, account),
        ).fetchone()[0]
    preference_head = (
        db.execute(
            """SELECT max(
                 (SELECT coalesce(max(event_id),0) FROM conversation_notification_events WHERE account=?),
                 (SELECT coalesce(max(event_id),0) FROM os_notification_events WHERE account=?))""",
            (account, account),
        ).fetchone()[0]
        if include_notification_preferences
        else 0
    )
    return max(
        original,
        recalled,
        recall_attempt,
        announcement,
        calls,
        remote_head,
        preference_head,
    )


def event_page(
    path,
    account,
    after,
    limit,
    *,
    include_groups=False,
    include_notice_changes=False,
    call_scope=None,
    pairs=None,
    notification_preferences=None,
    notification_pairs=None,
):
    group_filter = (
        """
        OR e.notification_id IS NOT NULL
        OR (m.membership_revision=e.membership_revision
            AND (e.active=0 OR
                 (m.active=1 AND g.status='active'
                  AND (e.active=1 OR e.position>m.history_through))))
    """
        if include_groups
        else ""
    )
    joins = (
        """
        LEFT JOIN chat_group_members m ON m.conversation_id=e.conversation_id AND m.account=e.account
        LEFT JOIN chat_groups g ON g.conversation_id=e.conversation_id
    """
        if include_groups
        else ""
    )
    recall_filter = "" if include_groups else " AND conversation_id LIKE 'dm:%'"
    announcement_union = (
        """
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,announcement_id,NULL,NULL,conversation_id,NULL,NULL,0,action,NULL,NULL
        FROM chat_announcement_events WHERE account=? AND event_id>?
    """
        if include_groups
        else ""
    )
    preference_union = (
        """
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,
          json_object('type','conversation.notification_preference_changed',
            'conversation',json_object('id',conversation_id,'type',
                 CASE WHEN conversation_id LIKE 'group:%' THEN 'group' ELSE 'direct' END),
            'muted',json(CASE WHEN muted THEN 'true' ELSE 'false' END),'revision',revision)
        FROM conversation_notification_events WHERE account=? AND event_id>?
          AND notification_preference_visible(conversation_id,authority,membership_revision)
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,
            json_object('source',source,'notice_id',notice_id,'action',action,
                        'first_event_id',first_event_id,'first_occurred_at',first_occurred_at)
        FROM os_notification_events WHERE account=? AND event_id>?
        """
        if notification_preferences is not None
        else ""
    )
    federation_union = (
        """
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,
          json_object('type',CASE WHEN public THEN 'space.changed' ELSE 'space.access_revoked' END,
                      'resource',json_object('instance_id',instance_id,'post_id',post_id),'revision',revision)
        FROM space_federation_events WHERE event_id>? AND active_event_source(instance_id,generation)
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,
          json_object('type',kind,'resource',json_object('instance_id',instance_id,'user_id',user_id),'revision',source_seq)
        FROM profile_federation_events WHERE event_id>? AND active_event_source(instance_id,generation)
        UNION ALL
        SELECT event_id,occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,payload
        FROM federation_account_events WHERE account=? AND event_id>?
        UNION ALL
        SELECT e.event_id,e.occurred_at,NULL,0,NULL,NULL,NULL,NULL,NULL,NULL,0,NULL,NULL,
          json_object('type','federation.message_available','message_id',e.message_id,
            'position',e.position,'membership_revision',e.membership_revision,
            'conversation',CASE WHEN e.group_id IS NULL THEN json_object('type','direct','id','dm:'||e.session_id)
              ELSE json_object('type','group','id',federated_group_address(e.instance_id,e.group_id)) END,
            'target_ref',CASE WHEN e.group_id IS NULL THEN json_object('instance_id',e.instance_id,'user_id',e.peer_user_id)
              ELSE json_object('instance_id',e.instance_id,'group_id',e.group_id) END)
        FROM federation_message_events e JOIN users u ON u.federation_id=e.viewer_id
        WHERE u.account=? AND e.event_id>? AND (
          (e.group_id IS NULL AND active_event_source(e.instance_id,NULL) AND EXISTS(
            SELECT 1 FROM federation_direct_messages d WHERE (d.session_id,d.id)=(e.session_id,e.message_id)
              AND d.confirmed=1 AND json_extract(d.payload,'$.recall') IS NULL))
          OR
          (e.group_id IS NOT NULL AND EXISTS(
            SELECT 1 FROM federation_group_cache_grants g JOIN federation_group_cache c
              USING(viewer_id,group_instance,group_id)
            WHERE (g.viewer_id,g.group_instance,g.group_id)=(e.viewer_id,e.instance_id,e.group_id)
              AND g.active AND g.revision=e.membership_revision AND c.position=e.position
              AND active_event_source(g.group_instance,g.verified_generation) AND g.verified_generation IS NOT NULL
              AND json_extract(c.payload,'$.recall') IS NULL))
        )
        """
        if pairs is not None
        else ""
    )
    with connection(path) as db:
        _space_sources(db, pairs)
        if notification_preferences is not None:
            notification_preferences.replay_filter(db, account, notification_pairs)
        rows = db.execute(
            f"""SELECT e.event_id,e.occurred_at,e.notification_id,e.notification_changed,
                       e.message_id,e.position,e.peer,e.conversation_id,e.membership_revision,
                       e.active,0 AS recalled,NULL AS announcement_action,NULL AS recall_error,NULL AS federation_payload
                FROM events e {joins}
                WHERE e.account=? AND e.event_id>? AND (e.notification_changed=0 OR ?)
                  AND (e.peer IS NOT NULL {group_filter})
                  AND NOT EXISTS(SELECT 1 FROM chat_recall_audit r
                                 WHERE r.conversation_id=e.conversation_id AND r.message_id=e.message_id)
                UNION ALL
                SELECT event_id,occurred_at,NULL,0,message_id,NULL,NULL,conversation_id,NULL,NULL,1,NULL,NULL,NULL
                FROM chat_recall_events WHERE account=? AND event_id>? {recall_filter}
                UNION ALL
                SELECT event_id,occurred_at,NULL,0,message_id,NULL,NULL,conversation_id,NULL,NULL,2,NULL,error_code,NULL
                FROM chat_recall_attempt_events WHERE account=? AND event_id>? {recall_filter}
                {announcement_union}
                {federation_union}
                {preference_union}
                ORDER BY event_id LIMIT ?""",
            (
                account,
                after,
                include_notice_changes,
                account,
                after,
                account,
                after,
                *((account, after) if include_groups else ()),
                *(
                    (after, after, account, after, account, after)
                    if pairs is not None
                    else ()
                ),
                *(
                    (account, after, account, after)
                    if notification_preferences is not None
                    else ()
                ),
                limit + 1,
            ),
        ).fetchall()
        call_items = (
            _call_events(db, account, after, limit, call_scope) if call_scope else []
        )
        rows = sorted(
            [*(dict(row) for row in rows), *call_items], key=lambda row: row["event_id"]
        )
        more = len(rows) > limit
        if more:
            cursor = rows[limit - 1]["event_id"]
        else:
            cursor = max(
                after,
                event_head(
                    db,
                    account,
                    include_groups=include_groups,
                    include_notice_changes=include_notice_changes,
                    include_calls=call_scope is not None,
                    pairs=pairs,
                    include_notification_preferences=notification_preferences
                    is not None,
                ),
            )
        if notification_preferences is not None:
            local = notification_preferences.directory.chat._local()
            _project_chat_notification_facts(db, rows[:limit], account, local)
            for row in rows[:limit]:
                if row.get("federation_payload"):
                    payload = json.loads(row["federation_payload"])
                    if "source" in payload:
                        row["projected_notice"] = os_notification_events.project(
                            db,
                            {**row, **payload},
                            account,
                            local,
                            notification_pairs,
                            after,
                        )
    items = []
    for row in rows[:limit]:
        if "call" in row:
            items.append(row)
            continue
        item = {
            "version": 1,
            "event_id": row["event_id"],
            "occurred_at": row["occurred_at"],
        }
        if "projected_notice" in row:
            item.update(row["projected_notice"])
        elif row["federation_payload"]:
            item.update(json.loads(row["federation_payload"]))
        elif row["announcement_action"]:
            item.update(
                type="group.announcement_changed",
                announcement_id=row["message_id"],
                action=row["announcement_action"],
                conversation=group_ref(row["conversation_id"]),
            )
        elif row["recalled"]:
            cid = row["conversation_id"]
            state = (
                "message.recalled"
                if row["recalled"] == 1
                else "message.recall_failed"
                if row["recall_error"]
                else "message.recall_pending"
            )
            item.update(
                type=state,
                message_id=row["message_id"],
                conversation={
                    "id": cid,
                    "type": "group" if cid.startswith("group:") else "direct",
                },
            )
            if row["recall_error"]:
                item["error_code"] = row["recall_error"]
        elif row["notification_id"] is not None:
            item.update(
                type=(
                    "notification.changed"
                    if row["notification_changed"]
                    else "notification.available"
                ),
                notification_id=row["notification_id"],
            )
        elif row["message_id"] is not None:
            item.update(
                type="message.available",
                message_id=row["message_id"],
                position=row["position"],
            )
            if row["peer"] is not None:
                item["peer_account"] = row["peer"]
            else:
                item["conversation"] = group_ref(row["conversation_id"])
                item["membership_revision"] = row["membership_revision"]
        else:
            item.update(
                type="conversation.access_changed",
                conversation=group_ref(row["conversation_id"]),
                active=bool(row["active"]),
                membership_revision=row["membership_revision"],
                history_through=row["position"],
            )
        item.update(row.get("notification_facts", {}))
        items.append(item)
    return {"items": items, "next_event_id": cursor, "has_more": more}


def _project_chat_notification_facts(db, rows, account, local):
    for row in rows:
        if row.get("call") or row["recalled"]:
            continue
        if row["federation_payload"]:
            event = json.loads(row["federation_payload"])
            if event.get("type") != "federation.message_available":
                continue
            direction, mention = _federated_chat_notification_facts(
                db, event, account, local
            )
            row["notification_facts"] = {"direction": direction, "mention": mention}
        elif row["message_id"] and row["announcement_action"] is None:
            source = db.execute(
                """SELECT m.sender,json_extract(m.payload,'$.kind') AS kind,
                       EXISTS(SELECT 1 FROM json_each(m.payload,'$.mention_spans')
                              WHERE json_extract(value,'$.account')=?)
                       OR EXISTS(SELECT 1 FROM json_each(m.payload,'$.content')
                                 WHERE json_extract(value,'$.type')='mention'
                                   AND json_extract(value,'$.account')=?) AS mentioned
                   FROM messages m WHERE m.conversation_id=? AND m.position=?""",
                (account, account, row["conversation_id"], row["position"]),
            ).fetchone()
            if source:
                facts = {
                    "direction": _message_direction(
                        source["kind"], source["sender"], account
                    )
                }
                if row["peer"] is None:
                    facts["mention"] = (
                        "self"
                        if source["mentioned"] and facts["direction"] == "incoming"
                        else "none"
                    )
                row["notification_facts"] = facts


def _message_direction(kind, sender, viewer):
    if kind in ("system", "call_record") or sender is None:
        return "system"
    return "outgoing" if sender == viewer else "incoming"


def _federated_chat_notification_facts(db, event, account, local):
    viewer = db.execute(
        "SELECT federation_id FROM users WHERE account=?", (account,)
    ).fetchone()[0]
    if event["conversation"]["type"] == "direct":
        row = db.execute(
            "SELECT payload FROM federation_direct_messages WHERE (session_id,id)=(?,?)",
            (event["conversation"]["id"][3:], event["message_id"]),
        ).fetchone()
        payload = json.loads(row["payload"])
        sender = payload["sender"]
        return _message_direction(
            payload.get("kind"),
            (sender["instance_id"], sender["user_id"]),
            (local, viewer),
        ), "none"
    target = event["target_ref"]
    row = db.execute(
        """SELECT payload FROM federation_group_cache
           WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)""",
        (viewer, target["instance_id"], target["group_id"], event["position"]),
    ).fetchone()
    payload = json.loads(row["payload"])
    author = payload.get("author")
    sender = (author["instance_id"], author["user_id"]) if author else None
    direction = _message_direction(payload["kind"], sender, (local, viewer))
    mentioned = direction == "incoming" and any(
        target["instance_id"] == local and target["user_id"] == viewer
        for target in payload.get("mentions", ())
    )
    return direction, "self" if mentioned else "none"


def _call_events(db, account, after, limit, scope):
    actor, session, now, may_receive, origin_for = scope
    if actor is None:
        return []
    rows = db.execute(
        """SELECT e.event_id,e.type,e.occurred_at,c.*
        FROM audio_call_events e JOIN audio_calls c ON c.id=e.call_id
        WHERE e.account=? AND e.event_id>? AND
              (e.type!='call.incoming' OR (c.state='ringing' AND c.caller_deadline>?))
        AND (c.state='ended' OR min(c.caller_deadline,coalesce(c.callee_deadline,c.caller_deadline))>?)
        ORDER BY e.event_id""",
        (account, after, now, now),
    )
    items = []
    for row in rows:
        caller, callee = call_state.participants(row)
        if actor not in (caller, callee) or not may_receive(row):
            continue
        if (
            row["type"] == "call.incoming"
            and caller.instance_id == actor.instance_id
            and not call_state.online(db, row, caller, "caller", now)
        ):
            continue

        peer = callee if actor == caller else caller
        peer_account = None
        if peer.instance_id == actor.instance_id:
            peer_account = call_state.account(db, peer.user_id)
            if peer_account is None:
                # A retired local peer no longer has an addressable conversation.
                continue
            cid = direct_id(account, peer_account)
        else:
            # Both the authority and replica validate this canonical pair ID.
            cid = "dm:" + row["pair_id"]
        items.append(
            {
                "version": 1,
                "event_id": row["event_id"],
                "type": row["type"],
                "occurred_at": row["occurred_at"],
                "conversation": {"type": "direct", "id": cid},
                "peer_account": peer_account,
                "call": call_state.status(row, actor, session, origin_for).model_dump(),
            }
        )
        if len(items) > limit:
            break
    return items
