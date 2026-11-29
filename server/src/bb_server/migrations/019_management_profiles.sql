-- Previous versions kept no account creation timestamp.
ALTER TABLE users ADD COLUMN registered_at TEXT;

CREATE INDEX messages_by_sender_time ON messages(sender,created_at)
 WHERE sender IS NOT NULL;
CREATE INDEX messages_by_conversation_user_time ON messages(conversation_id,created_at)
 WHERE sender IS NOT NULL;
