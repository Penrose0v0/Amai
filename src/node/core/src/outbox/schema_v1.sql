CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
CREATE TABLE record (
    seq INTEGER PRIMARY KEY,
    last_seq INTEGER NOT NULL,
    token INTEGER NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('batch', 'recognition', 'gap')),
    item_id TEXT,
    wall_time REAL,
    body BLOB NOT NULL,
    digest BLOB NOT NULL,
    bytes INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt REAL NOT NULL DEFAULT 0,
    last_reason TEXT
);
CREATE INDEX record_wall_time ON record(wall_time) WHERE wall_time IS NOT NULL;
CREATE INDEX record_next_attempt ON record(next_attempt, seq);
CREATE TABLE blob (
    sha256 TEXT PRIMARY KEY NOT NULL,
    content_type TEXT NOT NULL,
    bytes INTEGER NOT NULL,
    uploaded INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE record_blob (
    seq INTEGER NOT NULL REFERENCES record(seq) ON DELETE CASCADE,
    sha256 TEXT NOT NULL REFERENCES blob(sha256),
    PRIMARY KEY (seq, sha256)
) WITHOUT ROWID;
CREATE INDEX record_blob_sha ON record_blob(sha256);
CREATE TABLE dead_letter (
    seq INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,
    item_id TEXT,
    wall_time REAL,
    reason TEXT NOT NULL,
    at REAL NOT NULL
);
CREATE TABLE deferred (
    observation_id TEXT PRIMARY KEY NOT NULL,
    batch_id TEXT NOT NULL,
    wall_time REAL NOT NULL,
    same_as TEXT,
    reason TEXT NOT NULL,
    raw_ref TEXT NOT NULL,
    region_x REAL NOT NULL, region_y REAL NOT NULL, region_w REAL NOT NULL, region_h REAL NOT NULL,
    coverage_x REAL NOT NULL, coverage_y REAL NOT NULL, coverage_w REAL NOT NULL, coverage_h REAL NOT NULL,
    frame_x REAL, frame_y REAL, frame_w REAL, frame_h REAL,
    visible_parts TEXT,
    scope TEXT NOT NULL,
    app_name TEXT, bundle_id TEXT, window_title TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    retry_after REAL
);
CREATE INDEX deferred_queue ON deferred(wall_time) WHERE same_as IS NULL;
CREATE INDEX deferred_batch ON deferred(batch_id);
CREATE TABLE erased_range (
    id INTEGER PRIMARY KEY,
    start_time REAL NOT NULL,
    end_time REAL NOT NULL,
    host_tombstone INTEGER,
    host_erased INTEGER NOT NULL,
    created_at REAL NOT NULL
);
