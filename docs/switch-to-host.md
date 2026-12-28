# 实例隔离与日常实例的切换

> 状态（2026-12-21）：2026-12-19 15:53 经用户同意，日常实例已切换为 `/Applications/Amai.app`（`c486d87`，`hostReadPath` 打开）；
> `<仓库>/.build/Amai.app` 只作回滚副本保留。2026-12-21 用户决定不再等这一版的观察期；同日 13:24 经用户同意升级为
> `refactor/project-structure` 的 `a95c55b`（§3「升级」，备份 `Amai-backups/pre-upgrade-20261221-132358`，原包在其中的
> `replaced-Amai.app`），观察期从 13:28 重新开始，之前的样本另存为 `samples-c486d87.jsonl`。观察任务在 2026-12-19 至 12-21
> 之间每次都没有运行成功（§4），c486d87 那段只有 12-21 修复之后的样本。
> 2026-12-25 11:52 升级为 v0.4.0（`d32c194`，备份 `Amai-backups/pre-upgrade-20261225-115315`）。这次有新的数据库迁移 `0006`，回滚要连同数据库一起
> 恢复（§3「升级」）。用户决定不再延长观察期。同日 12:32 换成修复 `get_evidence` 的 `fe5499a`（v0.4.0 发布的包，备份
> `pre-upgrade-20261225-122929`）；没有新的迁移，退回 `d32c194` 只需换包。
> （2026-12-17 的状态：隔离已实现，切换用的脚本已写好并用合成数据自测，日常实例当时没有切换。）
>
> 项目结构重构（project-structure-plan.md）之后，Host / Client 改称 Hub / Node，二进制 `amai-host` 改为 `amai-hub`，环境变量
> `AMAI_HOST_*` 改为 `AMAI_HUB_*`，`HostConnectionSettings` 等类型随之改名。§1 是 2026-12-17 按当时的代码做的盘点，保留当时的名字；
> 表里的持久化名称（`host.sock`、`com.amai.host.*`、`Amai Host Client`、`hostReadPath` 等）没有改。

日常实例要从 `<仓库>/.build/Amai.app`（v0.3 单进程架构）改为安装在 `/Applications/Amai.app`，并打开 Hub–Node 架构（`hostReadPath`，
host-client-architecture.md §8.7、§8.8）。在此之前，从仓库打包的开发版与日常实例用的是**同一个**身份：同一个包标识符、同一份数据、
同一组钥匙串条目与 socket。本文说明怎样把两者隔开，以及切换、回滚与观察期怎么做。

## 1. 共享面盘点

逐项查自代码（`6e73f29`）。"处理"一列是本次的实现；正式变体的每个值都不变。

| 共享面 | 现状（改动前） | 风险 | 处理 |
|---|---|---|---|
| 包标识符 / UserDefaults 域 | 都是 `com.amai.app`；`hostReadPath`、`captureIntent`、界面语言等开关在这个域里；`amai-mcp` 按写死的 `com.amai.app` 读开关 | 开发版读到日常实例的"正在记录"与开关，直接开始录屏或连日常的 Host | 开发变体 `com.amai.app.dev`；`HostConnectionSettings.appDefaultsDomain` 按实例 |
| 数据根目录 | `~/Library/Application Support/Amai`（`AmaiPaths.standard()`）：`config.json`、`raw/`（原始缓冲）、`extracted/`、`store/`（主库 `amai.sqlite`、图像 `blobs/`、接管后 Host 的全部文件）、`index/`（记忆索引、助手对话记录 `assistant.sqlite` 与检索索引）、`outbox/`（发件箱）、`host-run/`、`logs/`、`claude-cli/` | 两个进程写同一个主库与原始缓冲 | 开发变体 `…/Amai-Dev`，以上全部随之移动 |
| Host 数据目录 | 一体形态（`managed`）是 `<根>/store`；外部启动（`external`）缺省 `…/Amai-Host`；Host 的接管备份 `store-adoption-backups`、定时备份 `store-backups` 在根旁边 | 同上 | 开发变体 `Amai-Dev/store`、`Amai-Dev-Host` |
| 记忆目录与 Markdown 导出 | `config.json` 的 `memory.root`，缺省 `~/.amai/memory`（新配置写入的就是它）；Host 的导出目录在接管时取它 | 开发版的导出覆盖日常的记忆文件 | 开发变体缺省 `~/.amai-dev/memory` |
| App 的钥匙串 | 服务名 `com.amai.app.<名>`（anthropic、openai、chatgpt.credential、chatgpt.host-id）；`amai-mcp` 进程内用 `KeychainStore()` 的缺省前缀 | 开发版读写日常的 API Key 与登录 | 前缀就是包标识符：`com.amai.app.dev.*`；`KeychainStore` 的缺省按实例 |
| Host 的钥匙串 | Go 里写死 `com.amai.host.<名>` | 开发版的 Host 读写日常 Host 的凭据 | Host 新增 `keyring_prefix` / `AMAI_HOST_KEYRING_PREFIX`（缺省仍是 `com.amai.host`），由启动方传入：开发变体 `com.amai.host.dev`；Go 里不推导实例 |
| 设备密钥（钥匙串） | 服务名 `Amai Host Client`，账户是 socket 路径 | socket 不同所以账户不同，但服务名相同、容易混 | 开发变体 `Amai Dev Host Client` |
| Unix socket | `<根>/store/host.sock`、`host-mcp.sock`、`inference.sock`；超过 103 字节时退到 `/tmp/amai-<uid>-<数据目录哈希>/` | 根不同时哈希已经不同；名字前缀相同，难以辨认 | 开发变体 `/tmp/amai-dev-<uid>-<哈希>/` |
| MCP 令牌与 `amai-mcp` 找 Host | 令牌在 `<Host 数据目录>/mcp-tokens/<客户端>.token`；`amai-mcp` 按偏好域 + 固定根推导；按需起的 Host 继承 `amai-mcp` 的环境 | 开发包里的 `amai-mcp` 去连日常的 Host、用日常的令牌 | `amai-mcp` 从**它所在的包**的 Info.plist（解析符号链接）推导实例；转发环境里给按需 Host 加 `AMAI_HOST_KEYRING_PREFIX`（只对开发变体） |
| 子进程 | App 启动 `amai-host`、`amai-inference`，环境去掉 `AMAI_HOST_*` | 子进程不知道自己属于哪个实例 | 监管者传 `AMAI_HOST_KEYRING_PREFIX` 与 `AMAI_INSTANCE`（只对开发变体）；子进程在包里，也能从 Info.plist 推导 |
| 全局快捷键 | 缺省 ⌘⇧Space，两个实例都注册 | 后注册的那个失败 | 开发变体缺省 ⌃⌥Space（只影响没有写过 `chatHotKey` 的配置） |
| 菜单栏 / 名字 | 同一个图标、`Amai` | 分不清是哪一个 | 开发变体显示名 "Amai Dev"，菜单栏图标旁边多一个 "Dev" |
| 日志 subsystem | `com.amai.app`（另有一处遗留的 `com.eira.app`，没有改） | 日志混在一起 | 开发变体 `com.amai.app.dev`（`AmaiLog`、`ChatGPTPlanClient`） |
| TCC（屏幕录制、辅助功能、麦克风） | 按包标识符 + 签名要求记录 | 同一个身份：开发版沿用日常的授权，打开就能录 | 开发变体是另一个标识符，授权单独给；`setup-dev-cert.sh` 只重置开发变体的 TCC 记录 |
| flock 锁 | `<Host 数据目录>/host.lock`、`<根>/host-run/supervisor.lock` | 共用时一个实例的 Host 挡住另一个 | 随根移动 |
| 升级记录 | `$TMPDIR/amai-update/` | 开发版读到正式安装的 brew 升级结果 | 开发变体 `$TMPDIR/amai-dev-update/` |
| 系统缓存 | `~/Library/Caches/<包标识符>`、`HTTPStorages`、Metal 缓存 | 无 | 随包标识符自动分开 |
| 登录项、URL scheme、通知 | 没有使用（不登记登录项、没有 `CFBundleURLTypes`、不发通知；Host 是子进程，不是 LaunchAgent） | 无 | 无需处理 |
| 本地模型 | `~/.cache/huggingface/hub` | 只读共享，避免下载两份 | 保持共享 |
| 打包输出 | `bundle.sh` 缺省写 `.build/Amai.app`，并按进程名退出正在运行的 "Amai" | 在仓库里打包会替换、退出日常实例 | 见下节 |

**有意保留的**：屏幕采集排除的是"本进程自己的包标识符"，两个实例会互相看到对方的窗口；日常实例因此可能记下开发版的窗口（开发版里通常是合成数据）。没有改，避免改变正式变体的采集行为。

## 2. 开发变体

- **身份来源**：`AmaiCore.AmaiInstance`。按顺序：所在 App 包的 Info.plist 里的 `AmaiInstanceVariant`（`Bundle.main`，以及按可执行文件路径解析符号链接后找到的 `Contents/Info.plist`）→ 环境变量 `AMAI_INSTANCE`（`official` / `dev`）→ 正式变体。
  包里写了变体时环境变量改不了它。所有名字与路径（上表）都从这里推导；Go Host 不推导，由启动方传入。
- **打包**：`./scripts/bundle.sh [release]` 缺省是开发变体，输出 `.build/dev/Amai Dev.app`：改 `CFBundleIdentifier`、`CFBundleName`、`CFBundleDisplayName`，加 `AmaiInstanceVariant=dev`；
  可执行文件名仍是 `Amai`。`AMAI_VARIANT=official` 是正式变体，输出 `.build/official/Amai.app`，Info.plist 与仓库里的相同。
- **不再写 `.build/Amai.app`**：选择"缺省改成开发变体、并且改路径"，而不是只改路径——只改路径时仓库里打出来的仍是与正式安装同一身份的应用（共享偏好、TCC、钥匙串）；
  只改变体不改路径时会覆盖日常实例正在运行的包。`bundle.sh` 对 `.build/Amai.app` 直接拒绝（`AMAI_ALLOW_LEGACY_APP_DIR=1` 才放行），
  并且只退出可执行文件路径就是被替换的那个包的进程。`release.sh` 打正式变体；`verify-instance.sh` 的验证包去掉变体键，沿用正式布局（在替身主目录里）。
- **测试**：`src/node/macos/Tests/AmaiCoreTests/AmaiInstanceTests`（正式变体的 11 个名字与改动前的硬编码值逐项相同；开发变体每一项都不同、路径互不包含；解析顺序；包里的辅助程序与符号链接）、
  `AmaiHubSupervisorTests`（正式布局的每个路径与旧值相同；开发布局全部在 `Amai-Dev/` 下、与正式布局没有交集；/tmp 退路；钥匙串前缀只在设置时传给 serve）、
  `HubForwardingTests`（开发包里的 `amai-mcp` 用 `Amai-Dev/store` 的令牌、不认正式安装的令牌、按需 Hub 带开发前缀）、Go `TestKeyringPrefix_*`。

### 已知问题（2026-12-17 走查发现，已修复）

- **采集上传被拒**：开关打开、缺省 `hostAuth=device` 时，本机配对只申请了 `owner`，发件箱的 `Submit` 被 Host 以 `permission_denied` 拒绝、积压在发件箱里。
  修复后配对申请 `sensor` 与 `owner`；已经只有 `owner` 的身份在新版本第一次登录前经本地令牌补上 `sensor`（同一台设备，不新增设备行），积压随之上传，不需要手动操作。
- **启动时的 Host 调用早于 Host 就绪**：助手授权同步失败后不重试。修复后这些调用在监管器报告就绪之后做（`HostReadySync`），失败退避重试，Host 重启后重做。
  详见 host-client-architecture.md §8.7、§8.8。

## 3. 切换

脚本都在 `scripts/switch/`，每一步是一个子命令，改东西之前打印要做的事并要求输入 `yes`；`--dry-run` 只打印。`scripts/switch/selftest.sh` 在替身主目录里用合成数据把它们走一遍。

| 步骤 | 命令 | 说明 |
|---|---|---|
| 0 | `scripts/switch/build-official.sh` | `git worktree add --detach` 一个干净检出（仓库里 `src/node/ios-poc/` 的未提交改动会让 `release.sh` 拒绝），在里面打正式变体的 release 包并跑 `verify-bundle.sh`；输出 `dist/switch/Amai-<版本>-<提交>/Amai.app` 与 zip、`BUILD-INFO.txt`（签名身份、版本、SHA-256）。包里有 `amai-hub`（`c486d87` 及更早是 `amai-host` 与 `amai-inference`）与 `amai-mcp` |
| 1 | `switch-daily.sh preflight <包>` | 只读：正式变体、签名有效、与 `.build/Amai.app` 的签名身份（Authority 与 TeamIdentifier）是否相同、`/Applications/Amai.app` 不存在、外部 MCP 配置里的客户端名 |
| 2 | `switch-daily.sh quit` | 按路径退出旧实例，等 Host 子进程退出；列出仍在运行的旧 `amai-mcp`（进程内模式会打开主库，接管的预检会拒绝） |
| 3 | `switch-daily.sh backup` | 调 `backup-daily.sh`，见下 |
| 4 | `switch-daily.sh install <包>` | `ditto` 到 `/Applications/Amai.app`（保留签名），已存在时拒绝；旧的 `.build/Amai.app` 不动、保留作回滚 |
| 5 | `switch-daily.sh enable-host` | `defaults write com.amai.app hostReadPath -bool true` |
| 6 | `switch-daily.sh launch` | 打开新包；首次启动时 Host 接管主库（备份、演练、核对，§8.8），App 把钥匙串里的 API Key 与 ChatGPT 登录导入 Host；等 `amai-host doctor` 连得上 |
| 7 | `switch-daily.sh tokens` | 给外部客户端签发 Host 的令牌（`claude-code` 与 tunnel-client profile 里 `--client` 的名字），写到 `store/mcp-tokens/<名>.token`；授权范围随主库接管，不变 |
| 8 | `switch-daily.sh mcp-config` | tunnel-client profile 与 Claude Code 条目里的路径改为 `/Applications/Amai.app/Contents/MacOS/amai-mcp` |
| 9 | `switch-daily.sh verify` | 只读：Host 状态、感知次数与备份时比较、后台任务的失败数、钥匙串条目名与备份时比较、经新 `amai-mcp` 的一次 `initialize` + `tools/list` |

### 备份（`backup-daily.sh`）

目标 `~/Library/Application Support/Amai-backups/pre-host-switch-<时间>/`（0700，与以往的 `pre-*` 备份同一位置）。日常实例运行时也可以做：

- 数据根目录整体 APFS clone（`cp -c`，不是 APFS 时普通复制），其中的每个 `*.sqlite`（主库、`index/` 的记忆索引与助手对话记录、发件箱）换成 `sqlite3 .backup` 的一致快照，副本上 `quick_check`；
- 记忆目录（`config.json` 的 `memory.root`）clone；偏好 `defaults export com.amai.app`；
- 外部 MCP 配置：tunnel-client 的 `~/.config/tunnel-client/amai.yaml` 整个复制（它可能含控制面的密钥，所以备份目录是 0700）；Claude Code 只取 `~/.claude.json` 里
  `.projects["<仓库>"].mcpServers.amai` 这一条（local 作用域，`claude mcp add` 写的位置），不复制整个文件；
- 钥匙串：`security find-generic-password -s <服务名>`（不带 `-g`/`-w`，不读密码、不弹框）记下 `com.amai.app.*`、`com.amai.host.*`、`Amai Host Client` 是否存在与账户名；
- 旧 App clone 一份；`manifest.txt`（主库几张表的行数——从备份副本读、迁移列表、App 的版本与签名）与 `SHA256SUMS`。

### 需要用户手动操作的点

1. **停止外部 MCP 客户端**：在运行 `tunnel-client run --profile amai` 的终端里 Ctrl-C；退出正在使用 `amai` MCP 的 Claude Code 会话（`quit` 一步会列出还在运行的 `amai-mcp`）。
2. **钥匙串授权框**：新包与日常实例签名身份相同时，App 读自己的条目不会弹框；Host 用 `/usr/bin/security` 新建 `com.amai.host.*` 条目一般也不弹。若出现授权框，选「始终允许」。
   若 preflight 报告签名身份不同，App 读旧条目会弹框（每个条目一次）。
3. **屏幕录制与辅助功能**：TCC 按包标识符与签名要求（designated requirement）记录，不按路径。新包是 `com.amai.app`、由同一个 Apple Development 身份签名时，
   要求满足，授权预计沿用，**不需要重新授权**。签名身份不同（例如变成 ad-hoc）时要在「系统设置 → 隐私与安全性」里给 `/Applications/Amai.app` 重新打开，并退出重开。
   注意切换后磁盘上有两个 `com.amai.app`（`.build/Amai.app` 保留作回滚）：用路径打开，不要用 `open -b`。
4. **重启 tunnel-client**：它只在启动时读 profile。Claude Code 在新开的会话里用新路径。
5. **界面里的验证**：活动页最近的活动、记忆页最近的记忆、助手问一个问题、菜单栏状态；删除一段测试时间段（例如刚才的 1 分钟）后确认它从活动与屏幕记录里消失。

### 回滚（`switch-daily.sh rollback`）

退出新包（Host 随之停止）→ `amai-host adoption rollback --mode reverse`（原地撤回 Host 追加的迁移，保留切换后的数据与删除，§8.8）→ `hostReadPath = NO` →
新包移进备份目录（`rolled-back-<时间>-Amai.app`，避免两个同标识符的包留在 /Applications）→ 用备份里的副本恢复 tunnel-client profile 与 Claude Code 条目 → 启动 `.build/Amai.app`
（不在时用备份里 clone 的那份）。需要用户做的：停止 / 重启 tunnel-client。钥匙串里 App 的条目从未删除；Host 的 `com.amai.host.*` 条目留着无害。
回滚之后 Host 独有的状态（设备、MCP 令牌、Host 的设置）丢弃，设置回到 `config.json`。

### 升级（`/Applications/Amai.app` 已是 Hub 模式）

把已切换的日常实例换成更新的安装包，数据库不动：新包的 Hub 直接打开已接管的库（不重新接管），回滚只要换回原来的包。
前提是两个版本之间**没有新的数据库迁移**（`src/hub/internal/store/migrations/`）。`c486d87` → `a95c55b` 没有；`a95c55b` → v0.4.0 有（`0006`），v0.4.0 → 0.5.0 有（`0007`、`0008`），
0.5.0 的 `452baba` → 助手由 Amai Agent 驱动的版本有（`0009`），见下面「有新迁移时的回滚」。

| 步骤 | 命令 | 说明 |
|---|---|---|
| 0 | `scripts/switch/build-official.sh` | 同上 |
| 1 | `switch-daily.sh upgrade-preflight <包>` | 只读：正式变体、带 Hub 与 `amai-mcp`、签名有效、与已安装的包签名身份相同；并列两边附带的 Amai Agent 的版本（包里的较旧说明 `AMAI_AGENT_SOURCE` 该换了）；列出外部客户端拉起的 `amai-hub mcp` / `amai-host mcp` 转发进程 |
| 2 | `switch-daily.sh upgrade <包>` | 退出 `/Applications/Amai.app` → `backup-daily.sh --label pre-upgrade`（App 已退出，快照是静止的）→ 原来的包原样移进备份目录 `replaced-Amai.app` → `ditto` 安装新包 |
| 3 | `switch-daily.sh launch` | 打开新包，等 Hub 就绪 |
| 4 | `switch-daily.sh verify --backup <第 2 步的备份>` | 同上，另外检查运行的 `serve` 进程来自新包 |
| 回滚 | `switch-daily.sh upgrade-rollback` | 退出新包 → 移进备份目录 → 放回 `replaced-Amai.app` → 启动。数据库、偏好与外部 MCP 配置都不动 |

**换成跨平台 Node、再换回来**（[node-migration.md](node-migration.md)）用同一组命令，先打两个包：

| | 命令 | 输出 |
|---|---|---|
| 新版 | `scripts/switch/build-official.sh --cross-platform` | `dist/switch/Amai-node-<版本>-<提交>/Amai.app` |
| 退路：Swift 版，带同一份新的 Hub | `scripts/switch/build-official.sh` | `dist/switch/Amai-<版本>-<提交>/Amai.app` |

换上：`upgrade-preflight`、`upgrade`、`launch`、`verify`，包用新版的。换回有两种，都不动数据库（两份 Hub 与 0.6.0 的都是第 9 版）：

- `switch-daily.sh upgrade <Swift 版的包>`，再 `launch`。记录全部能收，平时用这一种。
- `switch-daily.sh upgrade-rollback` 放回原来的 0.6.0。它的 Hub 规则较旧，收不下新版还没有送出的记录（留在设备上，再换到新版才送达）。

- 外部 MCP 配置不用改：Claude Code 与 tunnel-client 指向的 `/Applications/Amai.app/Contents/MacOS/amai-mcp` 路径不变，令牌在数据目录里。
  已在运行的转发进程继续用旧文件（`mv` 不改 inode），新开的会话用新包；App 不在的那几分钟里它们可能按需启动一个旧的 Hub，
  新 App 的监管进程启动时会结束它（改名之前的 `amai-host` 也认）。
- `hostReadPath` 留在偏好里：新版本不读它，回滚到的旧版本需要它。
- `verify` 的 MCP 检查在 2026-12-21 之前一直不可靠：非交互的 bash 把后台命令的标准输入换成 `/dev/null`，`amai-mcp` 收不到请求，
  现在显式写 `0<&0`。
- 日常实例的升级（2026-12-21，`c486d87` → `a95c55b`）：`upgrade` 约 1 分钟（App 已退出，备份 15G 逻辑大小、APFS 克隆），`launch`
  不重新接管，`verify` 全部通过（感知次数 156071 → 156075，完整性问题 0，钥匙串条目不变，`amai-mcp` 返回 6 个工具）。
- 日常实例的升级（2026-12-25，`a95c55b` → v0.4.0 `d32c194`）：`upgrade` 约 2.5 分钟，`launch` 59 秒后就绪（含迁移 `0006`，384.7 万个内容块），
  `verify` 全部通过。结果见[验收记录 §8](audits/2026-12-24-closeout-acceptance.md)。
- 日常实例的升级（2026-12-26，v0.4.0 `fe5499a` → 0.5.0 `452baba`，未发布）：先在隔离布局里用正式包演练升级、回滚、再升级（[E27](../eval/experiments/E27-upgrade-rollback/README.md)）。`upgrade` 2 分 41 秒，
  启动后迁移到 `0008`，`verify` 全部通过；与备份逐行比较，记忆、活动、授权没有变化，内容块没有缺少、没有等级被降低。之后打开网络监听（只绑定覆盖网络的地址），供另一台 Mac 上的 Agent 使用（[mcp.md](mcp.md)）。
- **有新迁移时的回滚**（没有在日常实例上执行过；2026-12-26 在合成库与日常数据库的副本上演练，[E27](../eval/experiments/E27-upgrade-rollback/README.md)、[E28](../eval/experiments/E28-daily-copy-rehearsal/README.md)）：
  旧的 Hub 拒绝打开带未知迁移的库，只换回旧包不够。不要只把备份里的 `support/store` 复制回来：升级之后用户删除的数据会重新出现。
  1. 退出 App，`switch-daily.sh upgrade-rollback --no-launch` 换回旧包（不加 `--no-launch` 会立即启动，旧的 Hub 打不开库）；
  2. 把 `Amai/store` 整个另存一份；
  3. 撤回新的迁移，升级之后的数据都保留。从 `0007` / `0008` 退回 v0.4.0：`sqlite3 -bail Amai/store/amai.sqlite < eval/experiments/E27-upgrade-rollback/reverse-0008.sql`。
     从 `0009` 退回 `452baba`：同样的命令，换成 `eval/experiments/E31-upgrade-to-agent/reverse-0009.sql`（[E31](../eval/experiments/E31-upgrade-to-agent/README.md)）；
  4. 只在退回 v0.4.0 时：去掉 `Amai/store/tombstones.journal` 里带 `"device"` 的行（旧版会把它们当成对全部设备生效，多删数据），其余行保留；
  5. 启动，`switch-daily.sh verify`。退回 `452baba` 之后，用命令行签发给另一台机器的 MCP 令牌会在启动时被换掉，要重新签发。

  **备用回滚**：数据库本身坏了、不能撤回时才用。升级前的库不知道升级之后做过的事，有删除日志的只有"删除一段时间"。不补的话，升级之后做的这些都会失效：
  单独删掉的记忆、活动、笔记、人物重新出现；手动调高的等级、改过的记忆文字、收回的授权、吊销的令牌、关掉的设置退回原样；整个换回 `store` 时，删掉的助手对话也会回来。
  启动之后它们会立即对外部 Agent 开放，并可能随记忆生成再发给云端模型，所以要在**启动之前**补上：
  1. 同上第 1、2 步（换回旧包、不启动；另存 `Amai/store`）；
  2. 只换回备份 `support/store` 里的 `amai.sqlite` 与 `blobs/`（先移走现有的 `amai.sqlite*`）。其余文件（`index/`、`mcp-tokens/`、`identity/`、`tombstones.journal` 等）用升级之后的；`tombstones.journal` 照上面第 4 步处理；
  3. `scripts/switch/carry-restrictions.py --newer <另存的>/amai.sqlite --restored Amai/store/amai.sqlite`，看数量，再加 `--apply`。只补更严的一侧，不带回升级之后新增的内容；
  4. 退出码 3 表示另存的库有读不出来的部分：外部客户端的授权已去掉，记忆生成也先不要打开；在界面里核对标 ✗ 的各项之后再重新开放；
  5. 启动，`verify`。第一次启动要重放按时间段的删除，日常规模约半分钟。

  升级之后记录的内容只在另存的库里；另存的那份与升级前的备份里仍有删掉的内容，确认不再需要之后由用户删除。
  从 App 的定时备份恢复（`amai-hub restore`）有同样的缺口：只重放按时间段的删除。要改成单独的删除也写进日志，见 [roadmap.md](roadmap.md) 的待决定事项。
  `upgrade-preflight` 不检查有没有新迁移，升级前要自己确认。
- 合成数据上的演练（2026-12-21）：`c486d87` 的 `amai-host` 接管冻结的 v0.3 库（助手设为本机模型、`host.toml` 里有推理服务的配置）→
  新的 `amai-hub` 打开它（推理服务的配置记一条"已忽略"、记忆模型保持 Claude Code、助手读作未配置、向量未配置、完整性检查通过）→
  再用旧的 `amai-host` 打开（照常服务、数量一致、完整性检查通过）。

- 0.5.0 → 0.6.0 的实际升级（2026-12-27）：备份约 1 分钟，替换与核对 2 分 45 秒，数据库从 8 升到 9（设备授权）。与备份逐行比对，
  记忆、活动、记录没有缺失；令牌与授权都在。之后 0.5.0 打不开这个库；退回时先运行
  [E31 的 `reverse-0009.sql`](../eval/experiments/E31-upgrade-to-agent/reverse-0009.sql)。

## 4. 观察期

`observe.sh` 每次追加一行到 `~/Library/Application Support/Amai-observation/samples.jsonl`，只读、不打开数据库文件：

| 测量项 | 来源 |
|---|---|
| App、Hub、`amai-inference`（只有 `c486d87` 及更早的包有）的 phys_footprint、RSS、累计 CPU 时间、能耗 | `footprint`（不行时 `vmmap --summary`）、`ps`、`top -stats power`（两次采样取第二次）；按 `/Applications/Amai.app` 里的路径找进程。Hub 是子命令为 `serve` 的那个进程（同一个可执行文件也以 `mcp` 子命令做外部客户端的转发）；样本里的角色名保持 `amai-host`，前后的样本可以接着比 |
| 磁盘：根目录、`store/`、图像、主库与 WAL、发件箱、日志、记忆目录、`Amai-backups`、接管备份、定时备份 | `du -sk` |
| 记忆生成：是否运行、最近一次的结论与错误类别、本进程的运行次数、连续失败数、待补做；隐私分类队列；设备与墓碑 | Host 的 `StatusService.GetStatus`（本机 socket，`store/local-token` 的 owner 令牌） |
| 后台任务的运行与失败次数、存储计数、发件流积压、缺口、备份 | `amai-hub doctor --json`（每次做一次 quick_check，耗时记在 `doctor_ms`；`--no-doctor` 跳过） |
| 电量与电源 | `pmset -g batt` |

`observe-report.sh` 汇总成 Markdown 表格（总览、进程内存与 CPU、磁盘增长、每天一行）。每小时运行：`scripts/switch/com.amai.observe.plist`（launchd，文件头有安装与卸载命令）。

launchd 运行的是复制到 `Amai-observation/observe.sh` 的副本：launchd 下的进程没有读 `~/Desktop` 的权限（TCC），2026-12-19 装上的任务直接运行仓库里的脚本，
每次都以 126 退出（`Operation not permitted`），错误输出又指向 `/dev/null`，到 2026-12-21 才发现。现在错误输出写到 `Amai-observation/observe.err`。
同一天还修正了找 Hub 进程的方式：之前按路径取第一个，会取到外部客户端拉起的 `amai-host mcp` 转发进程，Hub 的内存与 CPU 记成了转发进程的。
换了新版的 `observe.sh` 之后要重新复制一次。
设备自己的发件箱里还有多少没上传，Host 不知道；这里只记发件箱目录的大小。
