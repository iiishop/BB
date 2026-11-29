-- Historical group messages and other facts keep their original account IDs.
ALTER TABLE users ADD COLUMN deleted_at TEXT;
ALTER TABLE chat_groups ADD COLUMN creator TEXT REFERENCES users(account);
UPDATE chat_groups SET creator=owner;
CREATE INDEX chat_groups_active_owner ON chat_groups(owner) WHERE status='active';
CREATE INDEX events_member_join_order
 ON events(conversation_id,account,membership_revision,event_id) WHERE active=1;
