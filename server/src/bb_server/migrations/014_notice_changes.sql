ALTER TABLE events RENAME TO events_v13;
CREATE TABLE events (
 event_id INTEGER PRIMARY KEY AUTOINCREMENT,
 account TEXT NOT NULL REFERENCES users(account),
 message_id TEXT REFERENCES messages(id) ON DELETE CASCADE,
 conversation_id TEXT REFERENCES chat_conversations(id),
 peer TEXT REFERENCES users(account),
 position INTEGER,
 occurred_at TEXT NOT NULL,
 membership_revision INTEGER,
 active INTEGER CHECK(active IN (0,1)),
 notification_id TEXT REFERENCES bb_notices(id),
 notification_changed INTEGER NOT NULL DEFAULT 0,
 CHECK(notification_changed=0 OR (notification_changed=1 AND notification_id IS NOT NULL)),
 CHECK(
   (notification_id IS NOT NULL AND conversation_id IS NULL AND message_id IS NULL
     AND peer IS NULL AND position IS NULL AND membership_revision IS NULL AND active IS NULL)
   OR (notification_id IS NULL AND conversation_id IS NOT NULL AND position IS NOT NULL AND (
      (peer IS NOT NULL AND message_id IS NOT NULL AND membership_revision IS NULL AND active IS NULL)
      OR (peer IS NULL AND membership_revision IS NOT NULL AND
         ((message_id IS NOT NULL AND active IS NULL) OR (message_id IS NULL AND active IS NOT NULL)))
   ))
 ),
 UNIQUE(account,message_id),
 UNIQUE(notification_id,notification_changed)
);
INSERT INTO events(event_id,account,message_id,conversation_id,peer,position,occurred_at,membership_revision,active,notification_id)
 SELECT event_id,account,message_id,conversation_id,peer,position,occurred_at,membership_revision,active,notification_id
 FROM events_v13;
-- Keep the cursor high-water mark even if its most recent message was deleted.
INSERT INTO sqlite_sequence(name,seq)
 SELECT 'events',seq FROM sqlite_sequence
 WHERE name='events_v13' AND NOT EXISTS(SELECT 1 FROM sqlite_sequence WHERE name='events');
UPDATE sqlite_sequence SET seq=MAX(seq,COALESCE(
 (SELECT seq FROM sqlite_sequence WHERE name='events_v13'),0)) WHERE name='events';
DROP TABLE events_v13;
CREATE INDEX events_account_cursor ON events(account,event_id);
CREATE INDEX events_message ON events(message_id);
