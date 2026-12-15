# AmaiStore / AmaiBridge 代码审计（只读，2026-12-15，HEAD 46af608）

范围：`Sources/AmaiStore/`（36 个文件，11251 行）、`Sources/AmaiBridge/`（10 个文件，1884 行）、`Sources/AmaiStoreCLI/main.swift`、相关调用方与文档。
方法：逐文件读代码、grep 调用方；没有构建、运行、打开任何数据库。

标注约定：**【已验证】** = 读到了对应代码；**【推测】** = 由代码推出但没有实测，或依赖第三方默认行为。
路径省略前缀 `Sources/`；`Store/X` = `Sources/AmaiStore/X`，`Bridge/X` = `Sources/AmaiBridge/X`。

阅读深度说明：`PerceptionOverviewBuilder.swift`（1051 行）只精读了前 160 行与函数清单，`PerceptionOverviewCues.swift`、`DraftGeometry.swift`、`ElementLabels.swift`、`DeferredRecognizer.swift`、`LegacySpoolFeeder.swift` 读了头部、类型定义与调用点清单，没有逐行读完算法体。其余文件全文读过。`docs/decisions/0015`、`0016` 没有逐条对照（只对照了 `architecture.md` §2.7/§4/§5、ADR-0014、`refactor-plan.md` §4）。

---

## 0. 结论先行

1. 主库是**一个 SQLite 文件 + 一个 blobs 目录**，由 GRDB `DatabasePool`（WAL）打开。没有自定义 tokenizer、自定义 SQL 函数、自定义 collation，没有 `ValueObservation`。FTS5 用内置 `unicode61`，CJK 分词在**应用层**（`AmaiCore.SearchTerms`）完成后把"分好词的字符串"写进 contentless FTS5。对 Go 驱动的要求是：FTS5 + `contentless_delete=1`（SQLite ≥ 3.43）、JSON1（`json_each`）、窗口函数、`WITHOUT ROWID`、部分索引、`VACUUM INTO`、`secure_delete`。
2. **没有任何设备 / 来源机器的列**。感知层的四张去重表（`context`、`block`、`content`、`blob`）用本机自增整数主键，`link.to_id` 把 `block.id` 存成十进制字符串，`deferred_ocr.raw_ref` / `observation.raw_ref` 指向本机原始缓冲。多设备合并时这些 id 必须重映射或改成内容寻址。
3. **`amai-mcp` 进程直接打开主库**：只读连接 + 一个**可写**连接（按需隐私分类会写 `block` / `context` / `activity` / `memory` / `note` 的等级与 `privacy_classification_event`）。App 主连接没有设置 busy timeout（GRDB 默认 `immediateError`），只有旁路进程的可写连接等 5 秒。这是确凿的"共享数据库文件"耦合。
4. 访问控制在存储层强制，但**实现分两半**：检索与派生数据在 SQL 的 WHERE 里过滤；单条读取、摘录、人物、证据在取出行之后用同一规则的内存版本过滤。Go 重写要两处都保持。
5. 存储层与 Apple 框架的耦合集中在图像：`ImageCodec`（ImageIO + CoreGraphics + CryptoKit）、`ImageMasking`（CoreGraphics）、`BlobDirectory`（Darwin POSIX）。**同屏去重的哈希是"解码后像素画进 sRGB 8 位预乘 RGBA 位图的 SHA-256"**，依赖 CoreGraphics 的色彩管理，在 Go 侧无法逐位复现；HEIC 编码同样没有成熟的纯 Go 实现。

---

## 1. Schema

迁移名（`Store/AmaiDatabase.swift:139`，只能追加）：
`v1-observations`、`v2-derived`、`v3-images`、`v4-classification-cache`、`v5-run-diagnostics`、`v6-people`、`v7-p6-recheck-l0`。
迁移台账是 GRDB 的 `grdb_migrations(identifier)` 表（`Store/AmaiDatabase+PersonMerge.swift:274,287` 直接读写它）。

### 1.1 PRAGMA 与连接配置 【已验证】

| 项 | 取值 | 证据 |
|---|---|---|
| `secure_delete` | ON（每个连接） | `Store/AmaiDatabase.swift:110-117` |
| `journal_mode` | WAL（`DatabasePool` 自动设置；代码里没有显式写） | `Store/AmaiDatabase.swift:45`；GRDB `Core/Database.swift:532` |
| `synchronous` | NORMAL（GRDB 在 WAL 下设置） | GRDB `Core/Database.swift:539` |
| `foreign_keys` | ON（GRDB 默认 `foreignKeysEnabled = true`） | GRDB `Core/Configuration.swift:28` |
| busy 处理 | App 主连接：默认 `immediateError`（**没有 busy_timeout**）；`openExistingForWriting`：`.timeout(5)`；`openReadOnly`：新建的 `Configuration()`，既没有 `secure_delete` 也没有 timeout | `Store/AmaiDatabase.swift:63-65`、`Store/AmaiDatabase+OnDemandPrivacy.swift:120-123`、GRDB `Configuration.swift:331` |
| 内存库（测试） | `DatabaseQueue`，非 WAL，无 blobs 目录 | `Store/AmaiDatabase.swift:88-90` |
| 其他显式 PRAGMA | `quick_check`（启动完整性检查）、`wal_checkpoint(TRUNCATE)`（用户删除后）、`VACUUM INTO ?`（备份）、`VACUUM`（回退人物 schema） | `AmaiDatabase.swift:122`、`+Lifecycle.swift:158`、`+MemoryTruth.swift:50`、`+PersonMerge.swift:279` |

没有 `auto_vacuum`、`page_size`、`mmap_size`、`cache_size` 的设置。没有静态加密（ADR-0014 明确不做）。

### 1.2 FTS 【已验证】

四张虚表，定义相同：

```sql
CREATE VIRTUAL TABLE block_fts    USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61'); -- rowid = block.id
CREATE VIRTUAL TABLE activity_fts USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61'); -- rowid = activity.seq
CREATE VIRTUAL TABLE memory_fts   USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61'); -- rowid = memory.seq
CREATE VIRTUAL TABLE person_fts   USING fts5(terms, content='', contentless_delete=1, tokenize='unicode61'); -- rowid = person.seq
```
（`AmaiDatabase.swift:284-286,463-468`、`+People.swift:99-101`）

- **没有自定义 tokenizer、没有自定义 SQL 函数、没有自定义 collation**（全仓库 grep `add(function` / `add(collation` / `add(tokenizer` 无结果）。
- CJK 处理在应用层：`AmaiCore/SearchTerms.swift`。索引时 `indexTerms`（`:67`）：NFKC + NFC + 小写（`:33-37`）→ 按文字种类切段（`:21-31`）→ 拉丁 / 数字 / 片假名整词，汉字与平假名两字一组 bigram（单字保留单字）。结果用空格连接后作为 `terms` 写入（`+Observations.swift:198`、`+Activities.swift:235-237`、`+People.swift:721`）。
- 查询时 `queryPhrases`（`SearchTerms.swift:103`）去停用词（中英两张表，`:148-162`），每个短语是一串应相邻的词；`matchExpression`（`+Observations.swift:513-521`）把每个短语写成带引号的 FTS5 短语，短语间 AND / OR；单个汉字用前缀匹配 `"字"*`。
- 排序：记忆与人物用 `ORDER BY <fts>.rank`（内置 BM25，`+Memories.swift:340`、`+People.swift:443`）；感知数据与活动不按相关度排，只用 FTS 做过滤（`rowid IN (SELECT rowid FROM … MATCH ?)`）。
- 索引维护全部手写在事务里（没有触发器同步）：插入、`DELETE FROM x_fts WHERE rowid = ?`、用户删除后 `INSERT INTO x_fts(x_fts) VALUES('optimize')`（`+Lifecycle.swift:151`、`+DerivedLifecycle.swift:207-211`）。
- Go 侧含义：tokenizer 不需要移植成 C 扩展，但 **`SearchTerms` 必须逐位移植**（Unicode 归一化、`isAlphabetic` / `numericType` 的判定依赖 Swift 的 Unicode 表；不一致会让旧索引与新查询对不上）。【推测】最稳妥的做法是迁移时用 Go 实现重建四张 FTS 表（它们可重建）。

### 1.3 表清单（接近 DDL）

"可重建"指：只凭主库里其他表能否重算出来。

#### v1-observations（`AmaiDatabase.swift:143-318`）

```sql
capture(                               -- 一次感知。不可重建
  id TEXT PK,                          -- 批次 UUID 字符串
  wall_time REAL NOT NULL,             -- Unix 秒（Double）
  mono_time INTEGER NOT NULL,          -- 本机单调时钟（UInt64 按位存成 Int64）
  trigger_kind TEXT NOT NULL, trigger_detail TEXT,
  idle_seconds REAL, key_idle_seconds REAL,
  skip_reason TEXT,
  origin TEXT NOT NULL)                -- 'batch' | 'legacy-spool'（供数路径，不是设备）
  INDEX capture_wall_time(wall_time)

context(                               -- 一组窗口元数据；去重边界。不可重建（带等级）
  id INTEGER PK,                       -- rowid 别名，非 AUTOINCREMENT
  hash BLOB NOT NULL UNIQUE,           -- SHA-256[0..16) of bundle_id ␟ app_name ␟ window_title
  app_name TEXT, bundle_id TEXT, window_title TEXT,   -- 标题已脱敏
  app_level INTEGER, app_basis TEXT, title_level INTEGER, title_basis TEXT,
  cloud_check TEXT NOT NULL)           -- L4 规则版本或 'unchecked'
  INDEX context_bundle(bundle_id)

block(                                 -- 内容块：分级与检索的最小单位。不可重建
  id INTEGER PK AUTOINCREMENT,         -- 不复用；link.to_id 引用它
  context_id INTEGER NOT NULL → context(id),
  kind TEXT NOT NULL,                  -- ocr_line | ax_node | (vlm_paragraph 无写入方)
  hash BLOB NOT NULL,                  -- SHA-256[0..12)，见 §3.3
  text TEXT NOT NULL,                  -- 已脱敏
  x,y,w,h INTEGER,                     -- 万分之一单位，归一化，原点左上
  confidence INTEGER,                  -- 百分数
  privacy_level INTEGER, privacy_basis TEXT, cloud_check TEXT NOT NULL,
  role TEXT,                           -- AX 角色名
  UNIQUE(context_id, hash))
  INDEX block_unclassified(context_id) WHERE privacy_level IS NULL AND (privacy_basis IS NULL OR privacy_basis != 'user')

content(                               -- 一次提取的结果（有序块集合）。不可重建
  id INTEGER PK,
  context_id INTEGER NOT NULL → context(id),
  kind TEXT NOT NULL,                  -- ocr | ax
  hash BLOB NOT NULL,                  -- SHA-256[0..16) of 各块 hash 的 base64 用 ',' 连接
  block_count INTEGER, bytes INTEGER, layout_complete INTEGER,
  truncated INTEGER DEFAULT 0, redaction_count INTEGER DEFAULT 0, first_seen REAL,
  UNIQUE(context_id, kind, hash))

content_block(content_id → content ON DELETE CASCADE, ordinal INTEGER, block_id → block,
  PRIMARY KEY(content_id, ordinal)) WITHOUT ROWID
  INDEX content_block_block(block_id)

observation(                           -- 一次感知里的一个面。不可重建
  id TEXT PK,                          -- 面的 UUID 字符串（大写）
  capture_id TEXT NOT NULL → capture ON DELETE CASCADE,
  wall_time REAL NOT NULL, scope TEXT NOT NULL,        -- display | window | app
  context_id INTEGER NOT NULL → context,
  display_id INTEGER, window_id INTEGER,               -- 本机的 CGDirectDisplayID / CGWindowID
  x,y,w,h REAL, z_order INTEGER, layer INTEGER, visible_fraction REAL,
  is_focused INTEGER DEFAULT 0,
  text_content_id → content, ocr_state TEXT NOT NULL,
  ax_content_id → content, ax_state TEXT DEFAULT 'none',
  ax_focus_role TEXT, ax_focus_ordinal INTEGER,
  image_state TEXT DEFAULT 'none',                     -- none | stored | withheld | expired
  raw_ref TEXT,                                        -- 本机原始缓冲位置 "分段#帧号"
  redaction_version INTEGER NOT NULL,
  -- v3 追加：
  image_blob_id INTEGER → blob(id), image_withheld_reason TEXT)
  INDEX observation_wall_time, observation_capture, observation_context_time(context_id, wall_time),
        observation_text(text_content_id), observation_ax(ax_content_id) WHERE NOT NULL,
        observation_image(image_blob_id) WHERE NOT NULL,                                   -- v3
        observation_surface_image(scope, display_id, window_id, wall_time) WHERE image_blob_id IS NOT NULL  -- v3

deferred_ocr(                          -- 待事后识别队列。行可丢（丢了等于放弃补识别）
  observation_id TEXT PK → observation ON DELETE CASCADE,
  wall_time REAL, same_as TEXT → deferred_ocr ON DELETE SET NULL,
  reason TEXT, raw_ref TEXT,
  region_x/y/w/h REAL, coverage_x/y/w/h REAL, visible_parts TEXT(JSON),
  attempts INTEGER DEFAULT 0, retry_after REAL)
  INDEX deferred_ocr_queue(wall_time) WHERE same_as IS NULL; deferred_ocr_same_as(same_as) WHERE NOT NULL

tombstone(id INTEGER PK, start_time REAL, end_time REAL, created_at REAL)   -- 不可重建；无索引
cursor(name TEXT PK, position REAL, updated_at REAL)                        -- 不可重建
access_grant(principal TEXT, scope TEXT, max_level INTEGER,
  sensitive_confirmed INTEGER DEFAULT 0, allows_images INTEGER DEFAULT 0, updated_at REAL,
  PRIMARY KEY(principal, scope))                                            -- 不可重建（助手的行可由 config.json 重建）

privacy_class_retry(context_id INTEGER PK → context ON DELETE CASCADE,      -- 可清空重建（+PrivacyClassification.swift:104-111）
  attempts, retry_after REAL, last_error TEXT, classifier TEXT, updated_at REAL)
privacy_classification_event(id INTEGER PK AUTOINCREMENT, at REAL, trigger, principal, classifier,
  contexts, requested, classified, joined, outcome, error, latency_ms, input_tokens, output_tokens,
  cached_input_tokens /* v4 */)                                             -- 审计 / 计量，丢了不影响功能
  INDEX privacy_classification_event_at(at)
block_fts                                                                   -- 可重建
```

#### v2-derived（`AmaiDatabase.swift:320-472`）

```sql
activity(seq INTEGER PK AUTOINCREMENT, id TEXT NOT NULL UNIQUE,            -- id = UUID（规范化成大写）
  day TEXT, start_time REAL, end_time REAL, title, summary, category,
  apps TEXT DEFAULT '[]'(JSON), confidence REAL, origin TEXT,
  status TEXT CHECK IN('open','closed'), user_edited_at REAL,
  privacy_level, privacy_basis, privacy_floor, privacy_floor_unclassified INTEGER DEFAULT 0,
  created_at REAL, updated_at REAL, CHECK(end_time >= start_time))
  INDEX activity_start(start_time), activity_day(day)

memory(seq INTEGER PK AUTOINCREMENT, id TEXT NOT NULL UNIQUE,              -- id = 'm-' + 8 位十六进制随机数
  category, section, text, attributes TEXT DEFAULT '{}', source_days TEXT DEFAULT '[]',
  position INTEGER, status CHECK IN('active','retired','merged'),
  merged_into TEXT → memory(id), origin, confirmed_at REAL, user_edited_at REAL,
  privacy_level, privacy_basis, privacy_floor, privacy_floor_unclassified,
  created_at, updated_at, CHECK((status='merged') = (merged_into IS NOT NULL)))
  INDEX memory_place(category, section, position), memory_merged(merged_into) WHERE NOT NULL

memory_revision(id INTEGER PK AUTOINCREMENT, memory_id → memory ON DELETE CASCADE,
  text, attributes, section, status, changed_by, changed_at)

note(id TEXT PK,                                                           -- 'n-' + 8 位十六进制
  scope TEXT,                                                              -- 分区名 | 'daily:yyyy-MM-dd'
  body BLOB,                                                               -- UTF-8 字节，逐字节保存
  position INTEGER, origin CHECK(IN('user','import','digest') OR LIKE '%:digest'),
  privacy_level, privacy_basis, created_at, updated_at)
  INDEX note_scope(scope, position)

link(from_kind, from_id, to_kind, to_id TEXT,                              -- to_id：activity.id | observation.id | 十进制 block.id
  role CHECK IN('key','coverage'), state CHECK IN('valid','source_deleted','source_expired'),
  created_by, created_at,
  PRIMARY KEY(from_kind, from_id, to_kind, to_id),
  CHECK((from_kind='memory' AND to_kind IN('activity','observation','block'))
     OR (from_kind='activity' AND to_kind IN('observation','block')))) WITHOUT ROWID
  INDEX link_target(to_kind, to_id)                                        -- 多态引用，无外键

agent_run(id TEXT PK, mode, range_start, range_end, executor, model, prompt_digest, tools_digest,
  status, steps, input_tokens, output_tokens, read_max_level, read_unclassified,
  started_at, finished_at, error, diagnostics TEXT /* v5 */)
  INDEX agent_run_started(started_at)
agent_run_write(id INTEGER PK, run_id → agent_run ON DELETE CASCADE,
  target_kind, target_id, operation, accepted, reject_reason, created_at)
  INDEX agent_run_write_run(run_id, id)

activity_fts, memory_fts                                                   -- 可重建

-- 记忆迁移台账（读写在 AmaiMemoryMigration.MemoryMigrationLedger，经 package 级的 databaseWriter 直接写）
import_file(path TEXT PK, fingerprint, source_sha256, complete, layout BLOB, issues BLOB, imported_at)
import_record(path → import_file ON DELETE CASCADE, key, kind CHECK IN('memory','history','note','activity'),
  target_id, adopted, detail, PRIMARY KEY(path,key)) WITHOUT ROWID
  INDEX import_record_target(kind, target_id)
export_file(root TEXT /* 导出目录的绝对路径 */, path, sha256, exported_at, PRIMARY KEY(root,path)) WITHOUT ROWID
```
全部不可重建（`agent_run*` 是审计，丢了不影响功能）。

#### v3-images（`+Images.swift:20-78`）

```sql
blob(id INTEGER PK AUTOINCREMENT,
  hash BLOB NOT NULL,                  -- 脱敏后像素的 SHA-256（32 字节），不唯一
  path TEXT NOT NULL UNIQUE,           -- 'yyyy-MM-dd/b-<32 hex>.heic'，相对 <store>/blobs，日期取 UTC
  bytes, width, height, format TEXT,
  redaction_state CHECK IN('none_needed','masked'),
  redaction_version INTEGER, redaction_regions INTEGER DEFAULT 0, first_seen REAL)
  INDEX blob_redaction_version(redaction_version, id)
blob_trash(id INTEGER PK, path TEXT)   -- 待删文件清单

TRIGGER observation_image_released_on_delete  AFTER DELETE ON observation WHEN OLD.image_blob_id IS NOT NULL
        → DELETE FROM blob WHERE id = OLD.image_blob_id AND 没有别的 observation 引用
TRIGGER observation_image_released_on_update  AFTER UPDATE OF image_blob_id ON observation（同上）
TRIGGER blob_file_trashed_on_delete           AFTER DELETE ON blob → INSERT INTO blob_trash(path)
TRIGGER blob_file_trashed_on_replace          AFTER UPDATE OF path ON blob WHEN OLD.path != NEW.path → INSERT INTO blob_trash
```
这四个触发器是全库**仅有**的触发器，承载"没有引用的图像不保留"这条不变式。

#### v4 / v5 / v7

- v4：`ALTER TABLE privacy_classification_event ADD COLUMN cached_input_tokens`（`AmaiDatabase.swift:478-480`）
- v5：`ALTER TABLE agent_run ADD COLUMN diagnostics TEXT`（`:483-485`）
- v7：**纯数据迁移**（`:505-517`）。模型给出的 L0（`auto:llm:%`，不含 `auto:llm:reuse-user`）改回 NULL：`block`、`context` 两个字段、`note`；`activity` / `memory` 继承来的 L0 清掉等级与下限；`person` 清掉为 0 的下限。

#### v6-people（`+People.swift:18-102`）七张表

```sql
person(seq INTEGER PK AUTOINCREMENT, id TEXT NOT NULL UNIQUE /* UUID */, display_name,
  aliases TEXT '[]', attributes TEXT '{}', status CHECK IN('active','merged'),
  merged_into TEXT → person(id), origin, user_edited_at,
  privacy_level, privacy_basis, privacy_floor, created_at, updated_at,
  CHECK((status='merged') = (merged_into IS NOT NULL)))
  INDEX person_merged(merged_into) WHERE NOT NULL
person_revision(id INTEGER PK AUTOINCREMENT, person_id → person CASCADE, display_name, aliases, attributes, changed_by, changed_at)
person_memory(person_id → person CASCADE, memory_id → memory CASCADE,
  state CHECK IN('linked','rejected'), created_by, created_at, PRIMARY KEY(person_id, memory_id)) WITHOUT ROWID
  INDEX person_memory_memory(memory_id)
person_source(person_id → person CASCADE, to_kind CHECK IN('activity','observation','block','memory'), to_id,
  state CHECK IN('valid','source_deleted','source_expired'), created_by, created_at,
  PRIMARY KEY(person_id, to_kind, to_id)) WITHOUT ROWID
  INDEX person_source_target(to_kind, to_id)
person_merge(id INTEGER PK AUTOINCREMENT, kept_id → person CASCADE, merged_id → person CASCADE,
  status CHECK IN('proposed','merged','rejected','undone'), proposed_by, reason, snapshot TEXT(JSON), created_at, resolved_at)
person_tombstone(name_key TEXT PK /* SHA-256 hex of PersonName.key(name) */, deleted_at) WITHOUT ROWID
person_fts                                                                 -- 可重建
```

合计：普通表 30 张（v1 12、v2 10、v3 2、v6 6），FTS5 虚表 4 张，触发器 4 个。

---

## 2. ID 策略、设备列、时间

| 表 | 主键 | 生成方 | 多设备合并 |
|---|---|---|---|
| `capture.id` | UUID 字符串 | 感知层的批次 id（`Bridge/ObservationBridge.swift:165`）；旧缓冲供数时是事件 id 的 SHA-256 推出的确定性 UUID（`Bridge/LegacySpoolFeeder.swift:319-328`） | 可直接合并 |
| `observation.id` | UUID 字符串 | 感知层的面 id（`ObservationBridge.swift:155`） | 可直接合并 |
| `activity.id` / `person.id` | UUID，`UUID(uuidString:)?.uuidString` 规范化为大写（`+Activities.swift:230-232`） | 存储层 `UUID()` 或导入沿用 | 可直接合并 |
| `memory.id` / `note.id` | `m-` / `n-` + 8 位十六进制（32 位随机，本库内查重，`+Links.swift:356-363`） | 存储层 | **跨设备会相撞**（查重只在本库内） |
| `agent_run.id` | 调用方给的字符串 | 调度器 | 取决于调用方 |
| `context.id`、`content.id` | 整数 rowid | 本机 | **必须重映射**；自然键是 `context.hash`、`(context, kind, hash)` |
| `block.id`、`blob.id` | `AUTOINCREMENT` | 本机 | **必须重映射**；`link.to_id`、`person_source.to_id` 把 `block.id` 存成十进制字符串，概览与工具结果里以 `b:<id>` 形式交给模型并被写回为证据（`Store/PerceptionOverview.swift:355`） |
| `activity.seq` / `memory.seq` / `person.seq` | `AUTOINCREMENT` | 本机 | 只给 FTS 当 rowid，重建 FTS 时重新分配即可 |

**短 id（`+ShortIds.swift`）**：不是一列，是读取时算出来的。`observation.id` 在全表里唯一的最短前缀，至少 8 个字符（`:15,27-38`）；`resolveObservationId`（`:44-57`）把前缀解析回完整 id（大小写都认，前缀对应多条或零条时返回 nil）。**唯一性取决于整张表**：多设备数据并进同一张表后，旧的短 id 可能不再唯一，按"不存在"处理。给模型看的文本里写的是短 id（`o:<短 id>`）。

**设备 / 来源列**：没有。`capture.origin` 只有 `batch` / `legacy-spool` 两个取值，表示供数路径（`ObservationBridge.swift:39`、`LegacySpoolFeeder.swift:77`）。`observation.display_id` / `window_id`、`raw_ref`、`capture.mono_time` 都只在本机有意义。**同屏图像去重的键 `(scope, display_id, window_id)` 也是本机标识**（`+Images.swift:169-178`）：两台设备的 display_id 相同（都是主屏）时会互相当作"同一个面"比较哈希。

**时间**：全部是 `REAL`，Unix 纪元秒（`Date.timeIntervalSince1970`），与时区无关。例外：
- `activity.day`、`note.scope` 的 `daily:yyyy-MM-dd`、`memory.source_days` 是**本地日历日**字符串，归属由调用方决定，存储层只校验形状（`+Links.swift:328-334`）。库里不存时区。
- blob 目录名取 UTC 日期（`BlobDirectory.swift:23-28`）。
- 墓碑、保留期限、`mergeGap` 都按墙上时钟比较：**多设备时钟偏差会直接影响墓碑是否命中**。

---

## 3. 写路径

### 3.1 入口与调用链 【已验证】

`ScreenCapturer` → `WindowBatchIngest.receive`（`Bridge/WindowImageStorage.swift:160-167`）→ `ObservationBridge.ingest`（`Bridge/ObservationBridge.swift:60-185`）→ `AmaiDatabase.write`（`Store/AmaiDatabase+Observations.swift:11-71`）→（图像）有界队列 → `WindowImageStorage.store` → `PermanentRedaction.prepareForStorage` → `AmaiDatabase.attachImage`。

### 3.2 `ObservationBridge.ingest` 逐步

对批次里每个面（`CapturedSurface`）：

1. **标题脱敏**：`redactor.redact(raw)`；失败则不保存标题（`:67-75`）。
2. 构造 `PrivacyContext(appName, bundleId, 脱敏后的标题, contentBelongsToApp: scope == .window)`（`:78-81`）。
3. **标题 L4 检测**：`verdict(detector, in:)` 对脱敏后的文字调用 `isCloudProhibited`，命中则 `(L4, auto:l4-<版本>)`，否则 nil；`cloudCheck = detector.version`（`:83-87,288-293`）。
4. **识别文字**（`textPart`，`:295-312`）：整段一起脱敏（跨行的密钥）→ 超过 512 KB 按标量截断并标记 → 按 `\n` 切回行 → 行数没变时每行带原坐标与置信度，变了则都不带坐标（`redact(_:with:)`，`:317-342`）→ 逐块 L4 检测并打上 `cloudCheck`。脱敏抛错：这段文字不保存，`ocr_state = failed`。
5. **AX 内容**（`redact(_ snapshot:)`，`:351-408`）：每个带文字的节点一块；逐节点脱敏 + 整段再脱敏一次，两者不一致时以整段结果为准且不带坐标与角色；上限 128 KB / 2000 块，超出截短；焦点元素记角色与块序号。之后逐块 L4 检测。
6. 待事后识别的面：`ocr_state = deferred` 并带 `DeferredOCRWrite`（`:109-117`）。
7. 组装 `CaptureWrite` 调 `store.write`，按结果累计统计。

`detector` 为 nil 时 `cloudCheck` 为 nil，存储层把这些块与标题**按 L4 保存**（`+Observations.swift:94-95,141,156-159`）。

脱敏与 L4 规则本身在 `AmaiCore`（`SecretRedactor.swift`、`RuleCloudProhibitionDetector.swift`），用 `NSRegularExpression`，不在本次审计范围内。

### 3.3 去重键 【已验证】

全部是 SHA-256 截断，输入是脱敏后的内容（`+Observations.swift:206-208`）。分隔符 `␟` = U+001F。

| 层 | 键 | 计算（`PreparedObservation`，`+Observations.swift:175-201`） | 唯一约束 |
|---|---|---|---|
| 批次 | `capture.id` | — | 主键；重复写返回 `.duplicate`（`:21-23`） |
| 上下文 | 16 字节 | `SHA256(bundle_id ␟ app_name ␟ window_title)`，nil 当空串 | `context.hash UNIQUE` |
| 内容块 | 12 字节 | `SHA256(kind ␟ text ␟ box [␟ role])`；`box` = `x,y,w,h` 各乘 1000 取整后用 `,` 连接，没有坐标时是 `-`；`role` 只在非 nil 时追加 | `UNIQUE(context_id, hash)` |
| 一次提取 | 16 字节 | `SHA256(各块 hash 的 base64 用 ',' 连接)`（顺序敏感） | `UNIQUE(context_id, kind, hash)` |
| 图像 | 32 字节 | `ImageCodec.pixelHash`：宽、高（UInt64 小端）+ sRGB 8 位预乘 RGBA 全部像素的 SHA-256（`ImageCodec.swift:93-115`） | 无唯一约束；只与"同一个面上时间最近的一张"比较（`+Images.swift:169-178`） |

要点：
- 去重**只在一个上下文之内**：同样的文字在另一个应用或标题下是另一个块，各有等级。命中时沿用已有块的等级（`:87-92`）；上下文已存在时保留它原有的等级（`:136-138`）。
- 位置进入哈希但量化到千分之一，而存储的坐标是万分之一：后来的相近位置复用**第一次**存下的坐标。读取时遮挡外扩 0.4% 就是为了盖过这个误差（`ImageMasking.swift:8-10`）。
- 空字符串的块在哈希前被过滤（`:186`）。
- 哈希输入是 Swift `String` 的 UTF-8 字节，**没有做 Unicode 归一化**。Go 侧只要原样保存字节即可复现。

### 3.4 写入事务（`AmaiDatabase.write`，一个事务）

哈希与检索词在事务外算好（`:13`）。事务内：
1. 墓碑检查：`capture.wall_time` 落在任一墓碑里 → `.tombstoned`（`:16-20`）。
2. 幂等检查：`capture.id` 已存在 → `.duplicate`。
3. `INSERT capture`。
4. 每个面：取或建 `context` → 取或建 `ocr` 内容（`contentId`，`:75-132`：先按内容哈希整体命中；否则逐块取或建 `block` 并写 `block_fts`，再建 `content` 与 `content_block`）→ 同样处理 `ax` 内容 → `INSERT observation` → 需要时 `INSERT deferred_ocr`。
5. 返回 `.written(observations:newBlocks:)`。

事后识别的补写是另一个事务（`completeDeferredRecognition`，`+DeferredRecognition.swift:121-176`）：只写仍在 `deferred_ocr` 里、`ocr_state = 'deferred'`、不在墓碑里的行，复用同一个 `contentId`。

### 3.5 图像：永久脱敏 → HEIC → blob

1. `WindowBatchIngest.job(for:)`（`WindowImageStorage.swift:170-177`）：只有 `scope == .window`、这一批是 `.fresh` 识别、带画面、有 `imageCoverage` 的面才存图。队列上限 8 张 / 48 MB，满了丢图（文字照常入库）。
2. `WindowImageStorage.store`（`:79-100`）：密码框"有但没有位置"→ withheld；解码 JPEG；`canvas` 把画面放到与窗口完整范围对齐的画布上并缩到"整屏 1080 高"的比例（CoreGraphics）；密码框位置换成归一化框。
3. `PermanentRedaction.prepareForStorage`（`PermanentRedaction+Storage.swift:28-35`）：`SecretRedactor.linesToMask`（对**未脱敏**的识别原文逐行判断，含"像随机串"的行）+ 密码框 → 有该遮的行没有坐标则 withheld → `ImageMasking.mask` 涂黑 → 产出 `RedactedImage`（版本 `PermanentRedaction.version = 1`）。
4. `attachImage`（`+Images.swift:102-130`）：算像素哈希 → **第一次写事务**（`commitImage`）：感知数据不存在 / 在墓碑里 / `image_state != 'none'` / 同屏去重命中都在这里了结 → 否则 HEIC 编码（质量 0.5）→ `BlobDirectory.write`（临时文件、`fchmod 0600`、`fsync`、`rename`）→ **第二次写事务**重新判断并插入 `blob`、更新 `observation` → 第二次没用上文件则删掉。
5. 做不成：`markImageWithheld`（只在 `image_state = 'none'` 时生效，`:212-220`）。

**注意**：永久脱敏只涂凭据行与密码框。**L4 的内容块不在落盘时涂黑**，只在读取时按主体遮挡。blob 文件本身含 L4 像素。

### 3.6 派生数据的写入（供报告的 Host 侧参考）

- `upsertActivity`（`+Activities.swift:17-131`）、`createMemory` / `updateMemory` / `retireMemory` / `deleteMemory` / `mergeMemories` / `confirmMemory` / `reorderMemories`（`+Memories.swift`）、`addLinks`（`+Links.swift:16-27`）、`createNote` / `updateNote` / `deleteNote`（`+Notes.swift`）、人物（`+People.swift`、`+PersonMerge.swift`）。每个都是单个写事务，带 `WriteAuthor`（`DerivedModels.swift:11-32`：`user` | `agent:<run>` | `import` | 其他系统名）。
- 写入审计：`beginRun` / `finishRun` / `recordRunWrite`（`+AgentRuns.swift`）。审计由**调用方**写，存储层的写接口自己不记审计。

---

## 4. 读路径与访问主体

### 4.1 类型 【已验证】

`AccessPrincipal`（`AmaiCore/PrivacyLevel.swift:68-114`）：

| 主体 | `identifier` | 可见性 | 授权记录 |
|---|---|---|---|
| `.owner` | `owner` | 全部 | 不需要 |
| `.onDevice(name)` | `device:<name>` | L4 之外的全部，含未分类 | 不需要 |
| `.cloudEngine(name)` | `engine:<name>` | 同上 | 需要 `(engine:<name>, 'engine')` 一行 |
| `.external(name)` | `external:<name>` | 已分类且 ≤ 上限 | 每个范围一行 |
| `.assistant` | `assistant` | 同 external | 每个范围一行，由 `config.json` 同步 |

`AccessScope`（`:117-145`）：`observation` | `activity` | `memory:<分区>` | `engine`。
`PrivacyLevel`（`:13-31`）：0–4；`maxDelegated = 2`、`defaultExternalCeiling = 1`、`maxEngineReadable = 3`。

`Visibility`（`Store/AmaiDatabase+Access.swift:6-34`）有三种：`.everything` / `.engine` / `.downstream(level)`，各有 **SQL 版**（`condition(column)`）与**内存版**（`allows(level)`）。

`visibility(for:scope:in:)`（`:42-62`）：下游的上限在**读取时再钳一次**：`min(grant.max_level, sensitive_confirmed ? 2 : 1)`，即使授权表被改大也不超过。没有授权记录抛 `StoreError.accessDenied`（不是返回空）。

### 4.2 各读接口的过滤位置

| 接口 | 位置 | 过滤方式 |
|---|---|---|
| `searchObservations` | `+Observations.swift:226-387` | **SQL**：可见块的 EXISTS、应用 / 标题条件、FTS 命中必须落在可见块上、分组键对不可见内容置空；**内存**：摘录、字节数、`isPartial`、`Disclosure` |
| `observation(id:as:)` | `:391-464` | **内存**：取出全部块后 `visibility.allows` 过滤；无任何可见内容返回 nil（与不存在不可区分）；`redactionCount`、`rawRef` 只给 owner |
| `observationImage` | `+Images.swift:237-330` | 见 §4.4 |
| `observationFrames` | `+Images.swift:353-385` | SQL（应用 / 标题），先查图像授权 |
| `perceptionOverview` | `+Overview.swift:32-83` | SQL 取块时带条件 + 内存置空不可见字段；摘录取文字时再带一次条件（`:63`） |
| `activity` / `searchActivities` | `+Activities.swift:163-225` | **SQL** |
| `memory(id:)` | `+Memories.swift:291-298` | 内存（单行） |
| `searchMemories` | `:305-355` | **SQL**，逐分区各自的可见性 |
| `notes(scope:)` | `+Notes.swift:71-90` | SQL；分区笔记按 `memory:<分区>`，某天的笔记按 `activity` |
| `evidence(of:)` / `references(to:)` | `+Links.swift:118-213` | SQL + 内存；失效关联与 `hiddenCount` 不给下游 |
| 人物读取 | `+People.swift:415-539` | **内存**：等级在读取时算（`effectivePersonLevel`，`:825-836`），先取出全部再过滤、分页 |
| owner 专用 | `requireOwner`（`+AgentRuns.swift:140-144`） | `memoryRevisions`、`agentRun*`、`previewErase`、`blockEvidence`、`allNotes`、`allEvidenceLinks`、`personLinks` / `personSources` / `personRevisions` / `personMerges` / `profilesMerged` |

### 4.3 不带访问主体的接口（与"每个读取接口都要求访问主体"的说法有出入）【已验证】

- `public`：`statistics()`、`derivedStatistics()`、`grants()`、`isCloudEngineAuthorized`、`hasAccess`、`cursor`、`shortObservationIds`（能探测某个 observation id 是否存在）、`pendingBlocksMatching`（返回命中关键词的未分类块 id，`+OnDemandPrivacy.swift:160`）、`peopleMarkedDistinct`、`firstCaptureTime` / `hasRecordedContent` / `earliestPendingDeferredRecognition`、`latestCaptureTime`、`isErased`、`deferredRecognitionCounts`、`privacyClassificationStatus` / `Stats`、`memoryTruthSwitchedAt`、`appliedMigrations`。都只返回数量、时间、标识或布尔值，不返回正文。
- `package`（返回**全部等级的原文**）：`blocksNeedingCloudCheck`、`contextsNeedingCloudCheck`、`pendingPrivacyContexts`、`privacyClassificationWindow`、`unclassifiedDerived`、`pendingDeferredRecognitions`、`storedImage`、`databaseWriter`。注释写"只给 Bridge 用"，但整个仓库是一个 Swift 包，`package` 对所有 target 可见；实际调用方是 `AmaiPrivacy`（`PrivacyClassificationWorker.swift:171-178`、`PrivacyClassificationService.swift:83-316`）、`AmaiBridge`、`AmaiMemoryMigration`（`MemoryMigrationLedger.swift:49`）。

### 4.4 图像读取与动态遮挡

`observationImage`（`+Images.swift:237-330`）判定顺序：
1. 范围可见性（无授权抛错）。
2. 图像独立授权 `imagesAllowed`（`+Access.swift:72-81`）：owner / onDevice 恒真；cloudEngine 看引擎行的 `allows_images`；下游看 `observation` 行的 `allows_images`。没有 → `.denied(.imagesNotAuthorized)`，**先于**存在性判断。
3. 不存在或无任何可见内容 → nil。
4. 非 owner：`ocr_state` 必须是 `fresh` / `reused` / `empty`，否则 `.denied(.textUnavailable)`；`PermissionMask.decide`（`ImageMasking.swift:78-91`）：
   - 整体等级 `imageBaseLevel`（`+Images.swift:338-344`）= 应用与标题等级的较高者；任一未分类则未分类，但 L4 压过未分类；不被允许 → `.denied(.imageLevel)`。
   - 不可见的 OCR 块有坐标 → 涂黑；没有坐标 → `.denied(.unlocatedContent)`；`layout_complete = 0` 或 `truncated` → `.denied(.incompleteLayout)`。
   - **AX 块一律按"没有坐标"参与**：只要有一个主体看不到的 AX 块，整张拒绝（`:261-263,276-277`）。
5. `image_state`：`stored` → 读文件、按格式校验解码、`ImageMasking.mask`（失败 → `.denied(.maskingFailed)`，不退回原图）、可选缩小；`withheld` 只对 owner 如实报告。

`syncAssistantGrants` 把助手的 `allows_images` 恒写为 0（`AssistantAccess.swift:105-108`）。

### 4.5 授权的写入

- `setGrant`（`+Access.swift:100-120`）：只能给下游主体；不能用 `engine` 范围；`max_level > 2` 拒绝；`> 1` 必须 `sensitiveConfirmed`。
- `authorizeCloudEngine` / `revokeCloudEngine`（`:85-94`）。
- `syncAssistantGrants`（`AssistantAccess.swift:93-115`）：一个事务里让授权表与 `config.json` 的设置一致。调用点 `Amai/AppModel.swift:938`。**授权的"真相"有两处**：助手的在 `config.json`，外部 Agent 与云端引擎的只在授权表。

---

## 5. 生命周期

| 操作 | 实现 | 触发方 |
|---|---|---|
| 文本保留期到期 | `purgeObservations(before:)`（`+Lifecycle.swift:78-89`）：删 capture（级联 observation）→ 清无引用的 content / block / FTS / context；关联置 `source_expired`，失去的证据等级并入下限；派生数据保留；不留墓碑 | `AppModel.startRetention`，每 3600 秒一次（`Amai/AppModel.swift:1439-1458`）；`textRetentionDays` 为 nil（默认）时不启动 |
| 图像保留期到期 | `purgeImages(olderThan:)`（`+ImageLifecycle.swift:58-80`）：`UPDATE observation INDEXED BY observation_image SET image_state='expired', image_blob_id=NULL`，触发器删 blob 行并记待删清单 | `AppModel.startImageRetention`，每 3600 秒（`:1417-1436`）；默认 30 天 |
| 用户删除时间段 | `erase(from:to:)`（`+Lifecycle.swift:14-36`）：写墓碑（结束时间钳到 now）→ `eraseCaptures`（`:56-71`）：删感知数据、关联置 `source_deleted`、**时间范围完全落在区间内的活动一律删除**、`removeUnsupportedDerivedData`（`+DerivedLifecycle.swift:126-165`，迭代删除"有关键证据且全部被用户删除"的活动与记忆，再删只来自被删内容的人物）→ 提交后删图像文件 → `scrubDeletedContent`（四个 FTS `optimize` + `wal_checkpoint(TRUNCATE)`，最多重试 10 次，失败抛 `residueNotCleared`） | `AppModel.eraseEverything`（`:1179-1201`）：先删原始缓冲、停记忆生成与分类、清内存队列，再调 `erase` |
| 删除预览 | `previewErase`（`:42-52`）：同一段代码在事务里执行后回滚；占写锁；owner 专用 | 界面 |
| 来源失效 | `SourceLoss.invalidateLinks`（`+DerivedLifecycle.swift:25-75`）：必须在删除终点**之前**调用；同时处理 `link` 与 `person_source` | 上面三种删除、`deleteActivityRow` |
| 待删文件 | `removeTrashedImageFiles`（`+ImageLifecycle.swift:18-44`） | 每次删除 / 到期 / 替换之后 |
| 孤儿 blob 清扫 | `sweepBlobs(now:minimumAge: 900)`（`:114-184`）：清待删清单、陈旧临时文件、无记录的文件（修改时间 15 分钟内的不动）、把"有记录无文件"的置为过期、移除空日期目录 | **只在 App 启动时一次**（`AppModel.swift:1404`）；没有周期调用 |
| 启动维护 | `integrityProblems()`（`quick_check`）→ `bridge.recheckCloudProhibition()` → `sweepBlobs()` | `AppModel.startObservationMaintenance`（`:1386-1414`），`Task.detached(.utility)` |
| 中断的运行 | `closeInterruptedRuns(startedBefore:)`（`+AgentRuns.swift:58-69`） | 启动时（`AppModel.swift:434`） |
| L4 规则升级重检 | `ObservationBridge.recheckCloudProhibition`（`ObservationBridge.swift:191-219`）+ `applyCloudCheck` / `applyContextCloudCheck`（`+Lifecycle.swift:312-378`） | 启动时 |
| 图像规则升级回扫 | `imagesNeedingRedaction` / `storedImage` / `confirmImageRedaction` / `replaceImage` / `dropImage`（`+ImageLifecycle.swift:191-313`） | **没有调用方**（全仓库只有测试调用）。`PermanentRedaction.version` 仍是 1 |
| 派生数据删除后的清理 | `scrubDerivedContent`（`+DerivedLifecycle.swift:214-222`） | `deleteActivity` / `deleteMemory` / `deleteNote` / `deletePerson` 之后 |

所有定时器都在 App 进程的 `AppModel` 里；存储层自己没有任何后台任务。Bridge 里有两个循环 actor：`DeferredRecognizer`（30 秒）与 `LegacySpoolFeeder`（30 秒）。

---

## 6. PerceptionOverview / Builder / Cues

**定位**：是记忆生成 Agent 的"上下文构建"核心，不调用模型，结果确定。`refactor-plan` 里 `fallback:overview` 这个活动来源也指它。

- **入口**：`AmaiDatabase.perceptionOverview(from:to:budget:as:)`（`+Overview.swift:32-36`）。输入：时间范围、`OverviewBudget`（字符数或估算 token，`PerceptionOverview.swift:8-61`）、访问主体。输出：`PerceptionOverview`（段、统计、摘录、可继续读取的 `o:` / `b:` 标识），`rendered(timeZone:)` 产出给模型的中文定宽文本（`:210-237`）。
- **取数**（`overviewTimeline`，`+Overview.swift:87-295`）：一次读事务、四条主查询（采集 + 主面、上下文、可见块、内容到块的引用），用 `json_each(?)` 传 id 列表；再算两种标注：输入框草稿（`DraftGeometry`）与界面元素标签（`ElementLabels`）。块文字只在算指纹（FNV-1a 64 位，`:365-371`）、长度、线索分时经过内存。
- **算法**（`OverviewBuilder`，`PerceptionOverviewBuilder.swift:131` 起，注释 `:118-130`）：
  1. 切原子段：空档、跳过、空闲、窗口变化、同窗口内容集合的 Jaccard 相似度骤降（阈值 0.25）；
  2. 自底向上合并代价最小的边界，直到段头开销 ≤ 预算的 40%；
  3. 分配摘录：每个有新内容的段先一行，再按 `(活动秒数 × 新增块数)^0.5` 加深；段内按窗口分配、分层取得分最高的行；隔一次分配多给一个感知数据标识。
  参数 19 个（`OverviewParameters`，`:5-46`），注释自述"来自合成数据，没有在真实数据上调过"。
- **Cues**（`PerceptionOverviewCues.swift`，159 行）：纯字面的"时间词 / 请求词"打分（0–2），中英日关键词表，按首字符分桶的单遍扫描。
- **依赖**：`OverviewBuilder`、`OverviewCues`、`OverviewText`、`DraftGeometry`、`ElementLabels` 只 import `Foundation`（后两者加 `AmaiCore` 的 `OCRBox`），是**纯函数**（注释 `:118` 明示"没有数据库访问，没有随机性"）。数据库访问全在 `+Overview.swift`。
- **复杂度**：四个文件约 2040 行（Builder 1051、Overview 437、`+Overview` 390、Cues 159），另有 `DraftGeometry` 与 `ElementLabels`。测试 44 个（`OverviewTests` 26、`OverviewTransientTests` 8、`OverviewWindowTests` 3、`OverviewElementLabelTests` 7）。
- **Go 重写的注意点**：输出要逐位一致需要复现 (a) Unicode 标量计数与截断、(b) FNV-1a 指纹、(c) `Unicode.Scalar.properties.isAlphabetic`、(d) 并列时"取最靠前"的稳定性、(e) 自写的公历换算（`PerceptionOverview.swift:421-436`）。【推测】这是整个 Store 里移植成本最高的单块逻辑；它本身不依赖平台，可以先保留 Swift 实现放在 Client 侧，或以现有测试为规格移植。

---

## 7. Bridge 各组件

| 组件 | 职责 | 平台依赖 |
|---|---|---|
| `ObservationBridge`（actor，427 行） | §3.2；`recheckCloudProhibition`；`completeDeferred`；`storeImage` | `CoreGraphics`（只用 `CGRect` / `CGImage` 类型）。脱敏与检测经 `TextRedacting`、`CloudProhibitionDetecting` 协议注入 |
| `WindowBatchIngest`（actor）+ `WindowImageStorage`（`WindowImageStorage.swift`，242 行） | 批次接收方；有界图像队列；画布对齐与缩放 | `CoreGraphics`（`CGContext` 绘制）、`os`（日志） |
| `PermanentRedaction`（52 + 61 行） | 落盘前永久脱敏的判定；`RedactedImage` 的唯一正式产出处 | `CoreGraphics`；规则在 `AmaiCore.SecretRedactor` |
| `EgressImageScreening`（63 行） | 助手"带上屏幕"的实时截图外发前检查：先识别文字，凭据行 + L4 行涂黑，密码管理器窗口整张不发；任何失败返回 nil。**不经过主库** | `CoreGraphics`、`ImageCodec`（ImageIO）；识别经 `TextRecognizer` 协议（实现是 Vision，在别的模块） |
| `DeferredRecognizer`（actor，489 行） | 从原始缓冲取"同一时刻的整屏帧"→ 裁出窗口 → 识别 → `bridge.completeDeferred`；可选存图。30 秒一轮，每轮最多 20 次识别，占空比 0.3，单次 30 秒超时，3 次失败放弃；被现行规则排除的记 `skipped:excluded` | `CoreGraphics`（裁剪、JPEG 重编码经 `ImageCodec`）；`PerceptionReading`（原始缓冲，HEVC 解码在感知层） |
| `LegacySpoolFeeder`（actor，329 行） | 旧供数方式：按 `cursor('legacy-spool')` 水位读原始缓冲的整屏帧、识别、组批入库。v0.3.0 起只用于升级后读完旧缓冲与开发工具 | `CryptoKit`（确定性批次 id） |
| `ObservationSourceHandoff`（75 行） | 两种供数方式的衔接：`cursor('windows-cutover')` 记切换时刻；`BoundedPerceptionReader` 限制旧缓冲只读到切换时刻 | 无 |
| `ObservationConfiguration`（96 行） | `config.json` 的 `observations` 段（保留期限、是否存图等） | 无 |

Bridge 里**没有** VideoToolbox、Vision、ScreenCaptureKit 的直接调用；它们在感知层，经 `AmaiCore` 的协议（`TextRecognizer`、`PerceptionReading`、`CaptureBatchSink`）接入。

`ImageCodec`（`Store/ImageCodec.swift`，116 行）：`ImageIO`（`CGImageDestination` / `CGImageSource`，HEIC / JPEG / PNG）、`CoreGraphics`（缩放、像素位图）、`CryptoKit`（SHA-256）。
`BlobDirectory`（`Store/BlobDirectory.swift`，244 行）：`Darwin` 的 POSIX 调用（`open O_EXCL|O_NOFOLLOW`、`fchmod`、`fsync`、`rename`、`lstat`、`unlink`、`rmdir`、`st_mtimespec`）+ `FileManager`。路径白名单：只接受 `yyyy-MM-dd/b-<32 hex>.<heic|jpg|png>`。

---

## 8. 平台依赖与 GRDB 特性

### 8.1 AmaiStore 按文件 【已验证：逐文件 import】

| 依赖 | 文件 |
|---|---|
| `ImageIO` | `ImageCodec.swift` |
| `CoreGraphics` | `ImageCodec.swift`、`ImageMasking.swift`、`ImageModels.swift`（`CGImage` 出现在公开类型 `RedactedImage`、`ObservationImage` 里）、`AmaiDatabase+Images.swift`、`AmaiDatabase+ImageLifecycle.swift`；另外 `StoreModels.swift` 用 `CGRect`（经 Foundation） |
| `CryptoKit` | `ImageCodec.swift`、`AmaiDatabase+Observations.swift`（内容哈希）、`AmaiDatabase+People.swift`（名称墓碑） |
| `Darwin` | `BlobDirectory.swift` |
| 其余 26 个文件 | 只有 `Foundation` + `GRDB` + `AmaiCore`：纯 SQL 与业务逻辑 |

SHA-256 在任何平台都有；真正绑定 Apple 的是 **HEIC 编解码、像素哈希的位图渲染、涂黑与缩放**。

### 8.2 GRDB 特性

| 特性 | 是否使用 |
|---|---|
| `DatabasePool`（WAL、并发读） | 是。所有读走 `writer.read`，所有写走 `writer.write` |
| `DatabaseMigrator` | 是（`grdb_migrations` 表） |
| `ValueObservation` / `DatabaseRegionObservation` | **否**。界面靠轮询（`AppModel.startPolling` 每 2 秒，`AppModel.swift:1462-1469`） |
| 自定义 SQL 函数 / collation / tokenizer | **否** |
| Record 类型 / 查询接口 DSL | **否**，全部是手写 SQL + `Row` 下标 |
| `writeWithoutTransaction` | 是：WAL 截断、`VACUUM`、`VACUUM INTO`、回滚式预览 |
| `Row.fetchCursor` | 是（概览里流式读块） |
| `db.changesCount` / `lastInsertedRowID` / 命名参数 | 是 |

手写 SQL 意味着语句基本可以原样搬到 Go；需要注意的 SQLite 特性：窗口函数（`+Observations.swift:309-329`）、递归 CTE（`+DerivedLifecycle.swift:96-99`）、行值 `IN`（`+OnDemandPrivacy.swift:20`）、`INDEXED BY`、`IS` 比较 NULL、`json_each`、`dbstat`（可选，`try?`）。

---

## 9. 并发与多进程

### 9.1 谁打开主库 【已验证】

| 进程 / 模块 | 打开方式 | 证据 |
|---|---|---|
| **Amai.app** | `AmaiDatabase(directory:)`：读写、建库、迁移 | `Amai/AppModel.swift:190,224` |
| **amai-mcp**（外部 Agent 以 stdio 启动的独立进程） | ① `openReadOnly`：每次工具调用新开一个只读 `DatabasePool`，并在启动时为判定记忆来源再开一次 ② `openExistingForWriting`：首次需要按需分类时开一个**可写**池并缓存 | ① `AmaiMCP/AmaiMCPServer.swift:368-375`、`AmaiMCPServer+Database.swift:18-23,124`、`AmaiMCPServer/main.swift:42` ② `AmaiMCPServer.swift:328-345` |
| **amai-store**（CLI） | `openStore` 用 `AmaiDatabase(directory:)`：**读写 + 会执行迁移**，尽管旁边的注释写"只读工具" | `AmaiStoreCLI/main.swift:79-87` |
| amai-store `memory-switch` | `openExistingForWriting` + `backup`（`VACUUM INTO`）；`execute` / `rollback` 要求 App 已退出 | `AmaiStoreCLI/MemorySwitchCommand.swift:76-86,157`、`main.swift:119,126` |
| amai-store `soak` | 另用裸 `DatabaseQueue(path:)` 打开同一个文件 | `AmaiStoreCLI/SoakVerification.swift:57-58` |
| **amai-agent**（CLI） | `AmaiDatabase(directory:)`；`shadow` 拒绝正式数据目录 | `AmaiAgentCLI/main.swift:140,161` |
| **amai-bench** | 临时目录上的 `AmaiDatabase(directory:)` | `AmaiBenchmark/Common/NewPipeline.swift:25`、`Correctness/Privacy.swift:236` |
| AmaiUpgrade | App 进程内，迁移 / 回滚时多次开关 | `AmaiUpgrade/UpgradeMigration.swift:304,325,494,580,620`、`UpgradeRollback.swift:129,143` |
| **amai-agent-relay** / `AmaiAgentMCP` | **不打开数据库**（target 不依赖 AmaiStore，`Package.swift:198-212`）；转接到 App 进程里的内部 MCP 入口 | grep 无结果 |

另有三个**不是主库**的 SQLite 文件：`index/assistant.sqlite`（`AmaiAssistant/ChatSessionStore.swift:23`）、`index/memory.sqlite`（旧，`AmaiMemory/MemoryIndexDatabase.swift`）、迁移台账的独立文件形态（`AmaiMemoryMigration/MemoryMigrationLedger.swift:35`）。

### 9.2 amai-mcp 会写什么 【已验证】

`onDemandClassification()` 用可写连接构造 `PrivacyClassificationService`（`AmaiMCPServer.swift:328-345`），在 `search_observations` / `get_observation` 等工具交付之前调用（`:311-313`）。它的写入：
- `setBlockPrivacy` / `setContextPrivacy`（经 `PrivacyClassificationWorker.apply`，`AmaiPrivacy/PrivacyClassificationWorker.swift:208-228`；Service 在 `:316` 附近取窗口后调用）→ 改 `block`、`context`，并在同一事务里 `propagatePrivacy` 改 `activity` / `memory` 的等级；
- `applyDerivedClassification`（`PrivacyClassificationService.swift:196`）→ 改 `memory` / `activity` / `note`；
- `recordPrivacyClassificationEvent`（`:107,225`）→ 插 `privacy_classification_event`。
它还读 `config.json` 与钥匙串来构造分类器，并**从这个旁路进程直接调用云端模型**（`AmaiMCPServer.swift:336-342`）。

### 9.3 由此产生的隐式耦合

1. **schema 版本锁死**：两种旁路打开都要求 `appliedIdentifiers == Set(migrationNames)`（`AmaiDatabase.swift:66-67`、`+OnDemandPrivacy.swift:124-125`）。App 升级了 schema 而 `amai-mcp` 二进制是旧的（或反过来）时，MCP 整个不可用。`removePeopleSchema` 的注释（`+PersonMerge.swift:255-264`）明说回退时要让迁移列表"与上一版完全一致（`amai-mcp` 要求一致）"。
2. **写锁竞争**：App 主连接没有 busy timeout。`amai-mcp` 的写事务（等级回写 + 传播）持有写锁期间，App 的 `ingest`、记忆写入会立即得到 `SQLITE_BUSY`。【推测：按 GRDB 默认 `immediateError` 推出，没有实测；也没有看到 App 侧对 BUSY 的重试】。反方向 `amai-mcp` 等 5 秒。
3. **用户删除依赖别的进程不在读**：`scrubDeletedContent` 的 WAL 截断在别的连接持有读事务时返回 busy，重试约 5.5 秒后抛 `residueNotCleared`（`+Lifecycle.swift:154-165`）；注释点名"对外 MCP 的一次检索"。
4. **只读连接配置不同**：`openReadOnly` 没有 `secure_delete`（只读无所谓）也没有 busy timeout。
5. **`amai-store` 默认命令会迁移**：用新版 CLI 对着旧 schema 的正式库运行任何子命令都会升级它（与 `openReadOnly` 注释里"旁路进程不应替应用升级用户的数据库"的原则相反）。
6. **进程内并发**：存储层没有任何应用层锁；一致性全靠 SQLite 的单写者 + 每个操作一个事务。两段式操作（`attachImage`、`replaceImage`）在第二个事务里重新判断。

对 Host–Client 拆分的含义：现在"访问主体"是调用方传入的一个枚举值，**存储层信任调用方声明自己是谁**（`amai-mcp` 传 `.external(client)`，CLI 传 `.owner`）。任何能打开文件的进程都能自称 owner。改成 Host 服务后，主体必须由 Host 鉴权得出。

---

## 10. cursor 表与各类游标 / 标记

`cursor(name, position REAL, updated_at)`，读写 `cursor(_:)` / `setCursor`（`+Lifecycle.swift:390-407`）。`position` 一律是时间。

| name | 写入方 | 含义 |
|---|---|---|
| `memory.truth.database` | `markMemoryTruthDatabase(IfUnset)` / `clearMemoryTruthDatabase`（`+MemoryTruth.swift:10-44`） | "数据库是记忆的真相"的标记，值是切换时刻。**同步读取**，App 启动判定安装状态、`amai-mcp` 判定从哪里读记忆都靠它 |
| `memory-generation.incremental` / `.day-close` | `AmaiMemoryAgent/MemoryGenerationScheduler.swift:107-108,254-334` | 记忆生成已处理到的时刻；运行成功后才前移 |
| `memory-generation.fallback.incremental` / `.fallback.day-close` | 同上 `:109-110` | 规则兜底路径的游标 |
| `legacy-spool` | `Bridge/LegacySpoolFeeder.swift:76,143-162` | 旧原始缓冲的读取水位 |
| `windows-cutover` | `Bridge/ObservationSourceHandoff.swift:21-33` | 切到窗口级采集的时刻 |

其他状态：
- **调度只读量**（`+GenerationSchedule.swift`）：`firstCaptureTime`、`hasRecordedContent`、`earliestPendingDeferredRecognition`（记忆生成不越过还没补完识别的时间）。
- **运行记录**：`agent_run`（开始 / 结束 / 用量 / 读到的最高等级 / 诊断 JSON）与 `agent_run_write`（每次写入类操作是否被接受与拒绝原因）。不随时间段删除清理，所以约定 `error` / `reject_reason` / `diagnostics` 不得含内容（`+AgentRuns.swift:6-8`）。
- **分类**：`privacy_class_retry`（退避状态）、`privacy_classification_event`（按需分类的计量）。
- **迁移台账**：`import_file` / `import_record` / `export_file`。`export_file.root` 是**本机绝对路径**。
- **墓碑**：`tombstone`（时间段）、`person_tombstone`（名称哈希）、`person_memory.state = 'rejected'`、`person_merge.status IN ('rejected','undone')`：四种"用户否决过，自动流程不得恢复"的记录。

多设备含义：除 `memory.truth.database` 外，这些游标都是**每台采集设备 / 每个消费者一份**的语义，现在是全局单值。

---

## 11. 人物

七张表见 §1.3。语义（`+People.swift:6-16`、`+PersonMerge.swift:5-10`）：

- **不按名字去重**：`createPerson` 总是新建（`+People.swift:112-159`）。同名提示靠 `peopleNamed`（内存里比较 `PersonName.key`）。
- **访问**：档案归 `memory:social` 范围（`:105`）；关联的记忆仍按各自分区过滤。
- **等级在读取时算**（`effectivePersonLevel`，`:825-836`）：用户 / 规则给定的原样返回；继承的 = max(自己的下限, 并入的旧档案的下限与给定等级, 全家族有效来源此刻的等级)。保存的 `privacy_level` 列只是给统计看的缓存（`:861-870`）。
- **校验**：名称 ≤ 120 字符、别名 ≤ 20、属性 ≤ 20 个且键 ≤ 40 / 值 ≤ 400、拒绝 NUL（`:727-766`）。属性键小写化。
- **用户修改保护**：`origin = 'user'` 或 `user_edited_at` 非空的档案，非用户不能改写、删除（`:702-706`）；只补来源不受限。
- **关联**：用户解除的关联记为 `rejected`，非用户不能再建（`:358-363`）；用户建立的关联，非用户不能解除（`:400-404`）。
- **删除**：用户删除时把名称与别名的 `SHA256(PersonName.key)` 记进 `person_tombstone`；之后非用户不能用**显示名称**命中墓碑的名字新建（`:125-127` 只检查 `name`，不检查别名）；用户自己新建会清掉对应墓碑。
- **时间段删除的连带**：全部来源都被用户删除、名下无关联记忆、且不受用户保护的档案一并删除（`removeUnsupportedPeople`，`:939-960`）。

**PersonMerge**（`+PersonMerge.swift`）：
- `proposePersonMerge`（`:23-56`）：任何记忆写入者可提；这一对被否决或撤销过则拒绝；已有待确认建议时返回它。
- `mergePeople`（`:76-140`）：**只有用户**（`:79-81`）。不搬数据：被并入的行 `status='merged', merged_into=kept`，它名下的 `person_memory` / `person_source` 原样留着，读取时并在一起；此前并入"被并入者"的旧档案改为直接指向保留者（一层扁平），并把它们的 id 记进 `snapshot.reparented`；保留者的等级是给定的且低于被并入者时抬高；重建 FTS；删除这一对其余待确认建议。
- `undoPersonMerge`（`:144-170`）：状态改回 `active`，按快照把旧档案指回去，记 `undone`（之后这一对不能再被提议合并）。
- `removePeopleSchema`（`:266-283`）：删七张表与 `v6` / `v7` 两条迁移记录、`VACUUM`。**直接改 `grdb_migrations`**。

记忆合并（`mergeMemories`，`+Memories.swift:204-285`）与人物合并**语义不同**：记忆合并会搬 `link`、`person_memory`、`person_source` 到保留的那条，不可撤销；人物合并不搬、可撤销。

---

## 12. 业务不变式清单（Go 重写必须保持的行为契约）

### 写入与去重
1. 批次按 `capture.id` 幂等；整批一个事务。`+Observations.swift:11-71`
2. `capture.wall_time` 落在墓碑里的批次丢弃。`:16-20`
3. 没有声明经过 L4 检测（`cloudCheck == nil`）的块与标题按 L4 保存，`cloud_check = 'unchecked'`。`:94-95,141,156-159`
4. 去重以上下文为界；命中的块与上下文保留已有等级。`:80-92,136-138`
5. 哈希只对脱敏后的内容计算。`:204-208`；图像哈希只对已脱敏像素。`ImageCodec.swift:91`
6. `ocr_state = deferred` 却没有补做信息的存成 `skipped:deferred`。`+DeferredRecognition.swift:20-22`
7. 事后识别只填仍在等待中、不在墓碑里的行；完成顺序"跟随者先、被指向者后"。`:121-176`
8. 文本含 NUL 的写入拒绝。`+Links.swift:337-341`

### 隐私等级
9. 模型（`auto:llm:*`）给的等级必须是 L0–L3，只能首次分类或升级，不能清空。`+Lifecycle.swift:244-250`
10. 非用户的等级写入默认跳过用户设定（`privacy_basis = 'user'`）的字段。`:194,203,224,231`
11. L4 重检：检出的设 L4（用户设过的除外）；没检出的只放开"本地检测给的 L4"（`auto:l4-%`），模型与用户给的不动。`:312-378`
12. 感知数据的等级变化在**同一事务**里传播到派生数据。`:213,236,273,337`；`+DerivedPrivacy.swift:144-209`
13. 派生数据等级 = max(声明的下限, 有效关键证据里已有等级的最高值)；未分类证据不参与。`+DerivedPrivacy.swift:233-240,251-262`
14. Agent 只能用 `.inherited(floor:)` 且 L0–L3；`user` 依据只有用户能用；L4 只来自本地检测或用户。`:338-363`
15. 非用户改写只升不降；用户设定的等级只在新等级更高时被抬高并转为继承，旧等级并入下限。`:393-428`
16. 来源失效时失去的证据等级并入下限（等级不因来源消失而降低）。`:433-438`；`+DerivedLifecycle.swift:25-75`
17. 用户设定等级会清掉此前的下限。`+DerivedPrivacy.swift:68-95`
18. 复用分类只在同一上下文的相同文字、或相同应用之间；不跨上下文。`+PrivacyClassification.swift:285-335`

### 访问
19. 非 owner 的每次读取先判授权；无授权抛 `accessDenied` 而不是返回空。`+Access.swift:42-62`
20. 下游上限读取时再钳制：无确认 ≤ L1，任何情况 ≤ L2；未分类不可读。`:57-60,21-22`
21. 引擎读 L4 之外的全部（含未分类）；云端引擎必须有引擎授权行。`:19-20,48-52`
22. "不存在"与"不可见"对调用方不可区分。`+Observations.swift:390,418`、`+Activities.swift:161`、`+Memories.swift:290`
23. 看不到的应用 / 标题不返回也不参与匹配与分组。`+Observations.swift:246-263,273-283`
24. `redaction_count`、`raw_ref`、图像 withheld 的原因只给 owner。`:457-459`、`+Images.swift:305`
25. 失效关联与隐藏数量不给下游。`+Links.swift:137,144,202`
26. 历史版本、运行记录、删除预览、全量导出只给 owner。`requireOwner`
27. 授予规则：L3 / L4 永不授予下游；L2 需确认；`engine` 范围保留。`+Access.swift:104-115`

### 图像
28. 只接受 `RedactedImage`（无公开构造器）。`ImageModels.swift:12-38`
29. 无引用的图像不保留（触发器）；文件删除在事务提交之后，经待删清单。`+Images.swift:59-76`
30. 落盘文件从不原地修改；替换写新文件再换指针。`+ImageLifecycle.swift:236-295`
31. 图像读取：先判权限后报有无；遮挡失败不退回原图；非 owner 读不到没有识别结果的图。`+Images.swift:224-235,274,322`
32. 只编码 HEIC，失败不换格式。`ImageModels.swift:72-73`
33. blob 路径白名单，不跟随符号链接，文件 0600 / 目录 0700。`BlobDirectory.swift`

### 派生数据
34. 用户修改保护：记忆（`origin='user'` | `user_edited_at` | `confirmed_at`）非用户不能改写、撤下、删除、合并；只补来源允许。`+Memories.swift:96-98,142-144,161-163,216-223,420-425`
35. 活动（`origin='user'` | `user_edited_at`）非用户只能延长时间范围与补来源。`+Activities.swift:66-93,143-150`
36. 非用户写活动，时间范围与墓碑重叠则不写。`:42-44,71-73`
37. 同分区、文字逐字节相同的有效记忆不重复创建；改成重复文字被拒绝。`+Memories.swift:27-42,99-105`
38. 字符串比较逐字节（不做 Unicode 规范等价）。`:399-405`
39. 每次内容修改 / 撤下 / 合并前留 `memory_revision`。`:106,145,227`
40. 关联方向只有 memory→activity / observation / block、activity→observation / block；终点必须存在；`coverage` 可升 `key` 不可降。`+Links.swift:45-102`；表上 CHECK
41. 记忆只能由 user / agent / import 写（不接受 system 作者）。`+Memories.swift:379-384`
42. 笔记只能由 user / import 写（类型上没有 agent）；日终摘要只能放在某一天。`DerivedModels.swift:35-49`、`+Notes.swift:17-19`
43. 分区名固定六个，由代码校验。`+Links.swift:218`
44. 活动 id 必须是 UUID，大小写归一。`+Activities.swift:23-25,230-232`

### 生命周期
45. 用户删除写墓碑（结束时间不晚于 now），过期不写。`+Lifecycle.swift:16,73`
46. 用户删除：全部关键证据被删的派生数据一并删除，迭代到不动点；过期：派生数据全部保留。`+DerivedLifecycle.swift:126-178`
47. 用户删除后必须压实 FTS 并截断 WAL，做不到要报错（`residueNotCleared`）。`+Lifecycle.swift:27-31,149-166`
48. 主库打不开或迁移失败时保全原文件、报错，不删除重建。`AmaiDatabase.swift:42-55`
49. 旁路打开不迁移，schema 不一致即拒绝。`:59-74`

### 人物
50. 合并只有用户能做、可撤销；被否决 / 撤销过的一对不能再被提议。`+PersonMerge.swift:35-41,79-81`
51. 用户删除过的名称，非用户不能重建。`+People.swift:123-127`
52. 用户解除的关联非用户不能重建；用户建立的关联非用户不能解除。`:358-363,400-404`

---

## 13. 测试

`Tests/AmaiStoreTests`（17 个文件，276 个测试）：

| 文件 | 行 / 测试数 | 主题 |
|---|---|---|
| `StoreTests.swift` | 576 / 35 | 写入幂等、去重、墓碑、检索组合、逐块过滤、授权规则、L4 默认、重检、保留期、统计 |
| `DerivedDataTests.swift` | 996 / 34 | 活动 / 记忆 / 笔记 / 关联的写入与校验、用户修改保护、合并、历史版本 |
| `DerivedAccessTests.swift` | 622 / 22 | 派生数据按主体过滤、证据与反向查询、owner 专用接口 |
| `DerivedPrivacyTests.swift` | 608 / 17 | 等级继承、下限、只升不降、传播 |
| `DerivedLifecycleTests.swift` | 827 / 23 | 用户删除与过期对派生数据的影响、预览与实际一致、级联 |
| `ImageStoreTests.swift` | 1229 / 46 | 图像入库、同屏去重、触发器、待删清单、清扫、到期、回扫替换、按权限遮挡 |
| `PeopleTests.swift` | 792 / 31 | 人物全套：创建、关联、合并 / 撤销、墓碑、等级、删除连带 |
| `OverviewTests.swift` 等四个 | 673+249+101+193 / 44 | 概览的切分、预算、过滤、短暂窗口、按窗口分组、元素标签 |
| `DeferredRecognitionStoreTests.swift` | 163 / 8 | 待识别队列、补写、删除后不复活 |
| `AssistantAccessTests.swift` | 97 / 7 | 助手授权的编码、迁移、同步 |
| `ModelClassificationTests.swift` | 68 / 3 | 模型分类只升不降 |
| `P6RecheckMigrationTests.swift` | 85 / 1 | v7 数据迁移 |
| `AccessibilityDerivedTests.swift`、`ObservationFramesTests.swift` | 56+56 / 5 | AX 内容参与派生等级；按时间列图 |

`Tests/AmaiBridgeTests`（9 个测试文件，122 个测试）：

| 文件 | 行 / 测试数 | 主题 |
|---|---|---|
| `BridgeTests.swift` | 540 / 31 | 脱敏 → 检测 → 入库全链路、脱敏失败不落盘、截断、统计 |
| `WindowCaptureTests.swift` | 1143 / 37 | 窗口级批次入库（依赖 `AmaiPerception`） |
| `DeferredRecognitionTests.swift` | 522 / 17 | 事后识别的重试、过期、排除、删除后不写回 |
| `ImageRedactionTests.swift`、`ImageStorageRedactionTests.swift` | 166+136 / 16 | 永久脱敏的判定与产出 |
| `WindowImageStorageTests.swift` | 239 / 11 | 画布对齐、缩放、队列上限 |
| `EgressImageScreeningTests.swift`、`FeederImageTests.swift`、`AccessibilityStructureTests.swift` | 87+91+108 / 10 | 外发截图检查；旧缓冲存图；AX 结构 |

说明：以上是按文件名、行数与 `@Test` 计数给出的概览，**我没有逐个读测试体**，"主题"一列是根据文件名、被测接口的 grep 结果与 `StoreTests` 的测试标题归纳的。

可直接作为 Go 端行为规格的（都只经公开接口、用内存库或临时目录，不依赖 UI）：`StoreTests`、`DerivedDataTests`、`DerivedAccessTests`、`DerivedPrivacyTests`、`DerivedLifecycleTests`、`PeopleTests`、`ModelClassificationTests`、`AssistantAccessTests`、`DeferredRecognitionStoreTests`、`P6RecheckMigrationTests`。`ImageStoreTests` 与全部 Overview 测试需要先解决像素哈希 / 文本逐位一致的问题才能照搬。Bridge 测试更适合留在 Client 侧（Swift）。

另有 `amai-bench` 的 `Correctness/Privacy.swift` 与 `amai-store` 的 `ingest-verify` / `soak` 子命令做端到端核对（未读）。

---

## 14. 文档与代码不一致、遗留路径、潜在问题

### 文档与代码不一致 【已验证】
1. **"每个读取接口都要求访问主体"**（`architecture.md` §2.7、`AmaiDatabase.swift:29` 的注释）：不成立，见 §4.3。尤其 `package` 级接口返回全等级原文，而 `package` 等于整个仓库。
2. **`amai-store` 的 `openStore` 注释"只读工具"**（`AmaiStoreCLI/main.swift:82`）：实际是读写打开并执行迁移。
3. **`propagatePrivacy` 的注释**"设置感知数据等级的接口目前不会自己调用它"（`+DerivedPrivacy.swift:112-113`）：过时。三个接口都在事务内传播（`+Lifecycle.swift:213,236,273`）。
4. **`refactor-plan.md` §4.2 "图像整张的等级 = 其中最高的块等级"**：代码里整体等级只取应用与标题（`imageBaseLevel`），块是逐块遮挡。
5. **`refactor-plan.md` §4.10 "有未分类的块时拒绝提供整张图像"**：代码里下游看不到的未分类 OCR 块只要有坐标就涂黑后提供；只有整体等级未分类、块没有坐标、布局不完整、或存在不可见的 AX 块时才整张拒绝。
6. **`refactor-plan.md` §4.3**：`enrichment` 表不存在；`blob.redaction_state` 没有 `withheld` 取值（withheld 记在 `observation.image_state`）；`content.kind = vlm` / `block.kind = vlm_paragraph` 没有任何写入方；`observation` 缺 `layer`、`visible_fraction`、`image_withheld_reason`。
7. **`refactor-plan.md` §4.4–4.6**：`activity` / `memory` 缺 `seq`、`privacy_floor*`、`source_days`、`position`、`confirmed_at`；`memory_revision` 缺 `section`、`status`；`agent_run.status` 缺 `running`，缺 `diagnostics`、`read_unclassified`；`access_grant.scope` 缺 `engine`；`cursor` 的用途远多于"导入水位"。
8. **`refactor-plan.md` §4.11 的 `store/backups/`**：代码里没有这个目录（升级备份在 `upgrade-backup-<时间>/`，`architecture.md` §4 是对的）。
9. **`+PrivacyClassification.swift:99` 的注释**"主数据库在真实机器上尚未创建"：过时（v0.3.0 已发布）。
10. **`architecture.md` §5 "单进程"**：把 `amai-mcp` 列为例外，但没有写明它**直接读写主库文件、并自己调用云端模型**。

### 遗留路径
11. `PrivacyFloor.unclassified`、`privacy_floor_unclassified` 列、`agent_run.read_unclassified`、`LevelMix.unclassified`：保留字段，恒为 false / 0（`DerivedModels.swift:58-59`、`+DerivedPrivacy.swift:14-15`）。
12. `LegacySpoolFeeder` + `ObservationSourceHandoff` + `observation.raw_ref` + `capture.origin = 'legacy-spool'`：过渡期产物。但 `DeferredRecognizer` **仍然依赖原始缓冲**（`deferred_ocr.raw_ref`），所以原始缓冲不能随旧供数方式一起退役。
13. `ObservationConfiguration.enabled`、`.source`：v0.3.0 起不再读取，只为兼容旧配置文件保留。
14. 图像规则升级回扫的五个接口没有调用方（§5）。
15. 记忆迁移台账三张表、`removePeopleSchema`：一次性迁移 / 回退工具。

### 潜在问题
16. **App 主连接无 busy timeout + 旁路进程可写**（§9.3-2）。【推测，未实测】
17. **`tombstone` 无索引且只增不减**：每次 `write`、`attachImage`、`upsertActivity`、`completeDeferredRecognition` 都全表扫一遍。行数等于用户删除的次数，短期无碍。
18. **`sweepBlobs` 只在启动时跑**：长时间不重启时，删除失败留在 `blob_trash` 里的文件只会在下一次删除 / 到期时顺带重试。
19. **人物读取是 O(人数 × 来源数)**：`searchPeople`、`peopleNamed`、`peopleOverview` 对每份档案都重算等级并取全家族（`+People.swift:450,462,477`），没有分页下推。
20. **`effectiveOwners` / `personLinks`**：逐条记忆一条查询（`:546-549`）。
21. **`memory.id` 只有 32 位随机**：单库内查重没问题，跨设备合并会相撞。
22. **`person_tombstone` 只拦显示名称**：非用户用一个没被删过的显示名称 + 被删过的名字做别名可以绕过（`+People.swift:125`）。
23. **`updateNote` / `deleteNote` 的 `author` 参数没有被使用**（`+Notes.swift:47-66`）：没有"导入不得覆盖用户笔记"之类的校验，全靠类型上没有 agent 选项。
24. **`scrubDerivedContent` 吞掉 WAL 截断的错误**（`try?`，`+DerivedLifecycle.swift:219-221`），与 `scrubDeletedContent` 的"必须报告残留"不对称：单独删一条记忆 / 笔记后，残留不会被报告。
25. **L4 像素留在 blob 文件里**（§3.5 末）：这是设计（L4 = 不发云端，本地可留），但 Host–Client 拆分后"把 blob 同步到 Host"这件事本身就是 L4 内容离开设备，需要在新架构里明确。
26. **`openReadOnly` 每次工具调用新开一个连接池**（`AmaiMCPServer.swift:273,368`）：功能上没问题，开销与"schema 校验每次重做"值得注意。
27. **`export_file.root`、`blob.path` 的基准目录、`raw_ref`** 都是本机路径语义。

### 没能确认的事项
- App 侧遇到 `SQLITE_BUSY` 的实际表现（是否有重试、是否丢批次）：没有运行，也没有逐行读 `ScreenCapturer` 与 `AppModel` 的错误处理。
- `PerceptionOverviewBuilder` 第 160 行之后的算法细节、`DeferredRecognizer` / `LegacySpoolFeeder` 的完整控制流：只读了结构与调用点。
- ADR-0015、ADR-0016 与代码的逐条对照：没有做。
- `SearchTerms` 与 Go 的 Unicode 库在归一化、`isAlphabetic` 上是否逐位一致：需要实测。
- Apple 系统 SQLite 的确切版本与编译选项（`contentless_delete` 需要 ≥ 3.43；本机 `sqlite3` CLI 是 3.54.0，但 GRDB 链接的系统库版本没有核对）。
- 测试的实际通过情况：按要求没有运行。
