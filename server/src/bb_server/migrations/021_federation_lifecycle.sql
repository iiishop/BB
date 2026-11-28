ALTER TABLE chat_group_join_requests ADD COLUMN application_at TEXT;
UPDATE chat_group_join_requests SET application_at=(
 SELECT min(n.created_at) FROM bb_notices n
 WHERE n.request_id=chat_group_join_requests.id AND n.kind='group_application'
);
ALTER TABLE chat_groups ADD COLUMN federation_owner_instance TEXT;
ALTER TABLE chat_groups ADD COLUMN federation_owner_user_id TEXT;
ALTER TABLE federation_group_members ADD COLUMN joined_after_event INTEGER NOT NULL DEFAULT 0;
ALTER TABLE federation_group_members ADD COLUMN join_order INTEGER NOT NULL DEFAULT 0;
-- Preserve relative order of existing remote rows. Their native/remote tie
-- order was not recorded. Treat native memberships as earlier at a tied position.
UPDATE federation_group_members SET joined_after_event=coalesce((SELECT seq FROM sqlite_sequence WHERE name='events'),0),
 join_order=rowid;

CREATE TABLE federation_lifecycle_events (
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,
 recipient_instance TEXT NOT NULL,
 payload TEXT NOT NULL
);
CREATE INDEX federation_lifecycle_recipient ON federation_lifecycle_events(recipient_instance,sequence);
CREATE TABLE federation_lifecycle_cursors (
 instance_id TEXT PRIMARY KEY,
 last_sequence INTEGER NOT NULL CHECK(last_sequence>=0)
);
CREATE TABLE federation_retired_users (
 instance_id TEXT NOT NULL,
 user_id TEXT NOT NULL,
 PRIMARY KEY(instance_id,user_id)
);
CREATE TABLE federation_dissolved_groups (
 instance_id TEXT NOT NULL,
 group_id TEXT NOT NULL,
 PRIMARY KEY(instance_id,group_id)
);

INSERT INTO federation_lifecycle_events(recipient_instance,payload)
 SELECT '',json_object('kind','account_deleted','user_id',federation_id)
 FROM users WHERE deleted_at IS NOT NULL;

INSERT INTO federation_lifecycle_events(recipient_instance,payload)
 SELECT DISTINCT m.user_instance,json_object('kind','group_dissolved','group_id',g.conversation_id,
 'group_name',NULL,'viewer_id',NULL)
 FROM chat_groups g JOIN federation_group_members m ON m.group_id=g.conversation_id
 WHERE g.status='dissolved';
INSERT INTO federation_lifecycle_events(recipient_instance,payload)
 SELECT DISTINCT r.user_instance,json_object('kind','group_dissolved','group_id',g.conversation_id,
 'group_name',NULL,'viewer_id',NULL)
 FROM chat_groups g JOIN federation_group_requests r ON r.group_id=g.conversation_id
 WHERE g.status='dissolved';

DELETE FROM federation_outbox WHERE kind='group' AND generation='local' AND target_id IN (
 SELECT conversation_id FROM chat_groups WHERE status='dissolved'
);
DELETE FROM federation_group_messages WHERE group_id IN (
 SELECT conversation_id FROM chat_groups WHERE status='dissolved'
);
UPDATE federation_group_members SET active=0,revision=revision+1
 WHERE active=1 AND group_id IN (SELECT conversation_id FROM chat_groups WHERE status='dissolved');
UPDATE federation_group_requests SET state='superseded'
 WHERE state='pending' AND group_id IN (SELECT conversation_id FROM chat_groups WHERE status='dissolved');
DELETE FROM federation_direct_sessions WHERE local_user_id IN (
 SELECT federation_id FROM users WHERE deleted_at IS NOT NULL
);
DELETE FROM federation_group_cache_grants WHERE viewer_id IN (
 SELECT federation_id FROM users WHERE deleted_at IS NOT NULL
);
DELETE FROM federation_outbox WHERE viewer_id IN (
 SELECT federation_id FROM users WHERE deleted_at IS NOT NULL
);
