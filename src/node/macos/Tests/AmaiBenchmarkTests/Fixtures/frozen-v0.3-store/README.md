# 冻结的 v0.3 主数据库

`amai.sqlite.gz` 是一份 Swift 存储层（`AmaiDatabase`，GRDB，迁移 v1–v7）写下的**合成**主数据库，gzip 压缩。只含合成内容，
没有任何真实用户数据。用作"Host 接管 Swift 时代的数据库"的输入：

- `HostReadPathTests`（读路径、写入、导出，与 `../golden/readpath-*.json` 比较）；
- `HostSupervisorIntegrationTests`（App 的 Host 监管接管它、握手、崩溃重启）；
- `scripts/verify-host-adoption.sh`（三种安装情形里的"从 v0.3.x 升级"）。

测试经 `ReadPathFixture.unpack(into:)` 解压到临时目录，`AdoptedHost.frozen()` 接管它；测试依赖的标识、日期与数量记在
`ReadPathFixture` 的常量里（`HostReadPathTests.swift`）。

## 怎么生成的

在提交 `171ff95`（分支 `refactor/project-structure`）上，用当时的 `ReadPathFixture.seed`（`src/node/macos/Tests/AmaiBenchmarkTests/HostReadPathTests.swift`）
写一个新库：五批采集经 `ObservationBridge` 入库，活动、记忆（含一次修改与一次撤下）、笔记、人物（含一个合并建议）、证据关联按用户与
Agent 两种身份写入，再加两条授权。生成于 2026-12-20，时区 Asia/Tokyo（数据在 2026-12-17 10:00–11:00 JST）。之后用
`sqlite3 amai.sqlite "PRAGMA wal_checkpoint(TRUNCATE)"` 把 WAL 并进主文件，再 `gzip -9 -n`。

**生成它的代码已随 Swift 后端删除**，这份文件不能重新生成；需要不同的数据时另做新的夹具，不要改这一份。

## 内容

| 表 | 行数 |
|---|---|
| capture / observation | 5 / 5 |
| context / block | 4 / 9 |
| activity | 3 |
| memory | 4（3 条有效、1 条已撤下） |
| note | 2 |
| person / person_merge | 3 / 1 |
| link | 5 |
| access_grant | 2 |
| cursor | 0 |

`cursor` 是空的：没有"记忆以数据库为准"的标记（`memory.truth.database`）。v0.3.x 的应用建库时会写它，存储层本身不写。
接管时如果旁边的记忆目录里有 Markdown 文件、而库里没有这个标记，Host 会当成没有迁移的 v0.2.x 数据并拒绝接管；
`verify-host-adoption.sh` 因此在解压之后补上标记。测试里的 Host 不配记忆目录，不受影响。
