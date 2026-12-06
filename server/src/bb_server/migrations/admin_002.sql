CREATE TABLE call_ice_settings (
    id INTEGER PRIMARY KEY CHECK (id=1),
    revision INTEGER NOT NULL CHECK (revision >= 1),
    settings TEXT NOT NULL,
    shared_secret TEXT
);

INSERT INTO call_ice_settings VALUES (1, 1, '{}', NULL);
