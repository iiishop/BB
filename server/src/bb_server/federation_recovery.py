"""Durable outbox and individually authorized group catch-up."""

from uuid import uuid4

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.chat import RecallInfo
from bb_auth_contract.federation_chat import (
    DirectResult,
    DirectSend,
    FederatedGroupMessage,
    GroupGrant,
    GroupHistoryPage,
    GroupHistoryQuery,
    GroupSend,
    PeerGroupHistory,
)
from bb_auth_contract.federation_directory import CLIENT_PREFIX, GroupRef, UserRef
from bb_auth_contract.federation_recovery import (
    PeerAccess,
    PeerAccessQuery,
    QueuedSend,
    QueueId,
    QueuePage,
    QueuePageQuery,
    QueueSend,
    RemoteGroupPage,
    RemoteGroupQuery,
    RemoteGroupSession,
)
from fastapi import Depends, Response

from . import chat_announcements, chat_recall, federation_recall
from .chat import fail
from .chat_app_ids import group_address
from .federation import payload_digest
from .federation_tombstones import (
    require_local_user,
    require_remote_group,
    require_remote_user,
)
from .storage import connection

_UNFINISHED = ("pending", "sending", "uncertain")


def _scope(user, group):
    return user.user_id, group.instance_id, group.group_id


def _grant(row):
    return GroupGrant(
        active=bool(row["active"]),
        revision=row["revision"],
        visible_after=row["visible_after"],
    )


def _queued(row, *, draft_visible=True):
    direct = row["kind"] == "direct"
    result_type = DirectResult if direct else FederatedGroupMessage
    draft_type = DirectSend if direct else GroupSend
    target_type, target_field = (
        (UserRef, "user_id") if direct else (GroupRef, "group_id")
    )
    return QueuedSend(
        id=row["id"],
        kind=row["kind"],
        client_nonce=row["nonce"],
        target=target_type.model_validate(
            {"instance_id": row["target_instance"], target_field: row["target_id"]}
        ),
        draft=draft_type.model_validate_json(row["draft"])
        if draft_visible and row["state"] == "pending" and row["draft"]
        else None,
        state=row["state"],
        error_code=row["error_code"],
        result=result_type.model_validate_json(row["result"])
        if row["result"]
        else None,
    )


class Recovery:
    def __init__(self, chat):
        self.chat = chat
        self.federation = chat.federation
        self.path = self.federation.database
        self.clock = self.federation.clock

    def _generation(self, instance_id):
        if instance_id == self.chat._local():
            return "local"
        try:
            return self.federation.store.generation(instance_id)
        except ContractError as error:
            if error.status != 403:
                raise
            return None

    def _viewer(self, account):
        return self.chat._viewer(self.chat._local(), account).user

    def enqueue(self, account, body):
        viewer = self._viewer(account)
        message = body.message
        target, target_id = (
            (message.group.instance_id, message.group.group_id)
            if body.kind == "group"
            else (message.peer.instance_id, message.peer.user_id)
        )
        generation = self._generation(target)
        if generation is None:
            fail(403, "peer_required")
        if body.kind == "direct" and generation == "local":
            fail(409, "local_direct_operation")
        revision = None
        if body.kind == "group":
            if generation == "local":
                revision = self.chat.group_history(
                    account, GroupHistoryQuery(group=message.group, limit=1)
                ).grant.revision
            else:
                with connection(self.path) as db:
                    row = self._group_row(db, viewer, message.group)
                if not row or row["verified_generation"] != generation:
                    # A newly opened group or a new pairing must first be checked by its home.
                    revision = self.chat.group_history(
                        account, GroupHistoryQuery(group=message.group, limit=1)
                    ).grant.revision
                elif row["active"]:
                    revision = row["revision"]
                else:
                    fail(404, "not_found")
        key = (viewer.user_id, target, target_id, body.kind, message.client_nonce)
        digest = payload_digest("outbox", body)
        with connection(self.path, write=True) as db:
            require_local_user(db, viewer.user_id)
            if body.kind == "direct":
                require_remote_user(db, message.peer)
            elif generation == "local":
                if not db.execute(
                    "SELECT 1 FROM chat_groups WHERE conversation_id=? AND status='active'",
                    (target_id,),
                ).fetchone():
                    fail(404, "not_found")
            else:
                require_remote_group(db, message.group)
            row = db.execute(
                """SELECT * FROM federation_outbox
                   WHERE viewer_id=? AND target_instance=? AND target_id=? AND kind=? AND nonce=?""",
                key,
            ).fetchone()
            if row:
                if row["digest"] != digest or row["generation"] != generation:
                    fail(409, "outbox_nonce_conflict")
                return _queued(row)
            return _queued(
                db.execute(
                    """INSERT INTO federation_outbox
                   (viewer_id,target_instance,target_id,kind,nonce,id,digest,generation,group_revision,draft,state)
                   VALUES (?,?,?,?,?,?,?,?,?,?,'pending') RETURNING *""",
                    (
                        *key,
                        uuid4().hex,
                        digest,
                        generation,
                        revision,
                        message.model_dump_json(),
                    ),
                ).fetchone()
            )

    @staticmethod
    def _group_row(db, viewer, group):
        return db.execute(
            """SELECT * FROM federation_group_cache_grants
               WHERE viewer_id=? AND group_instance=? AND group_id=?""",
            _scope(viewer, group),
        ).fetchone()

    def list_outbox(self, account, body):
        viewer = self._viewer(account)
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT * FROM federation_outbox WHERE viewer_id=? AND sequence>?
                   ORDER BY sequence LIMIT ?""",
                (viewer.user_id, body.after_sequence, body.limit + 1),
            ).fetchall()
        generations = {
            target: self._generation(target)
            for target in {
                row["target_instance"]
                for row in rows[: body.limit]
                if row["state"] == "pending"
            }
        }
        items = [
            _queued(
                row,
                draft_visible=generations.get(row["target_instance"])
                == row["generation"],
            )
            for row in rows[: body.limit]
        ]
        for item in items:
            if isinstance(item.result, DirectResult):
                message = item.result.message
                item.result = DirectResult(
                    message=federation_recall.client_projection(
                        self.path, account, "dm:" + message.conversation_id, message
                    )
                )
            elif isinstance(item.result, FederatedGroupMessage):
                cid = group_address(viewer.instance_id, item.target)
                item.result = federation_recall.client_projection(
                    self.path,
                    account,
                    cid,
                    item.result,
                    self._generation(item.target.instance_id),
                )
        return QueuePage(
            items=items,
            next_after_sequence=rows[len(items) - 1]["sequence"]
            if items
            else body.after_sequence,
            has_more=len(rows) > body.limit,
        )

    def cancel(self, account, body):
        viewer = self._viewer(account)
        with connection(self.path, write=True) as db:
            row = db.execute(
                "SELECT * FROM federation_outbox WHERE id=? AND viewer_id=?",
                (body.id, viewer.user_id),
            ).fetchone()
            if not row:
                fail(404, "not_found")
            if row["state"] == "cancelled":
                return _queued(row)
            if row["state"] != "pending":
                fail(409, "outbox_not_cancellable")
            return _queued(
                db.execute(
                    """UPDATE federation_outbox SET state='cancelled',draft=NULL WHERE id=? RETURNING *""",
                    (body.id,),
                ).fetchone()
            )

    def _update_queue(self, row, *, state, retry_at=0, error=None, result=None):
        draft = row["draft"] if state in _UNFINISHED else None
        with connection(self.path, write=True) as db:
            if result is not None:
                result = self._recall_safe_result(db, row, result)
            return db.execute(
                """UPDATE federation_outbox SET state=?,draft=?,retry_at=?,error_code=?,result=?
                   WHERE id=? AND state=? AND retry_at=? RETURNING *""",
                (
                    state,
                    draft,
                    retry_at,
                    error,
                    result.model_dump_json() if result else None,
                    row["id"],
                    row["state"],
                    row["retry_at"],
                ),
            ).fetchone()

    def _recall_safe_result(self, db, row, result):
        if isinstance(result, DirectResult):
            item = result.message
            prior = chat_recall.audited(db, "dm:" + item.conversation_id, item.id)
            if prior:
                info = RecallInfo.model_validate_json(prior["recall"])
                return DirectResult(
                    message=federation_recall.direct_tombstone(item, info)
                )
            return result
        local = self.chat._local()
        group = GroupRef(instance_id=row["target_instance"], group_id=row["target_id"])
        cid = group_address(local, group)
        if group.instance_id == local:
            prior = chat_recall.audited(db, cid, result.id)
        else:
            prior = db.execute(
                """SELECT a.recall FROM chat_recall_audit a JOIN chat_recall_events e
                   USING(conversation_id,message_id) JOIN users u ON u.account=e.account
                   WHERE u.federation_id=? AND a.conversation_id=? AND a.message_id=?""",
                (row["viewer_id"], cid, result.id),
            ).fetchone()
        if prior:
            return federation_recall.group_tombstone(
                result, RecallInfo.model_validate_json(prior["recall"])
            )
        return result

    def deliver_next(self):
        now = self.clock()
        with connection(self.path) as db:
            row = db.execute(
                """SELECT q.*,u.account FROM federation_outbox q JOIN users u ON u.federation_id=q.viewer_id
                   WHERE q.state IN ('pending','sending','uncertain') AND q.retry_at<=?
                   ORDER BY q.retry_at,q.sequence LIMIT 1""",
                (now,),
            ).fetchone()
        if not row:
            return
        account = row["account"]
        target = row["target_instance"]
        if self._generation(target) != row["generation"]:
            self._update_queue(row, state="cancelled", error="pairing_ended")
            return
        try:
            if row["generation"] != "local":
                self.federation.prove_peer(self.federation.store.peer(target))
        except ContractError:
            # No application request was attempted on this pass.
            self._update_queue(row, state=row["state"], retry_at=self.clock() + 2)
            return
        claimed = self._update_queue(row, state="sending", retry_at=self.clock() + 25)
        if not claimed:
            return
        try:
            if self._generation(target) != claimed["generation"]:
                self._update_queue(claimed, state="cancelled", error="pairing_ended")
                return
            if claimed["kind"] == "group":
                result = self.chat.group_delivery(
                    account,
                    GroupSend.model_validate_json(claimed["draft"]),
                    claimed["group_revision"],
                    generation=claimed["generation"],
                )
            else:
                result = self.chat.direct_delivery(
                    account,
                    DirectSend.model_validate_json(claimed["draft"]),
                    generation=claimed["generation"],
                )
        except ContractError as error:
            code = error.body["error"]["code"]
            if error.status >= 500:
                self._update_queue(
                    claimed, state="uncertain", retry_at=self.clock() + 2, error=code
                )
            elif code in ("pairing_changed", "peer_required"):
                self._update_queue(claimed, state="cancelled", error="pairing_ended")
            else:
                self._update_queue(claimed, state="failed", error=code)
        else:
            self._update_queue(claimed, state="confirmed", result=result)

    def _link_group(self, row):
        if not row["active"]:
            return "not_member"
        generation = self._generation(row["group_instance"])
        if generation is None:
            return "unpaired"
        if generation != row["verified_generation"]:
            return "checking"
        if row["reachable"] is None:
            return "checking"
        return "available" if row["reachable"] else "offline"

    def group_sessions(self, account, body):
        viewer = self._viewer(account)
        cursor = (
            (body.after_group.instance_id, body.after_group.group_id)
            if body.after_group
            else ("", "")
        )
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT g.*,(SELECT max(c.position) FROM federation_group_cache c
                   WHERE (c.viewer_id,c.group_instance,c.group_id)=(g.viewer_id,g.group_instance,g.group_id)) AS last
                   FROM federation_group_cache_grants g WHERE g.viewer_id=? AND g.revision>0
                   AND (g.group_instance,g.group_id)>(?,?)
                   ORDER BY g.group_instance,g.group_id LIMIT ?""",
                (viewer.user_id, *cursor, body.limit + 1),
            ).fetchall()
        items = [
            RemoteGroupSession(
                group=GroupRef(
                    instance_id=row["group_instance"], group_id=row["group_id"]
                ),
                name=row["name"],
                grant=_grant(row),
                cached_through=row["last"] or row["visible_after"],
                send_access=self._link_group(row),
            )
            for row in rows[: body.limit]
        ]
        return RemoteGroupPage(
            items=items,
            next_after_group=items[-1].group if len(rows) > body.limit else None,
        )

    def cached_history(self, account, body):
        viewer = self._viewer(account)
        scope = _scope(viewer, body.group)
        generation = self._generation(body.group.instance_id)
        with connection(self.path) as db:
            row = self._group_row(db, viewer, body.group)
            if not row or not row["active"]:
                fail(404, "not_found")
            if generation is not None and generation != row["verified_generation"]:
                fail(409, "membership_verification_required")
            grant = _grant(row)
            after = max(body.after_position or 0, grant.visible_after)
            before = body.before_position
            query = """SELECT payload FROM federation_group_cache
                WHERE viewer_id=? AND group_instance=? AND group_id=? AND position>?
                AND (? IS NULL OR position<?) ORDER BY position """
            direction = "DESC" if before else "ASC"
            rows = db.execute(
                query + direction + " LIMIT ?",
                (*scope, after, before, before, body.limit + 1),
            ).fetchall()
        items = [
            FederatedGroupMessage.model_validate_json(row["payload"])
            for row in rows[: body.limit]
        ]
        cursor = items[-1].position if items else (before or after)
        if before:
            items.reverse()
        return GroupHistoryPage(
            grant=grant,
            items=items,
            next_position=cursor,
            has_more=len(rows) > body.limit,
        )

    def peer_access(self, account, body):
        return PeerAccess(
            instance_id=body.instance_id,
            paired=self._generation(body.instance_id) not in (None, "local"),
        )

    def sync_next(self):
        now = self.clock()
        with connection(self.path, write=True) as db:
            row = db.execute(
                """UPDATE federation_group_cache_grants SET retry_at=?
                   WHERE (viewer_id,group_instance,group_id)=(
                     SELECT viewer_id,group_instance,group_id FROM federation_group_cache_grants
                     WHERE active=1 AND retry_at<=? ORDER BY retry_at,viewer_id,group_id LIMIT 1)
                   RETURNING *""",
                (now + 30, now),
            ).fetchone()
        if not row:
            return
        group = GroupRef(instance_id=row["group_instance"], group_id=row["group_id"])
        viewer = UserRef(instance_id=self.chat._local(), user_id=row["viewer_id"])
        scope = _scope(viewer, group)
        more, reachable = False, False
        try:
            generation = self._generation(group.instance_id)
            if generation is not None:
                cursor = (
                    row["sync_after"]
                    if row["sync_after"] is not None
                    else row["visible_after"]
                )
                if generation != row["verified_generation"]:
                    cursor = 0
                data = self.chat._call(
                    group.instance_id,
                    "group-sync",
                    PeerGroupHistory(group=group, viewer=viewer, after_position=cursor),
                    generation=generation,
                )
                self.chat.group.cache(
                    viewer,
                    group,
                    data.page.grant,
                    data.page.items,
                    generation=generation,
                    synced_from=cursor,
                    sync_complete=not data.page.has_more,
                    name=data.name,
                )
                more, reachable = data.page.has_more, True
                if data.page.grant.active:
                    for sync in (federation_recall.sync_group, chat_announcements.sync):
                        try:
                            more |= sync(self.chat, viewer, group, generation)
                        except ContractError:
                            # Missing support or temporary transport error does not discard history.
                            pass
        except ContractError:
            # Failed transport leaves the last authenticated range and cursor intact.
            pass
        with connection(self.path, write=True) as db:
            db.execute(
                """UPDATE federation_group_cache_grants SET retry_at=?,reachable=?
                   WHERE viewer_id=? AND group_instance=? AND group_id=? AND retry_at=?""",
                (
                    self.clock() + (0 if more else 2),
                    int(reachable),
                    *scope,
                    row["retry_at"],
                ),
            )


_RECOVERY_ROUTES = {
    "/outbox/enqueue": ("enqueue", QueueSend, QueuedSend),
    "/outbox/list": ("list_outbox", QueuePageQuery, QueuePage),
    "/outbox/cancel": ("cancel", QueueId, QueuedSend),
    "/groups/sessions": ("group_sessions", RemoteGroupQuery, RemoteGroupPage),
    "/groups/cached-history": ("cached_history", GroupHistoryQuery, GroupHistoryPage),
    "/peers/access": ("peer_access", PeerAccessQuery, PeerAccess),
}


def install(app, recovery, current_session, no_query):
    auth = Depends(current_session)
    errors = {
        code: {"model": ErrorResponse}
        for code in (401, 403, 404, 409, 413, 422, 502, 503)
    }

    def handler(name, body_type):
        def endpoint(body: body_type, response: Response, identity=auth):
            response.headers["Cache-Control"] = "no-store"
            account = identity["account"]
            result = getattr(recovery, name)(account, body)
            if name == "cached_history":
                cid = group_address(recovery.chat._local(), body.group)
                generation = recovery._generation(body.group.instance_id)
                return result.model_copy(
                    update={
                        "items": [
                            federation_recall.client_projection(
                                recovery.path, account, cid, item, generation
                            )
                            for item in result.items
                        ]
                    }
                )
            return result

        endpoint.__name__ = "federation_recovery_" + name
        return endpoint

    for path, (name, request, result) in _RECOVERY_ROUTES.items():
        app.add_api_route(
            CLIENT_PREFIX + path,
            handler(name, request),
            methods=["POST"],
            response_model=result,
            responses=errors,
            dependencies=[Depends(no_query)],
            status_code=202 if path == "/outbox/enqueue" else 200,
        )
