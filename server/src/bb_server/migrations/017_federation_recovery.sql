ALTER TABLE federation_group_cache_grants ADD COLUMN verified_generation TEXT;
ALTER TABLE federation_group_cache_grants ADD COLUMN sync_after INTEGER;
ALTER TABLE federation_group_cache_grants ADD COLUMN retry_at REAL NOT NULL DEFAULT 0;
ALTER TABLE federation_group_cache_grants ADD COLUMN reachable INTEGER CHECK(reachable IN (0,1));
ALTER TABLE federation_group_cache_grants ADD COLUMN name TEXT;
UPDATE federation_group_cache_grants SET verified_generation='legacy' WHERE active=1;
CREATE INDEX federation_group_sync_due ON federation_group_cache_grants(retry_at) WHERE active=1;

CREATE TABLE federation_outbox (
 sequence INTEGER PRIMARY KEY,
 id TEXT NOT NULL UNIQUE,
 viewer_id TEXT NOT NULL REFERENCES users(federation_id) ON DELETE CASCADE,
 target_instance TEXT NOT NULL,
 target_id TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('group','direct')),
 nonce TEXT NOT NULL,
 digest TEXT NOT NULL,
 generation TEXT NOT NULL,
 group_revision INTEGER,
 draft TEXT,
 state TEXT NOT NULL CHECK(state IN ('pending','sending','uncertain','confirmed','cancelled','failed')),
 error_code TEXT,
 result TEXT,
 retry_at REAL NOT NULL DEFAULT 0,
 UNIQUE(viewer_id,target_instance,target_id,kind,nonce)
);
CREATE INDEX federation_outbox_due ON federation_outbox(retry_at,sequence)
 WHERE state IN ('pending','sending','uncertain');
CREATE INDEX federation_outbox_viewer ON federation_outbox(viewer_id,sequence);
