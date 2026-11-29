"""Project group enrollment onto the existing recipient-owned notification stream."""

from bb_auth_contract import ContractError
from bb_auth_contract.federation_chat import EnrollmentDecision, GroupHistoryQuery
from bb_auth_contract.federation_directory import GroupRef, Inbox

from . import chat_store, notices
from .chat_app_ids import group_address
from .storage import connection


class AppNotices:
    def __init__(self, directory):
        self.directory = directory
        self.chat = directory.chat
        self.path = directory.path
        self.clock = directory.clock
        self.next_scan = 0
        self.last_account = ""

    def sync_next(self):
        now = self.clock()
        if now < self.next_scan or not self.chat.federation.store.status().peers:
            return
        self.next_scan = now + 2
        with connection(self.path) as db:
            row = db.execute(
                """SELECT s.account FROM sessions s JOIN users u ON u.account=s.account
                   WHERE s.status='online' AND u.deleted_at IS NULL AND s.account>?
                   AND s.last_seen_at>? ORDER BY s.account LIMIT 1""",
                (self.last_account, now - 90),
            ).fetchone()
        if row is None:
            self.last_account = ""
            return
        account = row["account"]
        self.last_account = account
        try:
            self.discover(account)
            self.refresh_pending(account)
        except ContractError:
            # Session/peer changes may race with the scan; the ordinary list
            # path and the next cycle retry with the current identity.
            return

    def discover(self, account):
        viewer = self.directory.viewer(account)
        local = viewer.user.instance_id
        result = self.directory.remote.inbox(account, Inbox())
        for origin in result.pages:
            page = origin
            while True:
                self.remember(viewer, page.items)
                if page.next_before_request_id is None:
                    break
                try:
                    following = self.directory.remote.inbox(
                        account,
                        Inbox(
                            instance_id=origin.origin.instance_id,
                            before_request_id=page.next_before_request_id,
                        ),
                    )
                except ContractError as error:
                    if error.status != 403:
                        raise
                    break
                if not following.pages:
                    break
                page = following.pages[0]
        with connection(self.path, write=True) as db:
            changed = db.execute(
                """UPDATE bb_notices SET state='invalidated'
                   WHERE recipient=? AND state='pending' AND id IN (
                     SELECT n.notice_id FROM chat_app_enrollment n
                     LEFT JOIN federation_group_requests r ON n.request_id=r.id
                     WHERE (n.group_instance=? AND (r.id IS NULL OR r.state='superseded'))
                     OR (n.group_instance,n.group_id) IN (
                       SELECT instance_id,group_id FROM federation_dissolved_groups))
                   RETURNING id,recipient""",
                (account, local),
            ).fetchall()
            notices.publish_changes(db, changed, chat_store.timestamp(self.clock))

    def remember(self, viewer, requests):
        local = viewer.user.instance_id
        for item in requests:
            id = group_address(local, item.group)
            key = (item.group.instance_id, item.group.group_id, item.request_id)
            with connection(self.path) as db:
                if _notice_exists(db, viewer.account, key):
                    continue
            self.directory.remember_group(local, item.group)
            kind = (
                notices.INVITATION if item.kind == "invitation" else notices.APPLICATION
            )
            title = "入群邀请" if kind == notices.INVITATION else "入群申请"
            subject = item.actor if kind == notices.INVITATION else item.user
            card = self.directory.user_card(local, subject)
            name = card.username if card else "一位用户"
            try:
                profile = self.directory.group_profile(viewer, item.group, refresh=True)
            except ContractError:
                profile = None
            group_label = f"「{item.group_name}」"
            if profile:
                group_label += f"（群号：{profile['group_number']}）"
            text = (
                f"{name}邀请你加入{group_label}"
                if kind == notices.INVITATION
                else f"{name}申请加入{group_label}"
            )
            with connection(self.path, write=True) as db:
                if _notice_exists(db, viewer.account, key):
                    continue
                notice_id = notices.insert(
                    db,
                    viewer.account,
                    kind,
                    title,
                    text,
                    item.created_at,
                    link=("conversation", id.replace(":", "_", 1)),
                )
                db.execute(
                    "INSERT INTO chat_app_enrollment VALUES (?,?,?,?)",
                    (notice_id, *key),
                )

    def execute(self, account, body):
        with connection(self.path) as db:
            ref = db.execute(
                """SELECT m.* FROM chat_app_enrollment m
                   JOIN bb_notices n ON n.id=m.notice_id
                   WHERE m.notice_id=? AND n.recipient=?""",
                (body.notification_id, account),
            ).fetchone()
            if ref is None:
                return None
            row = notices.get(db, account, body.notification_id)
            if not notices.check_action(row, body.action_id):
                return notices.view(row)
        target = GroupRef(instance_id=ref["group_instance"], group_id=ref["group_id"])
        accept = body.action_id in ("accept", "approve")
        self.chat.decide(
            account,
            EnrollmentDecision(
                group=target, request_id=ref["request_id"], accept=accept
            ),
        )
        viewer = self.directory.viewer(account)
        with connection(self.path, write=True) as db:
            row = notices.get(db, account, body.notification_id)
            if notices.check_action(row, body.action_id):
                notices.process(
                    db, row, body.action_id, chat_store.timestamp(self.clock)
                )
            if accept and row["kind"] == notices.INVITATION:
                self.track(db, viewer, target)
            result = notices.view(notices.get(db, account, body.notification_id))
        if accept and row["kind"] == notices.INVITATION:
            self.refresh_group(viewer, target)
        return result

    @staticmethod
    def track(db, viewer, ref):
        db.execute(
            """INSERT INTO chat_app_group_pending(viewer_id,group_instance,group_id)
               VALUES (?,?,?) ON CONFLICT DO NOTHING""",
            (viewer.user.user_id, ref.instance_id, ref.group_id),
        )

    def refresh_group(self, viewer, ref):
        try:
            self.chat.group_history(
                viewer.account, GroupHistoryQuery(group=ref, limit=1)
            )
        except ContractError:
            return
        with connection(self.path, write=True) as db:
            db.execute(
                """DELETE FROM chat_app_group_pending
                   WHERE (viewer_id,group_instance,group_id)=(?,?,?)""",
                (viewer.user.user_id, ref.instance_id, ref.group_id),
            )
        try:
            self.directory.group_profile(viewer, ref, refresh=True)
        except ContractError:
            pass

    def refresh_pending(self, account):
        viewer = self.directory.viewer(account)
        now = self.clock()
        with connection(self.path, write=True) as db:
            rows = db.execute(
                """UPDATE chat_app_group_pending SET retry_at=?
                   WHERE (viewer_id,group_instance,group_id) IN (
                     SELECT viewer_id,group_instance,group_id FROM chat_app_group_pending
                     WHERE viewer_id=? AND retry_at<=? ORDER BY retry_at LIMIT 8
                   ) RETURNING group_instance,group_id""",
                (now + 3, viewer.user.user_id, now),
            ).fetchall()
        for row in rows:
            self.refresh_group(
                viewer,
                GroupRef(instance_id=row["group_instance"], group_id=row["group_id"]),
            )


def _notice_exists(db, account, key):
    return db.execute(
        """SELECT 1 FROM chat_app_enrollment m JOIN bb_notices n ON n.id=m.notice_id
           WHERE n.recipient=? AND (m.group_instance,m.group_id,m.request_id)=(?,?,?)""",
        (account, *key),
    ).fetchone()
