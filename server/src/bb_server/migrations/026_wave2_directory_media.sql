CREATE TABLE federation_number_observations (
 kind TEXT NOT NULL CHECK (kind IN ('user','group')),
 number TEXT NOT NULL,
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 observed_at INTEGER NOT NULL,
 candidate TEXT,
 PRIMARY KEY (kind,number,instance_id,generation)
);

ALTER TABLE chat_app_peer_uploads ADD COLUMN content_sha256 TEXT;
ALTER TABLE chat_app_peer_uploads ADD COLUMN verified_sha256 TEXT;
ALTER TABLE chat_app_peer_uploads ADD COLUMN upload_revision TEXT;

CREATE TRIGGER clear_remote_member_staging AFTER UPDATE OF active,revision ON federation_group_members
 WHEN NOT NEW.active OR OLD.revision != NEW.revision
 BEGIN
   DELETE FROM chat_app_peer_uploads WHERE group_id=NEW.group_id AND user_instance=NEW.user_instance
    AND user_id=NEW.user_id AND message_id IS NULL;
 END;

CREATE TRIGGER clear_native_member_staging AFTER UPDATE OF active,membership_revision ON chat_group_members
 WHEN NOT NEW.active OR OLD.membership_revision != NEW.membership_revision
 BEGIN
   DELETE FROM chat_app_peer_uploads WHERE group_id=NEW.conversation_id AND generation='local'
    AND user_id=(SELECT federation_id FROM users WHERE account=NEW.account) AND message_id IS NULL;
 END;

CREATE TRIGGER clear_outgoing_group_staging AFTER UPDATE OF active,revision,verified_generation ON federation_group_cache_grants
 WHEN NOT NEW.active OR OLD.revision != NEW.revision OR OLD.verified_generation IS NOT NEW.verified_generation
 BEGIN
   DELETE FROM chat_app_uploads WHERE viewer_id=NEW.viewer_id AND group_instance=NEW.group_instance
    AND group_id=NEW.group_id AND
    (NOT NEW.active OR revision!=NEW.revision OR generation IS NOT NEW.verified_generation);
 END;
