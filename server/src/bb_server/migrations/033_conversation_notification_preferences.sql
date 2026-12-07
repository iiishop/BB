CREATE TABLE conversation_notification_preferences (
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    muted INTEGER NOT NULL CHECK (muted IN (0,1)),
    revision INTEGER NOT NULL CHECK (revision > 0),
    updated_at TEXT NOT NULL,
    authority TEXT NOT NULL,
    PRIMARY KEY (account, conversation_id)
);

CREATE TABLE conversation_notification_operations (
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    operation_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    authority TEXT NOT NULL,
    expected_revision INTEGER NOT NULL CHECK (expected_revision >= 0),
    requested_muted INTEGER NOT NULL CHECK (requested_muted IN (0,1)),
    receipt TEXT NOT NULL,
    PRIMARY KEY (account, operation_id)
);

CREATE TABLE conversation_notification_events (
    event_id INTEGER PRIMARY KEY,
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    authority TEXT NOT NULL,
    membership_revision INTEGER NOT NULL,
    muted INTEGER NOT NULL CHECK (muted IN (0,1)),
    revision INTEGER NOT NULL CHECK (revision > 0),
    occurred_at TEXT NOT NULL
);
CREATE INDEX conversation_notification_replay ON conversation_notification_events(account,event_id);

ALTER TABLE bb_notices ADD COLUMN enrollment_request_id TEXT;
ALTER TABLE bb_notices ADD COLUMN enrollment_target TEXT;
ALTER TABLE bb_notices ADD COLUMN enrollment_decision TEXT
    CHECK (enrollment_decision IN ('accepted','rejected'));

CREATE TABLE os_notification_events (
    event_id INTEGER UNIQUE NOT NULL,
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    source TEXT NOT NULL CHECK (source IN ('enrollment','space','follow','remote_space')),
    notice_id TEXT NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('show','update','cancel')),
    occurred_at TEXT NOT NULL,
    first_event_id INTEGER NOT NULL,
    first_occurred_at TEXT NOT NULL,
    PRIMARY KEY (account,source,notice_id)
);
CREATE INDEX os_notification_replay ON os_notification_events(account,event_id);

CREATE TABLE space_follow_notifications (
    id TEXT NOT NULL UNIQUE,
    recipient TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    actor_instance TEXT NOT NULL,
    actor_id TEXT NOT NULL,
    generation TEXT NOT NULL,
    active INTEGER NOT NULL CHECK (active IN (0,1)),
    PRIMARY KEY (recipient,actor_instance,actor_id)
);

CREATE TABLE outgoing_group_applications (
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    group_instance TEXT NOT NULL,
    group_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    generation TEXT NOT NULL,
    retry_at REAL NOT NULL DEFAULT 0,
    PRIMARY KEY (account,group_instance,group_id,request_id)
);

CREATE TABLE space_peer_notices (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('reply','repost')),
    post_id TEXT NOT NULL REFERENCES space_posts(id),
    parent_id TEXT,
    original_post_id TEXT,
    recipient_instance TEXT NOT NULL,
    recipient_id TEXT NOT NULL,
    sequence INTEGER NOT NULL UNIQUE,
    occurred_at TEXT NOT NULL,
    CHECK ((kind='reply' AND parent_id IS NOT NULL AND original_post_id IS NULL)
        OR (kind='repost' AND parent_id IS NULL AND original_post_id IS NOT NULL))
);
CREATE INDEX space_peer_notices_replay ON space_peer_notices(recipient_instance,sequence);
CREATE INDEX space_peer_notices_post ON space_peer_notices(post_id);

CREATE TABLE space_remote_sources (
    instance_id TEXT NOT NULL,
    generation TEXT NOT NULL,
    scanned_through INTEGER NOT NULL,
    PRIMARY KEY (instance_id,generation)
);

CREATE TABLE space_remote_notices (
    instance_id TEXT NOT NULL,
    peer_notice_id TEXT NOT NULL,
    account TEXT NOT NULL REFERENCES users(account) ON DELETE CASCADE,
    post_id TEXT NOT NULL,
    comment_id TEXT,
    original_post_id TEXT,
    kind TEXT NOT NULL CHECK (kind IN ('reply','repost')),
    generation TEXT NOT NULL,
    active INTEGER NOT NULL CHECK (active IN (0,1)),
    notice_id TEXT NOT NULL UNIQUE,
    PRIMARY KEY (instance_id,peer_notice_id,account)
);

CREATE TRIGGER notification_account_deleted AFTER UPDATE OF deleted_at ON users
WHEN NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL
BEGIN
    DELETE FROM conversation_notification_preferences WHERE account=NEW.account;
    DELETE FROM conversation_notification_operations WHERE account=NEW.account;
    DELETE FROM conversation_notification_events WHERE account=NEW.account;
    DELETE FROM os_notification_events WHERE account=NEW.account;
    DELETE FROM space_follow_notifications WHERE recipient=NEW.account;
    DELETE FROM outgoing_group_applications WHERE account=NEW.account;
    DELETE FROM space_remote_notices WHERE account=NEW.account;
END;
