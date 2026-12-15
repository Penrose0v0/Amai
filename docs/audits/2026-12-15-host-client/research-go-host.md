# 用 Go 重写 Host（跨平台常驻守护进程）技术调研

调研日期：2026-12-15。方法：WebSearch / WebFetch 查官方文档、仓库 README、发布页、go.mod 原文；另外只读地看了一眼现有 Swift 存储层用到的 SQLite 特性（用于第 1.3 节）。

**阅读约定**

- **【事实】**：本次查证过，附来源链接。GitHub 发布页多数只显示"日 月"不显示年份；凡写了年份的，要么页面明确给出，要么由 pkg.go.dev / changelog 的完整日期佐证，否则标注"年份未显示"。
- **【判断】**：我的推断或建议，没有一手来源直接背书。
- **【未查证】**：没查到或来源互相矛盾，照实写出。
- 本机没有安装 Go 工具链，所以**没有做任何实测**；凡是"应当可行"的结论都需要在原型里验证。

---

## 0. 结论速览

| 主题 | 推荐 | 把握 |
|---|---|---|
| SQLite 驱动 | `modernc.org/sqlite`（纯 Go）为默认，经 `database/sql` 使用；保留用 build tag 换成 `mattn/go-sqlite3` 的余地（Syncthing 2.x 就是这个结构） | 高 |
| 数据访问 | `database/sql` + sqlc 生成的类型安全查询；FTS5 / 动态 SQL 手写；自写版本表迁移（或 goose） | 中高 |
| 打开 GRDB 旧库 | 可行。不需要自定义 tokenizer（现有库用 `unicode61` + 应用侧 bigram）；要逐项对齐每连接 PRAGMA、日期/UUID 编码、迁移标识 | 中高（需实测） |
| 图像 | Host 入库不转码、按 content-type 存原样；遮挡后的输出一律用标准库编码 JPEG；HEIC 解码用纯 Go 的 `gen2brain/h265` 须先过验证，过不了就让客户端改传 JPEG/WebP | 中 |
| MCP | 官方 `modelcontextprotocol/go-sdk`（v1.9.1）；同一二进制加一个 `mcp` 子命令做 stdio→本地 Host 的薄代理 | 高 |
| LLM | 官方 `anthropic-sdk-go` v2、`openai-go` v4；本地推理一律当作"OpenAI 兼容的本地服务"，Host 不内嵌推理 | 高 |
| 向量 | 先用纯 Go 暴力检索或 modernc 自带的 sqlite-vec；官方 vec1 还在 0.x，先观望 | 中 |
| 服务管理 | `kardianos/service` 可用但只把它当"安装器"；默认装成用户级（LaunchAgent / systemd --user / Windows 登录启动） | 中高 |
| 凭据 | `zalando/go-keyring`；无 Secret Service 的 Linux 回退到 systemd credentials 或 0600 文件（可选 age 加密） | 中高 |
| 跨语言共享逻辑 | 规范 + 一致性测试向量，各端各自实现；不用 gomobile / WASM 共享运行时 | 高 |
| Go 版本 | Go 1.27.x（当前 1.27.5） | 高 |

---

## 1. SQLite

### 1.1 驱动对比

**【事实】各驱动现状**

| 驱动 | 实现方式 | 最新版本 / 日期 | 捆绑 SQLite | 来源 |
|---|---|---|---|---|
| `mattn/go-sqlite3` | cgo，编译 C amalgamation | v1.14.55（12-13，年份未显示；v1.14.54 升到 SQLite 3.55.0） | 3.55.0 | [releases](https://github.com/mattn/go-sqlite3/releases) |
| `modernc.org/sqlite` | C 源码经 ccgo 转译成 Go，无 cgo | v1.64.1（2026-12-02）；近 3 个月 9 个版本 | 3.54.1（v1.61.0，2026-10-21 起） | [versions](https://pkg.go.dev/modernc.org/sqlite?tab=versions)、[CHANGELOG](https://gitlab.com/cznic/sqlite/-/raw/master/CHANGELOG.md) |
| `ncruces/go-sqlite3` | SQLite 的 Wasm 构建；**2026-03 起由 wazero 运行时改为用 wasm2go 把 Wasm 翻译成 Go** | v0.39.0（2026-12-09，升到 SQLite 3.55.0） | 3.55.0 | [repo](https://github.com/ncruces/go-sqlite3)、[releases](https://github.com/ncruces/go-sqlite3/releases) |
| `zombiezen.com/go/sqlite` | 基于 modernc 的非 `database/sql` 接口（crawshaw 的纯 Go 改写） | v1.4.2（2025-05-23，此后无发布） | 跟随 modernc | [releases](https://github.com/zombiezen/go-sqlite/releases) |
| `crawshaw.io/sqlite` | cgo，非 `database/sql` | 最后发布 2020-06-07 | 旧 | [go-sqlite-bench](https://github.com/cvilsmeier/go-sqlite-bench) |

**【事实】功能对比**

| 能力 | mattn | modernc | ncruces |
|---|---|---|---|
| FTS5 | 需 build tag `sqlite_fts5`（[README](https://github.com/mattn/go-sqlite3)） | 文档未明说；业界普遍反映内置（**【未查证】**，用 `PRAGMA compile_options` 实测） | `ext/fts5` 包，需 `fts5.Register`（2026-06 从核心拆出）（[ext](https://github.com/ncruces/go-sqlite3/tree/main/ext)） |
| 用 Go 写 FTS5 tokenizer | 无 Go API（需 C） | **【未查证】** 文档里没找到 | **有**：`RegisterCustom` + `API.CreateTokenizer`（v0.35.4 起）（[pkg](https://pkg.go.dev/github.com/ncruces/go-sqlite3/ext/fts5)） |
| 自定义函数 / 排序规则 | 有（`RegisterFunc` 等） | 有（`RegisterScalarFunction`、`RegisterFunction`、`RegisterCollationUtf8`） | 有 |
| Go 写虚表 | 需 tag `sqlite_vtable` | 有（`vtab` 包） | 有 |
| 在线备份 API | 有 | 有（`Backup` 类型：`Step/Remaining/PageCount/Finish`） | 有 |
| `VACUUM INTO` | 普通 SQL，三者都支持（SQLite ≥ 3.27） | 同左 | 同左 |
| preupdate / commit hook | 需 tag `sqlite_preupdate_hook` | 有（`HookRegisterer`） | 有 |
| 加载 C 动态扩展 | 默认开启 | **【判断】** 不能（纯 Go 没有 dlopen；文档未提及） | 不能加载原生扩展（只能用编进 Wasm 或 Go 写的） |
| 向量 | tag `sqlite_vec1`（官方 vec1，amd64 运行时选 AVX2） | 自带 `vec` 包 = sqlite-vec v0.1.9 的转译版 | `ext/vec1`（官方 vec1） |
| 静态加密 | 无（需换 SQLCipher 分支） | `vfs/xts`：AES-256-XTS，**2026-12-01 才加入**；WAL 下只能单进程 | `vfs/adiantum`、`vfs/xts`；**v0.37.0（2026-11）修过这两个 VFS 在 WAL 下的数据损坏** |
| ICU | tag `sqlite_icu` + 系统 icu4c | 无 | 无（有 Go 写的 `ext/unicode`） |
| 平台 | 有 C 工具链的平台 | linux/darwin/windows(amd64, arm64) 等 20+；windows/386 将弃用 | 同样广；Windows/macOS 默认构建的文件锁与共享内存 WAL 均为完整支持（[matrix](https://github.com/ncruces/go-sqlite3/wiki/Support-matrix)） |
| 特别注意 | 交叉编译要交叉 C 工具链 | go.mod 里 `modernc.org/libc` 的版本必须与它的 go.mod **完全一致** | 每个连接一个 Wasm 沙箱，内存占用更高；VFS 是 Go 重写的 |

**【事实】性能**（[cvilsmeier/go-sqlite-bench](https://github.com/cvilsmeier/go-sqlite-bench)，2026-03-23，Debian amd64，Go 1.26.0，单位 ms，越小越好；作者自己说"不科学、没有明确赢家"）

| 测试 | mattn | modernc | ncruces | zombiezen |
|---|---|---|---|---|
| 单事务插入 100 万行 | 1480 | 2419 | 2719 | 1746 |
| 查询 100 万行 | 871 | 758 | 850 | 263 |
| 复杂 JOIN 查询 | 998 | 1068 | 1263 | 488 |
| 大行（200 KB × 1 万行）查询 | 376 | 1094 | 528 | 952 |
| 8 协程并发读 | 2395 | 2061 | 2355 | 1033 |

modernc 自己的文档给的数字（2026-09，Go 1.27）：相对 C 版 SQLite 的 CPU 时间为 1.3×–2.0×（无索引排序、GROUP BY 最差），并建议用 `SetMaxOpenConns` 限制连接池（[pkg.go.dev](https://pkg.go.dev/modernc.org/sqlite)）。

**【事实】谁在用**

| 项目 | 驱动 | 来源 |
|---|---|---|
| Syncthing 2.x（2025-08 从 LevelDB 迁到 SQLite） | **cgo 构建用 mattn（官方发布的默认），非 cgo 构建用 modernc**：`db_open_cgo.go` 带 `//go:build cgo` 导入 mattn，DSN 选项 `_fk=true&_rt=true&_sync=1&_txlock=immediate`；go.mod 同时依赖 mattn v1.14.53 与 modernc v1.62.0；上层用 `jmoiron/sqlx` | [db_open_cgo.go](https://raw.githubusercontent.com/syncthing/syncthing/main/internal/db/sqlite/db_open_cgo.go)、[go.mod](https://raw.githubusercontent.com/syncthing/syncthing/main/go.mod)、[论坛](https://forum.syncthing.net/t/syncthing-on-sqlite-help-test/23981) |
| PocketBase | modernc v1.60.1（默认，无 cgo），`pocketbase/dbx` 查询构造器 | [go.mod](https://raw.githubusercontent.com/pocketbase/pocketbase/master/go.mod)、[文档](https://pocketbase.io/docs/go-overview) |
| Ollama | mattn v1.14.52（本来就因推理而依赖 cgo） | [go.mod](https://raw.githubusercontent.com/ollama/ollama/main/go.mod) |
| sqlc（工具自身） | v1.31.0 起用 ncruces 做 SQLite 分析器 | [releases](https://github.com/sqlc-dev/sqlc/releases) |
| Tailscale 客户端仓库 | go.mod 里没有 SQLite 驱动 | [go.mod](https://raw.githubusercontent.com/tailscale/tailscale/main/go.mod) |
| Litestream（v0.5.20，12-08） | **【未查证】** 发布页未写驱动 | [releases](https://github.com/benbjohnson/litestream/releases) |
| Gitea、Grafana | **【未查证】** 本次没查到当前状态（`grafana/sqlite` 仓库已于 2025-09-02 归档） | — |

Syncthing 的迁移做法值得直接参考：SQL 文件 `//go:embed`、`schemamigrations` 版本表、迁移在一条固定连接的单个事务里跑并先关外键、跑完 `foreign_key_check`、之后 `VACUUM` + `PRAGMA optimize` + WAL truncate checkpoint；预编译语句缓存（[basedb.go](https://raw.githubusercontent.com/syncthing/syncthing/main/internal/db/sqlite/basedb.go)）。

**【判断】推荐：modernc.org/sqlite**

- 纯 Go → `CGO_ENABLED=0` 交叉编译三平台、静态单二进制，这是"单一二进制守护进程"目标的核心收益。
- 它转译的是 SQLite 自己的 C 代码，**包括 C 写的 VFS（文件锁、WAL 共享内存）**；ncruces 则是用 Go 重写了 VFS。对不可重建的敏感数据，我更信任前者的保真度。
- 维护最活跃，跟进 SQLite 约落后一个小版本（3.54.1 对 3.55.0）。
- 本场景的数据量（每天数十万行文本块）对三个驱动都不构成压力；图像本来就存文件不存 BLOB，避开了 modernc 最慢的"大行读取"。
- 全程走 `database/sql`，驱动选择收敛到一个文件，仿照 Syncthing 留 build tag 切到 mattn 的后路。

**连接模型【判断】**：开两个 `*sql.DB` 指向同一文件——写库 `SetMaxOpenConns(1)` + `BEGIN IMMEDIATE`（`_txlock=immediate`），读库 N 个连接、`query_only`。这是 GRDB `DatabasePool`"单写多读"的等价物，也是 Go 社区的通行做法。每个连接都要设置 `foreign_keys=ON`、`busy_timeout`、`secure_delete=ON`（通过 DSN `_pragma` 或 connector 钩子，不能只对第一个连接执行）。

**风险**

- modernc 是单人主导的项目，转译器 bug 理论上可能造成 C 版没有的问题（v1.56–v1.58 修的是上游 SQLite 自身的 journal 回滚 bug，不是转译问题）。缓解：定期 `quick_check`、保留 `VACUUM INTO` 备份、CI 里同一套存储测试在 mattn 上也跑一遍。
- `modernc.org/libc` 版本必须精确锁定，依赖升级机器人容易把它单独升上去。
- 加密：modernc 的 `vfs/xts` 只有两周历史；ncruces 的同类功能上个月刚修过 WAL 损坏。**【判断】现在不要用驱动层加密**，继续依赖全盘加密 + 文件权限；真需要时 SQLCipher（cgo）是唯一久经考验的，但 Go 绑定分支众多、维护状况不明（[搜索结果](https://github.com/ncruces/go-sqlite3)，**【未查证】** sqlite3mc 没找到 Go 绑定）。
- 自定义 FTS5 tokenizer：若将来需要，只有 ncruces 有现成的 Go API。

### 1.2 CJK 全文检索

| 方案 | 可用性 | 评价 |
|---|---|---|
| `unicode61` | 三个驱动都内置 | 连续汉字整段成一个 token，直接用不可行 |
| `trigram`（内置） | 三个驱动都内置（SQLite ≥ 3.34） | 少于 3 字的查询无法 MATCH，中文两字词是硬伤；索引体积大 |
| ICU | 只有 mattn（tag + 系统 icu4c） | 破坏单二进制 |
| simple / jieba 等 C 扩展 | 只有 mattn 能加载 | 同上，且词典分词结果随版本变 |
| **应用侧预分词（汉字 bigram）+ `unicode61`** | 任何驱动 | 现有 Swift 实现就是这个做法：FTS5 无内容表（`content=''`, `contentless_delete=1`）只存预先切好的 `terms` |
| Go 写 tokenizer | 只有 ncruces | 现在不需要 |

**【判断】** 沿用应用侧 bigram，Go 端零特殊依赖。代价是"切词函数"成为必须跨语言逐字节一致的逻辑（见第 7 节）：Swift 按 Unicode script 分类字符，Go 1.27 的 `unicode` 表是 Unicode 17（[Go 1.27 notes](https://go.dev/doc/go1.27)），两边的表版本不同时边界字符可能分类不同——要么 Go 端全量重建 FTS（无内容表可重建，属于可重建数据），要么用测试向量锁定。**建议迁移时直接重建 FTS**，一劳永逸。

### 1.3 Go 打开 GRDB 创建的数据库

**【事实】**

- GRDB 的迁移记录表是 `CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)`，读取用 `SELECT identifier FROM grdb_migrations`；迁移默认在关闭外键的情况下执行、提交前做外键检查（[DatabaseMigrator.swift](https://raw.githubusercontent.com/groue/GRDB.swift/master/GRDB/Migration/DatabaseMigrator.swift)）。
- 现有库用到的 SQLite 特性（读现有源码所得）：WAL（`DatabasePool`）、`WITHOUT ROWID` 表、FTS5 无内容表 + `contentless_delete=1`（需要 SQLite ≥ 3.43）、`tokenize='unicode61'`、`PRAGMA secure_delete=ON`、`VACUUM INTO`、`wal_checkpoint(TRUNCATE)`、`quick_check`。没有自定义 SQL 函数、排序规则或 tokenizer。这些在三个 Go 驱动捆绑的 SQLite 3.54+ 里都是内置能力。

**【判断】可以无损打开，文件格式本身没有 GRDB 私有成分。需要注意：**

1. **WAL 是文件的持久属性**，Go 打开即处于 WAL；但 `foreign_keys`、`busy_timeout`、`secure_delete`、`synchronous` 都是**每连接**设置，GRDB 默认替你开了外键，Go 必须自己对每个连接设置，否则会静默写入违反外键的数据。
2. **值的编码约定**是最容易出错的地方：GRDB 默认把 `Date` 存成 UTC 文本 `YYYY-MM-DD HH:MM:SS.SSS`、`UUID` 存成 16 字节 BLOB（除非代码里显式用了字符串）、`Bool` 存 0/1、Codable 嵌套类型存 JSON 文本。Go 端要逐表核对实际存储形态（`typeof(col)` 抽样），不要依赖驱动的自动时间解析（各驱动对 `time.Time` 的读写格式不同，modernc 有 `_time_format` 选项）。**建议所有时间列在 Go 端按 `string`/`int64` 显式扫描再自己解析。**
3. **迁移衔接**：Go 的版本表应当把 `grdb_migrations` 里已有的标识当作"基线已应用"——检查标识集合恰好等于预期集合，然后写入自己的版本表；不要删除 `grdb_migrations`（保留回退到 Swift 版本的可能）。标识集合不符时拒绝打开而不是尝试修复。
4. **切换前**：让 Swift 端先 `wal_checkpoint(TRUNCATE)` 并正常退出，再对文件做 `VACUUM INTO` 备份；Go 首次打开先跑 `quick_check` 与 `foreign_key_check`。
5. **两个进程同时打开**（过渡期 Swift 与 Go 并存）：C 版 SQLite 与 modernc/mattn 的文件锁互相兼容；ncruces 默认构建在 macOS 上也兼容，但其 `sqlite3_dotlk` 构建不兼容（[matrix](https://github.com/ncruces/go-sqlite3/wiki/Support-matrix)）。**【判断】** 仍建议过渡期避免双写。
6. FTS 无内容表里存的是 Swift 切出来的 terms，见 1.2——建议重建。

### 1.4 数据访问层与迁移

| 方案 | 特点 | 对"SQL 即契约、精确控制事务"的适配 |
|---|---|---|
| `database/sql` 手写 | 零依赖、完全可控；扫描样板多 | 好，但易错 |
| **sqlc**（v1.31.1，2026-04-22）（[releases](https://github.com/sqlc-dev/sqlc/releases)） | 从 `.sql` 生成类型安全的 Go；生成码就是普通 `database/sql`，事务用 `WithTx(tx)` | **最契合**。**【未查证】** 对 FTS5 虚表 / `MATCH` / `bm25()` 的解析支持本次没查到，按经验这部分需要手写 |
| sqlx（Syncthing 在用 v1.4.0） | 薄封装，结构体扫描、命名参数 | 好；库本身多年少变化 |
| GORM / ent | ORM / 代码生成的图模型 | 不契合：隐藏 SQL、事务与查询形态不直观 |
| bun | 查询构造器 + 轻 ORM | 中等 |
| `pocketbase/dbx` | 查询构造器 | 中等 |

迁移工具：goose（v3.30.2，11-25，年份未显示；活跃）（[releases](https://github.com/pressly/goose/releases)）、golang-migrate、atlas（声明式，偏重）、自写版本表（Syncthing 的做法）。

**【判断】推荐**：sqlc 负责静态查询 + 手写少量动态/FTS 查询；迁移**自写**（嵌入 SQL 文件 + 版本表 + 单事务 + 迁移前 `VACUUM INTO` 备份 + 迁移后 `foreign_key_check`）。理由：迁移对这个项目是安全攸关路径（必须先备份、失败可恢复、要衔接 `grdb_migrations`），这些钩子用现成工具反而要绕；代码量一两百行。若不想自写，goose 作为库嵌入是次选。

---

## 2. 图像：HEIC 及替代格式

### 2.1 Go 生态现状

**【事实】**

| 库 | 能力 | 实现 | 状态 | 来源 |
|---|---|---|---|---|
| `gen2brain/heic` | 仅解码 | Rust 解码器编译为 WASM（wazero），可选 purego 调系统 libheif | **2026-11-26 被作者归档（只读）**，README 指向 `gen2brain/h265` | [repo](https://github.com/gen2brain/heic) |
| `gen2brain/h265` | HEVC/HEIC **解码 + 编码**，纯 Go，无 cgo/WASM | 解码器移植自 Rust 实现，声称在 JCT-VC v1 一致性套件上逐字节一致；编码仅 intra、8–12 bit；有 amd64/arm64 SIMD | 未归档；138 次提交、38 star、无正式发布；MIT；**README 声明不授予任何 HEVC 专利权利** | [repo](https://github.com/gen2brain/h265) |
| `strukturag/libheif-go` | 解码 + 编码（文件名显示有 encoder） | cgo 绑定 libheif | 20 次提交；LGPL-3.0；libheif 主仓库里的旧 Go 封装已弃用 | [repo](https://github.com/strukturag/libheif-go)、[libheif](https://github.com/strukturag/libheif) |
| `gen2brain/avif` | AVIF 解码 + 编码 | libavif/dav1d/aom 的 WASM | **2026-11-26 归档**，指向纯 Go 的 `gav1d` | [repo](https://github.com/gen2brain/avif) |
| `gen2brain/jpegxl` | JXL 解码 + 编码 | libjxl 的 WASM | **2026-11-26 归档**，指向纯 Go 的 `gen2brain/jxl` | [repo](https://github.com/gen2brain/jpegxl) |
| WebP | 解码：`golang.org/x/image/webp`（**【判断】** 仅解码，本次搜索没有相反证据）；纯 Go 有损编码：`deepteams/webp`、`go-images/webp`（v0.2.1，2026-10-25）等，都很年轻；`HugoSmits86/nativewebp` 只有无损 | 纯 Go | — | [搜索](https://pkg.go.dev/github.com/deepteams/webp) |
| JPEG / PNG | 标准库 `image/jpeg`、`image/png` 编解码 | 纯 Go | 极成熟 | — |

libheif 的编解码插件：HEIC 解码 libde265 / ffmpeg，编码 x265（GPL）/ kvazaar（BSD）（[README](https://github.com/strukturag/libheif)）。

**HEVC 专利【事实 + 未查证】**：HEVC 专利池（Access Advance / Via LA）按设备或软件副本"首次销售"收费，主要针对硬件与消费级软件（[Access Advance](https://accessadvance.com/licensing-programs/hevc-advance/)）。开源免费分发的软件编解码器是否需要付费、个人自用是否豁免，本次**没有查到明确的一手说法**。在 Apple 平台用系统 ImageIO / VideoToolbox 编码时，许可由 Apple 覆盖；Host 自带 HEVC 编解码代码则没有这层覆盖。这是法律问题，不是工程问题，需要另行确认。

**各平台原生支持**

| 格式 | Apple | Android | Windows | 浏览器 |
|---|---|---|---|---|
| JPEG | 全 | 全 | 全 | 全 |
| HEIC | 原生编解码（硬件） | **【未查证】** 按经验 Android 9/10+ 多数设备可编解码 | **【未查证】** 按经验需 HEVC 扩展 | 基本只有 Safari |
| WebP | 解码原生；**【未查证】** ImageIO 能否编码（按经验不能，需带 libwebp） | 原生编解码 | 解码 | 全 |
| AVIF | iOS 16 / macOS 13 起原生解码（[9to5mac](https://9to5mac.com/2022/07/15/apple-avif-image-safari-ios-16-macos-13/)）；编码 **【未查证】** | Android 12 起（[Wikipedia](https://en.wikipedia.org/wiki/AVIF)） | 来源互相矛盾（原生 vs 需 AV1 扩展） | 全 |
| JPEG XL | Safari 17 起解码 | **【未查证】** | Windows 11 于 2025-03 加入系统级支持 | Chrome 155 起默认解码（2026-10）；Firefox 157 计划默认开启（[Chrome blog](https://developer.chrome.com/blog/jpeg-xl-in-chrome)） |

### 2.2 推荐

关键观察：**"按访问主体动态遮挡"要求 Host 能解码存储格式，但不要求用同一格式重新编码**——遮挡后的输出可以是任何客户端都能解的格式。

**【判断】推荐方案**

1. **入库不转码**：Host 把客户端上传的字节原样存文件，库里记 content-type、尺寸、哈希。转码是有损且耗 CPU 的，没有理由在 Host 做。
2. **遮挡输出统一用标准库编码 JPEG**（质量 80–85）：纯 Go、零风险、所有客户端和 MCP 消费方都能解。无需遮挡的访问主体直接返回原文件。
3. **Host 必须能解码的格式集合**：JPEG、PNG（标准库）、WebP（x/image）起步即支持；**HEIC 作为条件支持**。
4. **HEIC 的取舍**——三个选项按我的倾向排序：
   - **A. 保留 HEIC（Apple 客户端硬件编码最省电、体积最小），Host 用 `gen2brain/h265` 纯 Go 解码。** 前提是原型阶段通过验证：用现有真实形态的合成样本（ImageIO 产出的 HEIC，含 grid/tile、不同位深）做解码正确性比对 + fuzz + 性能测量。解码放进带超时与内存上限的独立 goroutine/子进程，因为这是在解析外来二进制。
   - **B. 验证不过，或不愿意承担 HEVC 专利不确定性** → 协议层把规范格式改成 **JPEG**（最简单，体积约为 HEIC 的 1.5–2.5 倍，**【判断】** 未测）或 **WebP 有损**（体积居中、无专利，但 Apple 客户端要带 libwebp 软件编码，持续采集场景下耗电高于硬件 HEVC）。
   - **C. cgo + libheif**：功能最全，但引入 LGPL 动态库、破坏纯 Go 交叉编译，与单二进制目标冲突。不推荐。
5. 协议里让图像格式成为每张图的属性而非全局假设，这样非 Apple 客户端（Windows/Android/Linux）可以传 JPEG/WebP，不被 HEIC 绑死。

**不选 AVIF / JPEG XL 作为规范格式**：Go 侧的实现（gav1d、gen2brain/jxl）比 h265 更新、更没经过检验；编码慢；客户端原生编码支持不齐。

**风险**

- `gen2brain/h265` 很年轻（38 star、无发布版本），且同一作者在 2026-11-26 一次性归档了一批相邻仓库——单一维护者风险明显。缓解：vendoring、只用解码路径、保留"解码失败 → 返回占位图并记录"的降级。
- 归档的 `gen2brain/heic`（WASM）不建议作为新依赖。
- 纯 Go HEVC 解码单张截图的耗时没有公开数据，需测量；遮挡输出可按 (图像哈希, 遮挡矩形集合) 缓存。
- 旧库里已有的 HEIC 文件无论选哪条路都要能读，所以 A 的验证工作基本躲不掉——除非迁移时在 macOS 上用现有 Swift 工具批量转码一次。

---

## 3. MCP

**【事实】**

| | 官方 `modelcontextprotocol/go-sdk` | `mark3labs/mcp-go` |
|---|---|---|
| 最新版本 | **v1.9.1**（12-07，标为 Latest）；v1.9.0（11-30）；v1.7.0 在 pkg.go.dev 的日期为 2026-07-27 | **v1.9.0**（12-11）；近两个月发了 5 个小版本 |
| 稳定性 | v1.0.0 起承诺不做破坏性 API 变更 | 已过 v1（本次未确认 v1.0 的日期） |
| 传输 | stdio（`StdioTransport` / `CommandTransport`）、Streamable HTTP（服务端 + 客户端）、SSE 客户端 | stdio、SSE、Streamable HTTP、进程内 |
| 协议版本 | v1.7.0 起完整支持 **2026-07-28**；Streamable HTTP 仅在 `Stateless = true` 时接受 2026-07-28，否则协商回 2025-11-25 | 发布说明未列出具体修订号 |
| 授权 | 含 OAuth 客户端/资源服务器相关实现；v1.8–v1.9 做了大量加固（资源耗尽上限、同源重定向、发现元数据校验） | 有 OAuth 相关修复（token 刷新等） |
| 来源 | [releases](https://github.com/modelcontextprotocol/go-sdk/releases) | [releases](https://github.com/mark3labs/mcp-go/releases) |

**规范现状【事实】**：当前修订 **2026-07-28**（[versioning](https://modelcontextprotocol.io/specification/versioning)）。相对 2025-11-25 的主要变化（[changelog](https://modelcontextprotocol.io/specification/2026-07-28/changelog)）：

- **无状态化**：取消 `initialize` 握手与 `Mcp-Session-Id`；每个请求在 `_meta` 里自带协议版本与客户端能力；新增必须实现的 `server/discover`。
- 服务端主动请求（sampling、elicitation、roots）改为"多轮往返"（返回 `input_required`，客户端带着答案重试）。
- 用 `subscriptions/listen` 取代 HTTP GET 流与 resources subscribe；取消 SSE 断点续传。
- **Roots、Sampling、Logging 被标为弃用**；HTTP+SSE 旧传输弃用。
- `tools/list` 应按确定顺序返回（利于提示词缓存）；列表类结果要带 `ttlMs` / `cacheScope`。

**授权【事实】**（[authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)）：授权是**可选**的。HTTP 传输若做授权，应遵循 OAuth 2.1 子集：MCP server 作为资源服务器必须实现 RFC 9728 受保护资源元数据，客户端用 RFC 8707 resource 参数、PKCE、RFC 9207 `iss` 校验；客户端注册首选 Client ID Metadata Documents，**动态客户端注册（RFC 7591）已弃用**。**stdio 传输不应使用这套流程，而是从环境获取凭据。**

**【判断】推荐**

- 用**官方 SDK**：有 v1 兼容承诺、紧跟规范（发布日比规范生效日还早一天）、由 Go 团队参与维护，安全加固积极。mcp-go 功能不差，但对一个要长期维护的敏感数据服务，官方实现的规范一致性更重要。
- **常驻 Host 同时支持两种接入：**
  1. **Streamable HTTP**：Host 在回环地址（或 Unix socket）上挂 SDK 的 Streamable HTTP handler，开无状态模式。只读工具集天然适合无状态。
  2. **stdio**：外部 Agent 以 stdio 启动的是**同一个二进制的子命令**（例如 `host mcp`），它不打开数据库，只做 JSON-RPC 帧的转发：stdin/stdout ↔ 本地 Host 的 HTTP 端点。2026-07-28 的无状态模型让这个代理几乎只是逐请求转发，不需要维护会话。绝不能让 stdio 子进程直接开数据库——那会绕过"访问权限由后端执行"并引入第二个写者。
- **本地认证**：规范不要求本地做 OAuth。建议：回环端点要求 bearer token（每个访问主体一个，Host 签发并可吊销，token 决定可见的隐私等级）；stdio 代理从环境变量/凭据存储读 token，符合规范对 stdio 的要求。校验 `Origin`/`Host` 头防 DNS rebinding（mcp-go v1.6.0 为此专门加了 `WithAllowedHosts`，说明这是真实攻击面）。
- **Claude Code 子进程回调 Host 工具**：启动 CLI 时用 MCP 配置指向 Host 的 HTTP 端点并带一次性、仅限本次运行的 token（对应"记忆生成引擎"这个访问主体）。**【事实】** CLI 的 `--bare` 模式不会自动发现 MCP 配置，也不读 OAuth 凭据与钥匙串（[headless 文档](https://code.claude.com/docs/en/headless)）——用订阅登录态时不能开 bare，需要显式传 MCP 配置并注意它会加载用户自己的 hooks/skills。

**风险**

- 规范一年内发生了一次根本性变化（有状态 → 无状态），且弃用了三项特性；外部 Agent 客户端升级节奏不一，Host 需要同时接受 2025-11-25 与 2026-07-28（官方 SDK 的"仅 Stateless 模式接受新版本"这条限制要在原型里确认行为）。
- 若未来要远程访问（非回环），就必须上完整的 OAuth 资源服务器 + 外部授权服务器，对单用户应用很重。**【判断】** 用组网工具（如 Tailscale）解决远程访问，不要自己暴露公网端点。

---

## 4. LLM 调用、本地推理与向量检索

### 4.1 官方 SDK

**【事实】**

| SDK | 最新版本 | 模块路径 | 备注 | 来源 |
|---|---|---|---|---|
| `anthropic-sdk-go` | v2.22.0（12-14；README 的 `go get` 片段同为 v2.22.0） | `github.com/anthropics/anthropic-sdk-go/v2`，要求 Go 1.25+ | 近期发布说明涉及：流空闲 5 分钟超时（`WithStreamIdleTimeout`）、工具调用并发上限、敏感字段在 `fmt`/`slog` 中打印为 `REDACTED`、Bedrock/Vertex。**v2 内的小版本仍出现过破坏性改动**（如 v2.17.0 重命名 beta 字段） | [releases](https://github.com/anthropics/anthropic-sdk-go/releases)、[README](https://raw.githubusercontent.com/anthropics/anthropic-sdk-go/main/README.md) |
| `openai-go` | v4.8.0（12-14）；12 月 8–14 日一周 5 个版本 | `github.com/openai/openai-go/v4` | Responses API、SSE 流、函数工具构造器、结构化输出解码 | [releases](https://github.com/openai/openai-go/releases) |

**【未查证】** 两个 SDK 的 README 都没有直接展开提示词缓存的用法（Anthropic 的 README 只链接到平台文档）。按 API 设计，Anthropic 的 `cache_control` 是请求体字段，SDK 作为 API 的类型映射应当支持；OpenAI 侧缓存是自动的。落地前需对照 API 文档确认字段名。

**【判断】**

- 两个 SDK 都用，但**包在自己的 Provider 接口后面**（消息、工具定义、流事件、用量/缓存命中统计用自己的类型），因为两者发版极快（周更）且有破坏性改动，不能让它们的类型扩散到 Agent 循环里。
- "OpenAI 兼容"端点（本地服务、第三方网关）用 `openai-go` 改 base URL，但只依赖 **Chat Completions** 这个最大公约数；Responses API 只对 OpenAI 自家启用。
- **ChatGPT 订阅**：**【事实】** OpenAI 文档给出"Sign in with ChatGPT"（订阅额度）与 API key 两条认证路径，并建议自动化场景用 API key；ChatGPT 登录下的使用受 ChatGPT 条款约束（[auth 文档](https://developers.openai.com/codex/auth)）。**【未查证】** 第三方程序经 `codex exec` / app-server 使用订阅额度是否被条款允许，本次没有查到明确说法。**【判断】** 与 Claude Code 一样按"调用官方 CLI 子进程"处理最稳妥，不要自己实现订阅的 OAuth 令牌流。
- Agent 工具循环自己写（几百行），不引入 Agent 框架：需要对每一步的提示词增长、缓存断点、写入校验有完全控制。

### 4.2 本地模型：从 Go 调用的方式

**【事实】**

| 方案 | 现状 | 来源 |
|---|---|---|
| **Ollama** | **已支持 MLX**：v0.19（2026-03-30）以预览形式把 Apple Silicon 后端建在 MLX 上（当时要求 >32 GB 内存、只加速个别模型）；据第三方文章 v0.30.0（2026-05-13）转正并保留 llama.cpp 作为补充。当前 v0.40.22（12-05）：MLX 运行器把不活跃会话的缓存落盘并恢复、支持 stop 序列；同一版本线里同时在升级 llama.cpp。只有 safetensors 格式的模型走 MLX，GGUF 仍走 llama.cpp。Ollama 自己的 go.mod：Go 1.26、gin、mattn sqlite | [blog](https://ollama.com/blog/mlx)、[releases](https://github.com/ollama/ollama/releases)、[9to5mac](https://9to5mac.com/2026/03/31/ollama-adopts-mlx-for-faster-ai-performance-on-apple-silicon-macs/) |
| **llama.cpp `llama-server`** | OpenAI 兼容的 chat / responses / embeddings、rerank；Anthropic Messages 兼容；多模态（mmproj，标注为实验性）；工具调用（Jinja 模板默认开启）；提示词缓存默认开启（`cache_prompt`、`--cache-reuse`、`--cache-ram`、slot 落盘）；并行解码；router 多模型模式；embedding 池化可选 mean/cls/last | [server README](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md) |
| **LM Studio** | 0.4.0（2026-01-28）推出无界面守护进程 **llmster**（`lms daemon up`、`lms server start`），三平台；JIT 加载与空闲自动卸载。当时 MLX 引擎尚不支持并行请求（llama.cpp 引擎支持）。闭源 | [headless 文档](https://lmstudio.ai/docs/developer/core/headless)、[0.4.0](https://lmstudio.ai/blog/0.4.0) |
| **`mlx_lm.server`**（Python） | OpenAI 风格 chat completions；**文档明确写"不建议用于生产"**（只有基本安全检查）；另有实验性的 `server_v2`（OpenAI + Anthropic 兼容） | [SERVER.md](https://github.com/ml-explore/mlx-lm/blob/main/mlx_lm/SERVER.md) |
| **Swift 侧 OpenAI 兼容服务** | 没有官方的；社区有 `Defilan/mlx-server`（mlx-swift-lm 之上的薄 HTTP 层，自称 llama-server 的替代）、`SharpAI/SwiftLM`（约 300 star）、`PicoMLX/MLXKit`（自述未达生产可用）等，都是小项目 | [搜索结果](https://github.com/Defilan/mlx-server) |
| **vLLM** | Linux + NVIDIA，OpenAI 兼容 | **【未查证】** 本次未单独核实版本 |

**MLX vs llama.cpp 的公开数据【事实，但来源多为厂商自测与博客】**

- Ollama 自测（M5 Max，Qwen3.5-35B-A3B，2026-03-29）：切到 MLX 后 prefill 1154 → 1810 tok/s，decode 58 → 112 tok/s（[blog](https://ollama.com/blog/mlx)）。
- 第三方汇总：1–7B 小模型两者大致持平，14B 以上 MLX 领先；有文章称上下文超过约 3–4 万 token 时 llama.cpp 的 prefill 反超（[汇总](https://www.local-llm.net/compare/llama-cpp-vs-mlx/)，二手来源）。
- 学术对比见 arXiv [2511.05502](https://arxiv.org/abs/2511.05502)（本次没读到具体数字）。
- **【未查证】** 没有找到针对 Gemma 4 的 MLX 对 llama.cpp 提示词处理对比，也没有找到视觉输入、工具调用模板正确性、KV 缓存复用方面的系统性对比。这些必须用现有评测集自测。

**"推理作为独立本地服务"的先例【事实，粒度有限】**：Open WebUI 自动发现本机 Ollama 并支持任何 OpenAI 兼容后端；AnythingLLM 自述是"应用层而非推理引擎"，把 Ollama 等当作可选 provider；Screenpipe 文档里把 Ollama 列为可选 AI 后端（[Screenpipe](https://docs.screenpi.pe/ollama)、[AnythingLLM](https://github.com/mintplex-labs/anything-llm)）。**【未查证】** Jan、Msty、Khoj 是否自带并拉起 llama.cpp 子进程，本次没有读到源码级证据。

**【判断】推荐**

- **Host 不内嵌推理。** Go 没有成熟的 MLX 绑定；内嵌 llama.cpp 意味着 cgo + 每平台 GPU 后端，直接抵消选 Go 的理由。Host 只认一个抽象：**"一个 OpenAI 兼容的 base URL + 模型名 + 能力声明（视觉 / 工具 / embedding）"**。
- 默认文档化三种本地后端：**Ollama**（跨平台、自带服务安装与模型管理、Apple Silicon 上已是 MLX）、**llama-server**（最透明、缓存与并发控制最细、能做 embedding 与 rerank）、**LM Studio llmster**（闭源但省事）。
- **现有的 Swift + mlx-swift-lm 推理层不要丢**：把它包成一个只在 macOS 上存在的小型 OpenAI 兼容 sidecar（或继续放在 macOS 客户端进程里对 Host 暴露），这样已经验证过的模型加载、视觉预处理、提示词缓存行为可以原样保留，Host 侧无感。这比切到 Ollama 的 MLX 运行器风险小——后者对 Gemma 4 / Qwen 3.5 的视觉与工具调用质量需要重新评测。
- Embedding（Qwen3-Embedding）同理走 `/v1/embeddings`；注意池化方式（last-token）与归一化要和现有实现一致，否则旧向量全部作废（向量属于可重建数据，重建即可，但要有版本标记）。

**风险**

- 各后端的聊天模板、工具调用解析、图像 token 预算、思考内容处理都不一样，"OpenAI 兼容"只是线格式兼容。需要一套**按后端运行的一致性评测**，并把（后端, 版本, 模型）记入每次生成的诊断信息。
- sidecar 生命周期：谁启动、何时卸载模型、内存压力、崩溃恢复、端口冲突、回环端口的访问控制（本机其他进程可调用）。
- Ollama 版本节奏极快（一周多个版本），行为会漂移。
- 提示词缓存复用在 HTTP 边界上是"尽力而为"：要保证每步请求的前缀稳定，并从响应的用量字段确认命中。

### 4.3 向量检索

**【事实】**

| 方案 | 现状 | 在各驱动下 |
|---|---|---|
| **sqlite-vec**（asg017） | 稳定版 v0.1.9（03-31）；v0.1.10-alpha.4（05-18）加入 rescore / IVF（实验）/ DiskANN；**自述 pre-v1，会有破坏性变更**；之后约 7 个月没有新发布；主要赞助方 Mozilla | modernc：自带 `vec` 包（v0.1.9 转译版）；mattn：官方 cgo 绑定；ncruces：不再提供（改为 vec1）。[repo](https://github.com/asg017/sqlite-vec)、[releases](https://github.com/asg017/sqlite-vec/releases) |
| **vec1**（SQLite 官方团队） | sqlite.org 上的近似最近邻扩展；2026 年中为 0.7 版，**未见 1.0 公告** | mattn：tag `sqlite_vec1`；ncruces：`ext/vec1`；modernc：未见。[文档](https://sqlite.org/vec1/doc/trunk/doc/vec1.md)、[论坛](https://sqlite.org/forum/forumpost/9fea7e0fbb6ddd2f) |
| **chromem-go** | 纯 Go、内存 + 可选落盘、只有穷举搜索；自测 10 万文档约 40 ms（2024-03，i5-1135G7）；beta | 独立于 SQLite。[repo](https://github.com/philippgille/chromem-go) |
| 纯 Go 暴力检索 | 自写 | 向量存 SQLite BLOB，启动时载入内存 |
| HNSW 库 | **【未查证】** 本次未调研具体库 | — |

**【判断】**

- 规模估算：30 万条 × 1024 维 float32 ≈ 1.2 GB 内存，单次查询约 3 亿次乘加——纯 Go 标量循环单核大约 0.1–0.3 秒，多核并行可到几十毫秒量级（**估算，未测**；Go 1.27 的 `simd` 包仍是实验性的）。可行，但内存代价不小。
- 降本手段：Qwen3-Embedding 支持截断维度（MRL）时降到 256–512 维；或 int8 量化（内存 ÷4）+ 对前 K 个候选用原始向量重排；再或者先用 FTS / 时间 / 类别过滤缩小候选集再算距离。
- **推荐起步方案：向量存主库 BLOB（带模型与版本标识），Go 进程内暴力检索 + 上述降本手段。** 零额外依赖，结果精确，符合"可重建数据不得成为唯一来源"。量上去后再换 ANN：届时 vec1 大概率已稳定，而它在 modernc 下是否可用要到时再看——这是选 modernc 的一个已知代价。
- 不建议现在把 sqlite-vec 的虚表写进持久 schema：它 pre-v1 且发布停滞。

---

## 5. Go 守护进程工程实践

### 5.1 服务安装与管理

**【事实】**

- `kardianos/service`：支持 Windows 服务、Linux（systemd / Upstart / SysV 等）、macOS launchd；最近提交 2026-08-29、2026-07-06，此前一批在 2025-07-14；139 个未关 issue；已知限制：Linux 与 launchd 下 `Dependencies` 字段未实现、macOS 以 UserService 运行时交互式检测不准（[repo](https://github.com/kardianos/service)、[commits](https://github.com/kardianos/service/commits/master)）。**维护是低频但未停。**
- **Tailscale**：macOS 的开源 `tailscaled` 用 `sudo tailscaled install-system-daemon` 把二进制拷到 `/usr/local/bin` 并装 `/Library/LaunchDaemons/com.tailscale.tailscaled.plist`；Windows 上是名为 "Tailscale" 的 Windows 服务；它的 go.mod 里**没有** kardianos/service，也没有 viper/koanf、cron 库（配置用 `peterbourgon/ff`）（[wiki](https://www.github.com/tailscale/tailscale/wiki/Tailscaled-on-macOS)、[go.mod](https://raw.githubusercontent.com/tailscale/tailscale/main/go.mod)）。
- **Syncthing**：官方文档对几乎所有终端用户场景推荐**登录时启动**——Windows 用任务计划或启动文件夹（服务方式仅建议无人值守服务器，并警告安全含义）；macOS 用 `~/Library/LaunchAgents`；Linux 桌面用 systemd **user** 服务，服务器用 `syncthing@user.service`（[autostart 文档](https://docs.syncthing.net/users/autostart.html)）。
- **Ollama**：Linux 安装脚本建专用用户并装系统级 `ollama.service`；macOS / Windows 是菜单栏/托盘应用随登录启动（[linux 文档](https://docs.ollama.com/linux)）。

**【判断】推荐**

- 这是**单用户、访问用户私有数据**的进程，应当以**用户身份**运行：macOS **LaunchAgent**（不是 LaunchDaemon——后者以 root 在登录前运行，拿不到用户钥匙串，也不该碰用户数据）；Linux 桌面 **systemd --user**（配 `loginctl enable-linger` 可在未登录时运行），无桌面服务器用带 `User=` 的系统单元；Windows 用**登录时的任务计划**而非 Windows 服务（服务默认在 Session 0 / LocalSystem，凭据管理器与用户目录都不对）。Syncthing 的文档与此一致。
- macOS 上若 Host 随一个 .app 分发，由 Swift 客户端用 `SMAppService` 注册 LaunchAgent 更符合系统习惯（用户能在"登录项"里看到并关闭）；纯 CLI 分发（Homebrew）则由 `host service install` 写 plist。**【未查证】** `SMAppService` 的细节本次未查文档。
- `kardianos/service` 可以用，但建议**只用它做 install/uninstall/start/stop 与 Windows 服务控制握手**；plist 与 unit 文件内容自己掌握（它的模板选项有限）。只支持三个平台、每个平台一种模式的话，自写三份安装逻辑也就两三百行，Tailscale 就是自写的。

### 5.2 项目结构

**【事实】** 官方指南（[Organizing a Go module](https://go.dev/doc/modules/layout)）对服务端项目的建议：服务逻辑放 `internal/`，所有命令放 `cmd/`，其他非 Go 目录并列；"尽量把包放进 internal"。Syncthing 的存储层位于 `internal/db/sqlite`。

**【判断】** `golang-standards/project-layout` 不是官方标准（Go 团队成员公开表示过异议，**本次未重新查证链接**），其中的 `pkg/` 目录对不对外提供库的应用没有意义。建议：

```
cmd/host/            main：解析参数、装配依赖、信号处理
internal/store/      SQLite：迁移、查询（sqlc 生成码）、访问主体与权限
internal/ingest/     接收上传、脱敏校验、去重入库
internal/memory/     记忆生成 Agent 循环、工具、写入校验
internal/llm/        Provider 接口与各实现（anthropic / openai-compat / cli 子进程）
internal/mcpserver/  对外只读 MCP
internal/api/        查询/检索 HTTP API
internal/jobs/       调度：保留清理、导出、生成
internal/privacy/    L4 规则检测、遮挡
internal/platform/   服务安装、凭据存储、路径（按 GOOS 分文件）
```

包按职责而非按技术分层命名；依赖方向单向（`store` 不依赖上层）；接口定义在使用方。

### 5.3 并发与后台任务

**【事实】** robfig/cron 的 README 仍指向 2019 年的 v3.0.0，最后推送约 2024-07，有分叉称其自 2020 年起无人维护；gocron v2 在用（第三方页面显示 v2.19.1，**日期未查证**）；goqite 是基于 SQLite（也支持 Postgres）的持久消息队列（[robfig/cron](https://github.com/robfig/cron)、[gocron](https://pkg.go.dev/github.com/go-co-op/gocron/v2)、[goqite](https://pkg.go.dev/maragu.dev/goqite)）。Tailscale、PocketBase、Syncthing 的 go.mod 里都没有 cron 库。

**【判断】**

- 生命周期：`main` 里 `signal.NotifyContext` 得到根 context → `errgroup.WithContext` 启动各长期组件（HTTP、调度器、生成器）→ 任一组件返回错误或收到信号即整体取消 → 带超时的优雅关闭（先停接收，再等在途写事务，最后 `wal_checkpoint(TRUNCATE)` 并关库）。Windows 上还要处理服务控制管理器的停止通知。
- 调度：只有三四个周期任务，**自写基于 `time.Timer` 的小调度器**（下次运行时间持久化在库里，启动时补跑错过的）比引入 cron 库更清楚，也便于用 `testing/synctest` 测。需要 cron 表达式再考虑 gocron v2。
- **不需要独立的持久化任务队列。** 现有设计已经是"状态在主库里、增量处理、可重入"——任务状态就是数据本身的状态（哪些观察还没生成活动）。goqite / backlite 解决的是通用异步任务，这里引入等于多一套真相。river 需要 Postgres，不考虑。
- 有界并发：入库管道用带容量的 channel + 固定 worker 数；队列满时对客户端返回 429/背压而不是无限缓冲。记忆生成同一时刻只跑一个（单写者 + GPU 独占）。
- 每个外部调用（模型、子进程）都要有 context 超时；子进程用 `exec.CommandContext` + 进程组清理（Windows 用 Job Object）。

### 5.4 配置

**【事实】** koanf v2 最新见到 v2.3.6（**日期未查证**）；Tailscale 用 `peterbourgon/ff`；Ollama 依赖里有 `pelletier/go-toml/v2`。

**【判断】** 标准库 `flag` + 环境变量 + 一个 TOML 文件（`pelletier/go-toml/v2`）解到一个带校验的结构体就够了。viper 依赖树大、全局状态多；koanf 更干净但本项目用不到它的多来源合并。用户可改的设置（保留期限、模型选择）本来就在数据库/界面里，配置文件只放启动参数（数据目录、监听地址）。热加载只对极少数项有意义：用显式的"重新加载"API 或 SIGHUP 原子替换配置指针，不做文件监听。

### 5.5 日志与可观测性

**【事实】** Go 1.27 把 goroutine 泄漏 profile 转正，位于 `/debug/pprof/goroutineleak`（[Go 1.27 notes](https://go.dev/doc/go1.27)）。Anthropic SDK 已让敏感字段在 `fmt`/`slog` 里打印为 `REDACTED`（v2.19.0）。

**【判断】**

- `log/slog` 足够。脱敏分两层：（1）类型层——凡是可能携带用户内容的类型实现 `slog.LogValuer`，默认只输出长度/哈希/ID；（2）Handler 层——包一层按键名白名单放行的 Handler 兜底。日志里永远只记 ID 与计数，不记文本内容，这与"不得将敏感内容写入普通应用日志"直接对应。日志自己做滚动与上限（守护进程在 macOS/Windows 上没有 journald）。
- 指标：`expvar` 或一个只在回环上的 `/debug` 端点（队列深度、入库延迟、最近一次生成耗时、库大小）+ `net/http/pprof` 按需开启。**不需要** Prometheus client 与 OpenTelemetry——没有采集端，徒增依赖。生成运行的诊断继续记在主库里。
- pprof 端点必须只绑回环并受同一 token 保护（堆转储里有用户数据）。

### 5.6 测试

**【事实】** `testing/synctest`：`Test` 自 Go 1.25 起可用，`Sleep` 是 1.27 新增；bubble 内使用假时钟；对 mutex、真实网络 I/O、系统调用的阻塞**不算**"持久阻塞"，真实回环连接会让 bubble 无法空闲；Go 1.27 的 `httptest.NewTestServer` 使用与 synctest 兼容的内存网络（[synctest](https://pkg.go.dev/testing/synctest)、[Go 1.27 notes](https://go.dev/doc/go1.27)）。

**【判断】**

- 表驱动 + 子测试；存储层测试用真实 SQLite 临时文件（不要 mock 数据库）；`-race` 作为 CI 默认。
- `synctest` 用于调度器、超时、重试、保留清理这类依赖时间的逻辑——注意 SQLite 调用是系统调用，会让 bubble 不空闲，所以时间逻辑要能脱离真实数据库测试（接口隔离）。
- golden files：Markdown 导出、提示词渲染、MCP 工具输出。
- fuzz：上传协议解析、图像解码入口、L4 规则与 bigram 切词（配合第 7 节的测试向量）。
- 属性测试（`pgregory.net/rapid`，**版本未查证**）：适合"脱敏后不含原凭据""迁移前后行数与外键不变"这类不变量。
- `httptest` 起假的 OpenAI 兼容 / Anthropic 服务端回放录制的响应，测 Agent 循环与模型失败恢复。
- **不需要 testcontainers**：没有外部服务依赖。
- 恢复测试：写事务中途 kill 进程后重开、迁移中断后恢复备份、模型端口不可达时入库不受影响。

### 5.7 构建与发布

**【事实】**

- GoReleaser 最新稳定版 v2.20.6（12-10）。macOS 签名公证两种模式：**跨平台模式**内置 anchore/quill，可在任何系统上对裸二进制与通用二进制签名并公证，需要 .p12 证书 + App Store Connect .p8 密钥，**不能用于 .app 包**；**原生模式**（codesign + notarytool，支持 .app / DMG / pkg）**仅限 GoReleaser Pro**（[notarize 文档](https://goreleaser.com/customization/notarize/)、[releases](https://github.com/goreleaser/goreleaser/releases)）。
- 自更新：`creativeprojects/go-selfupdate` 支持 GitHub/Gitea/GitLab 发布源，内置 sha256 校验与 ECDSA 签名验证（[repo](https://www.github.com/creativeprojects/go-selfupdate)）；`golang.org/x/crypto/openpgp` 无人维护且有无修复版本的公告，别用 OpenPGP 验签。**【未查证】** `minio/selfupdate` 的维护状况、各库最新版本号。
- Tailscale：自动更新在管理后台或逐设备开启，发布后观察数天再对自动更新放量；Linux 上走包管理器或 `tailscale update`；Mac App Store 版由商店更新。Ollama：macOS / Windows 自动下载更新、用户点"重启以更新"；Linux 无自动更新，重跑安装脚本（[Tailscale 文档](https://tailscale.com/docs/features/client/update)、[Ollama FAQ](https://docs.ollama.com/faq)）。**【未查证】** Syncthing 自动升级的签名机制细节。

**【判断】**

- 纯 Go（modernc + 纯 Go 图像路径）→ 一台机器 `GOOS/GOARCH` 矩阵交叉编译全部目标，GoReleaser 开源版 + quill 就能在 Linux CI 上完成 macOS 裸二进制的签名公证。一旦引入 cgo（mattn、libheif），就需要每平台的 C 工具链或 zig cc，macOS 目标基本只能在 macOS 上构建——这是坚持纯 Go 的主要工程理由。
- 若 Host 嵌在 macOS .app 里分发，签名公证走现有 Swift 应用的流程即可，GoReleaser 只负责产出二进制。
- Windows：未签名的后台常驻程序会被 SmartScreen / 杀软拦，需要代码签名证书。**【未查证】** 2026 年的证书获取方式（如 Azure Trusted Signing 的个人可用性）。
- Homebrew：沿用现有 tap；**【未查证】** GoReleaser 对 formula 与 cask 的当前取舍。
- 自更新：macOS 走 Homebrew / 应用自身的更新；Linux 走包或安装脚本；Windows 才真正需要自更新。若做，要求：**独立于 TLS 的签名验证**（ed25519/ECDSA，公钥编进二进制）、原子替换、失败回滚、更新前做数据库备份（因为可能带迁移）。对敏感数据应用，宁可"提示有新版本"也不要静默自动更新。

### 5.8 Go 版本

**【事实】**（[release history](https://go.dev/doc/devel/release)、[Go 1.27 notes](https://go.dev/doc/go1.27)、[Go 1.26 notes](https://go.dev/doc/go1.26)）

- 当前稳定版 **Go 1.27.5**（2026-12-08）；Go 1.27.0 发布于 2026-08-19；Go 1.26.0 于 2026-02-10；1.25 线最后更新是 2026-08-19 的 1.25.14（按"支持最近两个大版本"的政策已不在支持范围）。
- Go 1.27 值得用的：`encoding/json/v2` 与 `jsontext` 成为正式包，旧 `encoding/json` 改由 v2 实现、反序列化明显变快（v2 默认拒绝非法 UTF-8 与重复键——对校验模型输出有用）；标准库新增 `uuid` 包；泛型方法；goroutine 泄漏 profile 转正；`synctest.Sleep`；`httptest.NewTestServer` 内存网络；`database/sql` 的 `ConvertAssign` 与 `RowsColumnScanner`；macOS 最低要求 13；`unicode` 升到 Unicode 17。
- Go 1.26：Green Tea GC 默认开启；`new(expr)`；`go fix` 重写为一组 modernizer；实验性的 `runtime/secret`（用后清零敏感内存）与 `simd/archsimd`。
- Go 1.25：`testing/synctest` 转正。

**【判断】** 直接以 Go 1.27 为基线（`go 1.27` 指令）。依赖方面：anthropic-sdk-go 要求 1.25+、modernc v1.60+ 要求 1.26+，都满足。`runtime/secret` 仍是实验性的，不要依赖。

---

## 6. 凭据安全存储

**【事实】**

| 库 | 现状 | 来源 |
|---|---|---|
| `zalando/go-keyring` | **v0.2.9（12-14，标为 Latest）**：新增 `ListUsers`、macOS 上拒绝会被 `security -i` 拆分的 `Set`、Windows 解码 UTF-16 密文；v0.2.7/0.2.8 在 03 月。后端：macOS 调 `/usr/bin/security`、Windows 凭据管理器、Linux/BSD Secret Service（D-Bus） | [releases](https://github.com/zalando/go-keyring/releases) |
| `99designs/keyring` | 最后发布 v1.2.2（2022-12-19），事实上停滞 | [pkg.go.dev](https://pkg.go.dev/github.com/99designs/keyring) |
| `byteness/keyring` | 99designs 的分叉（源自 aws-vault），v1.11.0（2026-06-11），自述"副业、尽力维护" | [pkg.go.dev](https://pkg.go.dev/github.com/byteness/keyring) |
| `lox/keyring` | 原作者的新分叉（2026-07-01 有发布），API 不兼容 | [pkg.go.dev](https://pkg.go.dev/github.com/lox/keyring) |
| systemd credentials | `systemd-creds encrypt` + 单元里的 `LoadCredentialEncrypted=`；密钥为 `/var/lib/systemd/credential.secret`（仅 root 可读）和/或 TPM2，AES-256-GCM；systemd 256 起支持按用户绑定（`--user`） | [man](https://man7.org/linux/man-pages/man1/systemd-creds.1.html)、[ArchWiki](https://wiki.archlinux.org/title/Systemd-creds) |

**【判断】推荐**

- **主路径：`zalando/go-keyring`**，包在自己的 `SecretStore` 接口后（Get/Set/Delete），纯 Go、无 cgo、维护正常。
- macOS 注意两点：（1）它通过 `security` 命令行工具读写钥匙串，条目的访问控制挂在 `security` 工具上而不是你的二进制上——同一用户下任何进程都能用 `security` 读出来，保护强度**低于**现有 Swift 实现直接用 Keychain API + 代码签名访问组；（2）Host 必须跑在用户会话里（LaunchAgent）才能访问登录钥匙串。若想保持原有强度，可以让 macOS 的 Swift 客户端继续持有钥匙串条目，在 Host 启动时经本地通道注入——**这是一个需要决策的取舍**。
- **无 Secret Service 的 Linux 回退（按优先顺序）：**
  1. systemd 管理的部署：`LoadCredentialEncrypted=`，进程从 `$CREDENTIALS_DIRECTORY` 读文件。代价：密钥绑定机器（TPM/主机密钥），迁移或重装后不可恢复——API key 可重新填，所以可接受。
  2. 通用回退：数据目录下 0600 权限的密钥文件，明确告知用户"此环境下凭据以文件权限保护"。可选用 **age**（`filippo.io/age`，**版本未查证**）以口令加密，但无人值守启动时口令从哪来的问题无解，实际多数情况退化为 0600 明文——不要用"加密文件"的名义给出虚假的安全感。
  3. 环境变量注入（容器场景）。
- 99designs/keyring 自带加密文件后端，但主仓库停滞、分叉各自为政，不建议为了这个后端引入。
- 凭据永远不进数据库、不进日志、不进导出；内存里用完即弃（Go 无法保证清零，`runtime/secret` 尚在实验）。

---

## 7. 跨语言共享确定性逻辑（脱敏 / L4 规则）

**【事实】**

- **gomobile**：仓库仍在更新（最近数月的提交包括"从 NDK 取默认 Android API level""直接调用 NDK Clang""gobind 支持 source overlay"，以及例行依赖升级）；`-target ios` 生成同时含 ios 与 iossimulator 的 XCFramework，且必须在装有 Xcode 的 macOS 上运行；历史上多次在 Xcode 升级后出现 xcframework 不兼容（如 Xcode 15.3，[issue 66500](https://golang.org/issue/66500)）（[commit log](https://go.googlesource.com/mobile/+log/refs/heads/master)、[Go Wiki: Mobile](https://go.dev/wiki/Mobile)）。
- **wazero**：见到的最新版本为 v1.12.0（**日期未查证**）。值得注意的旁证：ncruces/go-sqlite3 在 2026-03 从 wazero 运行时改为 wasm2go 静态翻译，gen2brain 的图像库也都加了 `wasm2go` 构建选项。
- **【未查证】** TinyGo 当前对 `regexp`、反射等的支持限制；c-shared 在各平台的现状本次未专门查。

**方案对比【判断】**

| 方案 | 优点 | 缺点 |
|---|---|---|
| gomobile bind（Go → iOS/Android 库） | 一份实现 | 每个进程嵌入一个 Go 运行时（体积数 MB、独立 GC 与线程）；绑定只支持有限的类型；随 Xcode/NDK 升级反复出问题；在 Swift 感知管线的热路径上跨语言调用；Windows/Linux 桌面客户端覆盖不到 |
| Go → WASM，各端用 WASM 运行时执行 | 真正的单一实现、沙箱化 | 标准 Go 编出的 wasm 体积大、启动慢；TinyGo 有语言/库限制；iOS 上需要解释型运行时（不允许 JIT），正则密集的规则会慢；Swift 侧要引入 WASM 运行时依赖 |
| c-shared（Go → C ABI 动态库） | 桌面三平台可用 | 同样嵌 Go 运行时；iOS 不适用动态库形式；cgo 构建链；与"纯 Go 交叉编译"相悖 |
| 反向：用 C/Rust 写核心，各语言绑定 | 运行时轻 | Go 端要 cgo，直接否决 |
| **规范 + 一致性测试向量，各端各自实现** | 无运行时耦合；每端用本语言的惯用实现；测试向量本身就是可读的规格 | 两份（以后更多份）实现要同步维护；一致性完全取决于向量的覆盖度 |

"规范 + 向量"是协议类项目的主流做法（Protobuf conformance 测试套件、Noise 协议的测试向量、各类密码学 KAT），**这些先例是常识性引用，本次未逐一查链接**。

**【判断】推荐：规范 + 测试向量。** 理由与做法：

1. 要共享的逻辑是**小而确定**的：正则/校验和类的凭据与 L4 检测规则、bigram 切词、内容哈希/去重键。体量不值得引入一个跨语言运行时。
2. **规则即数据**：把检测规则写成一个带版本号的数据文件（规则 ID、模式、校验函数名、上下文条件），两端加载同一份文件；只有少数"校验函数"（Luhn、各类校验位）需要双份代码。
3. **测试向量文件**（JSON Lines）与规则文件同仓库、同版本：`输入 → 期望的命中区间与规则 ID / 脱敏后输出 / 切词结果`。Swift 与 Go 的 CI 都跑同一份；每修一个 bug 先加向量。
4. **差分 fuzz**：一个脚本把同一批随机/变异输入喂给两端的命令行小工具并比较输出，定期跑，发现分歧即转成向量。
5. **重点防的不一致来源**：
   - **正则方言**：Go 的 `regexp` 是 RE2（无回溯、无前后查找、无反向引用），Swift 的 `NSRegularExpression` 是 ICU，Swift Regex 又是另一套。规则必须限定在两者语义一致的子集内（RE2 子集），并在规范里写明；`\d`、`\w`、`\b`、大小写折叠在 Unicode 下的含义两边不同，规则里一律用显式字符类。
   - **Unicode**：归一化形式（规范里固定为先 NFC 还是不归一化）、字符分类表版本（Go 1.27 是 Unicode 17，Swift 取决于系统 ICU）、字素簇 vs 码点 vs UTF-16 单元的**偏移量单位**——命中区间必须规定用哪种单位（建议 UTF-8 字节偏移）。
   - 规则版本要随数据一起记录，Host 能知道某条观察是被哪一版规则处理的。
6. **防线分工**：Client 脱敏是第一道，Host 入库前**再跑一遍**同版本规则作为校验（不一致即拒收或隔离并告警）——这样即使两端实现出现分歧，也是 fail-closed 而不是静默漏过。这也让"两端一致"从硬性前提降级为"被持续监测的性质"。

**风险**：向量覆盖不到的角落里两端分歧——用第 4、6 点兜底。规则文件格式一旦定下就是跨端契约，改格式要走版本协商。

---

## 8. 仍不确定、需要在原型里验证的事项

1. modernc.org/sqlite 下 FTS5（含 `contentless_delete=1`）是否开箱可用、有无 Go 的 tokenizer API——`PRAGMA compile_options` 一条语句即可确认。
2. Go 直接打开现有 GRDB 库：逐表核对日期 / UUID / JSON 的实际存储形态；`quick_check`、`foreign_key_check`。
3. `gen2brain/h265` 对 ImageIO 产出的 HEIC 的解码正确性、速度、抗畸形输入能力；HEVC 专利对自带解码器的含义。
4. 官方 MCP Go SDK 同时服务 2025-11-25 与 2026-07-28 客户端的实际行为；stdio 代理在两种协议版本下的转发。
5. 各本地推理后端（Ollama-MLX、llama-server、现有 Swift MLX）在现有评测集上的质量与缓存命中差异。
6. 纯 Go 暴力向量检索在目标规模下的实测延迟与内存。
7. `zalando/go-keyring` 在 LaunchAgent / systemd --user / Windows 登录任务三种运行方式下的可用性。
8. ChatGPT 订阅经 CLI 被第三方程序调用的条款许可。
9. 本文中标注【未查证】的版本号与平台支持项（Gitea / Grafana / Litestream 的驱动、gocron / koanf / wazero / rapid / age 的版本日期、WebP 与 AVIF 在 Apple 平台的编码支持、Windows 的 HEIC/AVIF 支持、SMAppService 细节）。
