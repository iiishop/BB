ALTER TABLE users ADD COLUMN federation_id TEXT
 CHECK(federation_id IS NULL OR (length(federation_id)=32 AND federation_id NOT GLOB '*[^0-9a-f]*'));
UPDATE users SET federation_id=lower(hex(randomblob(16)));
CREATE UNIQUE INDEX users_federation_id ON users(federation_id);
CREATE TRIGGER users_create_federation_id AFTER INSERT ON users
 WHEN NEW.federation_id IS NULL
 BEGIN
  UPDATE users SET federation_id=lower(hex(randomblob(16))) WHERE account=NEW.account;
 END;
CREATE TRIGGER users_keep_federation_id BEFORE UPDATE OF federation_id ON users
 WHEN OLD.federation_id IS NOT NULL AND NEW.federation_id IS NOT OLD.federation_id
 BEGIN
  SELECT RAISE(ABORT, 'User federation identity is immutable');
 END;

CREATE TABLE federation_group_requests (
 id TEXT PRIMARY KEY,
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 user_instance TEXT NOT NULL,
 user_id TEXT NOT NULL,
 actor_instance TEXT NOT NULL,
 actor_user_id TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('application','invitation')),
 created_at TEXT NOT NULL,
 UNIQUE(group_id, user_instance, user_id, kind)
);
CREATE INDEX federation_invitations_user
 ON federation_group_requests(user_instance,user_id,id) WHERE kind='invitation';
CREATE INDEX federation_applications_group
 ON federation_group_requests(group_id,id) WHERE kind='application';
