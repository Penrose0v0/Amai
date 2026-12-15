# Go Host 接管：正式数据副本上的演练（2026-12-16）

阶段 5 验收 ②（docs/host-client-architecture.md §8.3、§8.8）。在正式数据的两份**副本**上演练接管、实际运行、故障恢复与两种回滚。
本文只有数量、大小、耗时、表名、哈希前缀与结论，不含任何记录内容；检索探测的词从副本的全文词表里随机取，只比较命中数与 id 集合。

## 环境与做法

- 代码：`refactor/host-client` @ `6a61ba7`。`scripts/build-host.sh` 构建的正式 `amai-host`（0.3.0，无测试标签）；故障注入另用 `-tags amai_faultinject` 构建；
  Swift 的 `amai-store` 是 `swift build --build-system native` 的 debug 产物。
- 副本放在会话的 scratchpad 里，演练结束后整个删除。主库用 `sqlite3 ".backup"`（`mode=ro`）在线复制，图像目录、记忆目录、`config.json`
  按普通文件复制（图像用 APFS clone），对话记录同样 `.backup`。副本的 `config.json` 只把 `memory.root` 改成副本的记忆目录。
- 所有 Host 进程：`HOME` 指向副本里的空目录、`PATH` 只有系统目录（找不到 Claude Code CLI）、`AMAI_HOST_SECRETS=file`（不读钥匙串）、
  `--memory-generation=off`、`--listen off`、`--mcp-listen off`、没有推理服务。凭据导入跳过。没有发起任何模型调用
  （`DetectClaudeCode` 报告未找到，助手"本机模型不存在"不可用，`recall.embed` 因没有 embedder 跳过）。
- 日常实例在整个过程中保持运行并照常写入。
- 副本 A：接管 → 运行 → 运行中 kill -9 → reverse 回滚。副本 B（约 15 分钟后另取）：4 个检查点 kill -9 → 恢复 → `serve --adopt-swift-database`
  接管 → 删除一个时间段 → snapshot 回滚。

## 副本规模（副本 A，接管前）

| 项 | 数量 / 大小 |
|---|---|
| 主库 | 1,217,499,136 字节；schema v1–v7；32 张基线表共 18,099,958 行 |
| 主要表 | capture 132,481 · observation 352,642 · context 2,001 · content 99,541 · block 2,882,842 · content_block 14,551,007 · activity 1,767 · memory 201（有效 181）· memory_revision 32 · person 6 · note 38 · link 3,276 · agent_run 760 · privacy_classification_event 605 · export_file 64 · tombstone 0 |
| 图像 | blob 70,103 行，文件 70,103 个、5,293,995,567 字节，缺失 0 |
| 记忆目录 | 119 个文件，1.3 MB |
| 对话记录 | 405,504 字节 |
| 复制耗时 | 主库在线备份 2 s，图像 clone 10 s |

副本 B 比 A 多出日常实例在其间写入的数据（observation 352,816，capture 132,568，block 不变）。

## 1. 接管

| 项 | 副本 A（`adoption run`） | 副本 B（`serve --adopt-swift-database`） |
|---|---|---|
| 总耗时 | 256 s | 134 s（页缓存已热） |
| 分段（A，按日志与文件时刻推算） | 预检约 70 s（完整性与外键检查）· 备份约 45 s（`VACUUM INTO` 6 s，图像 clone 与逐文件 SHA-256、记忆、配置、对话约 39 s）· 演练与原地迁移、设置、对话约 72 s · 核对约 70 s | — |
| 峰值内存 | 最大常驻 129 MB | 整个 serve 进程（含接管）最大常驻 174 MB |
| 核对 | 32 张表、18,099,958 行逐表相同；演练与接管后各 128 次检索探测一致 | 32 张表、18,100,480 行；128 次探测一致 |

- **备份**：快照 1,128,034,304 字节、清单 13.4 MB（70,103 个图像与 119 个记忆文件的哈希）、对话记录、`config.json`；图像与记忆目录是 APFS clone。
- **独立比对**：`adoption compare --before <接管前快照> --after <接管后>` 通过（53 s）。
- **200 词检索比对**：从接管前的四张全文索引随机取 200 个词（block 101、activity 33、memory 33、person 33），Swift 建的索引与 Go 重建的索引
  命中的 rowid 集合 200/200 相同（共 13,694 次命中，零命中 0）。
- **追加的表**：change_log 1、change_state 1、device 1、host_migration 5、host_settings 1，gap、ingest_stream、ingest_stream_arrival、
  mcp_token、pending_regeneration 为 0。基线表的行数不变。
- **设置导入**（只列键）：`consolidationModel`（记忆模型的 11 个子键）、`localModelTag`、`memoryLanguage`、`primaryTimeZone`、
  `textRetentionDays`、`storesImages`、`imageRetentionDays`、`memoryGenerationEnabled`、`confirmedCloudEngine`、`initialBackfillHours`、
  `cloudEngineImages`、`mcp.enabled`、`memoryExportDirectory`（指向副本的记忆目录）、`assistant`（`agent` 的 12 个子键、`cloudAcknowledged`、
  `screenUserInput`）。凭据导入跳过，凭据存储为空。

## 2. 实际运行（副本 A，`serve --memory-generation=off`）

运行 12.4 分钟（之后 kill -9，见第 3 节），重启后又运行约 1 分钟，SIGTERM 不到 1 s 正常退出。

**查询服务（经本机 socket 与 Connect JSON）**，两轮结果相同（第二轮含 40 条合成数据）：

| 调用 | 结果 | 耗时 |
|---|---|---|
| `Hello` | 协议 1 | 1–4 ms |
| `PrivacyService.GetStatistics` | capture、observation、context、content、block 五项与副本的表行数相同 | **4.9–9.3 s** |
| `ActivityService.ListDayActivities`（最近 5 天） | 152 条，等于这 5 天的 activity 行数 | 3–40 ms |
| `ObservationService.ListFrames`（最近 2 小时，上限 200） | 200 | 5–8 ms |
| `ObservationService.GetLatestObservationTime` | 有值 | **11.1–11.5 s** |
| `SearchObservations`（每轮 20 个随机词） | 零命中 0 | 单次最长 604 ms |
| `SearchActivities`（10 个随机词） | 零命中 0 | 合计 ≤ 25 ms |
| `SearchMemories`（全部有效） | 181，等于有效记忆数 | 3–7 ms |
| `GetMemory` | 1 | ≤ 2 ms |
| `ListPeopleOverview` | 6，等于 person 行数 | 1–5 ms |
| `ListNotes`（全部 scope） | 38，等于 note 行数 | 20–105 ms |
| `ExportJSON` | 3 条消息、2,262,747 字节 | 40–54 ms |

**摄入**：用 `ingest/ingesttest` 的合成批次（墙上时间取当前时刻）经 `IngestService.Submit` 提交 20 批：全部 `STORED`、水位 20，162 ms；
原样重发 20 批全部 `DUPLICATE`；再提交 20 批，水位 40。合成标记词经 `SearchObservations` 可检索到。

**后台任务**（`POST /v1/admin/jobs/{name}/run`，failures 全为 0）：`retention.text` 0.2 ms、`retention.images` 63 ms、`blobs.sweep` 0.5 s、
`export.markdown` 0.16 s、`integrity.check` 6.3 s、`recall.cleanup` 5 ms；`recall.embed` 因没有 embedder 跳过。

- **Markdown 导出**：64 个文件里 63 个与 Swift 导出的文件逐字节相同（unchanged），1 个记为冲突、渲染结果写到 `.conflicts/`。
  原因是演练造成的：导出目标换成了副本目录（`export_file` 里只有原目录的记录），而日常实例在复制记忆目录之后 12 s 又导出了这个 daily 文件；
  Host 渲染出的文件与日常实例那次导出的文件 SHA-256 相同。
- **备份**：Host 首次启动时立即做了一次定时备份（之前没有），462 s：70,103 个图像 5,293,995,567 字节 + 数据库 1,133,510,656 字节，缺失 0。
  手动 `POST /v1/admin/backups` 排在它后面，客户端 300 s 超时；第二份备份在进行中被第 3 节的 kill -9 打断。

**资源**（15 s 采样 49 次，覆盖首次运行的 12 分钟，期间包括启动导出、整份备份与两轮查询）：CPU 平均 14%、峰值 102%；常驻内存 62–166 MB，
备份期间约 100 MB，空闲时 62–77 MB；进程 CPU 时间 1 分 37 秒。主库 1,222,979,584 → 1,224,069,120 字节（+1.09 MB），WAL 最大 3.5 MB。
同一时段副本 B 的接管与故障测试在并行运行，CPU 与磁盘有竞争，这些数字只作参考，不是资源基线（验收 ④）。

## 3. 故障恢复

**接管途中 kill -9**（副本 B，故障注入构建，检查点 `backup.blobs`、`rehearsal.done`、`adopt.migrated`、`verify.done` 各一次，依次在同一份副本上）：

| 检查点 | 被杀时刻 | 退出码 | serve | 恢复 | 恢复后 |
|---|---|---|---|---|---|
| backup.blobs | 159 s | 137 | 退出码 2 拒绝 | 0 s | v7，32 张基线表与原库逐表相同 |
| rehearsal.done | 164 s | 137 | 2 | 1 s | 同上 |
| adopt.migrated | 215 s | 137 | 2 | 19 s | 同上 |
| verify.done | 170 s | 137 | 2 | 9 s | 同上 |

`adoption status` 在恢复前都报告 `in_progress` 与所在阶段。之后用正式构建的 `serve --adopt-swift-database` 接管成功（第 1 节）。

**serve 运行中 kill -9**（副本 A）：第二组 20 批得到水位 40 的确认之后立即 kill -9（同时有一份备份在进行）。`PRAGMA quick_check` 为 ok（3 s），
observation 352,682 = 352,642 + 40；重启后 `GetStreamState` 水位 40，首、中、末三批的标记词都检索得到，重发 20 批全部 `DUPLICATE`。
被打断的备份留下 `.partial-*` 目录（按设计在下一次备份时清理）。

## 4. 回滚

**reverse（副本 A）**：Host 停止后 78 s 完成。schema 与 v7 基线相同；32 张基线表与回滚前逐表相同（接管后写入的保留）；Host 追加的表全部移除；
对话记录复制回 Swift 的位置（原文件改名保留）。与接管前相比只有这些差异，都有来由：合成摄入 capture/observation/context/content +40、
block/content_block +80；`export_file` +63（Host 往副本目录导出，演练造成）；`sqlite_sequence`。Swift 的 `amai-store stats` 能打开，
数量与上面一致；200 词检索比对（回滚时用 `textrules` 重建的全文索引对接管前的索引）200/200 相同。

**snapshot（副本 B）**：接管后经协议 `EraseRange` 删除一个随机选的 30 分钟时段（3 天以前、有数据）：observation 471、capture 180、block 620、
图像 57 个，保留了 2 条活动，墓碑编号 1，耗时 1.97 s。停止 Host 后按快照回滚 47 s，`tombstones_replayed` 1，schema v7。

- 回滚后各表行数与删除之后完全相同（Host 追加的表移除）；被删的 471 个 observation id、620 个 block id 一个都不在，这个时段里 capture 与
  observation 为 0；图像文件 70,046 个（删掉的 57 个没有回来）。Swift 的 `amai-store stats` 能打开。
- 原始字节扫描（方法同 `TestTombstoneJournal_RestoringAnOlderSnapshotDoesNotResurrectErasedData`）：针是被删 block 的 12 字节哈希 620 个与
  不同于任何留存 block 文字的文字 434 个（≥ 12 字节）。对照：删除前的快照里找到 620 + 433 个。删除后（Host 运行中）与回滚后的数据目录
  （不含图像）里各找到 11 个哈希、59 个文字，全部在 `amai.sqlite`：
  - 删除后：10 个哈希与全部 59 个文字仍是**留存行**的值（同样的文字在别的上下文里也出现、或是更长文字的一部分），不是残留；
  - **1 个哈希不可经 SQL 看到**：位于 `block` 表一个叶子页的未分配区（单元指针数组与单元内容之间，页内偏移 87）。删除前它在另外两个页面上。
    文字没有这种残留。
  - 回滚后（快照放回、按墓碑日志重放删除之后的文件）：分类相同——10 个哈希、59 个文字是留存行的值，**1 个哈希不可经 SQL 看到**。
    两次独立执行的删除（运行中的 Host、回滚时的重放）各留下 1 个，说明可以复现。
- 接管备份里的快照仍含被删内容（B7 的既定取舍：备份按保留期限轮换）。

## 5. 发现的问题

按严重程度：数据丢失或残留 → 功能差异 → 性能。没有发现数据丢失。

**残留**

1. 回滚（两种）之后，Host 的文件留在 Swift 的 `store/` 里：`index/assistant.sqlite`（Host 的对话记录副本）与 `identity/`（Host 的 TLS 私钥）。
   回滚把对话记录复制回 Swift 的位置，但没有删掉 Host 的这一份：之后在 Swift 里删除的对话，这里的副本不会随之删除。`host-adoption.json`、
   `host.lock`、`tombstones.journal` 按设计保留。
2. 删除之后，1 个被删 block 的 12 字节内容哈希留在页面的未分配区（见第 4 节），`secure_delete` 已开启；运行中删除与回滚时重放删除各出现一次。
   没有文字残留。来源没有确定（可能是 SQLite 的页面重组在未分配区留下旧字节），需要用合成数据单独复现。
3. 每次中断的接管都留下一份完整的接管备份（数据库快照约 1.1 GB 加图像 clone 与清单），不会自动清理；这次 4 次 kill 加 1 次完成，共 5 份。
   被打断的定时备份留下 `.partial-*`（本次 5 GB 以上），要等到下一次备份（默认 24 小时）才清掉。这些都含真实数据，是磁盘占用，也让已删除的
   内容多留一段时间（与 B7 同类）。

修复状态（2026-12-16，`refactor/host-client`；都只在合成数据上验证，没有再打开正式数据或它的副本）：

- 第 1 条 **已修复**（`4fb3346`、`a4ce26d`、`c47fd34`）：两种回滚都把 Host 的对话记录复制回 Swift 的位置，日志记为 `rolled_back` 之后删掉 `store/index/assistant.sqlite`
  （连同 `-wal`/`-shm`）、Host 的检索索引 `store/index/assistant-recall.sqlite`（`verify-host-adoption.sh` 的新检查发现它也留着）与 `store/identity/`；提交之前失败时它们都还在，删到一半时再执行 `rollback` 会补做；不知道 Swift 根目录、对话记录复制不回去时 Host 那份是唯一的一份，不删。`TestRollback_*` 断言回滚后两者不存在、
  Swift 位置的对话记录里有只在 Host 那份里的会话；`scripts/verify-host-adoption.sh` 的三处回滚之后同样检查。
- 第 2 条 **已查明来源并修复**（`1424244`）：不是 freelist（`secure_delete` 下释放的页整页清零），也不是连接没开 `secure_delete`（Host 的写连接、
  读连接、接管与回滚打开的连接都带它，`verifyConnection` 在打开时核对）。是 SQLite 平衡 B 树时的页面重建：`btree.c` 的 `rebuildPage` 从页尾重新排放
  单元，不清零新内容区之前的旧字节，移到别的页面的单元在原页面的未分配区留下旧副本；之后这一行被删除时只清零它当时所在的位置。合成数据复现：
  交错写入 1,200 次采集、删除中间一段（2,100 个块），删除之后 `block` 表叶子页（6 处）与一个索引的叶子页（1 处）的未分配区里
  留有 7 个哈希、2 段文字；回滚式的重放（旧快照 + 墓碑日志）留有 6 个哈希、2 段文字。**Swift 也有**：同一工作负载经 Swift 的
  `AmaiDatabase.erase`（GRDB，系统 SQLite）留下 2,100 个里的 3 个哈希。修法：用户删除时间段与重放墓碑之后执行 `VACUUM`（SQL 里没有只整理某些页的
  办法），失败时报告 `ErrResidueNotCleared`。代价（合成库，Go 的 modernc SQLite）：100 MB 6.4 s、500 MB 15.1 s、1.2 GB 35.6 s，WAL 峰值约一个
  数据库大小；期间写入排队，读取不受影响。`TestErase_LeavesNoDeletedBlockBytesInTheFiles` 与 `TestTombstoneReplay_LeavesNoDeletedBlockBytesInTheFiles`
  按本节的原始字节扫描方法断言哈希与文字都找不到。**没有处理**：到期清理、删除单条记忆或活动之后同样可能有旧副本（它们不做 `VACUUM`），
  Swift 的删除也没有改（一体形态下删除经 Host）。
- 第 3 条 **已修复**（`4f61741`）：恢复成功（日志记为 `recovered`）之后删除这次失败的接管的备份；删不掉时由下一次 `adoption run` 在覆盖日志之前删。
  已提交的那一份自动流程从不删，由用户确认观察期结束时 `amai-host adoption discard-backup --confirm` 删除（之后只能 reverse 回滚）；规则见
  `docs/host-client-architecture.md` §8.8。`.partial-*` 在 Host 启动时删。测试：`TestRun_CrashAtEveryCheckpoint`（每个检查点被杀、恢复之后备份为 0，
  再接管之后只有 1 份）、`TestRun_FailureRestoresImmediately`、`TestRun_RemovesTheBackupOfARecoveredAdoptionLeftBehind`、
  `TestDiscardBackup_OnlyAfterACommittedAdoption`、`TestStart_RemovesInterruptedBackups`；`verify-host-adoption.sh` 的 13 个检查点各断言只剩 1 份。
  本版之前留下的失败备份不在任何日志里，要手工删除。

**功能差异**：没有发现。接管、核对、检索、导出（63/63 逐字节相同）、摄入、幂等重发、崩溃恢复与两种回滚的结果都与预期相同。

**性能**

4. Host 的定时备份逐个复制图像（不用 clone）：本规模一次 462 s、约 6.4 GB；默认保留 7 份时约 45 GB。接管备份已经用 clone。首次启动时立即备份，
   与启动后的读取、导出同时进行。手动备份的管理端点同步等待完成，超过 300 s。
5. `GetLatestObservationTime` 11.1–11.5 s（不带时间范围时对全部 observation 做合并检索）。`GetStatistics` 4.9–9.3 s；作为参照，
   Swift `amai-store stats` 在同一副本上热缓存 1.9 s、冷缓存 9.7 s（同时有磁盘竞争）。界面若在启动时调用这两个，会明显慢。
6. 接管本身 134–256 s，其中预检约 70 s。首次切换时 App 要等这么久才能握手；监管者对 `adoption run` 没有超时，不会误杀，但界面期间的表现没有验证。

修复状态：

- 第 4 条 **已修复**（`01dbe6f`）：图像先 `clonefile`（复用接管备份的 `unix.Clonefile`），不支持时硬链接，跨卷时复制；取舍见
  `docs/host-client-architecture.md` §11.4（图像落盘后不原地修改、删除是 unlink，所以硬链接安全；原图删除后备份里仍有内容，随备份轮换消失，与 B7 一致）。
  合成数据（20,000 张、1.43 GB 图像，整份 `backup.Create`）：逐个复制 94.5 s、约 1.7 GB；clone 8.2 s、约 13 MB；硬链接 13.7 s、约 25 MB。
  定时备份的第一次检查推迟到启动 15 分钟之后；`POST /v1/admin/backups` 改为异步任务（202 + 任务编号，`GET /v1/admin/backups/tasks/{id}` 查询，
  已有一份在进行时返回那一个），`amai-host backup` 轮询到结束。测试：`TestPlaceImage_CloneThenLinkThenCopy`、`TestManualBackup_IsAnAsynchronousTask`、
  `TestScheduledBackup_WaitsAfterTheStart`、`TestProcess_ManualBackupWaitsForTheAsynchronousTask`。数据库快照每份仍是一整个数据库的大小（本规模约 1.1 GB × 7）。
- 第 5 条 **已修复**（`1eb0d89`）：`GetLatestObservationTime` 原来走完整的合并检索（窗口函数遍历全部 observation 再取第一条）。`store.LatestObservationTime`
  与检索共用同一组筛选（访问主体的可见性与查询条件），沿 `observation_wall_time` 从新到旧取第一条符合条件的行（`EXPLAIN QUERY PLAN`：
  `SCAN o USING INDEX observation_wall_time` + `SEARCH x USING INTEGER PRIMARY KEY`）——合并后第一条的末次出现时间就是这些行里最大的 wall_time，
  结果相同。`GetStatistics` 的主要浪费：block 表扫三遍且用 `LENGTH(CAST(text AS BLOB))`；`dbstat WHERE name LIKE 'block_fts%'` 是
  `SCAN dbstat VIRTUAL TABLE INDEX 0x0`，读遍整个数据库的每一页。改为 block 一遍扫出全部计数与字节数（`octet_length`，UTF-8 库里值相同），
  dbstat 按 `sqlite_master` 里的表名逐个 `name = ?`（`INDEX 0x2`，只读那几棵树）。语义不变：`TestLatestObservationTime_MatchesTheSearch`
  对用户本人、本机引擎、有与没有授权的下游、内置助手和 7 种时间范围逐一与旧做法比较（含拒绝访问的错误）；`TestStatistics_MatchesTheReferenceQueries`
  与改写前的查询逐项比较。合成库（100 万条感知数据、约 0.56 GB，`BenchmarkLatestObservationTime` / `BenchmarkStatistics`）：最新时间
  11.5 s → 84 µs（用户本人）、14.2 s → 126 µs（有授权的下游）；统计 1.14 s → 0.70 s。统计剩下的时间主要是 `content_block` 等大表的 `COUNT(*)`，
  不改 schema（不加计数表）就省不掉；合成库没有建全文索引，正式规模下 dbstat 那一项省下的会更多，没有在正式数据上测。
- 第 6 条 **没有处理**（不在这一轮的范围）：预检的 `integrity_check` 与外键检查、核对的逐表摘要都与数据库大小成正比；界面在接管期间的表现仍未验证。

## 6. 演练中的偏差与事故

- **事故**：为查看用法执行了 `amai-store stats --help`。这个命令不认 `--help`，按缺省位置打开了**正式**主数据库并读取了统计
  （`AmaiDatabase(directory:)` 读写方式打开、迁移器无事可做、只读查询，进程随即退出）。之后只读核对：正式库的迁移台账仍是 v1–v7 七项，
  日常实例在运行并照常写入。随后所有 `amai-store` 调用都经过要求显式 `--store` 且路径在 scratchpad 里的包装。
  这说明 `amai-store` 不带 `--store` 时会打开正式库，开发时容易误用。
  **已修复**（`ae0ef44`）：`--help`、不认识的子命令与参数在打开任何数据库之前就打印用法并退出；要用数据库的子命令不带 `--store` 时拒绝，
  缺省位置的正式库要显式加 `--default-store`。仓库里的脚本都已带 `--store`；README 与 `docs/mcp.md` 的示例改了。`verify-host-adoption.sh`
  检查 `stats`（退出码 2）、`stats --help`（0）与未知参数（2）。
- 副本的 `config.json` 改了 `memory.root`，导致第 2 节的 1 个导出冲突与 `export_file` +63，正式切换时不会出现。
- 副本 B 的检查点是依次在同一份副本上做的（每次恢复之后再杀下一个），不是每个检查点一份新副本。

## 7. 没有验证的事项

- 其余 9 个检查点（preflight、journal.started、backup.database、backup.memory、backup.done、journal.adopting、adopt.settings、adopt.chat、
  commit.done）只在合成数据上验证过（`scripts/verify-host-adoption.sh`）。
- 凭据导入（钥匙串）、记忆生成、助手、按需隐私分类、推理服务、对外 MCP：都没有在副本上运行。
- 经 App 与监管者的接管（GUI、握手、界面状态），以及 App 的发件箱经 Host 的真实采集。
- 资源基线（验收 ④）与 Benchmark（验收 ③）：本次的资源数字有并行负载，不能作基线。
- snapshot 回滚之后再次接管时删除不回来（合成数据上验证过）。
- Swift 对回滚后数据库的检索只间接验证（`amai-store stats` 与对全文索引的直接探测），没有经 App 界面。
- ~~第 5 节第 2 条残留的来源~~：已在合成数据上查明（页面重建留下的旧副本），见第 5 节的修复状态。修复（删除后 `VACUUM`）没有在正式数据的副本上再跑一遍。
