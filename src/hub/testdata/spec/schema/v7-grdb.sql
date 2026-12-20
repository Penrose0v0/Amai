CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
CREATE TABLE capture (
    id TEXT PRIMARY KEY NOT NULL,
    wall_time REAL NOT NULL,
    mono_time INTEGER NOT NULL,
    trigger_kind TEXT NOT NULL,
    trigger_detail TEXT,
    idle_seconds REAL,
    -- 距上次键盘按键的秒数（系统的 HID 状态，零权限；没有键值与次数）。旧原始缓冲供数为 NULL。
    -- 与相邻采集的时间差一起回答"这段时间里这台 Mac 上有没有人打字"。
    key_idle_seconds REAL,
    skip_reason TEXT,
    origin TEXT NOT NULL
);
CREATE INDEX capture_wall_time ON capture(wall_time);
CREATE TABLE context (
    id INTEGER PRIMARY KEY,
    hash BLOB NOT NULL UNIQUE,
    app_name TEXT,
    bundle_id TEXT,
    window_title TEXT,
    app_level INTEGER,
    app_basis TEXT,
    title_level INTEGER,
    title_basis TEXT,
    -- 标题经过了哪个版本的本地 L4 检测；'unchecked' 表示没有检测过（此时标题按 L4 处理）。
    cloud_check TEXT NOT NULL
);
CREATE INDEX context_bundle ON context(bundle_id);
CREATE TABLE block (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    context_id INTEGER NOT NULL REFERENCES context(id),
    kind TEXT NOT NULL,
    hash BLOB NOT NULL,
    text TEXT NOT NULL,
    x INTEGER, y INTEGER, w INTEGER, h INTEGER,
    confidence INTEGER,
    privacy_level INTEGER,
    privacy_basis TEXT,
    cloud_check TEXT NOT NULL,
    -- 辅助功能节点的标准角色名（AXStaticText、AXTextArea…），识别文字为 NULL。结构信息、不含内容，
    -- 进入 hash：同一段文字在输入框里与在消息列表里是两个块。
    role TEXT,
    UNIQUE (context_id, hash)
);
CREATE TABLE sqlite_sequence(name,seq);
CREATE TABLE content (
    id INTEGER PRIMARY KEY,
    context_id INTEGER NOT NULL REFERENCES context(id),
    kind TEXT NOT NULL,
    hash BLOB NOT NULL,
    block_count INTEGER NOT NULL,
    bytes INTEGER NOT NULL,
    -- 每个块都有坐标。为 0 时无法为这份内容生成按权限遮挡的图像。
    layout_complete INTEGER NOT NULL,
    truncated INTEGER NOT NULL DEFAULT 0,
    redaction_count INTEGER NOT NULL DEFAULT 0,
    first_seen REAL NOT NULL,
    UNIQUE (context_id, kind, hash)
);
CREATE TABLE content_block (
    content_id INTEGER NOT NULL REFERENCES content(id) ON DELETE CASCADE,
    ordinal INTEGER NOT NULL,
    block_id INTEGER NOT NULL REFERENCES block(id),
    PRIMARY KEY (content_id, ordinal)
) WITHOUT ROWID;
CREATE INDEX content_block_block ON content_block(block_id);
CREATE TABLE observation (
    id TEXT PRIMARY KEY NOT NULL,
    capture_id TEXT NOT NULL REFERENCES capture(id) ON DELETE CASCADE,
    wall_time REAL NOT NULL,
    scope TEXT NOT NULL,
    context_id INTEGER NOT NULL REFERENCES context(id),
    display_id INTEGER,
    window_id INTEGER,
    -- 窗口级的面：窗口的完整范围（全局坐标，点）、同一批里的前后次序（0 最靠前）、窗口层级、可见比例（0–1）。
    x REAL, y REAL, w REAL, h REAL,
    z_order INTEGER,
    layer INTEGER,
    visible_fraction REAL,
    is_focused INTEGER NOT NULL DEFAULT 0,
    text_content_id INTEGER REFERENCES content(id),
    ocr_state TEXT NOT NULL,
    -- 辅助功能读到的内容（kind = 'ax'，内容块是 ax_node）。一条感知数据可以同时有识别与辅助功能两份内容。
    -- ax_state：none | fresh | reused | empty | skipped:<原因> | unavailable:<原因> | failed
    ax_content_id INTEGER REFERENCES content(id),
    ax_state TEXT NOT NULL DEFAULT 'none',
    -- 这次读取时有键盘焦点的元素：角色，与它在 ax 内容里的位置（content_block.ordinal；元素没有文字时为 NULL）。
    -- 焦点是这一刻的状态，不属于去重的内容，所以记在这里而不是内容块上。
    ax_focus_role TEXT,
    ax_focus_ordinal INTEGER,
    image_state TEXT NOT NULL DEFAULT 'none',
    raw_ref TEXT,
    redaction_version INTEGER NOT NULL
, image_blob_id INTEGER REFERENCES blob(id), image_withheld_reason TEXT);
CREATE INDEX observation_wall_time ON observation(wall_time);
CREATE INDEX observation_capture ON observation(capture_id);
CREATE INDEX observation_context_time ON observation(context_id, wall_time);
CREATE INDEX observation_text ON observation(text_content_id);
CREATE INDEX observation_ax ON observation(ax_content_id) WHERE ax_content_id IS NOT NULL;
CREATE TABLE deferred_ocr (
    observation_id TEXT PRIMARY KEY NOT NULL REFERENCES observation(id) ON DELETE CASCADE,
    wall_time REAL NOT NULL,
    same_as TEXT REFERENCES deferred_ocr(observation_id) ON DELETE SET NULL,
    reason TEXT NOT NULL,
    raw_ref TEXT NOT NULL,
    region_x REAL NOT NULL, region_y REAL NOT NULL, region_w REAL NOT NULL, region_h REAL NOT NULL,
    coverage_x REAL NOT NULL, coverage_y REAL NOT NULL, coverage_w REAL NOT NULL, coverage_h REAL NOT NULL,
    visible_parts TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    retry_after REAL
);
CREATE INDEX deferred_ocr_queue ON deferred_ocr(wall_time) WHERE same_as IS NULL;
CREATE INDEX deferred_ocr_same_as ON deferred_ocr(same_as) WHERE same_as IS NOT NULL;
CREATE VIRTUAL TABLE block_fts USING fts5(
    terms, content='', contentless_delete=1, tokenize='unicode61'
)
/* block_fts(terms) */;
CREATE TABLE 'block_fts_data'(id INTEGER PRIMARY KEY, block BLOB);
CREATE TABLE 'block_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID;
CREATE TABLE 'block_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB, origin INTEGER);
CREATE TABLE 'block_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID;
CREATE TABLE tombstone (
    id INTEGER PRIMARY KEY,
    start_time REAL NOT NULL,
    end_time REAL NOT NULL,
    created_at REAL NOT NULL
);
CREATE TABLE cursor (
    name TEXT PRIMARY KEY NOT NULL,
    position REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE TABLE access_grant (
    principal TEXT NOT NULL,
    scope TEXT NOT NULL,
    max_level INTEGER NOT NULL,
    -- 外部主体读取 L2 需要的额外授权。
    sensitive_confirmed INTEGER NOT NULL DEFAULT 0,
    -- 图像外发的独立授权，默认关闭。
    allows_images INTEGER NOT NULL DEFAULT 0,
    updated_at REAL NOT NULL,
    PRIMARY KEY (principal, scope)
);
CREATE TABLE privacy_class_retry (
    context_id INTEGER PRIMARY KEY NOT NULL REFERENCES context(id) ON DELETE CASCADE,
    attempts INTEGER NOT NULL,
    retry_after REAL NOT NULL,
    last_error TEXT NOT NULL,
    classifier TEXT,
    updated_at REAL NOT NULL
);
CREATE TABLE privacy_classification_event (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    at REAL NOT NULL,
    trigger TEXT NOT NULL,
    principal TEXT,
    classifier TEXT,
    contexts INTEGER NOT NULL,
    requested INTEGER NOT NULL,
    classified INTEGER NOT NULL,
    joined INTEGER NOT NULL DEFAULT 0,
    outcome TEXT NOT NULL,
    error TEXT,
    latency_ms INTEGER NOT NULL,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0
, cached_input_tokens INTEGER NOT NULL DEFAULT 0);
CREATE INDEX privacy_classification_event_at ON privacy_classification_event(at);
CREATE INDEX block_unclassified ON block(context_id)
    WHERE privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user');
CREATE TABLE activity (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL UNIQUE,
    day TEXT NOT NULL,
    start_time REAL NOT NULL,
    end_time REAL NOT NULL,
    title TEXT NOT NULL,
    summary TEXT NOT NULL,
    category TEXT NOT NULL,
    apps TEXT NOT NULL DEFAULT '[]',
    confidence REAL,
    origin TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'closed' CHECK (status IN ('open', 'closed')),
    user_edited_at REAL,
    privacy_level INTEGER,
    privacy_basis TEXT,
    privacy_floor INTEGER,
    privacy_floor_unclassified INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    CHECK (end_time >= start_time)
);
CREATE INDEX activity_start ON activity(start_time);
CREATE INDEX activity_day ON activity(day);
CREATE TABLE memory (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL UNIQUE,
    category TEXT NOT NULL,
    section TEXT,
    text TEXT NOT NULL,
    attributes TEXT NOT NULL DEFAULT '{}',
    source_days TEXT NOT NULL DEFAULT '[]',
    position INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'retired', 'merged')),
    merged_into TEXT REFERENCES memory(id),
    origin TEXT NOT NULL,
    confirmed_at REAL,
    user_edited_at REAL,
    privacy_level INTEGER,
    privacy_basis TEXT,
    privacy_floor INTEGER,
    privacy_floor_unclassified INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    CHECK ((status = 'merged') = (merged_into IS NOT NULL))
);
CREATE INDEX memory_place ON memory(category, section, position);
CREATE INDEX memory_merged ON memory(merged_into) WHERE merged_into IS NOT NULL;
CREATE TABLE memory_revision (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    memory_id TEXT NOT NULL REFERENCES memory(id) ON DELETE CASCADE,
    text TEXT NOT NULL,
    attributes TEXT NOT NULL,
    section TEXT,
    status TEXT NOT NULL,
    changed_by TEXT NOT NULL,
    changed_at REAL NOT NULL
);
CREATE INDEX memory_revision_memory ON memory_revision(memory_id, id);
CREATE TABLE note (
    id TEXT PRIMARY KEY NOT NULL,
    scope TEXT NOT NULL,
    body BLOB NOT NULL,
    position INTEGER NOT NULL,
    -- 日终摘要的 origin 是 digest 或以 :digest 结尾（导入的是 import:digest）。Agent 不能写普通笔记。
    origin TEXT NOT NULL CHECK (origin IN ('user', 'import', 'digest') OR origin LIKE '%:digest'),
    privacy_level INTEGER,
    privacy_basis TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX note_scope ON note(scope, position);
CREATE TABLE link (
    from_kind TEXT NOT NULL,
    from_id TEXT NOT NULL,
    to_kind TEXT NOT NULL,
    to_id TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('key', 'coverage')),
    state TEXT NOT NULL DEFAULT 'valid' CHECK (state IN ('valid', 'source_deleted', 'source_expired')),
    created_by TEXT NOT NULL,
    created_at REAL NOT NULL,
    PRIMARY KEY (from_kind, from_id, to_kind, to_id),
    CHECK (
        (from_kind = 'memory' AND to_kind IN ('activity', 'observation', 'block'))
        OR (from_kind = 'activity' AND to_kind IN ('observation', 'block'))
    )
) WITHOUT ROWID;
CREATE INDEX link_target ON link(to_kind, to_id);
CREATE TABLE agent_run (
    id TEXT PRIMARY KEY NOT NULL,
    mode TEXT NOT NULL,
    range_start REAL,
    range_end REAL,
    executor TEXT NOT NULL,
    model TEXT,
    prompt_digest TEXT,
    tools_digest TEXT,
    status TEXT NOT NULL,
    steps INTEGER NOT NULL DEFAULT 0,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    read_max_level INTEGER,
    read_unclassified INTEGER NOT NULL DEFAULT 0,
    started_at REAL NOT NULL,
    finished_at REAL,
    error TEXT
, diagnostics TEXT);
CREATE INDEX agent_run_started ON agent_run(started_at);
CREATE TABLE agent_run_write (
    id INTEGER PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES agent_run(id) ON DELETE CASCADE,
    target_kind TEXT NOT NULL,
    target_id TEXT,
    operation TEXT NOT NULL,
    accepted INTEGER NOT NULL,
    reject_reason TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX agent_run_write_run ON agent_run_write(run_id, id);
CREATE VIRTUAL TABLE activity_fts USING fts5(
    terms, content='', contentless_delete=1, tokenize='unicode61'
)
/* activity_fts(terms) */;
CREATE TABLE 'activity_fts_data'(id INTEGER PRIMARY KEY, block BLOB);
CREATE TABLE 'activity_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID;
CREATE TABLE 'activity_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB, origin INTEGER);
CREATE TABLE 'activity_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID;
CREATE VIRTUAL TABLE memory_fts USING fts5(
    terms, content='', contentless_delete=1, tokenize='unicode61'
)
/* memory_fts(terms) */;
CREATE TABLE 'memory_fts_data'(id INTEGER PRIMARY KEY, block BLOB);
CREATE TABLE 'memory_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID;
CREATE TABLE 'memory_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB, origin INTEGER);
CREATE TABLE 'memory_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID;
CREATE TABLE import_file (
    path TEXT PRIMARY KEY NOT NULL,
    fingerprint TEXT NOT NULL,
    source_sha256 TEXT,
    complete INTEGER NOT NULL DEFAULT 0,
    layout BLOB NOT NULL,
    issues BLOB,
    imported_at REAL NOT NULL
);
CREATE TABLE import_record (
    path TEXT NOT NULL REFERENCES import_file(path) ON DELETE CASCADE,
    key TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('memory', 'history', 'note', 'activity')),
    target_id TEXT NOT NULL,
    adopted INTEGER NOT NULL DEFAULT 0,
    detail TEXT,
    PRIMARY KEY (path, key)
) WITHOUT ROWID;
CREATE INDEX import_record_target ON import_record(kind, target_id);
CREATE TABLE export_file (
    root TEXT NOT NULL,
    path TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    exported_at REAL NOT NULL,
    PRIMARY KEY (root, path)
) WITHOUT ROWID;
CREATE TABLE blob (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    hash BLOB NOT NULL,
    path TEXT NOT NULL UNIQUE,
    bytes INTEGER NOT NULL,
    width INTEGER NOT NULL,
    height INTEGER NOT NULL,
    format TEXT NOT NULL,
    redaction_state TEXT NOT NULL CHECK (redaction_state IN ('none_needed', 'masked')),
    redaction_version INTEGER NOT NULL,
    redaction_regions INTEGER NOT NULL DEFAULT 0,
    first_seen REAL NOT NULL
);
CREATE INDEX blob_redaction_version ON blob(redaction_version, id);
CREATE TABLE blob_trash (
    id INTEGER PRIMARY KEY,
    path TEXT NOT NULL
);
CREATE INDEX observation_image ON observation(image_blob_id) WHERE image_blob_id IS NOT NULL;
CREATE INDEX observation_surface_image ON observation(scope, display_id, window_id, wall_time)
    WHERE image_blob_id IS NOT NULL;
CREATE TRIGGER observation_image_released_on_delete AFTER DELETE ON observation
WHEN OLD.image_blob_id IS NOT NULL BEGIN
    DELETE FROM blob WHERE id = OLD.image_blob_id
        AND NOT EXISTS (SELECT 1 FROM observation WHERE image_blob_id = OLD.image_blob_id);
END;
CREATE TRIGGER observation_image_released_on_update AFTER UPDATE OF image_blob_id ON observation
WHEN OLD.image_blob_id IS NOT NULL AND OLD.image_blob_id IS NOT NEW.image_blob_id BEGIN
    DELETE FROM blob WHERE id = OLD.image_blob_id
        AND NOT EXISTS (SELECT 1 FROM observation WHERE image_blob_id = OLD.image_blob_id);
END;
CREATE TRIGGER blob_file_trashed_on_delete AFTER DELETE ON blob BEGIN
    INSERT INTO blob_trash (path) VALUES (OLD.path);
END;
CREATE TRIGGER blob_file_trashed_on_replace AFTER UPDATE OF path ON blob
WHEN OLD.path != NEW.path BEGIN
    INSERT INTO blob_trash (path) VALUES (OLD.path);
END;
CREATE TABLE person (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL,
    aliases TEXT NOT NULL DEFAULT '[]',
    attributes TEXT NOT NULL DEFAULT '{}',
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'merged')),
    merged_into TEXT REFERENCES person(id),
    origin TEXT NOT NULL,
    user_edited_at REAL,
    privacy_level INTEGER,
    privacy_basis TEXT,
    privacy_floor INTEGER,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    CHECK ((status = 'merged') = (merged_into IS NOT NULL))
);
CREATE INDEX person_merged ON person(merged_into) WHERE merged_into IS NOT NULL;
CREATE TABLE person_revision (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
    display_name TEXT NOT NULL,
    aliases TEXT NOT NULL,
    attributes TEXT NOT NULL,
    changed_by TEXT NOT NULL,
    changed_at REAL NOT NULL
);
CREATE INDEX person_revision_person ON person_revision(person_id, id);
CREATE TABLE person_memory (
    person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
    memory_id TEXT NOT NULL REFERENCES memory(id) ON DELETE CASCADE,
    state TEXT NOT NULL DEFAULT 'linked' CHECK (state IN ('linked', 'rejected')),
    created_by TEXT NOT NULL,
    created_at REAL NOT NULL,
    PRIMARY KEY (person_id, memory_id)
) WITHOUT ROWID;
CREATE INDEX person_memory_memory ON person_memory(memory_id);
CREATE TABLE person_source (
    person_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
    to_kind TEXT NOT NULL CHECK (to_kind IN ('activity', 'observation', 'block', 'memory')),
    to_id TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'valid' CHECK (state IN ('valid', 'source_deleted', 'source_expired')),
    created_by TEXT NOT NULL,
    created_at REAL NOT NULL,
    PRIMARY KEY (person_id, to_kind, to_id)
) WITHOUT ROWID;
CREATE INDEX person_source_target ON person_source(to_kind, to_id);
CREATE TABLE person_merge (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    kept_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
    merged_id TEXT NOT NULL REFERENCES person(id) ON DELETE CASCADE,
    status TEXT NOT NULL CHECK (status IN ('proposed', 'merged', 'rejected', 'undone')),
    proposed_by TEXT NOT NULL,
    reason TEXT,
    snapshot TEXT,
    created_at REAL NOT NULL,
    resolved_at REAL
);
CREATE INDEX person_merge_kept ON person_merge(kept_id);
CREATE INDEX person_merge_merged ON person_merge(merged_id);
CREATE TABLE person_tombstone (
    name_key TEXT PRIMARY KEY NOT NULL,
    deleted_at REAL NOT NULL
) WITHOUT ROWID;
CREATE VIRTUAL TABLE person_fts USING fts5(
    terms, content='', contentless_delete=1, tokenize='unicode61'
)
/* person_fts(terms) */;
CREATE TABLE 'person_fts_data'(id INTEGER PRIMARY KEY, block BLOB);
CREATE TABLE 'person_fts_idx'(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID;
CREATE TABLE 'person_fts_docsize'(id INTEGER PRIMARY KEY, sz BLOB, origin INTEGER);
CREATE TABLE 'person_fts_config'(k PRIMARY KEY, v) WITHOUT ROWID;
