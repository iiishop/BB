-- Only authenticated directory data and projection keys live here.
CREATE TABLE chat_app_people (
 id TEXT PRIMARY KEY,
 instance_id TEXT NOT NULL,
 user_id TEXT NOT NULL,
 account TEXT NOT NULL,
 username TEXT NOT NULL,
 UNIQUE(instance_id,user_id)
);

CREATE TABLE chat_app_groups (
 id TEXT PRIMARY KEY,
 instance_id TEXT NOT NULL,
 group_id TEXT NOT NULL,
 profile TEXT,
 UNIQUE(instance_id,group_id)
);

CREATE TABLE chat_app_enrollment (
 notice_id TEXT PRIMARY KEY REFERENCES bb_notices(id) ON DELETE CASCADE,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 request_id TEXT NOT NULL,
 UNIQUE(notice_id,group_instance,group_id,request_id)
);
CREATE INDEX chat_app_enrollment_request
 ON chat_app_enrollment(group_instance,group_id,request_id);

CREATE TABLE chat_app_group_pending (
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 retry_at REAL NOT NULL DEFAULT 0,
 PRIMARY KEY(viewer_id,group_instance,group_id)
);

CREATE TABLE chat_app_group_media (
 id TEXT NOT NULL,
 viewer_id TEXT NOT NULL,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 source_id TEXT NOT NULL,
 metadata TEXT NOT NULL,
 bytes BLOB,
 PRIMARY KEY(id,viewer_id,group_instance,group_id,position),
 FOREIGN KEY(viewer_id,group_instance,group_id,position)
  REFERENCES federation_group_cache(viewer_id,group_instance,group_id,position) ON DELETE CASCADE
);

CREATE TABLE chat_app_uploads (
 id TEXT PRIMARY KEY,
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 revision INTEGER NOT NULL,
 generation TEXT NOT NULL,
 metadata TEXT NOT NULL,
 bytes BLOB NOT NULL,
 uploaded_at REAL NOT NULL
);
CREATE INDEX chat_app_uploads_age ON chat_app_uploads(uploaded_at);

CREATE TABLE chat_app_peer_uploads (
 group_id TEXT NOT NULL REFERENCES chat_groups(conversation_id) ON DELETE CASCADE,
 user_instance TEXT NOT NULL,
 user_id TEXT NOT NULL,
 id TEXT NOT NULL,
 revision INTEGER NOT NULL,
 generation TEXT NOT NULL,
 metadata TEXT NOT NULL,
 bytes BLOB NOT NULL,
 received INTEGER NOT NULL,
 uploaded_at REAL NOT NULL,
 message_id TEXT,
 PRIMARY KEY(group_id,user_instance,user_id,id),
 FOREIGN KEY(message_id) REFERENCES federation_group_messages(id) ON DELETE CASCADE
);
CREATE INDEX chat_app_peer_uploads_age ON chat_app_peer_uploads(uploaded_at) WHERE message_id IS NULL;

CREATE TABLE chat_app_dm_uploads (
 id TEXT PRIMARY KEY,
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 session_id TEXT NOT NULL,
 metadata TEXT NOT NULL,
 bytes BLOB NOT NULL,
 uploaded_at REAL NOT NULL,
 message_id TEXT REFERENCES federation_direct_messages(id) ON DELETE CASCADE
);
CREATE INDEX chat_app_dm_uploads_age ON chat_app_dm_uploads(uploaded_at) WHERE message_id IS NULL;

CREATE TABLE chat_app_dm_media (
 id TEXT NOT NULL,
 session_id TEXT NOT NULL REFERENCES federation_direct_sessions(id) ON DELETE CASCADE,
 message_id TEXT NOT NULL REFERENCES federation_direct_messages(id) ON DELETE CASCADE,
 source_id TEXT NOT NULL,
 metadata TEXT,
 bytes BLOB,
 PRIMARY KEY(id,session_id)
);

CREATE TABLE chat_app_group_archive (
 viewer_id TEXT NOT NULL,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 payload TEXT NOT NULL,
 PRIMARY KEY(viewer_id,group_instance,group_id,position),
 FOREIGN KEY(viewer_id,group_instance,group_id)
  REFERENCES federation_group_cache_grants(viewer_id,group_instance,group_id) ON DELETE CASCADE
);

CREATE TABLE chat_app_archive_media (
 id TEXT NOT NULL,
 viewer_id TEXT NOT NULL,
 group_instance TEXT NOT NULL,
 group_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 source_id TEXT NOT NULL,
 metadata TEXT NOT NULL,
 bytes BLOB,
 PRIMARY KEY(id,viewer_id,group_instance,group_id,position),
 FOREIGN KEY(viewer_id,group_instance,group_id,position)
  REFERENCES chat_app_group_archive(viewer_id,group_instance,group_id,position) ON DELETE CASCADE
);

CREATE TABLE chat_app_alerts (
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 conversation_id TEXT NOT NULL,
 message_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 mention INTEGER NOT NULL CHECK(mention IN (0,1)),
 reply INTEGER NOT NULL CHECK(reply IN (0,1)),
 PRIMARY KEY(viewer_id,conversation_id,message_id)
);
CREATE INDEX chat_app_alerts_position ON chat_app_alerts(viewer_id,conversation_id,position);
