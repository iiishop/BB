CREATE TABLE chat_recall_attempts (
    account TEXT NOT NULL REFERENCES users(account),
    conversation_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    position INTEGER NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('direct','group')),
    target_instance TEXT NOT NULL,
    target_id TEXT NOT NULL,
    generation TEXT NOT NULL,
    membership_revision INTEGER,
    recall TEXT NOT NULL,
    retry_at REAL NOT NULL,
    error_code TEXT,
    hidden INTEGER NOT NULL DEFAULT 1 CHECK(hidden IN (0,1)),
    PRIMARY KEY (account,conversation_id,message_id)
);
CREATE INDEX chat_recall_attempts_pending ON chat_recall_attempts(retry_at)
    WHERE error_code IS NULL;

CREATE TABLE chat_recall_attempt_events (
    event_id INTEGER PRIMARY KEY,
    account TEXT NOT NULL REFERENCES users(account),
    conversation_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    occurred_at TEXT NOT NULL,
    error_code TEXT
);
CREATE INDEX chat_recall_attempt_events_account ON chat_recall_attempt_events(account,event_id);
