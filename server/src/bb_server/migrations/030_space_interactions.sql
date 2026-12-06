ALTER TABLE space_federation_comments ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1));

ALTER TABLE space_federation_likes ADD COLUMN active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1));
CREATE INDEX space_federation_comment_branch ON space_federation_comments(post_id,root_id,created_at,id);
CREATE INDEX space_federation_reposts_source ON space_federation_references(source_instance,source_post_id);

CREATE VIEW space_comment_rows AS
 SELECT c.id,c.post_id,c.author AS account,NULL AS instance_id,u.federation_id AS user_id,
        u.username,c.created_at,c.text,c.root_id,c.reply_to_id,c.deleted
 FROM space_comments c JOIN users u ON u.account=c.author
 UNION ALL
 SELECT id,post_id,NULL,actor_instance,actor_id,username,created_at,
        CASE WHEN deleted=0 THEN text END,root_id,parent_id,deleted
 FROM space_federation_comments;

CREATE VIEW space_like_rows AS
 SELECT l.post_id,l.account,NULL AS instance_id,u.federation_id AS user_id,u.username,
        l.account AS sort_key
 FROM space_likes l JOIN users u ON u.account=l.account WHERE l.active=1
 UNION ALL
 SELECT l.post_id,NULL,l.actor_instance,l.actor_id,p.username,l.actor_instance||'/'||l.actor_id
 FROM space_federation_likes l LEFT JOIN chat_app_people p
 ON (p.instance_id,p.user_id)=(l.actor_instance,l.actor_id) WHERE l.active=1;

ALTER TABLE space_notifications RENAME TO space_notifications_legacy;
CREATE TABLE space_notifications (
 id TEXT PRIMARY KEY, recipient TEXT NOT NULL REFERENCES users(account),
 kind TEXT NOT NULL CHECK(kind IN ('like','comment','reply','repost')),
 post_id TEXT NOT NULL REFERENCES space_posts(id), comment_id TEXT,
 target_post_id TEXT NOT NULL REFERENCES space_posts(id), actor TEXT REFERENCES users(account),
 version INTEGER NOT NULL, ack_version INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL,
 actor_instance TEXT, actor_user_id TEXT, actor_name TEXT,
 CHECK (
   (actor IS NOT NULL AND actor_instance IS NULL AND actor_user_id IS NULL)
   OR (actor IS NULL AND actor_instance IS NOT NULL AND actor_user_id IS NOT NULL)
 )
);
INSERT INTO space_notifications(id,recipient,kind,post_id,comment_id,target_post_id,actor,version,ack_version,created_at)
 SELECT id,recipient,kind,post_id,comment_id,target_post_id,actor,version,ack_version,created_at
 FROM space_notifications_legacy;
DROP TABLE space_notifications_legacy;
CREATE UNIQUE INDEX space_like_notification ON space_notifications(recipient,post_id) WHERE kind='like';
CREATE INDEX space_notification_order ON space_notifications(recipient,created_at DESC,id DESC);
