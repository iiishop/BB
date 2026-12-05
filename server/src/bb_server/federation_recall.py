"""Authority and replica sides of the authenticated chat recall protocol."""

from bb_auth_contract.chat import RecallInfo, RecallReceipt
from bb_auth_contract.federation_chat import (
    DirectMessage,
    DirectRecalls,
    DirectResult,
    FederatedGroupMessage,
    GroupRecalls,
    PeerDirectRecall,
    PeerGroupRecall,
    RecallChange,
    RecallChanges,
    RecallCommit,
)
from bb_auth_contract.federation_directory import GroupRef, UserCard, UserRef

from . import chat_recall as recall
from . import chat_recall_attempts as attempts
from .chat_app_ids import group_address, user_id
from .chat_media_gc import collect_committed
from .federation_direct_chat import conversation_id
from .federation_group_chat import _grant, _remote_owner, _require_grant
from .federation_media import segment_media_ids
from .federation_tombstones import require_local_user, require_remote_user
from .storage import connection


def actor_card(db, local, viewer, *, group_id=None):
    if viewer.instance_id == local:
        require_local_user(db, viewer.user_id)
        row = db.execute(
            "SELECT account,username FROM users WHERE federation_id=?",
            (viewer.user_id,),
        ).fetchone()
    elif group_id:
        row = db.execute(
            """SELECT account,username FROM federation_group_members
               WHERE group_id=? AND user_instance=? AND user_id=? AND active=1""",
            (group_id, viewer.instance_id, viewer.user_id),
        ).fetchone()
    else:
        require_remote_user(db, viewer)
        row = db.execute(
            "SELECT account,username FROM chat_app_people WHERE instance_id=? AND user_id=?",
            (viewer.instance_id, viewer.user_id),
        ).fetchone()
    if row is None:
        recall.fail(404, "not_found")
    return UserCard(user=viewer, account=row["account"], username=row["username"])


def group_role(db, local, group_id, viewer):
    grant = _require_grant(db, local, group_id, viewer)
    group = db.execute(
        """SELECT g.federation_owner_instance,g.federation_owner_user_id,u.federation_id AS owner_id
           FROM chat_groups g JOIN users u ON u.account=g.owner WHERE g.conversation_id=?""",
        (group_id,),
    ).fetchone()
    owner = _remote_owner(group, viewer)
    if group["federation_owner_instance"] is None:
        owner = (viewer.instance_id, viewer.user_id) == (local, group["owner_id"])
    return grant, owner


def group_commit(path, media_root, local, body, clock):
    gid = body.group.group_id
    with connection(path, write=True) as db:
        grant, can_moderate = group_role(db, local, gid, body.viewer)
        if (
            body.expected_revision is not None
            and grant.revision != body.expected_revision
        ):
            recall.fail(409, "membership_changed")
        actor = actor_card(db, local, body.viewer, group_id=gid)
        row = db.execute(
            """SELECT m.*,u.federation_id FROM messages m LEFT JOIN users u ON m.sender=u.account
               WHERE m.conversation_id=? AND m.id=?""",
            (gid, body.message_id),
        ).fetchone()
        now = clock()
        if row:
            sender = (
                UserRef(instance_id=local, user_id=row["federation_id"])
                if row["federation_id"]
                else None
            )
            if (
                body.viewer.instance_id != local
                and row["position"] <= grant.visible_after
                and not can_moderate
            ):
                recall.fail(404, "not_found")
            receipt = recall.recall_native(
                db, gid, row, actor, now, sender=sender, can_moderate=can_moderate
            )
        else:
            row = db.execute(
                "SELECT position,payload FROM federation_group_messages WHERE group_id=? AND id=?",
                (gid, body.message_id),
            ).fetchone()
            if not row or (row["position"] <= grant.visible_after and not can_moderate):
                recall.fail(404, "not_found")
            item = FederatedGroupMessage.model_validate_json(row["payload"])
            if item.kind == "system" or (
                body.viewer != item.author and not can_moderate
            ):
                recall.fail(403, "forbidden")
            if prior := recall.audited(db, gid, body.message_id):
                receipt = recall.receipt(prior, body.viewer, now)
            else:
                recall.authorize_recall(
                    body.viewer,
                    item.author,
                    item.created_at,
                    now,
                    can_moderate=can_moderate,
                )
                info = recall.recall_info(actor, now)
                pure_text = item.kind == "text" and all(
                    part.type == "text" and not part.mention
                    for part in item.segments or ()
                )
                deadline = (
                    recall.timestamp(now + 60)
                    if pure_text and item.author == body.viewer
                    else None
                )
                redact_group_home(db, local, gid, item, info, row["payload"], deadline)
                receipt = RecallReceipt(
                    message_id=item.id, recall=info, reedit_until=deadline
                )
        record = recall.audited(db, gid, body.message_id)
        result = RecallCommit(
            receipt=receipt,
            position=row["position"],
            audit_payload=record["original_payload"],
        )
    collect_committed(path, media_root)
    return result


def group_tombstone(item, info):
    return item.model_copy(
        update={
            "text": "",
            "reply_to": None,
            "mentions": [],
            "body_format": None,
            "segments": None,
            "recall": info,
        }
    )


def direct_tombstone(item, info):
    return item.model_copy(
        update={"text": "", "reply_to": None, "presentation": None, "recall": info}
    )


def redact_group_home(db, local, gid, item, info, original, deadline):
    redacted = group_tombstone(item, info)
    recall.audit(
        db, gid, item.model_dump(), info, original=original, reedit_until=deadline
    )
    db.execute(
        "UPDATE federation_group_messages SET payload=?,reply_position=NULL WHERE group_id=? AND id=?",
        (redacted.model_dump_json(), gid, item.id),
    )
    db.execute("DELETE FROM chat_app_peer_uploads WHERE message_id=?", (item.id,))
    if item.author and item.author.instance_id == local:
        native_ids = [
            media_id
            for media_id in segment_media_ids(item.segments)
            if db.execute(
                """SELECT 1 FROM media m JOIN users u ON u.account=m.owner
                   WHERE m.id=? AND m.group_id=? AND u.federation_id=?""",
                (media_id, gid, item.author.user_id),
            ).fetchone()
        ]
        if native_ids:
            recall.retire_media(db, native_ids)
    db.execute(
        "DELETE FROM chat_app_alerts WHERE conversation_id=? AND message_id=?",
        (gid, item.id),
    )
    redact_group_outbox(db, gid, item.id, info, target_instance=local)
    recall.group_events(db, gid, item.model_dump(), info)


def direct_commit(path, local, body, clock):
    viewer = body.actor.user
    if local != min(viewer.instance_id, body.peer.instance_id):
        recall.fail(403, "forbidden")
    sid = conversation_id(viewer, body.peer)
    with connection(path, write=True) as db:
        if viewer.instance_id != local:
            require_local_user(db, body.peer.user_id)
            require_remote_user(db, viewer)
        row = direct_row(db, sid, body.message_id)
        if not row:
            recall.fail(404, "not_found")
        item = DirectMessage.model_validate_json(row["payload"])
        if not (
            (viewer, body.peer) == (item.sender, item.recipient)
            or (viewer, body.peer) == (item.recipient, item.sender)
        ):
            recall.fail(404, "not_found")
        if viewer != item.sender:
            recall.fail(403, "forbidden")
        now = clock()
        cid = "dm:" + sid
        if prior := recall.audited(db, cid, item.id):
            receipt = recall.receipt(prior, viewer, now)
            original = prior["original_payload"]
        else:
            recall.authorize_recall(viewer, item.sender, item.created_at, now)
            info = recall.recall_info(body.actor, now)
            pure_text = item.presentation is None or (
                item.presentation.kind == "text"
                and all(
                    part.type == "text" and not part.mention
                    for part in item.presentation.segments
                )
            )
            deadline = recall.timestamp(now + 60) if pure_text else None
            original = row["payload"]
            redact_direct(db, local, item, info, original=original, deadline=deadline)
            receipt = RecallReceipt(
                message_id=item.id, recall=info, reedit_until=deadline
            )
        return RecallCommit(
            receipt=receipt, position=item.position, audit_payload=original
        )


def direct_row(db, sid, message_id):
    return db.execute(
        "SELECT payload FROM federation_direct_messages WHERE session_id=? AND id=? AND confirmed=1",
        (sid, message_id),
    ).fetchone()


def redact_direct(db, local, item, info, *, original=None, deadline=None):
    db.execute("PRAGMA secure_delete=ON")
    sid = item.conversation_id
    cid = "dm:" + sid
    redacted = direct_tombstone(item, info)
    recall.audit(
        db, cid, item.model_dump(), info, original=original, reedit_until=deadline
    )
    db.execute(
        "UPDATE federation_direct_messages SET payload=? WHERE session_id=? AND id=?",
        (redacted.model_dump_json(), sid, item.id),
    )
    db.execute(
        "DELETE FROM chat_app_dm_media WHERE session_id=? AND message_id=?",
        (sid, item.id),
    )
    db.execute(
        "DELETE FROM chat_app_dm_uploads WHERE session_id=? AND message_id=?",
        (sid, item.id),
    )
    db.execute(
        "DELETE FROM chat_app_alerts WHERE conversation_id=? AND message_id=?",
        (cid, item.id),
    )
    home = item.sender if item.sender.instance_id == local else item.recipient
    peer = item.recipient if home == item.sender else item.sender
    db.execute(
        """UPDATE federation_outbox SET result=? WHERE kind='direct'
           AND (viewer_id,target_instance,target_id)=(?,?,?) AND json_extract(result,'$.message.id')=?""",
        (
            DirectResult(message=redacted).model_dump_json(),
            home.user_id,
            peer.instance_id,
            peer.user_id,
            item.id,
        ),
    )
    account = db.execute(
        "SELECT account FROM users WHERE federation_id=?", (home.user_id,)
    ).fetchone()
    if account:
        recall.record_event(db, account["account"], cid, item.id, info)
        attempts.finish(db, account["account"], cid, item.id)


def redact_group_outbox(
    db, target_id, message_id, info, *, viewer_id=None, target_instance=None
):
    db.execute(
        """UPDATE federation_outbox SET result=json_set(
               json_remove(result,'$.reply_to','$.body_format','$.segments'),
               '$.text','', '$.mentions',json('[]'), '$.recall',json(?))
           WHERE kind='group' AND target_id=? AND json_extract(result,'$.id')=?
           AND (? IS NULL OR viewer_id=?)
           AND (? IS NULL OR target_instance=?)""",
        (
            info.model_dump_json(),
            target_id,
            message_id,
            viewer_id,
            viewer_id,
            target_instance,
            target_instance,
        ),
    )


def changes(db, cid, after, *, grant=None):
    lower = grant.visible_after if grant else 0
    rows = db.execute(
        """SELECT sequence,message_id,position,recall FROM chat_recall_audit
           WHERE conversation_id=? AND position>? AND sequence>? ORDER BY sequence LIMIT 101""",
        (cid, lower, after),
    ).fetchall()
    selected = rows[:100]
    return RecallChanges(
        items=[
            RecallChange(
                message_id=r["message_id"],
                position=r["position"],
                recall=RecallInfo.model_validate_json(r["recall"]),
            )
            for r in selected
        ],
        next_after=selected[-1]["sequence"] if selected else after,
        has_more=len(rows) > len(selected),
        group_grant=grant,
    )


def group_changes(path, local, body):
    with connection(path) as db:
        grant = _grant(db, local, body.group.group_id, body.viewer)
        if not grant.active:
            return RecallChanges(
                items=[], next_after=body.after, has_more=False, group_grant=grant
            )
        return changes(db, body.group.group_id, body.after, grant=grant)


def direct_changes(path, local, body):
    if local != body.peer.instance_id or local >= body.viewer.instance_id:
        recall.fail(403, "forbidden")
    sid = conversation_id(body.viewer, body.peer)
    with connection(path) as db:
        require_local_user(db, body.peer.user_id)
        require_remote_user(db, body.viewer)
        return changes(db, "dm:" + sid, body.after)


def apply_group_change(db, viewer, group, change, *, original=None, generation=None):
    cid = group_address(viewer.instance_id, group)
    readers = attempts.group_readers(db, cid, change.message_id, generation)
    _apply_group_change(db, viewer, group, change, original=original)
    for row in readers:
        if row["federation_id"] != viewer.user_id:
            reader = UserRef(
                instance_id=viewer.instance_id, user_id=row["federation_id"]
            )
            _apply_group_change(db, reader, group, change)


def _apply_group_change(db, viewer, group, change, *, original=None):
    db.execute("PRAGMA secure_delete=ON")
    cid = group_address(viewer.instance_id, group)
    mid, position, info = change.message_id, change.position, change.recall
    scope = (viewer.user_id, group.instance_id, group.group_id, position)
    row = db.execute(
        """SELECT payload FROM federation_group_cache
           WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)""",
        scope,
    ).fetchone()
    account = db.execute(
        "SELECT account FROM users WHERE federation_id=?", (viewer.user_id,)
    ).fetchone()
    archived = False
    if (
        row is None
        and original is not None
        and account
        and attempts.get(db, account["account"], cid, mid)
    ):
        # A signed success can race with archiving this initiator's cache.
        row = db.execute(
            """SELECT payload FROM chat_app_group_archive
               WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)""",
            scope,
        ).fetchone()
        archived = row is not None
    item = FederatedGroupMessage.model_validate_json(row["payload"]) if row else None
    if item and item.id != mid:
        recall.fail(409, "conflict")
    source = (
        row
        if item and not item.recall
        else db.execute(
            """SELECT result AS payload FROM federation_outbox WHERE kind='group'
           AND (viewer_id,target_instance,target_id)=(?,?,?) AND json_extract(result,'$.id')=?""",
            (*scope[:3], mid),
        ).fetchone()
    )
    if (
        source
        and (
            copy := FederatedGroupMessage.model_validate_json(source["payload"])
        ).recall
        is None
    ):
        if original is None and info.recalled_by == user_id(viewer):
            original = source["payload"]
        if copy.author == viewer:
            db.executemany(
                """DELETE FROM chat_app_uploads WHERE
                   (viewer_id,group_instance,group_id,id)=(?,?,?,?)""",
                (
                    (*scope[:3], media_id)
                    for media_id in segment_media_ids(copy.segments)
                ),
            )
    recall.audit(db, cid, {"id": mid, "position": position}, info, original=original)
    redact_group_outbox(
        db,
        group.group_id,
        mid,
        info,
        viewer_id=viewer.user_id,
        target_instance=group.instance_id,
    )
    if item:
        messages = "chat_app_group_archive" if archived else "federation_group_cache"
        media = "chat_app_archive_media" if archived else "chat_app_group_media"
        if not item.recall:
            db.execute(
                f"""UPDATE {messages} SET payload=?
                   WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)""",
                (group_tombstone(item, info).model_dump_json(), *scope),
            )
        db.execute(
            f"DELETE FROM {media} WHERE (viewer_id,group_instance,group_id,position)=(?,?,?,?)",
            scope,
        )
    db.execute(
        "DELETE FROM chat_app_alerts WHERE (viewer_id,conversation_id,message_id)=(?,?,?)",
        (viewer.user_id, cid, mid),
    )
    if account:
        recall.record_event(db, account["account"], cid, mid, info)
        attempts.finish(db, account["account"], cid, mid)


def apply_direct_change(db, local, sid, change, *, original=None):
    row = direct_row(db, sid, change.message_id)
    if not row:
        # The sender can be catching up a send receipt at the same time.
        recall.audit(
            db,
            "dm:" + sid,
            {"id": change.message_id, "position": change.position},
            change.recall,
            original=original,
        )
        return
    item = DirectMessage.model_validate_json(row["payload"])
    if item.position != change.position:
        recall.fail(409, "conflict")
    if original is None and not item.recall and item.sender.instance_id == local:
        original = row["payload"]
    if not item.recall or original is not None:
        redact_direct(db, local, item, change.recall, original=original)


def client_group_recall(chat, actor, group, message_id):
    body = PeerGroupRecall(group=group, viewer=actor.user, message_id=message_id)
    if group.instance_id == actor.user.instance_id:
        return group_commit(
            chat.federation.database,
            chat.group.media_root,
            group.instance_id,
            body,
            chat.federation.clock,
        ).receipt
    return _request_remote(chat, actor, group, body, "group")


def client_direct_recall(chat, actor, peer, message_id):
    body = PeerDirectRecall(actor=actor, peer=peer, message_id=message_id)
    local, remote = actor.user.instance_id, peer.instance_id
    if local < remote:
        return direct_commit(
            chat.federation.database, local, body, chat.federation.clock
        ).receipt
    return _request_remote(chat, actor, peer, body, "direct")


def _transport_uncertain(error):
    return (
        error.status in (502, 503, 504)
        or error.body["error"]["code"] == "peer_rejected"
    )


def _address(actor, target, kind):
    if kind == "group":
        return group_address(actor.instance_id, target)
    return "dm:" + conversation_id(actor, target)


def _group_grant(db, actor, group):
    return db.execute(
        """SELECT active,revision,visible_after,verified_generation FROM federation_group_cache_grants
           WHERE (viewer_id,group_instance,group_id)=(?,?,?)""",
        (actor.user_id, group.instance_id, group.group_id),
    ).fetchone()


def _matching_grant(grant, generation, revision, position):
    return bool(
        grant
        and grant["active"]
        and grant["verified_generation"] == generation
        and grant["revision"] == revision
        and position > grant["visible_after"]
    )


def _request_remote(chat, actor, target, body, kind):
    path, mid = chat.federation.database, body.message_id
    cid = _address(actor.user, target, kind)
    generation = chat.federation.store.generation(target.instance_id)
    with connection(path) as db:
        prior = attempts.get(db, actor.account, cid, mid)
        if prior and prior["error_code"] is None and prior["generation"] == generation:
            return attempts.pending_receipt(prior)
    try:
        result = chat._call(
            target.instance_id, f"{kind}-recall", body, generation=generation
        )
    except recall.ContractError as error:
        if not _transport_uncertain(error):
            raise
        return _enqueue_recall(chat, actor, target, mid, cid, kind, generation)
    _apply_remote_commit(chat, actor.user, target, mid, kind, generation, result)
    return result.receipt


def _enqueue_recall(chat, actor, target, mid, cid, kind, generation):
    with connection(chat.federation.database, write=True) as db:
        if chat.federation.store.generation(target.instance_id) != generation:
            recall.fail(409, "pairing_changed")
        revision = None
        if kind == "group":
            grant = _group_grant(db, actor.user, target)
            row = db.execute(
                """SELECT payload FROM federation_group_cache
                   WHERE (viewer_id,group_instance,group_id)=(?,?,?)
                   AND json_extract(payload,'$.id')=?""",
                (actor.user.user_id, target.instance_id, target.group_id, mid),
            ).fetchone()
            if row is None or grant is None:
                recall.fail(404, "not_found")
            item = FederatedGroupMessage.model_validate_json(row["payload"])
            revision = grant["revision"]
            if not _matching_grant(grant, generation, revision, item.position):
                recall.fail(404, "not_found")
            sender = item.author
        else:
            require_remote_user(db, target)
            row = direct_row(db, cid[3:], mid)
            if row is None:
                recall.fail(404, "not_found")
            item = DirectMessage.model_validate_json(row["payload"])
            sender = item.sender
        if sender != actor.user:
            recall.fail(403, "forbidden")
        now = chat.federation.clock()
        if item.recall:
            return recall.receipt(recall.audited(db, cid, mid), actor.user, now)
        return attempts.enqueue(
            db, actor, cid, item, kind, target, generation, revision, now
        )


def _apply_remote_commit(chat, viewer, target, mid, kind, generation, result):
    if result.receipt.message_id != mid or result.receipt.pending:
        recall.fail(502, "invalid_recall_receipt")
    change = RecallChange(
        message_id=mid, position=result.position, recall=result.receipt.recall
    )
    with connection(chat.federation.database, write=True) as db:
        if chat.federation.store.generation(target.instance_id) != generation:
            recall.fail(409, "pairing_changed")
        if kind == "group":
            apply_group_change(
                db,
                viewer,
                target,
                change,
                original=result.audit_payload,
                generation=generation,
            )
        else:
            apply_direct_change(
                db,
                viewer.instance_id,
                conversation_id(viewer, target),
                change,
                original=result.audit_payload,
            )


def _can_restore(chat, actor, target, row):
    path = chat.federation.database
    if row["kind"] == "direct":
        chat._call(
            target.instance_id,
            "direct-recalls",
            DirectRecalls(viewer=actor.user, peer=target),
            generation=row["generation"],
        )
        with connection(path) as db:
            try:
                require_remote_user(db, target)
            except recall.ContractError:
                return False
            return (
                direct_row(db, row["conversation_id"][3:], row["message_id"])
                is not None
            )
    page = chat._call(
        target.instance_id,
        "group-recalls",
        GroupRecalls(group=target, viewer=actor.user),
        generation=row["generation"],
    )
    grant = page.group_grant
    return (
        grant
        if grant and grant.active and row["position"] > grant.visible_after
        else False
    )


def client_projection(path, account, cid, item, generation=None):
    if item.recall:
        return item
    info, _ = attempts.projected(path, account, cid, item.id, generation)
    if info is None:
        return item
    if isinstance(item, DirectMessage):
        return direct_tombstone(item, info)
    return group_tombstone(item, info)


def deliver_pending(chat):
    path, clock = chat.federation.database, chat.federation.clock
    now = clock()
    with connection(path) as db:
        if not attempts.due(db, now):
            return
    with connection(path, write=True) as db:
        row = attempts.claim(db, now)
    if row is None:
        return
    local = chat._local()
    kind, mid, remote = row["kind"], row["message_id"], row["target_instance"]
    generation = row["generation"]
    restore = False
    try:
        if chat.federation.store.generation(remote) != generation:
            recall.fail(409, "pairing_changed")
        actor = chat._viewer(local, row["account"])
        if kind == "group":
            target = GroupRef(instance_id=remote, group_id=row["target_id"])
            body = PeerGroupRecall(
                group=target,
                viewer=actor.user,
                message_id=mid,
                expected_revision=row["membership_revision"],
            )
        else:
            target = UserRef(instance_id=remote, user_id=row["target_id"])
            body = PeerDirectRecall(peer=target, actor=actor, message_id=mid)
        try:
            result = chat._call(remote, f"{kind}-recall", body, generation=generation)
        except attempts.SignedRecallDenial as error:
            code = error.body["error"]["code"]
            if code == "message_already_recalled":
                # The ordinary signed recall feed supplies the winning tombstone.
                return
            restore = _can_restore(chat, actor, target, row)
        else:
            if result.position != row["position"]:
                recall.fail(502, "invalid_recall_receipt")
            _apply_remote_commit(
                chat, actor.user, target, mid, kind, generation, result
            )
            return
    except recall.ContractError as error:
        code = error.body["error"]["code"]
        if code not in (
            "pairing_changed",
            "peer_required",
            "membership_changed",
            "not_found",
            "federation_peer_deleted",
        ):
            return
    with connection(path, write=True) as db:
        if restore:
            try:
                if chat.federation.store.generation(remote) != generation:
                    restore = False
                elif kind == "group":
                    grant = _group_grant(db, actor.user, target)
                    restore = bool(
                        grant
                        and grant["active"]
                        and grant["verified_generation"] == generation
                        and grant["revision"] <= restore.revision
                        and row["position"] > grant["visible_after"]
                    )
                else:
                    require_remote_user(db, target)
            except recall.ContractError:
                restore = False
        active_generation = (
            attempts.pair_generation(chat.federation.store, remote)
            if kind == "group"
            else None
        )
        attempts.reject(
            db, row, code, restore=restore, now=clock(), generation=active_generation
        )


def sync_group(chat, viewer, group, generation):
    path = chat.federation.database
    scope = (viewer.user_id, group.instance_id, group.group_id)
    with connection(path) as db:
        row = db.execute(
            """SELECT recall_after,revision FROM federation_group_cache_grants
               WHERE (viewer_id,group_instance,group_id)=(?,?,?) AND active=1
                 AND verified_generation=?""",
            (*scope, generation),
        ).fetchone()
    if row is None:
        return False
    data = chat._call(
        group.instance_id,
        "group-recalls",
        GroupRecalls(group=group, viewer=viewer, after=row["recall_after"]),
        generation=generation,
    )
    grant = data.group_grant
    if grant is None or not grant.active or grant.revision != row["revision"]:
        # The ordinary group sync path handles access and epoch transitions.
        return False
    with connection(path, write=True) as db:
        if (
            chat.federation.store.generation(group.instance_id) != generation
            or not db.execute(
                """UPDATE federation_group_cache_grants SET recall_after=?
               WHERE (viewer_id,group_instance,group_id)=(?,?,?) AND active=1
                 AND revision=? AND verified_generation=? AND recall_after=?""",
                (
                    data.next_after,
                    *scope,
                    grant.revision,
                    generation,
                    row["recall_after"],
                ),
            ).rowcount
        ):
            return False
        for item in data.items:
            if item.position <= grant.visible_after:
                recall.fail(502, "invalid_recall_history")
            apply_group_change(db, viewer, group, item, generation=generation)
    return data.has_more


def sync_direct_next(chat):
    local, path = chat._local(), chat.federation.database
    clock = chat.federation.clock
    now = clock()
    with connection(path, write=True) as db:
        row = db.execute(
            """UPDATE federation_direct_sessions SET recall_retry_at=? WHERE id=(
               SELECT id FROM federation_direct_sessions WHERE peer_instance<? AND recall_retry_at<=?
               ORDER BY recall_retry_at,id LIMIT 1) RETURNING *""",
            (now + 30, local, now),
        ).fetchone()
    if row is None:
        return
    peer = UserRef(instance_id=row["peer_instance"], user_id=row["peer_user_id"])
    viewer = UserRef(instance_id=local, user_id=row["local_user_id"])
    data = None
    try:
        generation = chat.federation.store.generation(peer.instance_id)
        data = chat._call(
            peer.instance_id,
            "direct-recalls",
            DirectRecalls(viewer=viewer, peer=peer, after=row["recall_after"]),
            generation=generation,
        )
    except recall.ContractError:
        pass
    with connection(path, write=True) as db:
        sid = row["id"]
        if (
            data is not None
            and chat.federation.store.generation(peer.instance_id) == generation
            and db.execute(
                """UPDATE federation_direct_sessions SET recall_after=?
                   WHERE id=? AND recall_after=? AND recall_retry_at=?""",
                (data.next_after, sid, row["recall_after"], row["recall_retry_at"]),
            ).rowcount
        ):
            for item in data.items:
                apply_direct_change(db, local, sid, item)
        db.execute(
            "UPDATE federation_direct_sessions SET recall_retry_at=? WHERE id=? AND recall_retry_at=?",
            (
                clock() + (0 if data and data.has_more else 2),
                sid,
                row["recall_retry_at"],
            ),
        )
