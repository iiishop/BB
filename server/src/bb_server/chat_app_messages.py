"""Conversation, history and sending over the authoritative stores."""

import itertools
import json
import re
from contextlib import nullcontext
from dataclasses import dataclass

from bb_auth_contract import ContractError
from bb_auth_contract import chat as native_contract
from bb_auth_contract.chat_app import AppSendAttachment
from bb_auth_contract.conversation import direct_id
from bb_auth_contract.federation_chat import (
    DirectMessage,
    DirectSend,
    FederatedGroupMessage,
    GroupHistoryQuery,
    GroupSend,
)
from bb_auth_contract.federation_directory import GroupRef, UserCard, UserRef
from bb_auth_contract.federation_media import GroupPresentation
from bb_auth_contract.profile import PRESENCE_WINDOW_SECONDS

from . import avatars, call_records, chat, chat_queries, chat_recall, chat_store
from . import chat_recall_attempts as recall_attempts
from .chat import fail
from .chat_app_direct_media import DirectMessageRecalled, MissingDirectMessage
from .chat_app_directory import AVAILABLE, GroupAccess, SendDenied, disabled, retry_send
from .chat_app_ids import group_address, projected_group_id, user_id
from .chat_media_metadata import image_display
from .federation_direct_chat import conversation_id
from .federation_tombstones import require_remote_user
from .storage import connection

_REMOTE_DIRECT = re.compile(r"dm:[a-f0-9]{64}")
_TRANSPORT_FAILURE = {502, 503, 504}
_CACHE_ACCESS = {"unpaired", "offline"}
_APP_HISTORY = """(SELECT * FROM federation_group_cache UNION ALL SELECT * FROM chat_app_group_archive)"""


@dataclass(frozen=True)
class _GroupListState:
    revision: int
    visible_after: int
    generation: str | None
    state: str
    latest_position: int
    item: FederatedGroupMessage | None
    quote: FederatedGroupMessage | None
    hidden: tuple[bool, ...]
    preview: FederatedGroupMessage | None
    preview_quote: FederatedGroupMessage | None
    preview_pending: bool
    activity: str | None


def is_projected_direct(id):
    return bool(_REMOTE_DIRECT.fullmatch(id))


def _has_visible_content(payload):
    if payload.get("recall") or payload.get("status") == "recalled":
        return False
    if payload.get("attachment"):
        return True
    text = payload.get("text", "")
    media = payload.get("presentation") or payload
    parts = media.get("segments") or payload.get("content") or ()
    if any(part["type"] in ("image", "media") for part in parts):
        return True
    if parts:
        text = "".join(part.get("text", "") for part in parts)
    if media.get("body_format") == "markdown":
        text = chat.markdown_preview(text)
    return bool(text.strip())


def _preview_row(
    db, source, params, *, hidden=lambda item: False, contiguous_from=None
):
    position = contiguous_from
    for row in chat_queries.summary_candidates(db, source, params):
        if position is not None:
            if row["position"] != position:
                return None
            position -= 1
        payload = json.loads(row["payload"])
        if _has_visible_content(payload) and not hidden(payload):
            return row
    return None


def _contact_preview(item):
    if item is None:
        return None
    return {
        "id": item["id"],
        "sender_account": item["sender_account"],
        "sender_username": item["sender_username"],
        "sender_id": item.get("sender_id"),
        "preview_body": chat.preview(item),
    }


class AppMessages:
    def __init__(self, directory, media):
        self.directory = directory
        self.chat = directory.chat
        self.recovery = directory.recovery
        self.path = directory.path
        self.clock = directory.clock
        self.media = media

    def direct_peer(self, viewer, id):
        with connection(self.path) as db:
            return self.resolve_direct_peer(db, self.directory, viewer, id)

    @staticmethod
    def resolve_direct_peer(db, directory, viewer, id, *, generation_for=None):
        sid = id.removeprefix("dm:")
        row = db.execute(
            """SELECT peer_instance,peer_user_id FROM federation_direct_sessions
               WHERE id=? AND local_user_id=?""",
            (sid, viewer.user.user_id),
        ).fetchone()
        if row:
            peer = UserRef(
                instance_id=row["peer_instance"], user_id=row["peer_user_id"]
            )
            require_remote_user(db, peer)
            return peer
        # A search result may open a direct chat before its first message exists.
        for row in db.execute(
            "SELECT instance_id,user_id FROM chat_app_people WHERE instance_id!=?",
            (viewer.user.instance_id,),
        ):
            peer = UserRef(**dict(row))
            if conversation_id(viewer.user, peer) == sid:
                require_remote_user(db, peer)
                return peer
        if peer := directory.call_peer(
            viewer, pair_id=sid, connection_db=db, generation_for=generation_for
        ):
            return peer
        fail(404, "not_found")

    def direct_capability(self, peer):
        return (
            AVAILABLE
            if self.recovery._generation(peer.instance_id)
            else disabled("unpaired")
        )

    def native_message(self, viewer, item):
        if item["kind"] == "system":
            return item
        quote = item.get("reply_to")
        quote_account = (
            quote["sender_account"] if quote and not quote.get("recalled") else None
        )
        with connection(self.path) as db:
            rows = db.execute(
                "SELECT account,username,federation_id FROM users WHERE account IN (?,?,?)",
                (item["sender_account"], item.get("target_account"), quote_account),
            ).fetchall()
        cards = {row["account"]: row for row in rows}
        local = viewer.user.instance_id
        if sender := cards.get(item["sender_account"]):
            item["sender_id"] = user_id(
                UserRef(instance_id=local, user_id=sender["federation_id"])
            )
            item.setdefault("sender_username", sender["username"])
        if target := cards.get(item.get("target_account")):
            item["target_user_id"] = user_id(
                UserRef(instance_id=local, user_id=target["federation_id"])
            )
        if quoted_sender := cards.get(quote_account):
            item["reply_to"] = {
                **quote,
                "sender_id": user_id(
                    UserRef(instance_id=local, user_id=quoted_sender["federation_id"])
                ),
            }
        return item

    def display_author(self, viewer, ref):
        if ref == viewer.user:
            return viewer.account, viewer.username
        local = viewer.user.instance_id
        if card := self.directory.user_card(local, ref):
            return card.account, card.username
        # Early peer copies only contain the stable author reference. A deleted
        # or currently unreachable author is displayed without an invented name.
        return "10000000", "未知用户"

    def direct_message(self, viewer, item):
        account, name = self.display_author(viewer, item.sender)
        recipient, _ = self.display_author(viewer, item.recipient)
        presentation = item.presentation
        out = {
            "id": item.id,
            "position": item.position,
            "created_at": item.created_at,
            "sender_account": account,
            "sender_username": name,
            "sender_id": user_id(item.sender),
            "target_account": recipient,
            "target_user_id": user_id(item.recipient),
        }
        info, fields = (
            recall_attempts.projected(
                self.path, viewer.account, "dm:" + item.conversation_id, item.id
            )
            if not item.recall
            else (item.recall, {})
        )
        if info is None:
            try:
                out.update(
                    self._render_parts(
                        presentation.segments if presentation else (),
                        presentation.kind if presentation else "text",
                        item.text,
                        lambda media: self.media.direct.project(viewer, item, media),
                        viewer,
                    )
                )
            except DirectMessageRecalled as recalled:
                info, fields = recalled.info, recalled.fields
        out.update(fields)
        if info is not None:
            return {**out, "kind": "body", "status": "recalled", "recall": info}
        if presentation and presentation.body_format:
            out["body_format"] = presentation.body_format
        if item.reply_to:
            with connection(self.path) as db:
                row = db.execute(
                    """SELECT m.payload FROM federation_direct_messages m
                       JOIN federation_direct_sessions s ON s.id=m.session_id
                       WHERE m.session_id=? AND m.id=? AND m.confirmed=1 AND s.local_user_id=?""",
                    (item.conversation_id, item.reply_to, viewer.user.user_id),
                ).fetchone()
            quote = DirectMessage.model_validate_json(row["payload"]) if row else None
            author = quote.sender if quote else None
            out["reply_to"] = self._render_quote(
                viewer, "dm:" + item.conversation_id, item.reply_to, quote, author
            )
        return out

    def group_message(self, viewer, ref, item, quote=None):
        key = group_address(viewer.user.instance_id, ref)
        generation = (
            self.recovery._generation(ref.instance_id)
            if ref.instance_id != viewer.user.instance_id
            else None
        )
        out = {
            "id": item.id,
            "position": item.position,
            "created_at": item.created_at,
            "conversation": chat_store.group_ref(key),
        }
        if item.kind == "system":
            return {
                **out,
                "kind": "system",
                "system": (
                    {
                        "type": "group.announcement_published",
                        "announcement_id": item.announcement_id,
                    }
                    if item.announcement_id
                    else {"type": "text"}
                ),
                "text": item.text,
            }
        account, name = self.display_author(viewer, item.author)
        out.update(
            sender_account=account,
            sender_username=name,
            sender_id=user_id(item.author) if item.author else None,
        )
        info, fields = (
            recall_attempts.projected(
                self.path, viewer.account, key, item.id, generation
            )
            if not item.recall
            else (item.recall, {})
        )
        out.update(fields)
        if info:
            return {**out, "kind": "body", "status": "recalled", "recall": info}
        out.update(
            self._render_parts(
                item.segments or (),
                item.kind,
                item.text,
                lambda media: self.media.project(viewer, ref, item, media),
                viewer,
            )
        )
        if item.body_format:
            out["body_format"] = item.body_format
        if item.reply_to:
            out["reply_to"] = self._render_quote(
                viewer,
                key,
                item.reply_to,
                quote,
                quote.author if quote else None,
                generation,
            )
        return out

    def _render_parts(self, segments, kind, fallback, project, viewer):
        contents, attachment = [], None
        for segment in segments:
            if segment.type == "text":
                part = {"type": "text", "text": segment.text}
                if segment.mention:
                    card = self.directory.user_card(
                        viewer.user.instance_id, segment.mention
                    )
                    if card:
                        part.update(type="mention", account=card.account)
                contents.append(part)
            else:
                media = project(segment.media)
                if kind == "attachment":
                    attachment = media
                else:
                    part = {
                        "type": "image",
                        "media_id": media["media_id"],
                        **image_display(media),
                    }
                    if segment.markdown_source:
                        part["markdown_source"] = segment.markdown_source
                    contents.append(part)
        if not contents and attachment is None:
            contents.append({"type": "text", "text": fallback or "[消息]"})
        return {
            "kind": "attachment" if attachment else "body",
            "content": None if attachment else contents,
            "attachment": attachment,
        }

    def _render_quote(
        self, viewer, conversation_id, id, quote, author, generation=None
    ):
        account, username = (
            self.display_author(viewer, author) if author else (None, None)
        )
        out = {
            "message_id": id,
            "sender_account": account,
            "sender_username": username,
            "preview": quote.text[:160] if quote else "消息",
        }
        recalled = quote is not None and quote.recall is not None
        if not recalled:
            info, _ = recall_attempts.projected(
                self.path, viewer.account, conversation_id, id, generation
            )
            recalled = info is not None
        if recalled:
            out.update(preview=chat_recall.RECALLED_QUOTE, recalled=True)
        elif author is not None:
            out["sender_id"] = user_id(author)
        return out

    def _direct_history(self, viewer, sid, after, before, limit):
        bound, direction = ("<", "DESC") if before is not None else (">", "ASC")
        cursor = before if before is not None else after or 0
        with connection(self.path) as db:
            rows = db.execute(
                f"""SELECT m.payload FROM federation_direct_messages m
                    JOIN federation_direct_sessions s ON s.id=m.session_id
                    WHERE s.id=? AND s.local_user_id=? AND m.confirmed=1
                    AND position {bound} ? ORDER BY position {direction} LIMIT ?""",
                (sid, viewer.user.user_id, cursor, limit + 1),
            ).fetchall()
        items = [
            self.direct_message(viewer, DirectMessage.model_validate_json(row[0]))
            for row in rows[:limit]
        ]
        if items:
            cursor = items[-1]["position"]
        if before is not None:
            items.reverse()
        return {"items": items, "next_position": cursor, "has_more": len(rows) > limit}

    def _native_group_history(self, viewer, ref, after, before, limit, association):
        bound, direction = ("<", "DESC") if before is not None else (">", "ASC")
        cursor = before if before is not None else after or 0
        with connection(self.path) as db:
            membership = chat_store.active_membership(db, viewer.account, ref.group_id)
            rows = db.execute(
                f"""SELECT * FROM (
                       SELECT position,payload,0 AS projected FROM messages WHERE conversation_id=?
                       UNION ALL
                       SELECT position,payload,1 FROM federation_group_messages
                       WHERE group_id=? AND position>?
                    ) WHERE position {bound} ? ORDER BY position {direction} LIMIT ?""",
                (
                    ref.group_id,
                    ref.group_id,
                    membership["history_through"],
                    cursor,
                    limit + 1,
                ),
            ).fetchall()
            native = {
                item["id"]: item
                for item in (
                    json.loads(row["payload"])
                    for row in rows[:limit]
                    if not row["projected"]
                )
            }
            chat_queries.project_messages(
                db, viewer.account, native.values(), association
            )
        items = []
        for row in rows[:limit]:
            if row["projected"]:
                item = FederatedGroupMessage.model_validate_json(row["payload"])
                quote = self._quote(viewer, ref, item)
                items.append(self.group_message(viewer, ref, item, quote))
            else:
                item = native[json.loads(row["payload"])["id"]]
                items.append(self.native_message(viewer, item))
        if items:
            cursor = items[-1]["position"]
        if before is not None:
            items.reverse()
        return {"items": items, "next_position": cursor, "has_more": len(rows) > limit}

    def _quote(self, viewer, ref, item, *, snapshot=None):
        if not item.reply_to:
            return None
        with (
            nullcontext(snapshot)
            if snapshot is not None
            else connection(self.path) as db
        ):
            if ref.instance_id == viewer.user.instance_id:
                row = db.execute(
                    """SELECT payload FROM federation_group_messages
                       WHERE group_id=? AND id=?""",
                    (ref.group_id, item.reply_to),
                ).fetchone()
                projecting_native = row is None
                if projecting_native:
                    row = db.execute(
                        """SELECT m.*,u.federation_id AS local_author FROM messages m
                           LEFT JOIN users u ON u.account=m.sender
                           WHERE m.conversation_id=? AND m.id=?""",
                        (ref.group_id, item.reply_to),
                    ).fetchone()
            else:
                projecting_native = False
                row = db.execute(
                    f"""SELECT payload FROM {_APP_HISTORY}
                       WHERE viewer_id=? AND group_instance=? AND group_id=?
                       AND json_extract(payload,'$.id')=?""",
                    (viewer.user.user_id, ref.instance_id, ref.group_id, item.reply_to),
                ).fetchone()
            if row is None:
                return None
            if projecting_native:
                from .federation_group_chat import _legacy_message

                return _legacy_message(db, viewer.user.instance_id, row)
            return FederatedGroupMessage.model_validate_json(row["payload"])

    def history(
        self, account, id, after=None, before=None, limit=50, association=False
    ):
        viewer = self.directory.viewer(account)
        if after is not None and before is not None:
            fail(422, "validation_error")
        if is_projected_direct(id):
            peer = self.direct_peer(viewer, id)
            return {
                **self._direct_history(viewer, id[3:], after, before, limit),
                "send_capability": self.direct_capability(peer),
            }
        if id.startswith("dm:"):
            result = chat_queries.history(
                self.path, account, id, after, before, limit, association
            )
            result["items"] = [
                self.native_message(viewer, item) for item in result["items"]
            ]
            return {**result, "send_capability": AVAILABLE}
        ref = self.directory.resolve_group(viewer, id)
        if ref.instance_id == viewer.user.instance_id:
            page = self._native_group_history(
                viewer, ref, after, before, limit, association
            )
            return {**page, "send_capability": AVAILABLE}

        query = GroupHistoryQuery(
            group=ref,
            after_position=after,
            before_position=before,
            limit=min(limit, 20),
        )
        access = self.directory.group_access(viewer, ref)
        state = access.state
        if state == "dissolved":
            fail(404, "not_found")
        if (
            access.grant is not None
            and access.grant["revision"] > 0
            and not access.grant["active"]
        ):
            return self._archived_group_page(viewer, ref, query, access.capability)
        if state not in _CACHE_ACCESS:
            try:
                data = self.chat.group_history(account, query)
            except ContractError as error:
                if error.status == 404:
                    current = self.directory.group_access(viewer, ref)
                    if (
                        current.grant is not None
                        and current.grant["revision"] > 0
                        and not current.grant["active"]
                    ):
                        return self._archived_group_page(
                            viewer, ref, query, current.capability
                        )
                if error.status not in _TRANSPORT_FAILURE and error.body["error"][
                    "code"
                ] not in ("peer_required", "pairing_changed"):
                    raise
                self.mark_unreachable(viewer, ref, access.grant)
            else:
                return self._remote_group_page(viewer, ref, data, AVAILABLE)

        data = self.recovery.cached_history(account, query)
        access = self.directory.group_access(viewer, ref)
        return self._remote_group_page(viewer, ref, data, access.capability)

    def _archived_group_page(self, viewer, ref, query, capability):
        bound, direction = (
            ("<", "DESC") if query.before_position is not None else (">", "ASC")
        )
        cursor = (
            query.before_position
            if query.before_position is not None
            else query.after_position or 0
        )
        with connection(self.path) as db:
            rows = db.execute(
                f"""SELECT a.payload FROM chat_app_group_archive a
                    JOIN federation_group_cache_grants g USING(viewer_id,group_instance,group_id)
                    WHERE (a.viewer_id,a.group_instance,a.group_id)=(?,?,?)
                    AND g.active=0 AND a.position {bound} ? ORDER BY a.position {direction} LIMIT ?""",
                (
                    viewer.user.user_id,
                    ref.instance_id,
                    ref.group_id,
                    cursor,
                    query.limit + 1,
                ),
            ).fetchall()
        entries = [
            FederatedGroupMessage.model_validate_json(row["payload"])
            for row in rows[: query.limit]
        ]
        if entries:
            cursor = entries[-1].position
        if query.before_position is not None:
            entries.reverse()
        quotes = {entry.id: entry for entry in entries}
        return {
            "items": [
                self.group_message(
                    viewer,
                    ref,
                    entry,
                    quotes.get(entry.reply_to) or self._quote(viewer, ref, entry),
                )
                for entry in entries
            ],
            "next_position": cursor,
            "has_more": len(rows) > query.limit,
            "send_capability": capability,
        }

    def _remote_group_page(self, viewer, ref, data, capability):
        quotes = {item.id: item for item in data.items}
        return {
            "items": [
                self.group_message(
                    viewer,
                    ref,
                    item,
                    quotes.get(item.reply_to) or self._quote(viewer, ref, item),
                )
                for item in data.items
            ],
            "next_position": data.next_position,
            "has_more": data.has_more,
            "send_capability": capability,
        }

    def mark_unreachable(self, viewer, ref, grant):
        if grant is None:
            return
        with connection(self.path, write=True) as db:
            db.execute(
                """UPDATE federation_group_cache_grants SET reachable=0
                   WHERE viewer_id=? AND group_instance=? AND group_id=?
                   AND active=1 AND revision=? AND verified_generation IS ?
                   AND retry_at=?""",
                (
                    viewer.user.user_id,
                    ref.instance_id,
                    ref.group_id,
                    grant["revision"],
                    grant["verified_generation"],
                    grant["retry_at"],
                ),
            )

    def _remote_draft(self, viewer, body, outgoing_media):
        if isinstance(body, AppSendAttachment):
            return (
                "[附件]",
                [],
                GroupPresentation(
                    kind="attachment", segments=[outgoing_media(body.media_id)]
                ),
            )
        segments = []
        mentions = {}
        for part in body.content:
            if part.type == "image":
                segment = outgoing_media(part.media_id)
                segments.append(
                    segment.model_copy(
                        update={"markdown_source": part.markdown_source}
                    ).model_dump()
                )
                continue
            if part.type == "mention":
                card = self._mention_card(viewer, part.account, part.user_id)
                mentions[user_id(card.user)] = card.user
                segments.append(
                    {"type": "text", "text": "@" + card.username, "mention": card.user}
                )
                continue
            if not part.mentions:
                segments.append({"type": "text", "text": part.text})
                continue
            text = part.text.encode("utf-16-le")
            offset = 0
            for mention in part.mentions:
                card = self._mention_card(viewer, mention.account, mention.user_id)
                mentions[user_id(card.user)] = card.user
                start, end = mention.start * 2, mention.end * 2
                if offset < start:
                    segments.append(
                        {"type": "text", "text": text[offset:start].decode("utf-16-le")}
                    )
                segments.append(
                    {"type": "text", "text": "@" + card.username, "mention": card.user}
                )
                offset = end
            if offset < len(text):
                segments.append(
                    {"type": "text", "text": text[offset:].decode("utf-16-le")}
                )
        for account in body.mentioned_accounts:
            card = self._mention_card(viewer, account, None)
            mentions[user_id(card.user)] = card.user
        if len(segments) > 300 or len(mentions) > 100:
            fail(422, "validation_error")
        value = "".join(part.get("text", "[图片]") for part in segments)
        presentation = (
            GroupPresentation(body_format=body.body_format, segments=segments)
            if body.body_format
            or len(value) > 1600
            or any(part["type"] == "media" or part.get("mention") for part in segments)
            else None
        )
        return value[:1600], list(mentions.values()), presentation

    def _mention_card(self, viewer, account, id):
        if id:
            return self.directory.selected_user(viewer, id)
        return self.chat._viewer(viewer.user.instance_id, account)

    def _native_send_request(self, viewer, body, id, peer):
        model = (
            native_contract.SendAttachment
            if isinstance(body, AppSendAttachment)
            else native_contract.SendMessage
        )
        payload = body.model_dump(exclude={"target_account", "conversation"})
        for part in payload.get("content", []):
            if target := part.pop("user_id", None):
                part["account"] = self._mention_card(
                    viewer, part["account"], target
                ).account
            for selection in part.get("mentions") or ():
                if target := selection.pop("user_id", None):
                    selection["account"] = self._mention_card(
                        viewer, selection["account"], target
                    ).account
        return model.model_validate(
            {
                **payload,
                **(
                    {"target_account": peer}
                    if peer
                    else {"conversation": chat_store.group_ref(id)}
                ),
            }
        )

    def _needs_group_adapter(self, viewer, body, ref):
        if ref.instance_id != viewer.user.instance_id:
            return True
        if not isinstance(body, AppSendAttachment):
            for part in body.content:
                targets = (
                    (part,)
                    if part.type == "mention"
                    else getattr(part, "mentions", None) or ()
                )
                if any(
                    selection.user_id
                    and self._mention_card(
                        viewer, selection.account, selection.user_id
                    ).user.instance_id
                    != viewer.user.instance_id
                    for selection in targets
                ):
                    return True
        with connection(self.path) as db:
            return (
                body.reply_to_message_id
                and db.execute(
                    "SELECT 1 FROM federation_group_messages WHERE group_id=? AND id=?",
                    (ref.group_id, body.reply_to_message_id),
                ).fetchone()
                is not None
            )

    def send(self, account, body, association=False):
        viewer = self.directory.viewer(account)
        id = (
            body.conversation.id
            if body.conversation
            else direct_id(account, body.target_account)
        )
        if is_projected_direct(id):
            peer = self.direct_peer(viewer, id)
            capability = self.direct_capability(peer)
            if not capability["can_send"]:
                raise SendDenied(capability)
            text, _, presentation = self._remote_draft(
                viewer,
                body,
                lambda mid: self.media.direct.outgoing(viewer, id[3:], mid),
            )
            try:
                self.directory.user_card(viewer.user.instance_id, peer)
                result = self.chat.direct_send(
                    account,
                    DirectSend(
                        peer=peer,
                        client_nonce=body.client_nonce,
                        text=text,
                        reply_to=body.reply_to_message_id,
                        presentation=presentation,
                    ),
                )
            except ContractError as error:
                if error.status in _TRANSPORT_FAILURE:
                    retry_send()
                if error.body["error"]["code"] in ("peer_required", "pairing_changed"):
                    capability = self.direct_capability(peer)
                    if not capability["can_send"]:
                        raise SendDenied(capability) from None
                    retry_send()
                raise
            return self.direct_message(viewer, result.message)
        if id.startswith("dm:"):
            with connection(self.path) as db:
                peer = chat_store.direct_peer(db, account, id)
            return self.native_message(
                viewer,
                chat.submit(
                    self.path,
                    account,
                    self._native_send_request(viewer, body, id, peer),
                    self.clock,
                    association,
                ),
            )
        ref = self.directory.resolve_group(viewer, id)
        access = self.directory.group_access(viewer, ref)
        access.require_send()
        if not self._needs_group_adapter(viewer, body, ref):
            try:
                return self.native_message(
                    viewer,
                    chat.submit(
                        self.path,
                        account,
                        self._native_send_request(viewer, body, id, None),
                        self.clock,
                        association,
                        local_id=viewer.user.instance_id,
                    ),
                )
            except ContractError as error:
                latest = self.directory.group_access(viewer, ref).capability
                if error.status == 404 and not latest["can_send"]:
                    raise SendDenied(latest) from None
                raise

        generation = self.recovery._generation(ref.instance_id)
        try:
            text, mentions, presentation = self._remote_draft(
                viewer, body, lambda mid: self.media.outgoing(viewer, access, mid)
            )
            draft = GroupSend(
                group=ref,
                client_nonce=body.client_nonce,
                text=text,
                reply_to=body.reply_to_message_id,
                mentions=mentions,
                presentation=presentation,
            )
            item = self.chat.group_delivery(
                account,
                draft,
                access.grant["revision"] if access.grant else None,
                generation=access.grant["verified_generation"]
                if access.grant
                else None,
            )
        except ContractError as error:
            code = error.body["error"]["code"]
            if error.status in _TRANSPORT_FAILURE:
                self.mark_unreachable(viewer, ref, access.grant)
                retry_send()
            if code in ("peer_required", "pairing_changed"):
                current = self.directory.group_access(viewer, ref)
                current.require_send()
                retry_send()
            if error.status == 404 or code == "group_grant_changed":
                try:
                    self.chat.group_history(
                        account, GroupHistoryQuery(group=ref, limit=1)
                    )
                except ContractError:
                    latest = self.directory.group_access(viewer, ref).capability
                    if not latest["can_send"]:
                        raise SendDenied(latest) from None
                if code == "group_grant_changed":
                    retry_send()
            raise
        if access.grant:
            from bb_auth_contract.federation_chat import GroupGrant

            (item,) = self.chat.group.cache(
                viewer.user,
                ref,
                GroupGrant(
                    active=True,
                    revision=access.grant["revision"],
                    visible_after=access.grant["visible_after"],
                ),
                [item],
                generation=generation,
            )
        return self.group_message(viewer, ref, item, self._quote(viewer, ref, item))

    def locate(self, viewer, message_id):
        with connection(self.path) as db:
            row = db.execute(
                "SELECT conversation_id, position FROM messages WHERE id=?",
                (message_id,),
            ).fetchone()
            if row:
                return row["conversation_id"], row["position"]
            row = db.execute(
                """SELECT m.session_id,m.position FROM federation_direct_messages m
                   JOIN federation_direct_sessions s ON s.id=m.session_id
                   WHERE m.id=? AND m.confirmed=1 AND s.local_user_id=?""",
                (message_id, viewer.user.user_id),
            ).fetchone()
            if row:
                return "dm:" + row["session_id"], row["position"]
            row = db.execute(
                "SELECT group_id,position FROM federation_group_messages WHERE id=?",
                (message_id,),
            ).fetchone()
            if row:
                return row["group_id"], row["position"]
            row = db.execute(
                f"""SELECT group_id,group_instance,position FROM {_APP_HISTORY}
                   WHERE viewer_id=? AND json_extract(payload,'$.id')=?""",
                (viewer.user.user_id, message_id),
            ).fetchone()
        if row:
            ref = GroupRef(instance_id=row["group_instance"], group_id=row["group_id"])
            return group_address(viewer.user.instance_id, ref), row["position"]
        fail(404, "not_found")

    def _anchor(self, account, message_id, association):
        viewer = self.directory.viewer(account)
        id, position = self.locate(viewer, message_id)
        page = self.history(
            account, id, after=position - 1, limit=1, association=association
        )
        for item in page["items"]:
            if item["id"] == message_id:
                return id, item
        fail(404, "not_found")

    def message(self, account, message_id, association):
        return self._anchor(account, message_id, association)[1]

    def context(
        self,
        account,
        message_id,
        before_limit,
        after_limit,
        association,
        *,
        expected_conversation=None,
    ):
        id, anchor = self._anchor(account, message_id, association)
        if expected_conversation is not None and expected_conversation != id:
            fail(404, "not_found")
        position = anchor["position"]
        before = self._context_side(
            account, id, position, before_limit, association, before=True
        )
        after = self._context_side(
            account, id, position, after_limit, association, before=False
        )
        items = [*before["items"], anchor, *after["items"]]
        missing = []
        truncated = False
        for first, second in itertools.pairwise(items):
            left, right = first["position"] + 1, second["position"]
            room = 100 - len(missing)
            missing.extend(range(left, min(right, left + room)))
            truncated |= right - left > room
        if id.startswith("group:"):
            target = {"conversation": chat_store.group_ref(id)}
        elif is_projected_direct(id):
            target = {
                "conversation": {"type": "direct", "id": id},
                "peer_account": anchor["target_account"]
                if anchor["sender_id"] == user_id(self.directory.viewer(account).user)
                else anchor["sender_account"],
            }
        else:
            with connection(self.path) as db:
                target = {"peer_account": chat_store.direct_peer(db, account, id)}
        return {
            **target,
            "anchor_message_id": message_id,
            "range": {
                "start_position": items[0]["position"],
                "end_position": items[-1]["position"],
            },
            "before_has_more": before["has_more"],
            "after_has_more": after["has_more"],
            "missing_positions": missing,
            "missing_truncated": truncated,
            "reply_relations": "inline",
            "items": items,
        }

    def _context_side(self, account, id, position, limit, association, *, before):
        items = []
        cursor = position
        bound = "before" if before else "after"
        while True:
            page = self.history(
                account,
                id,
                limit=max(1, limit - len(items)),
                association=association,
                **{bound: cursor},
            )
            if limit == 0:
                return {"items": [], "has_more": bool(page["items"])}
            if before:
                items[:0] = page["items"]
            else:
                items.extend(page["items"])
            if len(items) >= limit or not page["has_more"] or not page["items"]:
                return {"items": items, "has_more": page["has_more"]}
            cursor = page["next_position"]

    def _listed_direct_message(self, viewer, payload):
        item = DirectMessage.model_validate_json(payload)
        try:
            result = self.direct_message(viewer, item)
        except MissingDirectMessage:
            # Lifecycle sync can remove the session after the list query selects it.
            return None
        # Text-only messages never enter the media authorization check.
        with connection(self.path) as db:
            current = db.execute(
                """SELECT m.payload FROM federation_direct_messages m
                   JOIN federation_direct_sessions s ON s.id=m.session_id
                   WHERE s.local_user_id=? AND m.session_id=? AND m.id=? AND m.confirmed=1""",
                (viewer.user.user_id, item.conversation_id, item.id),
            ).fetchone()
        return result if current is not None and current["payload"] == payload else None

    def _direct_summary(self, viewer, address, last, association=False):
        remote = is_projected_direct(address)
        if remote:
            source = """SELECT m.position,m.payload FROM federation_direct_messages m
                        JOIN federation_direct_sessions s ON s.id=m.session_id
                        WHERE s.id=? AND s.local_user_id=? AND m.confirmed=1"""
            params = (address[3:], viewer.user.user_id)
            tail_query = "SELECT last_position FROM federation_direct_sessions WHERE id=? AND local_user_id=?"
            self.direct_peer(viewer, address)
        else:
            source = "SELECT position,payload FROM messages WHERE conversation_id=?"
            params = (address,)
            tail_query = "SELECT last_position FROM chat_conversations WHERE id=?"
        with connection(self.path) as db:
            if not remote:
                chat_store.authorize(db, viewer.account, address)
            tail = db.execute(tail_query, params).fetchone()
            if tail is None:
                fail(404, "not_found")
            missed = call_records.missed_calls_by_position(db, viewer.user, address)
            newest_missed = next(
                (call for call in missed.values() if call["unread"]), None
            )
            activity = chat_queries.summary_activity(db, source, params)

            def select_preview(skip_position):
                row = _preview_row(
                    db,
                    source,
                    params,
                    hidden=lambda item: (
                        skip_position(item["position"])
                        or (
                            remote
                            and recall_attempts.hidden(
                                db, viewer.account, address, item["id"], None
                            )
                        )
                    ),
                )
                if row is None:
                    return None
                payload = row["payload"]
                if remote:
                    return payload
                item = json.loads(payload)
                return chat_queries.project_messages(
                    db, viewer.account, [item], association
                )[0]

            selected = select_preview(
                lambda position: position in missed and not missed[position]["unread"]
            )
            fallback = (
                select_preview(
                    lambda position: (
                        position >= newest_missed["position"] or position in missed
                    )
                )
                if newest_missed is not None
                else None
            )

        def project_preview(payload):
            if payload is None:
                return None
            preview = (
                self._listed_direct_message(viewer, payload)
                if remote
                else self.native_message(viewer, payload)
            )
            if preview is None or preview.get("status") == "recalled":
                return None
            return call_records.project(self.path, [preview], viewer.user)[0]

        return {
            "preview_message": project_preview(selected),
            "last_activity_at": activity or last["created_at"],
            "latest_position": tail["last_position"],
            **(
                {
                    "missed_call_unread": {
                        "position": newest_missed["position"],
                        "message_id": newest_missed["message_id"],
                    },
                    "fallback_preview": project_preview(fallback),
                }
                if newest_missed is not None
                else {}
            ),
        }

    def mark_missed_seen(self, account, address, position):
        if not address.startswith("dm:"):
            fail(404, "not_found")
        viewer = self.directory.viewer(account)
        if is_projected_direct(address):
            self.direct_peer(viewer, address)
        with connection(self.path, write=True) as db:
            if is_projected_direct(address):
                if (
                    db.execute(
                        "SELECT 1 FROM federation_direct_sessions WHERE id=? AND local_user_id=?",
                        (address[3:], viewer.user.user_id),
                    ).fetchone()
                    is None
                ):
                    fail(404, "not_found")
            else:
                chat_store.authorize(db, account, address)
            seen = call_records.mark_missed_seen(
                db, viewer.user, account, address, position, self.clock
            )
        return {"seen_through_position": seen}

    def _group_list_state(self, viewer, ref, address):
        scope = (viewer.user.user_id, ref.instance_id, ref.group_id)
        with connection(self.path) as db:
            grant = self.recovery._group_row(db, viewer.user, ref)
            if grant is None or not grant["revision"]:
                return None
            state = self.recovery._link_group(grant)
            # Only the current period's store is eligible for the row preview.
            table = (
                "federation_group_cache"
                if grant["active"]
                else "chat_app_group_archive"
            )
            source = f"""SELECT position,payload FROM {table}
                         WHERE (viewer_id,group_instance,group_id)=(?,?,?) AND position>?"""
            params = (*scope, grant["visible_after"])
            row = next(chat_queries.summary_candidates(db, source, params), None)
            tail = max(
                grant["visible_after"],
                grant["sync_after"] or 0,
                row["position"] if row is not None else 0,
            )
            item = (
                FederatedGroupMessage.model_validate_json(row["payload"])
                if row is not None and state != "checking"
                else None
            )
            generation = grant["verified_generation"]
            try:
                quote = (
                    self._quote(viewer, ref, item, snapshot=db)
                    if item is not None
                    else None
                )
            except ContractError as error:
                if error.status != 404:
                    raise
                # The row can still be listed when its preview cannot be resolved.
                item = quote = None
            hidden = (
                tuple(
                    recall_attempts.hidden(db, viewer.account, address, mid, generation)
                    for mid in (item.id, item.reply_to)
                    if mid is not None
                )
                if item is not None
                else ()
            )
            preview = preview_quote = activity = None
            pending = state == "checking"
            if not pending:
                activity = chat_queries.summary_activity(db, source, params)
                p_row = _preview_row(
                    db,
                    source,
                    params,
                    hidden=lambda payload: recall_attempts.hidden(
                        db, viewer.account, address, payload["id"], generation
                    ),
                    contiguous_from=tail,
                )
                if p_row is not None:
                    preview = FederatedGroupMessage.model_validate_json(
                        p_row["payload"]
                    )
                    try:
                        preview_quote = self._quote(viewer, ref, preview, snapshot=db)
                    except ContractError as error:
                        if error.status != 404:
                            raise
                        preview = None
                # A sparse cache is not evidence that the missing history was
                # erased. The existing group sync cursor fills this range.
                if preview is None:
                    count = db.execute(
                        f"SELECT count(*) FROM ({source})", params
                    ).fetchone()[0]
                    pending = count != tail - grant["visible_after"] or (
                        grant["active"] and grant["summary_complete_through"] != tail
                    )
            return _GroupListState(
                grant["revision"],
                grant["visible_after"],
                generation,
                state,
                tail,
                item,
                quote,
                hidden,
                preview,
                preview_quote,
                pending,
                activity,
            )

    def _listed_remote_group(self, viewer, ref, address, include_refs):
        last = preview = None
        stable = False
        for _ in range(2):
            try:
                profile = self.directory.group_profile(viewer, ref)
            except ContractError as error:
                if error.status != 404:
                    raise
                return None
            if profile["status"] == "dissolved":
                return None
            before = self._group_list_state(viewer, ref, address)
            if before is None:
                return None
            try:
                if before.item is not None:
                    last = self.group_message(viewer, ref, before.item, before.quote)
                if before.preview is not None:
                    preview = self.group_message(
                        viewer, ref, before.preview, before.preview_quote
                    )
                    if preview.get("status") == "recalled":
                        preview = None
            except ContractError as error:
                if error.status != 404:
                    raise
                last = None
            current = self._group_list_state(viewer, ref, address)
            if current is None:
                return None
            if current == before:
                stable = True
                break
            # A recall or membership change can land after rendering succeeds.
            # Retry once against the new state and omit the preview if it changes again.
            last = preview = None
        pending = (
            not stable
            or current.preview_pending
            or (current.preview is not None and preview is None)
        )
        return {
            "conversation": profile["conversation"],
            "display_name": profile["name"],
            "group_number": profile["group_number"],
            **({"group_ref": ref} if include_refs else {}),
            "avatar_url": profile["avatar_url"],
            "avatar_version": profile["avatar_version"],
            "last_message": last,
            **({"preview_pending": True} if pending else {"preview_message": preview}),
            "last_activity_at": current.activity or "1970-01-01T00:00:00Z",
            "latest_position": current.latest_position,
            "history_through": current.visible_after,
            "membership_revision": current.revision,
            "send_capability": GroupAccess(ref, None, current.state).capability,
        }

    def _listed_native_group(self, viewer, ref, row, association, include_refs):
        try:
            page = self._native_group_history(
                viewer, ref, None, row["latest_position"] + 1, 1, association
            )
        except ContractError as error:
            if error.status != 404:
                raise
            page = {"items": []}
        with connection(self.path) as db:
            membership = chat_store.active_membership(db, viewer.account, ref.group_id)
            tail = db.execute(
                "SELECT last_position FROM chat_conversations WHERE id=?",
                (ref.group_id,),
            ).fetchone()[0]
            source = """SELECT position,payload,0 AS projected FROM messages
                        WHERE conversation_id=? AND position>?
                        UNION ALL
                        SELECT position,payload,1 FROM federation_group_messages
                        WHERE group_id=? AND position>?"""
            bounds = (ref.group_id, membership["history_through"]) * 2
            activity = chat_queries.summary_activity(db, source, bounds)
            selected = _preview_row(db, source, bounds)
        last = (
            page["items"][0]
            if page["items"]
            and membership["membership_revision"] == row["membership_revision"]
            else None
        )
        preview = None
        if selected is not None:
            current = self._native_group_history(
                viewer, ref, None, selected["position"] + 1, 1, association
            )["items"]
            with connection(self.path) as db:
                after = chat_store.active_membership(db, viewer.account, ref.group_id)
            if (
                current
                and current[0]["position"] == selected["position"]
                and (after["membership_revision"] == membership["membership_revision"])
                and _has_visible_content(current[0])
            ):
                preview = current[0]
        return {
            **row,
            **({"group_ref": ref} if include_refs else {}),
            "last_message": last,
            "preview_message": preview,
            "last_activity_at": activity or row["last_activity_at"],
            "latest_position": max(tail, membership["history_through"]),
            "history_through": membership["history_through"],
            "membership_revision": membership["membership_revision"],
            "send_capability": AVAILABLE,
        }

    def conversations(self, account, after, limit, association, *, include_refs=False):
        viewer = self.directory.viewer(account)
        local = viewer.user.instance_id
        native = chat_queries.conversations(
            self.path, account, after, limit, association, shared=True
        )
        with connection(self.path) as db:
            db.create_function(
                "app_group_address",
                2,
                projected_group_id,
                deterministic=True,
            )
            remote_groups = db.execute(
                """SELECT g.group_instance,g.group_id,
                   app_group_address(g.group_instance,g.group_id) AS address
                   FROM federation_group_cache_grants g
                   WHERE viewer_id=? AND revision>0 AND address>?
                   ORDER BY address LIMIT ?""",
                (viewer.user.user_id, after, limit + 1),
            ).fetchall()
            remote_direct = db.execute(
                """SELECT s.*,m.payload,'dm:'||s.id AS address
                   FROM federation_direct_sessions s JOIN federation_direct_messages m
                   ON m.session_id=s.id AND m.position=(
                       SELECT max(position) FROM federation_direct_messages
                       WHERE session_id=s.id AND confirmed=1)
                   WHERE s.local_user_id=? AND address>? ORDER BY address LIMIT ?""",
                (viewer.user.user_id, after, limit + 1),
            ).fetchall()
        merged = [
            *((row["conversation"]["id"], "local", row) for row in native["items"]),
            *((row["address"], "direct", row) for row in remote_direct),
            *((row["address"], "group", row) for row in remote_groups),
        ]
        merged.sort(key=lambda item: item[0])
        result = []
        people = []
        for address, kind, row in merged[:limit]:
            if kind == "local":
                try:
                    if "peer_account" not in row:
                        ref = GroupRef(instance_id=local, group_id=address)
                        result.append(
                            self._listed_native_group(
                                viewer, ref, row, association, include_refs
                            )
                        )
                    else:
                        if row["last_message"] is None:
                            continue
                        card = self.chat._viewer(local, row["peer_account"])
                        display = self.directory.display_card(card, local)
                        with connection(self.path) as db:
                            item, _, _ = chat_queries.find_message(
                                db, account, row["last_message"]["id"], association
                            )
                        last = self.native_message(viewer, item)
                        people.append(card)
                        result.append(
                            {
                                **row,
                                **({"peer_ref": card.user} if include_refs else {}),
                                "last_message": last,
                                "peer_user_id": user_id(card.user),
                                "avatar_url": display["avatar_url"],
                                "avatar_version": display["avatar_version"],
                                "send_capability": AVAILABLE,
                                **self._direct_summary(
                                    viewer, address, last, association
                                ),
                            }
                        )
                except ContractError as error:
                    if error.status != 404:
                        raise
            elif kind == "direct":
                peer = UserRef(
                    instance_id=row["peer_instance"], user_id=row["peer_user_id"]
                )
                card = self.directory.user_card(local, peer)
                account_number = card.account if card else "10000000"
                last = self._listed_direct_message(viewer, row["payload"])
                if last is None:
                    continue
                try:
                    summary = self._direct_summary(viewer, address, last)
                except ContractError as error:
                    if error.status != 404:
                        raise
                    continue
                result.append(
                    {
                        "conversation": {"id": address, "type": "direct"},
                        "peer_account": account_number,
                        "peer_user_id": user_id(peer),
                        **({"peer_ref": peer} if include_refs else {}),
                        "display_name": card.username if card else "未知用户",
                        "avatar_url": "",
                        "avatar_version": avatars.default_version(account_number),
                        "last_message": last,
                        **summary,
                        "send_capability": self.direct_capability(peer),
                    }
                )
            else:
                ref = GroupRef(
                    instance_id=row["group_instance"], group_id=row["group_id"]
                )
                if projected := self._listed_remote_group(
                    viewer, ref, address, include_refs
                ):
                    result.append(projected)
        self.directory.remember_people(people)
        more = len(merged) > limit or native["next_cursor"] is not None
        # Advance past the scanned rows even when a retired chat was omitted.
        return {"items": result, "next_cursor": merged[limit - 1][0] if more else None}

    def contacts(self, account, cursor, limit, *, include_refs=False):
        viewer = self.directory.viewer(account)
        local = viewer.user.instance_id
        if cursor and not re.fullmatch(r"[1-9][0-9]{7}_[a-f0-9]{64}", cursor):
            fail(422, "invalid_cursor")
        previous = int(cursor[:8]) - 1 if cursor else 0
        with connection(self.path) as db:
            now = self.clock()
            rows = db.execute(
                f"""SELECT a.*,{chat_queries.ACCOUNT_LAST_SEEN} AS presence_last_seen
                    FROM users a WHERE a.deleted_at IS NULL AND a.account!=? AND account>?
                    ORDER BY account LIMIT ?""",
                (
                    now - PRESENCE_WINDOW_SECONDS,
                    account,
                    str(previous) if cursor else "",
                    limit + 2,
                ),
            ).fetchall()
            sessions = db.execute(
                """SELECT s.*,m.payload FROM federation_direct_sessions s JOIN federation_direct_messages m
                   ON m.session_id=s.id AND m.position=(
                       SELECT max(position) FROM federation_direct_messages WHERE session_id=s.id AND confirmed=1)
                   WHERE s.local_user_id=?""",
                (viewer.user.user_id,),
            ).fetchall()
            native = [
                (
                    UserRef(instance_id=local, user_id=row["federation_id"]),
                    chat_queries.app_user_card(row, now),
                    chat_queries.latest_direct_message(db, account, row["account"]),
                )
                for row in rows
            ]
        data = []
        remember = []
        for ref, card, message in native:
            remember.append(
                UserCard(user=ref, account=card["account"], username=card["username"])
            )
            if message:
                message = self.native_message(viewer, message)
            data.append((ref, card, message, direct_id(account, card["account"])))
        self.directory.remember_people(remember)
        for entry in sessions:
            ref = UserRef(
                instance_id=entry["peer_instance"], user_id=entry["peer_user_id"]
            )
            card = self.directory.user_card(local, ref)
            display = (
                self.directory.display_card(card, local, directory_presence=True)
                if card
                else {
                    "account": "10000000",
                    "username": "未知用户",
                    "presence": "unknown",
                    "avatar_url": "",
                    "avatar_version": avatars.default_version(user_id(ref)),
                }
            )
            item = self._listed_direct_message(viewer, entry["payload"])
            if item is None:
                continue
            data.append((ref, display, item, "dm:" + entry["id"]))
        keyed = {}
        for ref, display, item, address in data:
            opaque = user_id(ref)
            key = display["account"] + "_" + opaque
            if not cursor or key > cursor:
                keyed[key] = (ref, display, item, address, opaque)
        keys = sorted(keyed)
        items = []
        for key in keys[:limit]:
            ref, display, item, address, opaque = keyed[key]
            try:
                summary = self._direct_summary(viewer, address, item) if item else {}
            except ContractError as error:
                if error.status != 404:
                    raise
                continue
            preview = _contact_preview(summary.get("preview_message"))
            items.append(
                {
                    **display,
                    "user_id": opaque,
                    **({"user_ref": ref} if include_refs else {}),
                    "conversation": {"type": "direct", "id": address},
                    "last_contact_at": summary.get("last_activity_at"),
                    "last_message": preview,
                    "preview_message": preview,
                    **(
                        {
                            "missed_call_unread": summary["missed_call_unread"],
                            "fallback_preview": _contact_preview(
                                summary["fallback_preview"]
                            ),
                        }
                        if "missed_call_unread" in summary
                        else {}
                    ),
                }
            )
        return {
            "items": items,
            "next_cursor": keys[limit - 1] if len(keys) > limit else None,
        }
