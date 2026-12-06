"""Durable reclamation after group dissolution or account deletion."""

import logging
import os
import re
import sqlite3

from .storage import connection
from .storage_errors import storage_failure

logger = logging.getLogger(__name__)


def collect_committed(path, directory):
    """A committed mutation remains successful if physical cleanup needs retry."""
    try:
        collect(path, directory)
    except (sqlite3.Error, OSError) as error:
        storage_failure(error, route="chat_media_gc")


def release(db):
    # Preserve anything still referenced from live chat, including shared covers.
    removed = db.execute(
        """WITH RECURSIVE retired(id) AS (
            SELECT m.id FROM chat_groups g JOIN media m ON m.group_id=g.conversation_id
            WHERE g.status='dissolved'
            UNION
            SELECT m.id FROM media m
            WHERE m.group_id IS NULL AND (
                m.owner IN (SELECT account FROM users WHERE deleted_at IS NOT NULL)
                OR m.peer IN (SELECT account FROM users WHERE deleted_at IS NOT NULL)
            )
        ), kept(id) AS (
            SELECT r.id FROM retired r WHERE (
                EXISTS(SELECT 1 FROM chat_message_media x WHERE x.media_id=r.id)
                OR EXISTS(SELECT 1 FROM media v WHERE v.cover_id=r.id
                    AND NOT EXISTS(SELECT 1 FROM retired WHERE id=v.id))
            )
            UNION
            SELECT m.cover_id FROM media m JOIN kept k ON k.id=m.id
            WHERE m.cover_id IS NOT NULL
        )
        DELETE FROM media WHERE id IN (
            SELECT id FROM retired WHERE id NOT IN (SELECT id FROM kept)
        ) RETURNING id"""
    ).fetchall()
    db.executemany(
        "INSERT INTO chat_media_gc(media_id) VALUES (?) ON CONFLICT DO NOTHING",
        removed,
    )


def collect(path, directory):
    with connection(path) as db:
        if db.execute("SELECT 1 FROM chat_media_gc LIMIT 1").fetchone() is None:
            return
    with connection(path, write=True) as db:
        for (media_id,) in db.execute("SELECT media_id FROM chat_media_gc").fetchall():
            if not re.fullmatch(r"[a-f0-9]{32}", media_id):
                logger.error("chat_media_gc_invalid_key")
                continue
            live = db.execute("SELECT 1 FROM media WHERE id=?", (media_id,)).fetchone()
            if not live:
                try:
                    (directory / media_id).unlink(missing_ok=True)
                    thumbs = directory / "derivatives" / "thumb-v1"
                    (thumbs / (media_id + ".jpg")).unlink(missing_ok=True)
                    for leftover in thumbs.glob(media_id + ".*.tmp"):
                        leftover.unlink(missing_ok=True)
                    if os.name == "posix":
                        for parent in (directory, thumbs):
                            if parent.is_dir():
                                descriptor = os.open(
                                    parent, os.O_RDONLY | os.O_DIRECTORY
                                )
                                try:
                                    os.fsync(descriptor)
                                finally:
                                    os.close(descriptor)
                except OSError:
                    logger.warning("chat_media_gc_retry")
                    continue
            db.execute("DELETE FROM chat_media_gc WHERE media_id=?", (media_id,))
