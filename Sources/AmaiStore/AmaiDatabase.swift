import AmaiCore
import Foundation
import GRDB

public enum StoreError: Error, Equatable, Sendable {
    /// 数据库打不开或迁移失败。原文件原样保留，不删除重建：这里是不可重建的主数据。
    case unusable(String)
    /// 外部主体没有授权记录。
    case accessDenied(principal: String, scope: String)
    /// 授权超出允许的范围（例如把 L3 / L4 授予下游 Agent、未经额外确认把 L2 授予下游 Agent、给用户本人设授权）。
    case invalidGrant(String)
    /// 用户删除之后，被删内容在日志文件里的残留没能清掉（有别的连接一直在读）。数据行已经删除，但删除不算完成。
    case residueNotCleared
    /// 用户修改保护：这条活动或记忆由用户创建、修改或确认过，非用户的写入不能改写、撤下、删除或合并它。
    /// `reason` 只含标识与原因，可以原样回给模型。
    case userProtected(id: String, reason: String)
    /// 要修改的记录不存在。
    case notFound(kind: String, id: String)
    /// 来源关联指向的活动、感知数据或内容块不存在（可能已被删除）。
    case linkTargetMissing(kind: String, id: String)
    /// 写入不合法：不允许的关联方向、未知的分区、空的文字、与另一条有效记忆重复等。说明里只有字段名与标识，没有内容。
    case invalidWrite(String)
}

/// 主数据库（ADR-0014）：感知数据、活动记录、长期记忆、来源关联、隐私等级与授权都在这一个 SQLite 文件里。
/// P1 只有感知数据的表，其余层在各自的阶段以迁移加入。
///
/// 与可删除重建的记忆索引不同，这里的 schema 变更一律走版本化迁移；打开失败时保全原文件并报错。
/// 这是唯一直接读写主数据库的模块；所有读取接口都要求访问主体（`AccessPrincipal`），过滤在查询里完成。
/// 数据库只在这里打开：之后引入静态加密时不需要改动调用方（ADR-0014）。
public final class AmaiDatabase: Sendable {
    public static let databaseFileName = "amai.sqlite"

    let writer: any DatabaseWriter

    /// 同一个包里需要直接读写主数据库自有表的模块用（记忆迁移的台账）。不经访问主体：只给本机的迁移流程。
    package var databaseWriter: any DatabaseWriter { writer }
    /// 数据库文件所在目录；内存数据库为 nil。
    public let directory: URL?
    let log = AmaiLog.logger("store")

    public init(directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let pool = try DatabasePool(
                path: directory.appendingPathComponent(Self.databaseFileName).path,
                configuration: Self.configuration()
            )
            try Self.migrator.migrate(pool)
            self.writer = pool
            self.directory = directory
        } catch {
            throw StoreError.unusable(String(describing: type(of: error)))
        }
    }

    /// 只读打开：不创建文件，不执行迁移。供只读的旁路进程（对外 MCP）使用——它不应替应用升级用户的数据库。
    /// 数据库不存在、打不开、或 schema 不是这个版本认识的（应用还没升级它，或它来自更新的版本）时抛 `StoreError.unusable`。
    public static func openReadOnly(directory: URL) throws -> AmaiDatabase {
        let path = directory.appendingPathComponent(databaseFileName).path
        guard FileManager.default.fileExists(atPath: path) else { throw StoreError.unusable("missing") }
        do {
            var configuration = Configuration()
            configuration.readonly = true
            let pool = try DatabasePool(path: path, configuration: configuration)
            let applied = try pool.read { db in try migrator.appliedIdentifiers(db) }
            guard applied == Set(migrationNames) else { throw StoreError.unusable("schema") }
            return AmaiDatabase(readOnly: pool, directory: directory)
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.unusable(String(describing: type(of: error)))
        }
    }

    /// 已存在、schema 已核对过的数据库（`openExistingForWriting`）。
    init(existing writer: any DatabaseWriter, directory: URL) {
        self.writer = writer
        self.directory = directory
    }

    private init(readOnly writer: any DatabaseWriter, directory: URL) {
        self.writer = writer
        self.directory = directory
    }

    /// 内存数据库，供测试使用。
    public static func inMemory() throws -> AmaiDatabase {
        try AmaiDatabase(writer: try DatabaseQueue(configuration: configuration()))
    }

    /// 只迁移到指定的版本。供迁移测试构造旧版本的数据库，正式代码不使用。
    init(directory: URL, migratingUpTo migration: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(
            path: directory.appendingPathComponent(Self.databaseFileName).path,
            configuration: Self.configuration()
        )
        try Self.migrator.migrate(pool, upTo: migration)
        self.writer = pool
        self.directory = directory
    }

    private init(writer: any DatabaseWriter) throws {
        self.writer = writer
        self.directory = nil
        try Self.migrator.migrate(writer)
    }

    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // 删除的内容在页面里清零，而不是只标记为空闲：用户删除数据后不应还能从文件里恢复出来。
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        return configuration
    }

    /// 完整性检查（`quick_check`）。耗时随数据库大小增长，应在后台调用。返回发现的问题；为空表示正常。
    public func integrityProblems() async throws -> [String] {
        try await writer.read { db in
            let rows = try String.fetchAll(db, sql: "PRAGMA quick_check")
            return rows == ["ok"] ? [] : rows
        }
    }

    /// 测试用：握住一个读事务一段时间，模拟另一个连接正在读。
    func holdReadTransaction(for duration: Duration) async throws {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        try await writer.read { db in
            _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture")
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    // MARK: - Schema

    /// 当前 schema 的迁移名，供测试核对。新增迁移只能追加，已发布的迁移不得修改。
    static let migrationNames = ["v1-observations", "v2-derived", "v3-images", "v4-classification-cache", "v5-run-diagnostics", "v6-people", "v7-p6-recheck-l0"]

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-observations") { db in
            try db.execute(sql: """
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

                -- 一组窗口元数据。字段级的隐私等级标在这里：应用与窗口标题各自一个等级。
                -- 它也是内容去重的边界：同样的文字出现在另一个上下文里是另一个内容块，有自己的等级。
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

                -- 内容块：隐私分级与检索的最小单位（OCR 的一行、AX 的一个节点、描述的一段）。
                -- id 不复用（AUTOINCREMENT）：活动记录与长期记忆的来源关联会引用它。
                -- 文字已经脱敏；hash 在脱敏之后计算。坐标相对所在面的图像，原点在左上角，以万分之一为单位的整数
                --（每个值 2 字节；内容块是行数最多的表，行的大小直接决定数据库的大小）。confidence 是百分数。
                -- privacy_level：0–3 是语义等级（由模型或用户给出），4 是 L4（绝不发给云端模型，本地检测或用户设定）；
                -- NULL 表示还没有做 L0–L3 的分类——不向下游 Agent 开放，但 Amai 自己的引擎可以处理（ADR-0015）。
                -- cloud_check：经过了哪个版本的本地 L4 检测；'unchecked' 表示没有检测过，此时等级一律存成 4（宁可不给引擎看）。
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

                -- 一次提取的结果：有序的一组内容块。画面不变时多条感知数据引用同一份。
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
                );
                CREATE INDEX observation_wall_time ON observation(wall_time);
                CREATE INDEX observation_capture ON observation(capture_id);
                CREATE INDEX observation_context_time ON observation(context_id, wall_time);
                CREATE INDEX observation_text ON observation(text_content_id);
                CREATE INDEX observation_ax ON observation(ax_content_id) WHERE ax_content_id IS NOT NULL;

                -- 等待事后识别的窗口（observation.ocr_state = 'deferred'）：省电、助手占用或识别积压时不丢感知数据，
                -- 文字识别留到之后从旧原始缓冲里同一时刻的那一帧补做。这里只有位置与几何，没有图像与文字。
                -- 补做完成（或确定做不成：那一帧已过期等）后这一行删除，observation 的 ocr_state 改成结果。
                -- same_as：同一个窗口、画面指纹没变的更早一条（它自己的 same_as 为 NULL）。识别一次，结果一并填上。
                -- 那一条被删除（用户删除时间段）时 same_as 置空，这一条改为自己排队、读自己的那一帧。
                -- region_*：窗口画面在整屏图像上的范围（归一化，原点左上）；coverage_*：它对应的全局坐标范围（点），
                -- 识别出的坐标经它换回窗口完整范围（observation 的 x/y/w/h）。visible_parts：region 里属于这个窗口的部分
                --（JSON，相对 region 归一化的 [x, y, w, h] 数组），NULL 表示整块。
                -- attempts / retry_after：识别失败或那一帧还在写入时的重试。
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

                -- 全文索引建在分好词的检索词上（AmaiCore.SearchTerms），rowid 即 block.id。
                -- 不保存原文（contentless），可以按行删除。
                CREATE VIRTUAL TABLE block_fts USING fts5(
                    terms, content='', contentless_delete=1, tokenize='unicode61'
                );

                -- 已删除的时间段：进行中的写入在提交时比对，避免把刚删掉的数据写回来。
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

                -- 用户本人之外的主体在各范围的授权。没有记录的外部主体不可读。
                -- 等级不等于授权：数据是 L1 不代表任何主体可以读它。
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
                """)
            // 异步 L0–L3 分类的重试状态与索引（AmaiDatabase+PrivacyClassification.swift）。
            try db.execute(sql: Self.privacyClassificationSchemaSQL)
        }
        // 活动记录、长期记忆、用户笔记、来源关联与运行记录（重构阶段 P4 的存储层）。只新增表，不改动 v1 的任何对象。
        migrator.registerMigration("v2-derived") { db in
            try db.execute(sql: """
                -- 活动记录。对外的稳定标识是 id（UUID，导入旧片段时沿用原值）；
                -- seq 只给全文索引当 rowid 用：一个不会因 VACUUM 改变、也不复用的整数。
                -- privacy_floor / privacy_floor_unclassified：写入它的运行在此之前读到过的内容的最高等级，
                -- 以及是否读到过未分类的内容；来源失效时，失去的证据的等级也并进这里（等级不因来源消失而降低）。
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

                -- 长期记忆。id 形如 m-xxxxxxxx，创建时生成，之后不变。
                -- 分区名不加 CHECK（由代码校验）：新增分区不应需要重建这张表。
                -- 被合并的行留着（status = merged），merged_into 指向保留的那条；保留的那条被删除时它们一并删除。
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

                -- 每次修改之前的版本；changed_by / changed_at 是把它替换掉的那次修改。随记忆删除。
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

                -- 用户手写的自由内容。scope 是分区名或 daily:yyyy-MM-dd。
                -- body 存成 BLOB（UTF-8 字节）：原文逐字节保存，不经过任何文本层面的转换。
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

                -- 来源关联。to_id 是 activity.id、observation.id 或十进制的 block.id。
                -- 同一对起点与终点只有一行；终点被删除或过期后行保留，只改 state。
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
                -- 反向查询：某个证据被谁引用。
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
                );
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

                -- 全文索引：做法同 block_fts（建在 SearchTerms 分好的检索词上，不保存原文，可按行删除），rowid 即 seq。
                -- 活动索引的是标题与摘要，记忆索引的是文字与小节名。
                CREATE VIRTUAL TABLE activity_fts USING fts5(
                    terms, content='', contentless_delete=1, tokenize='unicode61'
                );
                CREATE VIRTUAL TABLE memory_fts USING fts5(
                    terms, content='', contentless_delete=1, tokenize='unicode61'
                );
                """)
            // 记忆迁移的台账（重构 §9）：文件版式、条目与行的对应关系、上一次导出的哈希。不可重建。
            try db.execute(sql: Self.memoryMigrationSchemaSQL)
        }
        // 图像（重构阶段 P3）：blob 表、待删清单、observation 的图像引用与维持引用关系的触发器。内容见 AmaiDatabase+Images.swift。
        migrator.registerMigration("v3-images") { db in
            try createImageSchema(in: db)
        }
        // 按需分类的缓存命中（2026-11-28）：衡量后台消耗时要区分缓存命中的输入 token。
        migrator.registerMigration("v4-classification-cache") { db in
            try db.execute(sql: "ALTER TABLE privacy_classification_event ADD COLUMN cached_input_tokens INTEGER NOT NULL DEFAULT 0")
        }
        // 运行的诊断记录（2026-11-28）：执行器、内部 MCP 与工具的事件时间线（JSON，只有结构信息，不含内容），
        // 用来定位卡住、超时的运行。
        migrator.registerMigration("v5-run-diagnostics") { db in
            try db.execute(sql: "ALTER TABLE agent_run ADD COLUMN diagnostics TEXT")
        }
        // 人物（ADR-0016，2026-12-06）：人物档案、人物与记忆的关联、档案的来源、合并记录。只新增表，不改动已有的任何对象。
        migrator.registerMigration("v6-people") { db in
            try db.execute(sql: Self.peopleSchemaSQL)
        }
        // 分类标准 p6（ADR-0018，2026-12-08）：等级改按伤害定级，删除"有公开依据的个人信息归为 L0"，姓名与所属机构默认 L1。
        // 旧标准（p4.1、p5、p5.1）下由模型判为 L0 的内容在 p6 下可能偏低，改回未分类：下游读不到未分类的内容，
        // 用到时按 p6 重新分类。L0 是最低的一级，重新分类只会持平或升高，不会降低任何等级。
        // 用户设定的等级、从用户设定复用来的等级、本地 L4 检测都不动；Amai 自己的引擎照常读取未分类的内容。
        migrator.registerMigration("v7-p6-recheck-l0") { db in
            try db.execute(sql: Self.recheckLegacyLowLevelsSQL)
        }
        return migrator
    }

    /// `v7-p6-recheck-l0`：旧标准下由模型给出的 L0 改回未分类。
    /// - 内容块、应用与窗口标题、笔记：依据是 `auto:llm:<分类器>` 的 L0（不含 `auto:llm:reuse-user`，那是沿用用户设定的等级）。
    /// - 活动、记忆：继承来的 L0（依据 `inherited`）清掉等级与模型声明的下限；依据仍是继承，来源按 p6 分好之后
    ///   由存储层重新计算，按需分类也会把它们当作未分类处理。
    /// - 人物：等级在读取时由下限与来源算出（`effectivePersonLevel`），只清掉为 0 的下限。
    static let recheckLegacyLowLevelsSQL = """
        UPDATE block SET privacy_level = NULL, privacy_basis = NULL
            WHERE privacy_level = 0 AND privacy_basis LIKE 'auto:llm:%' AND privacy_basis != 'auto:llm:reuse-user';
        UPDATE context SET app_level = NULL, app_basis = NULL
            WHERE app_level = 0 AND app_basis LIKE 'auto:llm:%' AND app_basis != 'auto:llm:reuse-user';
        UPDATE context SET title_level = NULL, title_basis = NULL
            WHERE title_level = 0 AND title_basis LIKE 'auto:llm:%' AND title_basis != 'auto:llm:reuse-user';
        UPDATE note SET privacy_level = NULL, privacy_basis = NULL
            WHERE privacy_level = 0 AND privacy_basis LIKE 'auto:llm:%' AND privacy_basis != 'auto:llm:reuse-user';
        UPDATE activity SET privacy_level = NULL, privacy_floor = NULL WHERE privacy_level = 0 AND privacy_basis = 'inherited';
        UPDATE memory SET privacy_level = NULL, privacy_floor = NULL WHERE privacy_level = 0 AND privacy_basis = 'inherited';
        UPDATE person SET privacy_floor = NULL WHERE privacy_floor = 0 AND privacy_basis = 'inherited';
        """

    /// 记忆迁移台账的三张表。定义放在这里，是因为主数据库的迁移要建它们；读写在 `AmaiMemoryMigration.MemoryMigrationLedger`。
    public static let memoryMigrationSchemaSQL = """
        -- 导入过的文件。path 相对记忆目录（work.md、daily/2026-11-06.md）；某一天只有旧片段、没有 daily 文件时也用 daily 的路径。
        -- fingerprint：这次导入的全部输入（Markdown 文件与当天的 segments.json）的哈希，用来判断输入有没有变。
        -- source_sha256：Markdown 文件本身的哈希；没有这个文件时为 NULL。
        -- complete = 0：导入中途停下，下次从这个文件继续。
        -- layout：文件版式（JSON）。issues：这次导入报告的问题（JSON，只有位置与种类），输入不变时原样重报。
        CREATE TABLE import_file (
            path TEXT PRIMARY KEY NOT NULL,
            fingerprint TEXT NOT NULL,
            source_sha256 TEXT,
            complete INTEGER NOT NULL DEFAULT 0,
            layout BLOB NOT NULL,
            issues BLOB,
            imported_at REAL NOT NULL
        );

        -- 一个条目、一段用户内容或一个旧片段对应的行。key 由内容算出（片段是它的 UUID），同一个文件里唯一。
        -- adopted = 1：数据库里已有一条不是导入产生的、文字相同的记忆，导入没有新建；之后也不会删除它。
        -- detail：活动记录表里没有的字段（旧片段的 provider）。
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

        -- 上一次导出写下的内容。root 是导出目录的绝对路径：同一个数据库可以导出到不止一个目录。
        CREATE TABLE export_file (
            root TEXT NOT NULL,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            exported_at REAL NOT NULL,
            PRIMARY KEY (root, path)
        ) WITHOUT ROWID;
        """
}
