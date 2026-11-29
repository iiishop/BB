DROP TABLE public_schema;
CREATE TABLE public_schema (version INTEGER PRIMARY KEY CHECK(version=2));
INSERT INTO public_schema VALUES(2);
CREATE TABLE public_verification (
    config_version INTEGER PRIMARY KEY,
    business_target TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('reachable','target_mismatch','failed')),
    checked_at REAL NOT NULL
);
