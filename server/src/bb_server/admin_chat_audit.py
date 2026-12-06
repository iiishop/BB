"""Message recall audit on the separate management listener."""

import json
from contextlib import contextmanager, nullcontext
from pathlib import Path

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.admin import PREFIX, AdminChatRecall, AdminChatRecallPage
from bb_auth_contract.chat import OpaqueId
from bb_auth_contract.chat_app import AppConversationId
from fastapi import Query, Response

from .chat_recall import audited
from .storage import connection


def install(app, business_database, business_access=None):
    access = business_access or nullcontext
    prefix = PREFIX + "/chat/recalls"
    errors = {code: {"model": ErrorResponse} for code in (401, 403, 404, 503)}

    @contextmanager
    def snapshot():
        if business_database is None or not Path(business_database).is_file():
            raise ContractError(503, "business_unavailable", "business_unavailable")
        with access(), connection(Path(business_database), existing=True) as db:
            yield db

    def summary(row):
        return {
            "conversation_id": row["conversation_id"],
            "message_id": row["message_id"],
            "position": row["position"],
            "status": "recalled",
            "recall": json.loads(row["recall"]),
            "has_original": bool(row["has_original"]),
        }

    @app.get(prefix, response_model=AdminChatRecallPage, responses=errors)
    def list_recalls(
        conversation_id: AppConversationId,
        before: int | None = Query(None, ge=1, le=9007199254740991),
        limit: int = Query(50, ge=1, le=100),
    ):
        with snapshot() as db:
            rows = db.execute(
                """SELECT sequence,conversation_id,message_id,position,recall,
                          original_payload IS NOT NULL AS has_original
                   FROM chat_recall_audit WHERE conversation_id=? AND (? IS NULL OR sequence<?)
                   ORDER BY sequence DESC LIMIT ?""",
                (conversation_id, before, before, limit + 1),
            ).fetchall()
        return {
            "items": [summary(row) for row in rows[:limit]],
            "next_before": rows[limit - 1]["sequence"] if len(rows) > limit else None,
        }

    @app.get(
        prefix + "/{conversation_id}/{message_id}",
        response_model=AdminChatRecall,
        responses=errors,
    )
    def lookup(
        conversation_id: AppConversationId, message_id: OpaqueId, response: Response
    ):
        response.headers["Cache-Control"] = "private, no-store"
        with snapshot() as db:
            row = audited(db, conversation_id, message_id)
            if row is None:
                raise ContractError(404, "not_found", "not_found")
            return {
                **summary(
                    {**dict(row), "has_original": row["original_payload"] is not None}
                ),
                "original": json.loads(row["original_payload"])
                if row["original_payload"]
                else None,
            }
