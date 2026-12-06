CREATE TABLE missed_call_messages (
    viewer_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position > 0),
    call_id TEXT NOT NULL UNIQUE REFERENCES audio_calls(id) ON DELETE CASCADE,
    PRIMARY KEY (viewer_id, conversation_id, position)
) WITHOUT ROWID;

CREATE TABLE missed_call_seen (
    viewer_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    seen_through_position INTEGER NOT NULL CHECK (seen_through_position > 0),
    PRIMARY KEY (viewer_id, conversation_id)
) WITHOUT ROWID;

ALTER TABLE federation_group_cache_grants
ADD COLUMN summary_complete_through INTEGER;
