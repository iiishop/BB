CREATE TABLE federation_message_events (
 event_id INTEGER PRIMARY KEY,
 viewer_id TEXT NOT NULL REFERENCES users(federation_id),
 instance_id TEXT NOT NULL,
 group_id TEXT,
 peer_user_id TEXT,
 session_id TEXT,
 message_id TEXT NOT NULL,
 position INTEGER NOT NULL,
 membership_revision INTEGER,
 occurred_at TEXT NOT NULL,
 CHECK ((group_id IS NULL AND peer_user_id IS NOT NULL AND session_id IS NOT NULL AND membership_revision IS NULL)
     OR (group_id IS NOT NULL AND peer_user_id IS NULL AND session_id IS NULL AND membership_revision IS NOT NULL))
);
CREATE INDEX federation_message_events_replay ON federation_message_events(viewer_id,event_id);

CREATE TRIGGER wave2_direct_insert_event AFTER INSERT ON federation_direct_messages
 WHEN NEW.confirmed=1 AND json_extract(NEW.payload,'$.recall') IS NULL
 BEGIN
   INSERT INTO sqlite_sequence(name,seq)
    SELECT 'events',0 WHERE NOT EXISTS(SELECT 1 FROM sqlite_sequence WHERE name='events');
   UPDATE sqlite_sequence SET seq=seq+1 WHERE name='events';
   INSERT INTO federation_message_events
    SELECT (SELECT seq FROM sqlite_sequence WHERE name='events'), s.local_user_id,
      s.peer_instance,NULL,s.peer_user_id,s.id,NEW.id,NEW.position,NULL,json_extract(NEW.payload,'$.created_at')
    FROM federation_direct_sessions s WHERE s.id=NEW.session_id;
 END;
CREATE TRIGGER wave2_direct_confirm_event AFTER UPDATE OF confirmed ON federation_direct_messages
 WHEN NEW.confirmed=1 AND OLD.confirmed=0 AND json_extract(NEW.payload,'$.recall') IS NULL
 BEGIN
   INSERT INTO sqlite_sequence(name,seq)
    SELECT 'events',0 WHERE NOT EXISTS(SELECT 1 FROM sqlite_sequence WHERE name='events');
   UPDATE sqlite_sequence SET seq=seq+1 WHERE name='events';
   INSERT INTO federation_message_events
    SELECT (SELECT seq FROM sqlite_sequence WHERE name='events'), s.local_user_id,
      s.peer_instance,NULL,s.peer_user_id,s.id,NEW.id,NEW.position,NULL,json_extract(NEW.payload,'$.created_at')
    FROM federation_direct_sessions s WHERE s.id=NEW.session_id;
 END;
CREATE TRIGGER wave2_group_projection_event AFTER INSERT ON federation_group_cache
 WHEN json_extract(NEW.payload,'$.recall') IS NULL
 BEGIN
   INSERT INTO sqlite_sequence(name,seq)
    SELECT 'events',0 WHERE NOT EXISTS(SELECT 1 FROM sqlite_sequence WHERE name='events');
   UPDATE sqlite_sequence SET seq=seq+1 WHERE name='events';
   INSERT INTO federation_message_events
    SELECT (SELECT seq FROM sqlite_sequence WHERE name='events'),g.viewer_id,g.group_instance,
      g.group_id,NULL,NULL,json_extract(NEW.payload,'$.id'),NEW.position,g.revision,json_extract(NEW.payload,'$.created_at')
    FROM federation_group_cache_grants g WHERE (g.viewer_id,g.group_instance,g.group_id)=
      (NEW.viewer_id,NEW.group_instance,NEW.group_id) AND g.active AND NEW.position>g.visible_after;
 END;
