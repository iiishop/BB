"""Read the committed business schema without opening a write connection."""

import sqlite3
from collections.abc import Callable
from contextlib import closing
from pathlib import Path

from bb_auth_contract import ErrorResponse
from bb_auth_contract.chat_v2 import (
    BRIDGE_CONTRACT_VERSION,
    SERVER_READINESS_PATH,
    ServerReadiness,
)
from fastapi import Depends, FastAPI, Response

from bb_server import storage
from bb_server.storage_errors import storage_failure


def read_schema_status(path: Path, *, migrating: bool) -> ServerReadiness:
    current = None
    if migrating:
        state = "migration_in_progress"
    else:
        try:
            with closing(
                sqlite3.connect(
                    path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0
                )
            ) as db:
                current = db.execute("PRAGMA user_version").fetchone()[0]
        except (OSError, sqlite3.Error) as error:
            code = storage_failure(error, method="GET", route=SERVER_READINESS_PATH)
            state = "storage_busy" if code == "storage_busy" else "storage_unavailable"
        else:
            if current < storage.SCHEMA_VERSION:
                state = "migration_pending"
            elif current > storage.SCHEMA_VERSION:
                state = "schema_version_ahead"
            else:
                state = "ready"
    return ServerReadiness(
        bridge_contract_version=BRIDGE_CONTRACT_VERSION,
        current_schema_version=current,
        expected_schema_version=storage.SCHEMA_VERSION,
        state=state,
    )


def install_schema_readiness(
    app: FastAPI, path: Path, current_session: Callable
) -> None:
    @app.get(
        SERVER_READINESS_PATH,
        dependencies=[Depends(current_session)],
        response_model=ServerReadiness,
        responses={status: {"model": ErrorResponse} for status in (401, 503)},
    )
    def schema_readiness(response: Response):
        """Readiness of the database and bridge contract for polling clients."""
        response.headers["Cache-Control"] = "no-store"
        return read_schema_status(
            path, migrating=getattr(app.state, "schema_migrating", False)
        )
