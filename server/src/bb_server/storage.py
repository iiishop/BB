import hashlib
import logging
import secrets
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path

from bb_auth_contract.profile import PRESENCE_WINDOW_SECONDS

LOCK_WAIT_SECONDS = 3.0
SCHEMA_VERSION = 33
SESSION_RETENTION_SECONDS = 86400
FRESH_SESSION = "s.status='online' AND s.last_seen_at>?"
logger = logging.getLogger(__name__)


def _lock_statement(db, statement):
    """Run a transaction-boundary statement, letting SQLite wait for the lock.

    The connection carries `busy_timeout` = LOCK_WAIT_SECONDS, so collisions are
    retried inside the C layer instead of unwinding to Python on every attempt.
    A BUSY that escapes anyway means the lock was held for the whole budget: that
    is a real stall and belongs upstream as 503, not a tighter retry loop here.

    SQLite keeps a transaction active when COMMIT returns BUSY. IO/LOCKED and any
    other error are never retried.
    """
    started = time.monotonic()
    try:
        db.execute(statement)
    except sqlite3.Error as error:
        if getattr(error, "sqlite_errorcode", 0) & 255 != sqlite3.SQLITE_BUSY:
            raise
        error.storage_attempts = 1
        error.storage_wait_ms = round((time.monotonic() - started) * 1000, 1)
        error.storage_phase = statement
        logger.warning(
            "storage_lock_exhausted phase=%s budget_ms=%.1f",
            statement,
            LOCK_WAIT_SECONDS * 1000,
        )
        raise


@contextmanager
def connection(path: Path, *, write=False, existing=False):
    # `timeout` is SQLite's busy_timeout: the lock wait happens inside the C
    # layer, so a collision no longer unwinds to Python and re-runs the statement.
    # Every route in this server is a sync `def`, so FastAPI dispatches it to the
    # threadpool — a waiting connection never blocks the event loop.
    target = path.resolve().as_uri() + "?mode=rw" if existing else path
    db = sqlite3.connect(
        target, uri=existing, timeout=LOCK_WAIT_SECONDS, isolation_level=None
    )
    db.row_factory = sqlite3.Row
    try:
        db.execute("PRAGMA foreign_keys=ON")
        if write:
            _lock_statement(db, "BEGIN IMMEDIATE")
        else:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            # BEGIN is deferred: acquire the SHARED snapshot before yielding.
            # A pending/exclusive writer may block this, even for a read route.
            _lock_statement(db, "SELECT rootpage FROM sqlite_schema LIMIT 1")
        yield db
        if write:
            _lock_statement(db, "COMMIT")
        else:
            db.commit()
    except BaseException:
        db.rollback()
        raise
    finally:
        db.close()


def migrate(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with connection(path, write=True) as db:
        version = db.execute("PRAGMA user_version").fetchone()[0]
        if version > SCHEMA_VERSION:
            raise RuntimeError("Database schema is newer than this server")
        # Standalone DEA-538 used versions 15/16 for different migrations.
        # Detect that layout by columns before replaying the federation steps.
        imported = {}
        if version in (15, 16):
            columns = {row["name"] for row in db.execute("PRAGMA table_info(users)")}
            if "federation_id" not in columns:
                version = 14
                imported = {19: "registered_at" in columns, 20: "deleted_at" in columns}
        for number, filename in [
            (1, "001_auth.sql"),
            (2, "002_profile.sql"),
            (3, "003_chat.sql"),
            (4, "004_space.sql"),
            (5, "005_follows.sql"),
            (6, "006_covers.sql"),
            # Version 8 supersedes the identical index rebuild in version 7.
            (8, "007_cover_hashes.sql"),
            (9, "009_shared_chat.sql"),
            (10, "010_group_lifecycle.sql"),
            (11, "011_group_profile_revision.sql"),
            (12, "012_chat_alerts.sql"),
            (13, "013_chat_replies.sql"),
            (14, "014_notice_changes.sql"),
            (15, "015_federation_directory.sql"),
            (16, "016_federation_chat.sql"),
            (17, "017_federation_recovery.sql"),
            (18, "018_federation_pair_generation.sql"),
            (19, "019_management_profiles.sql"),
            (20, "020_account_deletion.sql"),
            (21, "021_federation_lifecycle.sql"),
            (22, "022_chat_app_projection.sql"),
            (23, "023_wave_one.sql"),
            (24, "024_recall_attempts.sql"),
            (25, "025_wave3_calls.sql"),
            (26, "026_wave2_directory_media.sql"),
            (27, "027_wave2_space.sql"),
            (28, "028_wave2_profile_stream.sql"),
            (29, "029_wave2_chat_events.sql"),
            (30, "030_space_interactions.sql"),
            (31, "031_wave2_media_dimensions.sql"),
            (32, "032_conversation_summary.sql"),
            (33, "033_conversation_notification_preferences.sql"),
        ]:
            if version >= number or imported.get(number):
                continue
            if number == 8:
                # Rebuild the auxiliary alias index from the surviving source
                # bytes so prior comparison rules cannot be bypassed on retry.
                db.create_function(
                    "cover_source_sha256",
                    1,
                    lambda source: hashlib.sha256(source).digest(),
                    deterministic=True,
                )
            sql = (Path(__file__).parent / "migrations" / filename).read_text(
                encoding="utf-8"
            )
            # executescript commits first. SQLite's parser keeps trigger bodies
            # together while each complete statement stays in this transaction.
            fragments = sql.split(";")
            pending = ""
            for fragment in fragments[:-1]:
                pending += fragment + ";"
                if sqlite3.complete_statement(pending):
                    db.execute(pending)
                    pending = ""
            if (pending + fragments[-1]).strip():
                db.execute(pending + fragments[-1])
            db.execute(f"PRAGMA user_version={number}")


def insert_user(path: Path, username: str, password_hash: str) -> str:
    with connection(path, write=True) as db:
        for _ in range(100):
            account = str(10_000_000 + secrets.randbelow(90_000_000))
            cursor = db.execute(
                """INSERT INTO users(account,username,password,registered_at)
                VALUES (?,?,?,strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(account) DO NOTHING""",
                (account, username, password_hash),
            )
            if cursor.rowcount:
                return account
    raise sqlite3.OperationalError("Account allocation exhausted")


def find_user(path: Path, account: str):
    with connection(path) as db:
        return db.execute(
            """SELECT account,username,password FROM users
            WHERE account=? AND deleted_at IS NULL""",
            (account,),
        ).fetchone()


def insert_session(path: Path, account: str, token_hash: str, now: float | None = None):
    with connection(path, write=True) as db:
        return bool(
            db.execute(
                """INSERT INTO sessions(token_hash,account,last_seen_at)
            SELECT ?,account,? FROM users WHERE account=? AND deleted_at IS NULL""",
                (token_hash, time.time() if now is None else now, account),
            ).rowcount
        )


def maintain_sessions(db, now: float):
    # Derive the offline boundary even after a server outage. Both operations are
    # in one write transaction, also shared by heartbeat to prevent resurrection.
    db.execute(
        "UPDATE sessions SET status='offline', offline_since=last_seen_at+? WHERE last_seen_at<=? AND status='online'",
        (PRESENCE_WINDOW_SECONDS, now - PRESENCE_WINDOW_SECONDS),
    )
    db.execute(
        "DELETE FROM sessions WHERE status='offline' AND offline_since<?",
        (now - SESSION_RETENTION_SECONDS,),
    )


def cleanup_sessions(path: Path, now: float):
    with connection(path, write=True) as db:
        maintain_sessions(db, now)


def read_valid_session(db, token_hash: str, now: float):
    # Match maintenance without taking a writer lock or changing presence.
    return db.execute(
        """SELECT users.account, users.username, s.last_seen_at, s.status
           FROM sessions s JOIN users USING(account)
           WHERE s.token_hash=? AND (
             (CASE WHEN s.status='online' THEN s.last_seen_at+?
                   ELSE s.offline_since END) < ?
           ) IS NOT TRUE""",
        (token_hash, PRESENCE_WINDOW_SECONDS, now - SESSION_RETENTION_SECONDS),
    ).fetchone()


def find_session(
    path: Path, token_hash: str, now: float | None = None, *, read_only=False
):
    timestamp = time.time() if now is None else now
    with connection(path, existing=read_only) as db:
        if read_only:
            return read_valid_session(db, token_hash, timestamp)
        # Authentication is normally read-only. Taking the sole writer lock for
        # every lookup competes with message commits even when no session is due.
        # Do not retain a read transaction while acquiring the writer lock: the
        # maintenance statements recheck their predicates after BEGIN IMMEDIATE.
        due = db.execute(
            "SELECT 1 FROM sessions WHERE (status='online' AND last_seen_at<=?) OR (status='offline' AND offline_since<?) LIMIT 1",
            (
                timestamp - PRESENCE_WINDOW_SECONDS,
                timestamp - SESSION_RETENTION_SECONDS,
            ),
        ).fetchone()
        if not due:
            return db.execute(
                "SELECT users.account, users.username FROM sessions JOIN users USING(account) WHERE token_hash=?",
                (token_hash,),
            ).fetchone()
    # Release the read snapshot before waiting for a writer: no lock upgrade.
    with connection(path, write=True) as db:
        maintain_sessions(db, timestamp)
        return db.execute(
            "SELECT users.account, users.username FROM sessions JOIN users USING(account) WHERE token_hash=?",
            (token_hash,),
        ).fetchone()


def heartbeat(path: Path, token_hash: str, now: float) -> bool:
    with connection(path, write=True) as db:
        maintain_sessions(db, now)
        return bool(
            db.execute(
                "UPDATE sessions SET last_seen_at=?, status='online', offline_since=NULL WHERE token_hash=?",
                (now, token_hash),
            ).rowcount
        )


def delete_session(path: Path, token_hash: str):
    with connection(path, write=True) as db:
        db.execute("DELETE FROM sessions WHERE token_hash=?", (token_hash,))


def get_profile(path: Path, account: str, *, identity_id: str | None = None):
    with connection(path) as db:
        return db.execute(
            """SELECT account,username,signature,avatar_path,avatar_version FROM users
            WHERE account=? AND deleted_at IS NULL AND (? IS NULL OR federation_id=?)""",
            (account, identity_id, identity_id),
        ).fetchone()


def update_profile(path: Path, account: str, changes: dict):
    with connection(path, write=True) as db:
        for field in ("username", "signature"):
            if field in changes:
                db.execute(
                    f"UPDATE users SET {field}=? WHERE account=? AND deleted_at IS NULL",
                    (changes[field], account),
                )
