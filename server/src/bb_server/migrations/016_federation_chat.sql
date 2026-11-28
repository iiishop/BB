ALTER TABLE federation_group_requests RENAME TO federation_group_requests_v15;
CREATE TABLE federation_group_requests (
 id TEXT PRIMARY KEY,
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 user_instance TEXT NOT NULL,
 user_id TEXT NOT NULL,
 actor_instance TEXT NOT NULL,
 actor_user_id TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('application','invitation')),
 created_at TEXT NOT NULL,
 state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','accepted','rejected','superseded'))
);
INSERT INTO federation_group_requests
 (id,group_id,user_instance,user_id,actor_instance,actor_user_id,kind,created_at)
 SELECT id,group_id,user_instance,user_id,actor_instance,actor_user_id,kind,created_at
 FROM federation_group_requests_v15;
DROP TABLE federation_group_requests_v15;
CREATE UNIQUE INDEX federation_group_requests_pending
 ON federation_group_requests(group_id,user_instance,user_id,kind) WHERE state='pending';
CREATE INDEX federation_invitations_user
 ON federation_group_requests(user_instance,user_id,id) WHERE kind='invitation' AND state='pending';
CREATE INDEX federation_applications_group
 ON federation_group_requests(group_id,id) WHERE kind='application' AND state='pending';

CREATE TABLE federation_group_members (
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 user_instance TEXT NOT NULL,
 user_id TEXT NOT NULL,
 account TEXT NOT NULL,
 username TEXT NOT NULL,
 active INTEGER NOT NULL CHECK(active IN (0,1)),
 revision INTEGER NOT NULL CHECK(revision>0),
 visible_after INTEGER NOT NULL CHECK(visible_after>=0),
 PRIMARY KEY(group_id,user_instance,user_id)
);

CREATE TABLE federation_group_messages (
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id),
 position INTEGER NOT NULL,
 id TEXT UNIQUE NOT NULL,
 author_instance TEXT NOT NULL,
 author_id TEXT NOT NULL,
 client_nonce TEXT NOT NULL,
 digest TEXT NOT NULL,
 reply_position INTEGER,
 payload TEXT NOT NULL,
 PRIMARY KEY(group_id,position),
 UNIQUE(group_id,author_instance,author_id,client_nonce)
);

CREATE TABLE federation_group_cache_grants (
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 active INTEGER NOT NULL CHECK(active IN (0,1)),
 revision INTEGER NOT NULL,
 visible_after INTEGER NOT NULL,
 PRIMARY KEY(viewer_id,group_instance,group_id)
);
CREATE TABLE federation_group_cache (
 viewer_id TEXT NOT NULL,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 payload TEXT NOT NULL,
 PRIMARY KEY(viewer_id,group_instance,group_id,position),
 FOREIGN KEY(viewer_id,group_instance,group_id)
 REFERENCES federation_group_cache_grants(viewer_id,group_instance,group_id) ON DELETE CASCADE
);

CREATE TABLE federation_direct_sessions (
 id TEXT PRIMARY KEY,
 local_user_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 peer_instance TEXT NOT NULL,
 peer_user_id TEXT NOT NULL,
 last_position INTEGER NOT NULL DEFAULT 0,
 UNIQUE(local_user_id,peer_instance,peer_user_id)
);
CREATE TABLE federation_direct_messages (
 session_id TEXT NOT NULL REFERENCES federation_direct_sessions(id) ON DELETE CASCADE,
 position INTEGER NOT NULL,
 id TEXT UNIQUE NOT NULL,
 author_instance TEXT NOT NULL,
 client_nonce TEXT,
 digest TEXT,
 confirmed INTEGER NOT NULL CHECK(confirmed IN (0,1)),
 payload TEXT NOT NULL,
 PRIMARY KEY(session_id,position),
 UNIQUE(session_id,author_instance,client_nonce)
);
