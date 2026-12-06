"""Server-owned unread set for explicitly selected group recipients."""

import json

from bb_auth_contract import ContractError
from bb_auth_contract import mentions as wire

from .chat_media_metadata import project_native_images
from .chat_store import active_membership
from .storage import connection


def member_names(db, conversation_id, accounts):
    if not accounts:
        return {}
    markers = ",".join("?" for _ in accounts)
    rows = db.execute(
        f"""SELECT m.account, u.username FROM chat_group_members m JOIN users u USING(account)
        WHERE m.conversation_id=? AND m.active=1 AND m.account IN ({markers})""",
        (conversation_id, *accounts),
    ).fetchall()
    if len(rows) != len(accounts):
        raise ContractError(
            422, "validation_error", "Mentioned account is not a group member"
        )
    return {row["account"]: row["username"] for row in rows}


def mention_label(account, names):
    return "@" + " ".join(names[account].splitlines())


def render_markdown(content, names):
    """Freeze the visible display name at commit, preserving Markdown bindings."""
    return [
        {**part, "text": mention_label(part["account"], names)}
        if part["type"] == "mention"
        else part
        for part in content
    ]


def expand_selections(content):
    """Map editor ranges to the same ordered segments as MCP input."""
    for part in content:
        if not part.get("mentions"):
            yield part
            continue
        text = part["text"].encode("utf-16-le")
        offset = 0
        for selection in part["mentions"]:
            start, end = selection["start"] * 2, selection["end"] * 2
            if start > offset:
                yield {"type": "text", "text": text[offset:start].decode("utf-16-le")}
            yield {"type": "mention", "account": selection["account"]}
            offset = end
        if offset < len(text):
            yield {"type": "text", "text": text[offset:].decode("utf-16-le")}


def render_inline(content, names):
    """Snapshot the display text and bind each selection to its rendered range."""
    rendered = []
    spans = []
    text = []
    offset = 0
    for part in content:
        if part["type"] == "image":
            if text:
                rendered.append({"type": "text", "text": "".join(text)})
                text.clear()
                offset = 0
            rendered.append(part)
            continue
        is_mention = part["type"] == "mention"
        value = mention_label(part["account"], names) if is_mention else part["text"]
        end = offset + len(value.encode("utf-16-le")) // 2
        if is_mention:
            spans.append(
                {
                    "part_index": len(rendered),
                    "start": offset,
                    "end": end,
                    "account": part["account"],
                }
            )
        text.append(value)
        offset = end
    if text:
        rendered.append({"type": "text", "text": "".join(text)})
    return rendered, spans


def details(path, account, body):
    with connection(path) as db:
        active_membership(db, account, body.conversation_id)
        rows = db.execute(
            """SELECT m.id AS message_id,m.position,m.sender AS sender_account,
              m.created_at,m.payload
            FROM chat_unread_alerts u JOIN messages m USING(conversation_id,position)
            WHERE u.account=? AND u.conversation_id=? AND u.mention=1 AND u.position<?
            ORDER BY u.position DESC LIMIT ?""",
            (
                account,
                body.conversation_id,
                body.before_position or 2**63 - 1,
                body.limit + 1,
            ),
        ).fetchall()
        messages = [json.loads(row["payload"]) for row in rows[: body.limit]]
        project_native_images(db, messages)
    items = []
    for row, message in zip(rows, messages):
        fields = dict(row)
        fields.pop("payload")
        if "body_format" in message:
            fields["body_format"] = message["body_format"]
        items.append(
            {
                **fields,
                "sender_username": message["sender_username"],
                "content": message["content"],
                "mention_spans": message.get("mention_spans"),
            }
        )
    return {
        "items": items,
        "next_cursor": items[-1]["position"] if len(rows) > body.limit else None,
    }


ROUTES = {wire.DETAIL_PATH: (wire.MentionQuery, wire.MentionPage, details)}
