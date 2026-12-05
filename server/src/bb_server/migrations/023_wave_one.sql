ALTER TABLE space_posts ADD COLUMN visibility TEXT NOT NULL DEFAULT 'public'
 CHECK(visibility IN ('public','followers','private'));
ALTER TABLE space_posts ADD COLUMN version INTEGER NOT NULL DEFAULT 1;
ALTER TABLE space_drafts ADD COLUMN visibility TEXT NOT NULL DEFAULT 'public'
 CHECK(visibility IN ('public','followers','private'));

CREATE TABLE chat_recall_audit (
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,
 conversation_id TEXT NOT NULL,
 message_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 recall TEXT NOT NULL,
 original_payload TEXT,
 reedit_until TEXT,
 UNIQUE(conversation_id,message_id)
);
CREATE INDEX chat_recall_audit_sync ON chat_recall_audit(conversation_id,sequence);

-- Recall can target an older position in a local or projected conversation.
-- These events draw IDs from the same SQLite sequence as existing chat events.
CREATE TABLE chat_recall_events (
 event_id INTEGER PRIMARY KEY,
 account TEXT NOT NULL REFERENCES users(account),
 conversation_id TEXT NOT NULL,
 message_id TEXT NOT NULL,
 occurred_at TEXT NOT NULL,
 UNIQUE(account,conversation_id,message_id)
);
CREATE INDEX chat_recall_events_account ON chat_recall_events(account,event_id);
ALTER TABLE federation_group_cache_grants ADD COLUMN recall_after INTEGER NOT NULL DEFAULT 0;
ALTER TABLE federation_group_cache_grants ADD COLUMN announcement_after INTEGER NOT NULL DEFAULT 0;
ALTER TABLE federation_direct_sessions ADD COLUMN recall_after INTEGER NOT NULL DEFAULT 0;
ALTER TABLE federation_direct_sessions ADD COLUMN recall_retry_at REAL NOT NULL DEFAULT 0;

CREATE TABLE chat_announcements (
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 id TEXT NOT NULL,
 markdown TEXT NOT NULL,
 created_at TEXT NOT NULL,
 updated_at TEXT NOT NULL,
 PRIMARY KEY(group_id,id)
);
CREATE INDEX chat_announcements_latest ON chat_announcements(group_id,created_at DESC,id DESC);
CREATE TABLE chat_announcement_media (
 group_id TEXT NOT NULL,
 announcement_id TEXT NOT NULL,
 media_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 metadata TEXT NOT NULL,
 peer_bytes BLOB,
 PRIMARY KEY(group_id,announcement_id,media_id),
 FOREIGN KEY(group_id,announcement_id) REFERENCES chat_announcements(group_id,id) ON DELETE CASCADE
);
CREATE INDEX chat_announcement_media_id ON chat_announcement_media(media_id);
CREATE TABLE chat_announcement_operations (
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 actor_instance TEXT NOT NULL,
 actor_user_id TEXT NOT NULL,
 operation_id TEXT NOT NULL,
 request_hash TEXT NOT NULL,
 announcement_id TEXT NOT NULL,
 PRIMARY KEY(group_id,actor_instance,actor_user_id,operation_id)
);
CREATE TABLE chat_announcement_changes (
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 announcement_id TEXT NOT NULL,
 action TEXT NOT NULL CHECK(action IN ('publish','update','delete')),
 occurred_at TEXT NOT NULL
);
CREATE INDEX chat_announcement_changes_group ON chat_announcement_changes(group_id,sequence);
CREATE TABLE chat_announcement_events (
 event_id INTEGER PRIMARY KEY,
 account TEXT NOT NULL REFERENCES users(account),
 conversation_id TEXT NOT NULL,
 announcement_id TEXT NOT NULL,
 action TEXT NOT NULL,
 occurred_at TEXT NOT NULL,
 sequence INTEGER NOT NULL,
 UNIQUE(account,conversation_id,sequence)
);
CREATE INDEX chat_announcement_events_account ON chat_announcement_events(account,event_id);
CREATE TRIGGER clean_dissolved_announcements AFTER UPDATE OF status ON chat_groups
 WHEN NEW.status='dissolved' AND OLD.status!='dissolved'
 BEGIN
   DELETE FROM chat_announcements WHERE group_id=NEW.conversation_id;
 END;
