CREATE TABLE audio_calls (
    id TEXT PRIMARY KEY,
    pair_id TEXT NOT NULL,
    caller_instance TEXT NOT NULL,
    callee_instance TEXT NOT NULL,
    pair_generation TEXT,
    caller_id TEXT NOT NULL,
    callee_id TEXT NOT NULL,
    caller_session TEXT NOT NULL,
    callee_session TEXT,
    caller_deadline REAL NOT NULL,
    callee_deadline REAL,
    state TEXT NOT NULL CHECK (state IN ('ringing','connecting','active','ended')),
    version INTEGER NOT NULL CHECK (version >= 1),
    ice_generation INTEGER NOT NULL CHECK (ice_generation >= 0),
    offered INTEGER NOT NULL DEFAULT 0 CHECK (offered IN (0,1)),
    answered INTEGER NOT NULL DEFAULT 0 CHECK (answered IN (0,1)),
    caller_connected INTEGER NOT NULL DEFAULT 0 CHECK (caller_connected IN (0,1)),
    callee_connected INTEGER NOT NULL DEFAULT 0 CHECK (callee_connected IN (0,1)),
    connected_at REAL,
    ended_at REAL,
    end_reason TEXT CHECK (end_reason IN ('completed','missed','rejected','cancelled')),
    replica INTEGER NOT NULL DEFAULT 0 CHECK (replica IN (0,1)),
    replica_version INTEGER NOT NULL DEFAULT 0,
    next_replica_attempt REAL NOT NULL DEFAULT 0,
    record TEXT
);
CREATE INDEX audio_calls_pair ON audio_calls(pair_id, state);
CREATE INDEX audio_calls_pending ON audio_calls(replica_version, version);
CREATE INDEX audio_calls_participants ON audio_calls(caller_instance, caller_id, callee_instance, callee_id);
CREATE UNIQUE INDEX audio_calls_one_open_pair ON audio_calls(pair_id) WHERE state!='ended' AND replica=0;

CREATE TABLE audio_call_operations (
    actor_instance TEXT NOT NULL,
    actor_id TEXT NOT NULL,
    actor_session TEXT NOT NULL,
    operation_id TEXT NOT NULL,
    intent_hash TEXT NOT NULL,
    call_id TEXT NOT NULL REFERENCES audio_calls(id),
    collision INTEGER NOT NULL CHECK (collision IN (0,1)),
    PRIMARY KEY (actor_instance, actor_id, actor_session, operation_id)
);
CREATE INDEX audio_call_operations_by_call ON audio_call_operations(call_id);

CREATE TABLE audio_call_events (
    event_id INTEGER PRIMARY KEY,
    account TEXT NOT NULL REFERENCES users(account),
    call_id TEXT NOT NULL REFERENCES audio_calls(id),
    type TEXT NOT NULL CHECK (type IN ('call.incoming','call.changed')),
    occurred_at TEXT NOT NULL
);
CREATE INDEX audio_call_events_cursor ON audio_call_events(account, event_id);
CREATE INDEX audio_call_events_by_call ON audio_call_events(call_id);

CREATE TABLE audio_call_records (
    message_id TEXT PRIMARY KEY,
    call_id TEXT NOT NULL UNIQUE REFERENCES audio_calls(id)
);
