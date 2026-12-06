CREATE TABLE profile_federation_stream (
 seq INTEGER PRIMARY KEY AUTOINCREMENT,
 user_id TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('profile.changed','profile.access_revoked'))
);
CREATE TRIGGER profile_stream_user AFTER UPDATE OF username,signature,avatar_version,deleted_at ON users
 WHEN NEW.username IS NOT OLD.username OR NEW.signature IS NOT OLD.signature
   OR NEW.avatar_version IS NOT OLD.avatar_version OR NEW.deleted_at IS NOT OLD.deleted_at
 BEGIN
   INSERT INTO profile_federation_stream(user_id,kind)
   VALUES (NEW.federation_id,CASE WHEN NEW.deleted_at IS NULL THEN 'profile.changed' ELSE 'profile.access_revoked' END);
 END;
CREATE TRIGGER profile_stream_cover_insert AFTER INSERT ON account_covers
 BEGIN
   INSERT INTO profile_federation_stream(user_id,kind)
   SELECT federation_id,'profile.changed' FROM users WHERE account=NEW.account AND deleted_at IS NULL;
 END;
CREATE TRIGGER profile_stream_cover_update AFTER UPDATE OF cover_id ON account_covers
 WHEN OLD.cover_id IS NOT NEW.cover_id
 BEGIN
   INSERT INTO profile_federation_stream(user_id,kind)
   SELECT federation_id,'profile.changed' FROM users WHERE account=NEW.account AND deleted_at IS NULL;
 END;
CREATE TRIGGER profile_stream_cover_delete AFTER DELETE ON account_covers
 BEGIN
   INSERT INTO profile_federation_stream(user_id,kind)
   SELECT federation_id,'profile.changed' FROM users WHERE account=OLD.account AND deleted_at IS NULL;
 END;

CREATE TABLE profile_federation_sources (
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 scanned_through INTEGER NOT NULL,
 PRIMARY KEY(instance_id,generation)
);
CREATE TABLE profile_federation_events (
 event_id INTEGER PRIMARY KEY,
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 source_seq INTEGER NOT NULL,
 user_id TEXT NOT NULL,
 kind TEXT NOT NULL,
 occurred_at TEXT NOT NULL,
 UNIQUE(instance_id,generation,source_seq)
);
