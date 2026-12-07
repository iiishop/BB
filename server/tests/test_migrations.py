import hashlib
import json
import sqlite3
import time
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from bb_server.app import create_app
from bb_server.notices import publish_changes
from bb_server.storage import SCHEMA_VERSION, connection, migrate


def migrate_through(path, monkeypatch, version):
    """Prepare an old schema using the real scripts through its version."""
    read_text = Path.read_text

    def historical_script(source, **kwargs):
        number, _, _ = source.name.partition("_")
        if (
            source.parent.name == "migrations"
            and number.isdigit()
            and int(number) > version
        ):
            return ""
        return read_text(source, **kwargs)

    with monkeypatch.context() as old_schema:
        old_schema.setattr(Path, "read_text", historical_script)
        migrate(path)
    with connection(path, write=True) as db:
        db.execute(f"PRAGMA user_version={version}")


def test_media_dimensions_upgrade_preserves_images_without_dimensions(
    tmp_path, monkeypatch
):
    path = tmp_path / "v30-chat.db"
    migrate_through(path, monkeypatch, 30)
    with connection(path, write=True) as db:
        db.executemany(
            "INSERT INTO users(account,username,password) VALUES (?,?,'$argon2id$fixture')",
            [("12345678", "Sender"), ("12345679", "Recipient")],
        )
        db.execute(
            """INSERT INTO media(id,owner,peer,mime,kind,filename,size)
               VALUES ('old','12345678','12345679','image/png','image','old.png',7)"""
        )
    migrate(path)
    migrate(path)
    with connection(path, write=True) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert tuple(
            db.execute(
                "SELECT filename,size,width,height FROM media WHERE id='old'"
            ).fetchone()
        ) == ("old.png", 7, None, None)
        with pytest.raises(sqlite3.IntegrityError):
            db.execute("UPDATE media SET width=8 WHERE id='old'")
        db.execute("UPDATE media SET width=8,height=6 WHERE id='old'")
        assert tuple(
            db.execute("SELECT width,height FROM media WHERE id='old'").fetchone()
        ) == (8, 6)
        assert not db.execute("PRAGMA foreign_key_check").fetchall()


def test_wave_two_upgrade_replays_only_existing_public_posts(tmp_path, monkeypatch):
    path = tmp_path / "wave-one.db"
    migrate_through(path, monkeypatch, 24)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('12345678','Author','$argon2id$fixture')"
        )
        db.executemany(
            """INSERT INTO space_posts (id,author,created_at,text,seq,visibility)
               VALUES (?,'12345678','2026-01-01T00:00:00Z',?,?,?)""",
            (
                ("public", "public body", 1, "public"),
                ("private", "private body", 2, "private"),
            ),
        )
    migrate(path)
    migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert [
            tuple(row)
            for row in db.execute(
                "SELECT post_id,revision,public FROM space_federation_stream"
            )
        ] == [("public", 1, 1)]
        assert (
            db.execute("SELECT text FROM space_posts WHERE id='private'").fetchone()[0]
            == "private body"
        )


def test_federation_chat_upgrade_preserves_v15_pending_request(tmp_path, monkeypatch):
    path = tmp_path / "v15-federation.db"
    migrate_through(path, monkeypatch, 15)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('12345678','Owner','$argon2id$fixture')"
        )
        group = "group:" + "d" * 32
        db.execute(
            "INSERT INTO chat_conversations(id,kind,created_at) VALUES (?,'group','time')",
            (group,),
        )
        db.execute(
            """INSERT INTO chat_groups(conversation_id,group_number,owner,name,description)
               VALUES (?,'12345678','12345678','Original','')""",
            (group,),
        )
        old = (
            "a" * 32,
            group,
            "b" * 64,
            "c" * 32,
            "b" * 64,
            "c" * 32,
            "application",
            "time",
        )
        db.execute(
            "INSERT INTO federation_group_requests VALUES (?,?,?,?,?,?,?,?)", old
        )
    migrate(path)
    migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert tuple(
            db.execute("SELECT * FROM federation_group_requests").fetchone()
        ) == (*old, "pending")
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []


def test_failed_migration_rolls_back_entire_schema(tmp_path, monkeypatch):
    path = tmp_path / "failed.db"
    monkeypatch.setattr(
        Path,
        "read_text",
        lambda *args, **kwargs: "CREATE TABLE partial(id INTEGER); INVALID SQL;",
    )
    with pytest.raises(sqlite3.OperationalError):
        migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 0
        assert (
            db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
            == []
        )


def test_newer_schema_is_never_downgraded(tmp_path):
    path = tmp_path / "future.db"
    with sqlite3.connect(path) as db:
        db.execute(f"PRAGMA user_version={SCHEMA_VERSION + 1}")
    with pytest.raises(RuntimeError, match="newer"):
        migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION + 1


def test_recall_attempt_migration_keeps_confirmed_audit_from_version_23(
    tmp_path, monkeypatch
):
    path = tmp_path / "wave-one.db"
    migrate_through(path, monkeypatch, 23)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('12345678','Owner','$argon2id$fixture')"
        )
        db.execute(
            """INSERT INTO chat_recall_audit(conversation_id,message_id,position,recall,original_payload)
               VALUES ('dm:existing','message-1',1,'{}','original')"""
        )
        db.execute(
            "INSERT INTO chat_recall_events VALUES (1,'12345678','dm:existing','message-1','time')"
        )
    migrate(path)
    migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert (
            db.execute("SELECT original_payload FROM chat_recall_audit").fetchone()[0]
            == "original"
        )
        assert db.execute("SELECT event_id FROM chat_recall_events").fetchone()[0] == 1
        assert not db.execute("SELECT 1 FROM chat_recall_attempts").fetchone()
        assert not db.execute("SELECT 1 FROM chat_recall_attempt_events").fetchone()
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []


def test_group_profile_migration_preserves_existing_v10_group(tmp_path, monkeypatch):
    path = tmp_path / "v10-group.db"
    owner = "10000001"
    migrate_through(path, monkeypatch, 10)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES (?,'Owner','$argon2id$fixture')",
            (owner,),
        )
        group = "group:" + "1" * 32
        db.execute(
            "INSERT INTO chat_conversations(id,kind,created_at) VALUES (?,'group','2026-11-27')",
            (group,),
        )
        db.execute(
            """INSERT INTO chat_groups(conversation_id,group_number,owner,name,description)
            VALUES (?,'10000002',?,'Existing','Original description')""",
            (group, owner),
        )
        db.execute("INSERT INTO chat_group_members VALUES (?,?,1,0,1)", (group, owner))
    migrate(path)
    with connection(path, write=True) as db:
        db.execute(
            "UPDATE chat_groups SET profile_revision=2 WHERE conversation_id=?",
            (group,),
        )
    migrate(path)
    with connection(path) as db:
        row = db.execute(
            """SELECT name,description,profile_revision,invite_settings_revision,creator
            FROM chat_groups WHERE conversation_id=?""",
            (group,),
        ).fetchone()
        assert tuple(row) == ("Existing", "Original description", 2, 1, owner)
        membership = db.execute(
            "SELECT active,membership_revision FROM chat_group_members WHERE account=?",
            (owner,),
        ).fetchone()
        assert tuple(membership) == (1, 1)
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION


def test_notice_change_migration_preserves_events_and_cursor_high_water(
    tmp_path, monkeypatch
):
    path = tmp_path / "v13-events.db"
    account = "10000001"
    migrate_through(path, monkeypatch, 13)

    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES (?,'Owner','$argon2id$fixture')",
            (account,),
        )
        db.execute(
            """INSERT INTO bb_notices(id,recipient,kind,title,text,created_at,state)
            VALUES ('notice',?,'group_invitation','Invitation','Text','2026-11-28','pending'),
                   ('deleted_event',?,'group_invitation','Invitation','Text','2026-11-28','pending')""",
            (account, account),
        )
        db.execute(
            """INSERT INTO events(event_id,account,occurred_at,notification_id)
            VALUES (7,?,'2026-11-28','notice'),(17,?,'2026-11-28','deleted_event')""",
            (account, account),
        )
        db.execute("DELETE FROM events WHERE event_id=17")

    migrate(path)
    migrate(path)
    with connection(path, write=True) as db:
        rows = db.execute("SELECT recipient,id FROM bb_notices WHERE id='notice'")
        publish_changes(db, rows.fetchall(), "2026-11-28")
        events = db.execute(
            "SELECT event_id,account,notification_id,notification_changed FROM events ORDER BY event_id"
        ).fetchall()
        assert [tuple(row) for row in events] == [
            (7, account, "notice", 0),
            (18, account, "notice", 1),
        ]
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION


def test_upgrade_step1_preserves_old_accounts_and_sessions(tmp_path):
    path = tmp_path / "v1.db"
    schema = Path(__file__).parents[1] / "src/bb_server/migrations/001_auth.sql"
    token = "synthetic-migration-token"
    with sqlite3.connect(path) as db:
        db.executescript(schema.read_text())
        db.execute("PRAGMA user_version=1")
        db.execute(
            "INSERT INTO users VALUES ('12345678', 'Old user', '$argon2id$fixture')"
        )
        db.execute(
            "INSERT INTO sessions VALUES (?, '12345678', '2020-01-01T00:00:00.000Z')",
            (hashlib.sha256(token.encode()).hexdigest(),),
        )
    before = time.time()
    with TestClient(create_app(path)) as api:
        headers = {"Authorization": "Bearer " + token}
        assert api.get("/auth/session", headers=headers).json() == {
            "account": "12345678",
            "username": "Old user",
        }
        with connection(path) as db:
            assert (
                db.execute(
                    "SELECT registered_at FROM users WHERE account='12345678'"
                ).fetchone()[0]
                is None
            )
        assert (
            api.get("/users/12345678/profile", headers=headers).json()["signature"]
            is None
        )
    migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert db.execute("SELECT last_seen_at FROM sessions").fetchone()[0] >= int(
            before
        )
        assert db.execute("SELECT avatar_path FROM users").fetchone()[0] is None


def test_failed_step2_migration_leaves_step1_unchanged(tmp_path, monkeypatch):
    path = tmp_path / "v1.db"
    schema = Path(__file__).parents[1] / "src/bb_server/migrations/001_auth.sql"
    with sqlite3.connect(path) as db:
        db.executescript(schema.read_text())
        db.execute("PRAGMA user_version=1")
    monkeypatch.setattr(
        Path,
        "read_text",
        lambda *args, **kwargs: (
            "ALTER TABLE users ADD COLUMN partial TEXT; INVALID SQL;"
        ),
    )
    with pytest.raises(sqlite3.OperationalError):
        migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 1
        assert [row[1] for row in db.execute("PRAGMA table_info(users)")] == [
            "account",
            "username",
            "password",
        ]


def test_space_upgrade_preserves_v3_chat_and_rollback(tmp_path, monkeypatch):
    path = tmp_path / "v3.db"
    migrations = Path(__file__).parents[1] / "src/bb_server/migrations"
    with sqlite3.connect(path) as db:
        for name in ("001_auth.sql", "002_profile.sql", "003_chat.sql"):
            db.executescript((migrations / name).read_text())
        db.execute("PRAGMA user_version=3")
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('12345678','fixture','$argon2id$fixture')"
        )
        db.execute(
            "INSERT INTO messages VALUES ('m','12345678','12345678',1,'12345678','12345678','time','payload')"
        )
    original = Path.read_text
    with monkeypatch.context() as patch:
        patch.setattr(
            Path,
            "read_text",
            lambda self, **kw: original(self, **kw) + "; INVALID SQL;",
        )
        with pytest.raises(sqlite3.OperationalError):
            migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 3
        assert (
            db.execute(
                "SELECT name FROM sqlite_master WHERE name LIKE 'space_%'"
            ).fetchall()
            == []
        )
        assert db.execute("SELECT payload FROM messages").fetchone()[0] == "payload"
    migrate(path)
    migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert db.execute("SELECT payload FROM messages").fetchone()[0] == "payload"
        assert db.execute("SELECT count(*) FROM space_posts").fetchone()[0] == 0


@pytest.mark.parametrize(
    ("version", "migration"),
    [
        (8, "009_shared_chat.sql"),
        (8, "010_group_lifecycle.sql"),
        (9, "010_group_lifecycle.sql"),
        (8, "011_group_profile_revision.sql"),
        (8, "013_chat_replies.sql"),
    ],
)
def test_v8_chat_migration_rollback_and_retry_preserve_live_wire_state(
    tmp_path, monkeypatch, version, migration
):
    path = tmp_path / f"v{version}.db"
    migrations = Path(__file__).parents[1] / "src/bb_server/migrations"
    alice, bob = "10000001", "10000002"
    timestamp = "2026-11-27T20:00:00.000Z"
    request = {
        "target_account": bob,
        "client_nonce": "old-nonce",
        "content": [{"type": "text", "text": "old text"}],
    }
    message = {
        "id": "old-message",
        "sender_account": alice,
        "target_account": bob,
        "created_at": timestamp,
        "position": 4,
        "kind": "body",
        "content": request["content"],
        "attachment": None,
    }
    digest = hashlib.sha256(
        json.dumps(
            request, sort_keys=True, separators=(",", ":"), ensure_ascii=False
        ).encode()
    ).hexdigest()
    token = "synthetic-old-chat-session"
    headers = {"Authorization": f"Bearer {token}"}
    with sqlite3.connect(path) as db:
        for name in (
            "001_auth.sql",
            "002_profile.sql",
            "003_chat.sql",
            "004_space.sql",
            "005_follows.sql",
            "006_covers.sql",
        ):
            db.executescript((migrations / name).read_text())
        db.execute("PRAGMA user_version=8")
        db.executemany(
            "INSERT INTO users(account,username,password) VALUES (?,?,'$argon2id$fixture')",
            [(alice, "Alice"), (bob, "Bob")],
        )
        db.execute(
            """INSERT INTO sessions(token_hash,account,created_at,last_seen_at,status)
            VALUES (?,?,?,?,'online')""",
            (hashlib.sha256(token.encode()).hexdigest(), alice, timestamp, time.time()),
        )
        db.execute(
            "INSERT INTO messages VALUES (?,?,?,?,?,?,?,?)",
            (message["id"], alice, bob, 4, alice, bob, timestamp, json.dumps(message)),
        )
        db.execute(
            "INSERT INTO operations VALUES (?,?,?,?)",
            (alice, "old-nonce", digest, message["id"]),
        )
        db.execute(
            "INSERT INTO events VALUES (42,?,?,?,?,?)",
            (alice, message["id"], bob, 4, timestamp),
        )
        db.execute("UPDATE sqlite_sequence SET seq=55 WHERE name='events'")
        db.execute(
            "INSERT INTO media VALUES ('cover',?,?,'image/png','image','cover.png',5,NULL)",
            (alice, bob),
        )
        db.execute(
            "INSERT INTO media VALUES ('clip',?,?,'video/mp4','video','clip.mp4',9,'cover')",
            (alice, bob),
        )
        if version == 9:
            db.executescript((migrations / "009_shared_chat.sql").read_text())
            db.execute("PRAGMA user_version=9")

    read_text = Path.read_text
    with monkeypatch.context() as patch:

        def break_migration(file, *args, **kwargs):
            content = read_text(file, *args, **kwargs)
            return content + "\nINVALID SQL;" if file.name == migration else content

        patch.setattr(Path, "read_text", break_migration)
        with pytest.raises(sqlite3.OperationalError):
            migrate(path)
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == version
        if version == 8:
            assert db.execute("SELECT pair_low,pair_high FROM messages").fetchone() == (
                alice,
                bob,
            )
        else:
            assert (
                db.execute("SELECT conversation_id FROM messages").fetchone()[0]
                == f"dm:{alice}:{bob}"
            )
        assert (
            db.execute("SELECT 1 FROM sqlite_schema WHERE name='bb_notices'").fetchone()
            is None
        )
        assert db.execute("SELECT event_id FROM events").fetchone()[0] == 42
        assert (
            db.execute(
                "SELECT seq FROM sqlite_sequence WHERE name='events'"
            ).fetchone()[0]
            == 55
        )
        assert (
            db.execute("SELECT cover_id FROM media WHERE id='clip'").fetchone()[0]
            == "cover"
        )

    for _ in range(2):
        with TestClient(create_app(path)) as api:
            assert (
                api.get("/operations/old-nonce", headers=headers).json()["message"]
                == message
            )
            assert (
                api.post("/messages", headers=headers, json=request).json() == message
            )
            assert api.get("/events", headers=headers).json()["next_event_id"] == 42
            assert (
                api.get("/media/clip/metadata", headers=headers).json()[
                    "cover_media_id"
                ]
                == "cover"
            )
            assert (
                api.get(f"/conversations/{bob}/messages", headers=headers).json()[
                    "items"
                ][0]
                == message
            )
    with TestClient(create_app(path)) as api:
        item = api.post(
            "/messages", headers=headers, json={**request, "client_nonce": "new-nonce"}
        ).json()
        assert item["position"] == 5
        events = api.get("/events?after_event_id=42", headers=headers).json()
        assert events["items"][0]["event_id"] > 55
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        assert db.execute("SELECT COUNT(*) FROM messages").fetchone()[0] == 2


@pytest.mark.parametrize("standalone_version", [15, 16])
def test_upgrade_standalone_dea538_layout_preserves_deletions(
    tmp_path, monkeypatch, standalone_version
):
    path = tmp_path / "standalone-dea538.sqlite"
    migrate_through(path, monkeypatch, 14)
    scripts = Path(__file__).parents[1] / "src/bb_server/migrations"
    with sqlite3.connect(path) as db:
        db.executescript((scripts / "019_management_profiles.sql").read_text())
        db.execute(
            "INSERT INTO users(account,username,password,registered_at) VALUES ('12345678','Founder','$argon2id$fixture','original-time')"
        )
        if standalone_version == 16:
            db.executescript((scripts / "020_account_deletion.sql").read_text())
            db.execute(
                "UPDATE users SET deleted_at='retired-time' WHERE account='12345678'"
            )
        db.execute(f"PRAGMA user_version={standalone_version}")
    migrate(path)
    migrate(path)
    with connection(path) as db:
        user = db.execute(
            "SELECT federation_id,registered_at,deleted_at FROM users"
        ).fetchone()
        assert user["registered_at"] == "original-time"
        assert user["deleted_at"] == (
            "retired-time" if standalone_version == 16 else None
        )
        assert len(user["federation_id"]) == 32
        assert not db.execute("SELECT * FROM federation_group_messages").fetchall()
        events = [
            json.loads(row["payload"])
            for row in db.execute("SELECT payload FROM federation_lifecycle_events")
        ]
        assert events == (
            [{"kind": "account_deleted", "user_id": user["federation_id"]}]
            if standalone_version == 16
            else []
        )
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert not db.execute("PRAGMA foreign_key_check").fetchall()


def test_space_interaction_upgrade_keeps_v29_likes_comments_and_ack(
    tmp_path, monkeypatch
):
    path = tmp_path / "v29-space.db"
    migrate_through(path, monkeypatch, 29)
    with connection(path, write=True) as db:
        db.execute(
            "INSERT INTO users(account,username,password) VALUES ('12345678','Author','$argon2id$fixture')"
        )
        db.execute(
            """INSERT INTO space_posts(id,author,created_at,text,seq,visibility)
               VALUES ('post','12345678','time','body',1,'public')"""
        )
        db.execute("INSERT INTO space_likes VALUES ('post','12345678',1)")
        db.execute("INSERT INTO space_federation_likes VALUES ('post','peer','reader')")
        db.execute(
            """INSERT INTO space_federation_comments VALUES
               ('comment','post','peer','reader','Remote reader','comment',NULL,'time','root')"""
        )
        db.execute(
            """INSERT INTO space_notifications VALUES
               ('notice','12345678','like','post',NULL,'post','12345678',3,2,'time')"""
        )
    migrate(path)
    migrate(path)
    with connection(path) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == SCHEMA_VERSION
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        assert [
            tuple(row)
            for row in db.execute(
                "SELECT account,instance_id FROM space_like_rows WHERE post_id='post' ORDER BY sort_key"
            )
        ] == [("12345678", None), (None, "peer")]
        assert tuple(
            db.execute(
                "SELECT instance_id,username,text,deleted FROM space_comment_rows WHERE id='comment'"
            ).fetchone()
        ) == ("peer", "Remote reader", "root", 0)
        assert tuple(
            db.execute(
                "SELECT actor,version,ack_version FROM space_notifications WHERE id='notice'"
            ).fetchone()
        ) == ("12345678", 3, 2)


@pytest.mark.parametrize("starting_version", [0, 32])
def test_notification_preference_migration_preserves_users_and_rolls_back(
    tmp_path, monkeypatch, starting_version
):
    path = tmp_path / "notification-migration.db"
    if starting_version:
        migrate_through(path, monkeypatch, starting_version)
        with connection(path, write=True) as db:
            db.execute(
                "INSERT INTO users(account,username,password) VALUES ('12345678','Alice','$argon2id$fixture')"
            )
        original = Path.read_text

        def broken_script(source, **kwargs):
            script = original(source, **kwargs)
            if source.name == "033_conversation_notification_preferences.sql":
                return script + "\nINSERT INTO missing_migration_table VALUES (1);\n"
            return script

        with monkeypatch.context() as failed:
            failed.setattr(Path, "read_text", broken_script)
            with pytest.raises(
                sqlite3.OperationalError, match="missing_migration_table"
            ):
                migrate(path)
        with connection(path) as db:
            assert db.execute("PRAGMA user_version").fetchone()[0] == 32
            assert not db.execute(
                "SELECT 1 FROM sqlite_schema WHERE name='conversation_notification_preferences'"
            ).fetchone()

    migrate(path)
    migrate(path)
    with connection(path, write=True) as db:
        assert db.execute("PRAGMA user_version").fetchone()[0] == 33
        if starting_version:
            assert (
                db.execute(
                    "SELECT username FROM users WHERE account='12345678'"
                ).fetchone()[0]
                == "Alice"
            )
        else:
            db.execute(
                "INSERT INTO users(account,username,password) VALUES ('12345678','Alice','$argon2id$fixture')"
            )
        db.execute(
            "INSERT INTO conversation_notification_preferences VALUES ('12345678','test',1,1,'now','local')"
        )
        db.execute("UPDATE users SET deleted_at='now' WHERE account='12345678'")
        assert not db.execute(
            "SELECT * FROM conversation_notification_preferences"
        ).fetchall()
        assert not db.execute("PRAGMA foreign_key_check").fetchall()
