CREATE TABLE space_federation_stream (
 seq INTEGER PRIMARY KEY AUTOINCREMENT,
 post_id TEXT NOT NULL,
 published_at TEXT NOT NULL,
 revision INTEGER NOT NULL,
 public INTEGER NOT NULL CHECK(public IN (0,1))
);
INSERT INTO space_federation_stream(post_id,published_at,revision,public)
 SELECT id,created_at,version,1 FROM space_posts WHERE deleted=0 AND visibility='public';

CREATE TRIGGER space_stream_publish AFTER INSERT ON space_posts
 WHEN NEW.deleted=0 AND NEW.visibility='public'
 BEGIN
   INSERT INTO space_federation_stream(post_id,published_at,revision,public)
    VALUES(NEW.id,NEW.created_at,NEW.version,1);
 END;
CREATE TRIGGER space_stream_visibility AFTER UPDATE OF version,visibility,deleted ON space_posts
 WHEN (OLD.deleted=0 AND OLD.visibility='public') OR (NEW.deleted=0 AND NEW.visibility='public')
 BEGIN
   INSERT INTO space_federation_stream(post_id,published_at,revision,public)
    VALUES(NEW.id,NEW.created_at,NEW.version,NEW.deleted=0 AND NEW.visibility='public');
 END;
CREATE TRIGGER space_stream_retired_author AFTER UPDATE OF deleted_at ON users
 WHEN NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL
 BEGIN
   INSERT INTO space_federation_stream(post_id,published_at,revision,public)
    SELECT p.id,p.created_at,p.version+1,0 FROM space_posts p WHERE p.author=NEW.account AND p.deleted=0
     AND EXISTS(SELECT 1 FROM space_federation_stream s WHERE s.post_id=p.id AND s.public=1);
 END;

CREATE TABLE space_federation_sources (
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 scanned_through INTEGER NOT NULL,
 PRIMARY KEY(instance_id,generation)
);
CREATE TABLE space_federation_index (
 index_seq INTEGER PRIMARY KEY AUTOINCREMENT,
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 post_id TEXT NOT NULL,
 published_at TEXT NOT NULL,
 source_seq INTEGER NOT NULL,
 revision INTEGER NOT NULL,
 public INTEGER NOT NULL CHECK(public IN (0,1)),
 UNIQUE(instance_id,generation,post_id)
);
CREATE INDEX space_federation_mix ON space_federation_index(published_at DESC,instance_id DESC,post_id DESC);
CREATE TABLE space_federation_events (
 event_id INTEGER PRIMARY KEY,
 instance_id TEXT NOT NULL,
 generation TEXT NOT NULL,
 post_id TEXT NOT NULL,
 source_seq INTEGER NOT NULL,
 revision INTEGER NOT NULL,
 public INTEGER NOT NULL,
 occurred_at TEXT NOT NULL,
 UNIQUE(instance_id,generation,source_seq)
);
CREATE TABLE federation_account_events (
 event_id INTEGER PRIMARY KEY,
 account TEXT NOT NULL REFERENCES users(account),
 operation_id TEXT NOT NULL,
 payload TEXT NOT NULL,
 occurred_at TEXT NOT NULL,
 UNIQUE(account,operation_id)
);
CREATE INDEX federation_account_events_replay ON federation_account_events(account,event_id);

CREATE TABLE space_federation_follows (
 follower_instance TEXT NOT NULL,
 follower_id TEXT NOT NULL,
 author_id TEXT NOT NULL REFERENCES users(federation_id),
 generation TEXT NOT NULL,
 active INTEGER NOT NULL,
 revision INTEGER NOT NULL,
 PRIMARY KEY(follower_instance,follower_id,author_id)
);
CREATE TABLE space_federation_operations (
 actor_instance TEXT NOT NULL,
 actor_id TEXT NOT NULL,
 operation_id TEXT NOT NULL,
 request_hash TEXT NOT NULL,
 result TEXT NOT NULL,
 PRIMARY KEY(actor_instance,actor_id,operation_id)
);
CREATE TABLE space_federation_likes (
 post_id TEXT NOT NULL REFERENCES space_posts(id) ON DELETE CASCADE,
 actor_instance TEXT NOT NULL,
 actor_id TEXT NOT NULL,
 PRIMARY KEY(post_id,actor_instance,actor_id)
);

CREATE TABLE space_federation_comments (
 id TEXT PRIMARY KEY,
 post_id TEXT NOT NULL REFERENCES space_posts(id) ON DELETE CASCADE,
 actor_instance TEXT NOT NULL,
 actor_id TEXT NOT NULL,
 username TEXT NOT NULL,
 root_id TEXT NOT NULL,
 parent_id TEXT,
 created_at TEXT NOT NULL,
 text TEXT NOT NULL
);
CREATE INDEX space_federation_comment_page ON space_federation_comments(post_id,parent_id,created_at,id);

CREATE TABLE space_federation_references (
 post_id TEXT PRIMARY KEY REFERENCES space_posts(id) ON DELETE CASCADE,
 source_instance TEXT NOT NULL,
 source_post_id TEXT NOT NULL
);

CREATE TRIGGER purge_deleted_federated_space AFTER UPDATE OF deleted ON space_posts
 WHEN OLD.deleted=0 AND NEW.deleted=1
 BEGIN
   DELETE FROM space_federation_likes WHERE post_id=NEW.id;
   DELETE FROM space_federation_comments WHERE post_id=NEW.id;
   DELETE FROM space_federation_references WHERE post_id=NEW.id;
   DELETE FROM space_federation_operations WHERE json_extract(result,'$.post.post_id')=NEW.id;
 END;
