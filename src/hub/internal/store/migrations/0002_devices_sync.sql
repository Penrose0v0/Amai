-- 多设备与同步（ADR-0021，docs/host-client-architecture.md §5.6）。
-- 全部是追加：新表，以及带默认值的新列。不改变已有列的含义；Swift 写下的行不需要改动。
-- context 与 block 保持与设备无关（同一段文字在两台设备的同一应用同一标题下是同一个内容块）。

-- 设备。标识由配对与连接的认证得出，不由消息体声明。
-- roles：逗号分隔的角色（sensor、owner）。key_fingerprint：公钥指纹，同机自动登记的设备为 NULL。
-- revoked_at：吊销时间；吊销不删除该设备已上报的数据。
-- tombstone_acked：这台设备确认处理到的墓碑编号（tombstone.id）；0 表示还没有确认过任何墓碑。
CREATE TABLE device (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    platform TEXT NOT NULL,
    roles TEXT NOT NULL,
    key_fingerprint TEXT,
    created_at REAL NOT NULL,
    last_seen_at REAL,
    revoked_at REAL,
    tombstone_acked INTEGER NOT NULL DEFAULT 0
);

-- 发件流：一台设备的一段连续编号的上报。Client 的本地缓冲丢失或重装后开始一个新的流。
-- acked_seq：连续确认水位——序号不大于它的记录全部已有结论（已保存、重复、因墓碑丢弃，或被声明为缺口）。
-- 序号从 1 开始；0 表示还没有任何记录有结论。
CREATE TABLE ingest_stream (
    id TEXT PRIMARY KEY NOT NULL,
    device_id TEXT NOT NULL REFERENCES device(id),
    acked_seq INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX ingest_stream_device ON ingest_stream(device_id);

-- 水位之上已经有结论的序号区间（乱序到达）。水位前进时并入并删除。
CREATE TABLE ingest_stream_arrival (
    stream_id TEXT NOT NULL REFERENCES ingest_stream(id) ON DELETE CASCADE,
    first_seq INTEGER NOT NULL,
    last_seq INTEGER NOT NULL,
    PRIMARY KEY (stream_id, first_seq),
    CHECK (last_seq >= first_seq)
) WITHOUT ROWID;

-- 缺口声明：Client 因容量上限、保留期限或故障无法上传的序号区间。保存下来供界面在时间线上显示。
-- start_time / end_time：这段记录的时间范围（设备时间），不知道时为 NULL。dropped：丢弃的记录数量。
-- declared_by：client（设备声明）或 host（Host 从备份恢复后记下的不可恢复区间）。
CREATE TABLE gap (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    stream_id TEXT NOT NULL REFERENCES ingest_stream(id),
    device_id TEXT NOT NULL REFERENCES device(id),
    first_seq INTEGER NOT NULL,
    last_seq INTEGER NOT NULL,
    start_time REAL,
    end_time REAL,
    reason TEXT NOT NULL,
    dropped INTEGER NOT NULL DEFAULT 0,
    declared_by TEXT NOT NULL DEFAULT 'client',
    created_at REAL NOT NULL,
    CHECK (last_seq >= first_seq),
    UNIQUE (stream_id, first_seq, last_seq)
);
CREATE INDEX gap_device_time ON gap(device_id, start_time);

-- 待补做的时间范围：批次的时间早于记忆生成已经处理到的位置（晚到的数据，ADR-0021 第 7 条）。
-- 只在一次覆盖它的记忆生成运行成功之后才移除。
CREATE TABLE pending_regeneration (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    start_time REAL NOT NULL,
    end_time REAL NOT NULL,
    reason TEXT NOT NULL,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    CHECK (end_time >= start_time)
);
CREATE INDEX pending_regeneration_time ON pending_regeneration(start_time);

-- capture：采集设备、发件流与序号、设备时区、Host 接收时间。已有的行归到固定的 local 设备。
-- device_id 不加外键：SQLite 不允许给带非 NULL 默认值的新列加 REFERENCES；设备是否存在由写入代码校验。
-- stream_id / stream_seq / device_tz / received_at 对 Swift 时代的行为 NULL。
ALTER TABLE capture ADD COLUMN device_id TEXT NOT NULL DEFAULT 'local';
ALTER TABLE capture ADD COLUMN stream_id TEXT;
ALTER TABLE capture ADD COLUMN stream_seq INTEGER;
ALTER TABLE capture ADD COLUMN device_tz TEXT;
ALTER TABLE capture ADD COLUMN received_at REAL;
CREATE INDEX capture_device_time ON capture(device_id, wall_time);
CREATE INDEX capture_stream ON capture(stream_id, stream_seq) WHERE stream_id IS NOT NULL;

-- 图像同屏去重的键加上设备：两台设备的 display_id 相同（都是主屏）时不应互相当作"同一个面"。
-- observation 冗余保存设备（与所属 capture 相同），去重查询才能走索引。原有的 observation_surface_image 索引保留不动。
ALTER TABLE observation ADD COLUMN device_id TEXT NOT NULL DEFAULT 'local';
CREATE INDEX observation_device_surface_image ON observation(device_id, scope, display_id, window_id, wall_time)
    WHERE image_blob_id IS NOT NULL;
