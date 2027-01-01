# 发布与安装分发

Amai 通过 GitHub Releases 分发预构建的 `Amai.app`，用户用 Homebrew Cask 安装（与 Eira 相同的流程）。

```bash
brew install --cask Penrose0v0/tap/amai     # 安装
brew upgrade --cask amai                    # 更新
brew uninstall --cask amai                  # 卸载（数据保留；--zap 会删除主数据库，见「卸载时删除与保留的数据」）
```

要求：Apple Silicon、macOS 15+。

## 组成

| 位置 | 内容 |
|---|---|
| `Penrose0v0/Amai` 的 GitHub Releases | `Amai-X.Y.Z.zip`（仓库公开，brew 可直接下载；Eira 仓库为私有，所以 Eira 的 zip 放在 tap 仓库） |
| `Penrose0v0/homebrew-tap` 的 `Casks/amai.rb` | cask，与 Eira 共用同一个 tap |
| `scripts/packaging/homebrew/amai.rb.template` | cask 模板；`release.sh` 填入版本与 sha256 |
| `scripts/release.sh` | Release 构建、检查、打包、生成 cask 与发布说明，打印发布命令；**不发布** |
| `scripts/verify-bundle.sh` | 检查 App 是否完整可分发 |
| `scripts/build-hub.sh` | 构建随 App 分发的 Go Hub `amai-hub`（正式构建，检查没有测试代码；`bundle.sh` 调用） |
| `scripts/build-agent.sh` | 从 `AMAI_AGENT_SOURCE`（amai-agent 仓库的检出）构建随 App 附带的 `amai-agent`，版本号取自它自己的仓库（`bundle.sh` 调用，ADR-0030） |
| `scripts/verify-hub-adoption.sh` | Hub 接管 v0.3.x 主数据库的三种安装情形（全新、从 v0.3.x 升级、升级中途被杀），隔离实例、合成数据 |
| `scripts/verify-instance.sh` | 在隔离环境里验证全新安装与升级（见「安装与升级的验证」） |
| `scripts/test.sh` | 全量测试（Swift 与 Go），以及按过滤 / 按包的针对性测试；执行策略见 AGENTS.md §8.1 |
| `scripts/set-version.sh` | 设置版本号（两个 Node 与 Hub 用同一个） |
| `docs/releases/vX.Y.Z.md` | 手写的发布说明（可选）。存在时 `release.sh` 原样使用它，否则由上一个 tag 以来的提交记录生成 |

## 发布一个版本

发布前按 AGENTS.md §8.1 的发布质量门槛完成验收：`scripts/test.sh`、与基线对比的 Benchmark、完整的界面走查，涉及安装、升级或数据接管时加上 `verify-hub-adoption.sh` 与 `verify-instance.sh`。`verify-bundle.sh` 由下面的 `release.sh` 执行。

1. 设置版本号（Swift 版的唯一来源是 `src/node/macos/Resources/Info.plist`；`amai-mcp` 从 App 的 Info.plist 读取同一版本。跨平台 Node 的在 `src/node/Cargo.toml`，脚本一起改）：

   ```bash
   ./scripts/set-version.sh 0.2.0     # 版本号设为 0.2.0，构建号加 1
   git commit -am "chore: release v0.2.0"
   ```

2. 构建并打包（要求工作区干净；本地试打包可加 `--allow-dirty`）：

   ```bash
   AMAI_AGENT_SOURCE=<amai-agent 的检出> ./scripts/release.sh
   ```

   - App 组装在 `.build/dist/Amai.app`，不退出、不替换正在运行的开发版，不读写用户数据。
   - 依次执行 `AMAI_VARIANT=official bundle.sh release`（Swift 构建、`build-hub.sh` 构建 `amai-hub`、`amai-mcp`、界面翻译、SwiftPM 资源 bundle、Swift 运行库、逐个签名；`build-agent.sh` 构建 `amai-agent`）→ `verify-bundle.sh` → `ditto` 打包。构建需要 `go`。
   - 发布的包必须带上 `amai-agent`：没有给出 `AMAI_AGENT_SOURCE`，或者那份检出有未提交的改动，脚本直接停下。平时用 `bundle.sh` 打包可以不带，那时引导与设置里只能连接远程的 Agent。
   - 产出 `dist/Amai-X.Y.Z.zip`、`dist/amai.rb`、`dist/RELEASE_NOTES-X.Y.Z.md`（`dist/` 不提交）。发布说明取自 `docs/releases/vX.Y.Z.md`（有的话；v0.3.0 有），否则列出提交记录。

   要发布已经在日常实例上验证过的包时，不重新构建：`scripts/switch/build-official.sh` 与 `release.sh` 的构建和检查相同，把它输出的 zip 复制为 `dist/Amai-X.Y.Z.zip`，
   按它的 SHA-256 生成 cask（v0.4.0 这样发布）。前提是 tag 与构建的提交之间只有文档改动（`git diff <构建的提交>..<tag> -- src scripts` 为空）。

3. 按脚本最后打印的命令发布：推送 tag → `gh release create` 上传 zip → 把 `dist/amai.rb` 复制到 tap 仓库的 `Casks/amai.rb` 并推送。

## 跨平台 Node 的发布

替换 Swift 版之后用的流程（条件与次序见 [node-migration.md](node-migration.md)）。第一次用它发布的是 v0.7.0（2027-01-02，只有 macOS）：第 3、4 步关于 Windows 的部分跳过，Release 里只放 zip。

1. 版本号与上面相同。发布之前的检查见 [src/node/README.md](../src/node/README.md)「打包与检查」；用 `--like <上一个发布的 Amai.app>` 核对签名要求没有变，变了的话用户的系统授权与钥匙串都要重来。
2. 在 Mac 上：`AMAI_AGENT_SOURCE=<amai-agent 新标签的检出> ./scripts/release.sh --cross-platform`，产出与 Swift 版相同的三样东西（zip、cask、发布说明）。安装与升级的方式不变，仍然是 Homebrew。
3. 在 Windows 上，从同一个 tag：`AMAI_VARIANT=official` 运行 `node scripts\node\bundle-windows.mjs release`，产出安装包 `Amai_X.Y.Z_x64-setup.exe` 与升级说明 `latest.json`。
4. zip、安装包与 `latest.json` 放进**同一个** Release（`release.sh` 最后打印的命令）：已经装好的 Windows 应用从最新的 Release 里读 `latest.json`，缺了它就看不到新版本。只修 macOS 的版本也一样。

第一次发布 Windows 版之前要定下两件事，用法都写在 `bundle-windows.mjs` 的开头：

- **升级用的密钥**：公钥编进应用，之后的每个安装包都用私钥签名。私钥丢了，已经装出去的应用就再也不能在应用内升级；泄漏了，别人签的安装包也会被接受。没有公钥的构建只提示有新版本，请用户去下载页面。
- **代码签名证书**：没有的话，从网上下载之后第一次运行会被 SmartScreen 拦一下；打开了智能应用控制的电脑会直接拦下，没有放行的选项。

## App 里的程序（阶段 5 起）

| `Contents/MacOS/` | 说明 |
|---|---|
| `Amai` | App（Node：采集、封装、发件箱、界面） |
| `amai-mcp` | 外部 MCP 的入口：只转发给 Hub（`amai-hub mcp`），同目录找 `amai-hub` |
| `amai-agent` | Amai Agent（`scripts/build-agent.sh`；独立项目，ADR-0030）。包里的这一份只是安装来源：用户选择"装在这台 Mac 上"时复制到 `~/.amai-agent/bin`，由 launchd 运行；App 更新后在设置里提示更新 |
| `amai-hub` | Go Hub（`scripts/build-hub.sh`：darwin/arm64、纯 Go、`-trimpath`、版本号与 App 相同；不带 `amai_testcontrol` / `amai_faultinject` 标签，构建后检查） |

2026-12-20 起（项目结构重构，ADR-0022 / 0023）App 只运行 Hub 模式：以子进程启动并监管 `amai-hub`（`AmaiHubSupervisor`），自己不打开主数据库；
开关 `hostReadPath` 与进程内路径已删除。内置推理 `amai-inference`、`mlx.metallib` 与 Claude Code 的内部转接 `amai-agent-relay` 不再打包；
从带推理服务的构建升级上来时，监管进程结束上一版本留下的推理进程并删除它的 socket、令牌与日志。构建需要 `go`（`brew install go`）。

改名（Host → Hub，ADR-0022）对升级的影响：二进制 `amai-host` 改为 `amai-hub`，App 与 Hub 之间的环境变量 `AMAI_HOST_*` 改为 `AMAI_HUB_*`。
监管进程按 `host.pid` 结束遗留进程时也认旧包里的 `amai-host`；`amai-mcp` 照样接受改名之前的 `--host-binary`、`AMAI_HOST_BIN`、`AMAI_MCP_HOST_IDLE`
与 `AMAI_HOST_DATA_DIR` 等（新名字优先），外部客户端的配置不用改。自己运行 `amai-host serve` 的外部 Hub 要换成 `amai-hub`，环境变量随之改名（发布说明里写明）。
数据目录里的文件名（`host.json`、`host.sock` 等）、钥匙串与偏好设置的名称不变（对照表见 architecture.md）。
`bundle.sh` 缺省打**开发变体**（"Amai Dev"，`com.amai.app.dev`，`.build/dev/Amai Dev.app`，数据与钥匙串和正式安装分开），`AMAI_VARIANT=official` 才是正式身份；不再写 `.build/Amai.app`（见 [switch-to-host.md](switch-to-host.md)「实例隔离」）。开发时打到别的目录：`AMAI_VARIANT=official AMAI_APP_DIR=.build/host-client-bundle/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh release`。

## verify-bundle.sh 检查的内容

- 版本号与预期一致；`Amai`、`amai-mcp`、`amai-hub`、`amai-agent` 都在、为 arm64；后三个单独签名有效；
- 已移除的 `mlx.metallib`、`amai-inference`、`amai-agent-relay` **不在**包里；
- `zh-Hans` / `en` / `ja` 的界面翻译与权限说明；SwiftPM 资源 bundle 都有 Info.plist；
- 动态库只链接系统库与 `Contents/Frameworks`，rpath 不含 Xcode 或 `/Users/` 路径；
- 代码签名完整有效（`codesign --verify --strict --deep`）；
- `amai-hub` 是正式构建（构建标签、二进制里没有测试控制服务与故障注入、`version` 不报告测试构建），版本与 App 相同；在临时目录里启动
  （凭据存文件、不做定时备份、不运行记忆生成），`SessionService.Hello` 的协议版本与 App 兼容，SIGTERM 后正常退出；
- `amai-mcp` 冒烟测试：在这个临时 Hub 上签发一个只给检查用的客户端令牌，`amai-mcp` 经它转发（`amai-mcp` → `amai-hub mcp` → Hub）完成 MCP 握手、
  列出六个只读工具（`search_memory`、`get_timeline`、`get_memory`、`get_evidence`、`search_observations`、`get_observation`），版本号与 App 一致；不碰本机任何真实的 Hub 与数据；
- `amai-agent` 在临时数据目录里启动、用自己的令牌回答设置请求，SIGTERM 后正常退出；不下载执行层，不登记后台服务。

## 安装与升级的验证

启动时 App 的监管进程先运行 `amai-hub adoption run`，按安装状态分三条路（project-structure-plan.md §6、ADR-0022 第 5 条），发布前都要在隔离环境里走一遍，不碰正式安装的数据：

| 情形 | 起点 | 应当看到 |
|---|---|---|
| 全新安装 | 空的替身主目录 | Hub 建库并写入"数据库是记忆的真相"标记；出现首次使用引导；点"开始记录"之前不采集 |
| 从 v0.3.x 升级 | v0.3.x 的主数据库（Swift 建的 v7 库，已有真相标记） | 第一次启动由 Hub 接管（备份 → 演练 → 接管 → 校验），之后直接正常启动，没有升级窗口；接管前后逐表等价。Hub 层面由 `verify-hub-adoption.sh` 在冻结的 v0.3 合成库上验证（含中途被杀与两种回滚，见下面「Hub 接管的隔离验证」） |
| 只有 v0.2.x 的数据 | `fixture` 写入的 v0.2.1 格式数据（Markdown 记忆、`extracted/`，没有主数据库） | Hub 拒绝接管（退出码 4），不建库、不动旧数据；菜单与主窗口说明要先装 v0.3.x 完成迁移，并给出下载页面的入口 |

v0.3.0 发布时的三种情形（全新、从 v0.2.1 经应用内迁移升级、已迁移的安装）与它们的验证记录见 roadmap.md「v0.3.0 发布准备」；应用内迁移、升级窗口与 `--verify-migrate` 从 2026-12-20 起已删除。

引导是否出现由偏好设置决定（`amai.onboardingCompleted`，或记录过采集状态 `amai.captureIntent`）：真实的升级用户已经有采集状态，升级后不会看到引导；隔离实例的偏好设置一开始是空的，迁移之后会看到引导。要模拟已经用过的用户，写 `amai.onboardingCompleted`（`defaults write com.amai.app.verify amai.onboardingCompleted -bool true`），不要写 `amai.captureIntent`（见下面的注意事项）。

`scripts/verify-instance.sh` 提供隔离的实例：

- 验证用的包另取标识符 `com.amai.app.verify`：偏好设置、屏幕录制授权与钥匙串前缀都与正式安装分开（只换主目录不够，偏好设置不跟着主目录走，隔离实例会读到正式安装的"已完成引导、正在记录"）。
- **不要让隔离实例开始记录**：从终端直接启动的进程会沿用终端自己的屏幕录制授权。验证时不要给隔离实例设置"正在记录"的状态（偏好设置 `amai.captureIntent`），也不要在它的引导里点「开始记录」——没有这个状态它不会开始采集。
- 数据目录与记忆目录经 `CFFIXED_USER_HOME` 指到替身主目录。

```bash
AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh       # 先打一个包（不替换日常运行的实例）
./scripts/verify-instance.sh build                              # 复制成 .build/verify/Amai.app 并改标识符、重新 ad-hoc 签名
H=$(mktemp -d)
./scripts/verify-instance.sh fixture "$H" zh                    # 可选：写入 v0.2.1 格式的合成数据（zh | en | ja），验证"只有 v0.2.x 的数据"被拒绝；全新安装跳过这一步
./scripts/verify-instance.sh run "$H"                           # 在替身主目录里启动（前台）
./scripts/verify-instance.sh state "$H"                         # 只打印数量：标记、各表行数、记忆文件数、备份与迁移日志
./scripts/verify-instance.sh defaults read                      # 隔离实例自己的偏好设置；另有 defaults write <键> <值> 与 defaults reset
```

`run` 后面的参数原样传给 App。下面的参数**只在变体包里生效**（包标识符形如 `com.amai.app.*`，正式的包忽略它们；`src/node/macos/Sources/Amai/VerifyRun.swift`）：

| 参数 | 作用 |
|---|---|
| `--verify-report <目录>` | 启动几秒后把这次启动的状态写成 `report.txt`（Hub 进程的状态、是否有未迁移的 v0.2 数据、是否显示引导、主窗口是否就绪、采集与记忆生成的状态、记忆模型的来源、问题列表、感知数据的条数；没有任何内容），截下本应用自己打开的窗口，然后退出 |
| `--verify-allow-heavy-work` | 用合成的屏幕记录验证记忆模型的各个来源时用：不看电源档位（它要到开始记录时才开始监测），允许记忆生成运行；同时「继续记录」不起作用，保证这个实例里不会混进真实的屏幕内容（做法见 `eval/experiments/E17-memory-model-sources/`） |
| `--verify-open-settings <页>` | 启动后打开设置窗口的这一页（`general`、`perception`、`model`、`assistant`、`privacy`、`status`、`advanced`）。隔离实例的菜单栏图标与正式安装的一模一样；需要人在这个实例里操作（例如登录 ChatGPT）时直接把窗口打开 |

v0.3.0 的验证记录在 roadmap.md「v0.3.0 发布准备」。在真实数据的副本上演练时，副本的配置里必须先把 `memoryGeneration.enabled` 设为 `false`、`memory.root` 设为 `~/.amai/memory`（否则隔离实例会用配置里的云端模型处理真实数据，或把导出写进真实的记忆目录），并且只输出数量与哈希，用完立即删除。

### 需要人手检查的部分

隔离实例覆盖不到下面这些，发布前在一台干净的 Mac（或新的 macOS 用户）上用 `dist/Amai-X.Y.Z.zip` 走一遍：

1. **屏幕录制权限**：引导的权限页点「授权」→ 系统弹窗 → 在系统设置里打开开关 → 回到引导，状态变为已授权；完成引导时自动重新启动，重新启动后开始记录（菜单栏图标变为记录中）。
2. **辅助功能权限**：点「授权」出现系统弹窗；授权后状态即时变为已授权，不需要重新启动；不授权也能完成引导并记录。
3. **记忆模型的三种来源**（2026-12-20 起没有内置的本地模型，ADR-0023），各自从"什么都没装 / 没登录"的状态开始：
   - API Key / 外部模型服务：保存 Key、测试连接、保存并应用时出现发送范围的确认；自定义端点（OpenAI 兼容）的 Key 可以不填，指向本机地址
     （`localhost`、`127.0.0.1`、`::1`）时不需要确认，其他地址（包括局域网）按远程处理、需要确认；
   - ChatGPT 订阅：浏览器登录、选模型、保存并应用时的确认；
   - Claude 订阅：没装 Claude Code、装了没登录、已登录三种状态下的提示，保存并应用时的确认。

   另外检查「设置 → 助手」里的向量服务：可以不配置；远程地址保存前确认。
   **助手（Amai Agent）**：引导里三种选择各走一遍——不启用；装在这台 Mac 上（第一次会下载执行层，要联网，随后在浏览器里登录 Claude 或 ChatGPT）；连接另一台机器（填地址，那台机器会显示配对码；没有屏幕时在那里运行 `amai-agent clients pair` 看码）。
4. **「稍后设置」**：完成引导后只保存屏幕记录；活动页说明记忆生成没有开启；之后在「设置 → 模型」里选好并打开开关，开始生成。
5. **从 v0.3.x 升级**（先装 v0.3.x 用一会儿，再 `brew upgrade` 或替换 App）：第一次启动由 Hub 接管，之后按原来的状态继续记录、记忆照常生成；原来选了"本地模型"的安装升级后读作未配置，界面提示选择模型。
   另装一次 v0.2.1 的数据（没有升级到 v0.3.x）再装新版本：应当看到"先安装 v0.3"的说明，数据不被改动。
6. **界面语言**：英文、日文下把引导与设置各走一遍，看有没有截断或没翻译的文字。

## Hub 接管的隔离验证（Host–Client 重构阶段 5 起）

`scripts/verify-hub-adoption.sh` 用打包好的 `amai-hub`，在 `/tmp` 下的临时目录里（`HOME` 也指过去，凭据存文件、不做定时备份、不运行记忆生成、
不启动推理服务）走三种情形：全新安装；冻结的 v0.3 合成库（`src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store`，补上 v0.3.x 应用建库时写的
记忆真相标记）的接管、经协议读、接管后删除再按快照回滚、不写入按 reverse 回滚；故障注入的构建在 13 个检查点各 kill -9 一次之后的恢复与再接管。
每种情形断言接管前后逐表等价（基线表的行数与内容摘要）、全文索引重建后检索结果一致、回滚之后回到原状（或者删除的数据不回来；reverse 回滚
不比较 Hub 定时导出记下的 `export_file`），回滚后的库是 Swift 应用能用的 v7 库（sqlite3 的完整性检查、迁移记录正好是 v1–v7、各表行数）。
不碰 `~/Library/Application Support/Amai`。

```bash
AMAI_VARIANT=official AMAI_APP_DIR=.build/host-client-bundle/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh release
./scripts/verify-hub-adoption.sh --app .build/host-client-bundle/Amai.app
```

## 从 0.2.x 升级到 0.3.0

> 这一节是 v0.3.0 的说明。v0.3.0 之后的版本不再包含应用内迁移（ADR-0022 第 5 条）：v0.2.x 的用户要先安装 v0.3.x 完成迁移，再升级；
> 新版本遇到只有 v0.2 数据的安装会拒绝并说明（见「安装与升级的验证」）。下面"模型"一条里的"本地模型"在 v0.3.0 之后已删除（ADR-0023）。

- **第一次启动会迁移数据**。0.2.x 的记忆是 Markdown 文件；0.3.0 把记忆、活动与屏幕记录放进本机的主数据库（`~/Library/Application Support/Amai/store/`）。升级后第一次启动只出现升级窗口：说明变化 → 备份并迁移 → 权限 → 确认记忆模型 → 重新启动。迁移完成之前不记录屏幕。
- **迁移不删除旧数据**：旧的记忆归档（`<记忆目录>/.archive/pre-sqlite-<时间>/`）、`extracted/`、`snapshots/`、升级备份（`upgrade-backup-<时间>/`）都留在磁盘上，占用会增加；确认新版本正常后在「设置 → 高级」里删除。
- **失败时**：提交点（写下真相标记）之前任何一步失败或被中断，主数据库恢复到迁移前的状态，记忆目录（除新增的归档外）、`extracted/` 与配置文件不被改动，仍可继续使用 0.2.x。等待迁移期间应用启动时也不重写 `config.json`。
- **重新确认记忆模型**：新架构下记忆模型直接读取屏幕记录。选用云端模型时，屏幕文字（凭据与密码管理器里的内容除外）会发送给该服务，比 0.2.x 的范围（活动摘要与记忆文本）大。迁移后记忆生成先关闭，确认后才开启；跳过则只保存屏幕记录。
- **隐私默认值的变化**：屏幕文字默认一直保留，脱敏后的画面默认保留 30 天（0.2.x 只把截图保留在 72 小时的缓冲里）。
- **MCP**：0.2.x 的 `mcp.categories` 不换算成新的授权。升级后外部客户端读不到记忆，要在「设置 → 隐私」里按客户端重新授权（[mcp.md](mcp.md)）。
- **模型**：0.2.x 的"屏幕理解模型"一步不再存在；`extraction.modelTag` 现在只表示记忆模型选"本地模型"时用的模型。记忆模型的四种来源在界面上并列。验证范围：截至 2026-12-06，记忆生成在真实数据上长期运行过的只有 Claude 订阅（Claude Code，Sonnet）；本地模型、API Key、ChatGPT 订阅的路径已实现，发布前的最后一轮验证会实际运行它们，结果尚未产生。发布说明里按实际结果如实写明。

### 降级回 0.2.1

- 迁移提交之前：什么都不用撤销，直接装回 0.2.1 即可。
- 迁移成功之后：仍可以装回 0.2.1。它读记忆目录里导出的 Markdown，忽略 `store/`。注意两点：0.2.1 会把 `config.json` 重写成不含新段落（`observations`、`memoryGeneration` 等）的样子；降级期间 0.2.1 对 Markdown 的改动，再次升级时**不会**被导入——那时真相标记已经存在，这些文件被当作与导出冲突的外部修改（保留在原处，数据库里的版本另存到 `.conflicts/`）。
- 开发者的事后回滚工具：`amai-store memory-switch rollback`（要求应用已退出；不随 App 分发；只在 v0.3.0 的源码里有，2026-12-20 随 Swift 后端删除）。

## 发布前的推理检查

已没有内置推理（ADR-0023），发布前不再有加载本地模型的检查。`verify-bundle.sh` 不调用任何模型。App 里原来的 `--inference-check`、`--assistant-check`、`--assistant-access-check`（在隔离预览里加载本地模型、走助手的装配路径）已删除（2026-12-20）：隔离预览不再打开任何数据库（改用内存里的合成数据），这几项检查依赖的主数据库与 Markdown 索引都不在了。本地模型的集成测试（`AMAI_MLX_INTEGRATION=1`）随 MLX 一起删除。

外部模型服务与向量服务的接入由 Go 的测试覆盖：`src/hub/e2e` 在回环地址上起假的 OpenAI 兼容服务（对话与 `/embeddings`），检查不填 Key 时没有发送 Authorization、向量服务被调用；本机 / 远程的判定（`domain.IsOnDeviceURL`）有单元测试（`src/hub/internal/domain/endpoint_test.go`）；`src/hub/internal/llm/openaicompat` 有向量客户端的单元测试。对真实的外部服务（Ollama、llama.cpp 等）的端到端运行没有作为发布检查。

### 设置页截图（2026-12-08）

`--memory-preview <目录> --settings-tour <输出目录> [-tour-expand-examples YES] -AppleLanguages '(en)'`：把「设置 → 助手」（没有启用时的样子）与隐私设置页放在检查自己的窗口里（与设置窗口同宽），从上到下逐屏截图。`--onboarding-tour` 也逐屏截取能滚动的步骤。不切换设置窗口的标签：预览与正式安装共用偏好设置。

## 应用内更新（2026-11-18）

参考 Eira：`UpdateController`（App）与 `AppUpdate`（AmaiCore，纯逻辑与测试）。

- 启动 15 秒后检查一次 `https://api.github.com/repos/Penrose0v0/Amai/releases/latest`，之后每 6 小时一次；只读取公开的版本号，不发送用户数据，失败时静默跳过。草稿与预发布不算新版本。隔离预览模式不联网检查。
- 有新版本：菜单栏图标换成蓝色（非模板图片：Amai 符号着色为蓝色，警告符号用调色板符号），菜单最上方出现「更新到 vX」。
- Homebrew 安装的副本（在「应用程序」文件夹，且 Caskroom 中有 amai）：确认后像退出一样收尾（视频分段正常结束），由独立的 `/bin/sh` 运行 `brew upgrade --cask amai`，输出写入日志文件，结束后无论成败都重新打开 App。不能在 Amai 进程内等待：cask 的 `uninstall quit` 会在升级时退出 Amai。
- 重新打开后读取升级记录（`$TMPDIR/amai-update/`）：退出码为 0 且版本确实变新才算成功；否则菜单中显示「更新到 vX 失败」与 brew 输出的最后几行，并提供「打开下载页面」。「更新到 vX」按钮同时就是重试。
- 其他副本（开发构建、手动下载）不能原地升级，点击后打开下载页面。
- 在预览中查看效果：`--memory-preview <目录> --preview-update 0.2.0`；`--menubar-tour <输出目录>` 截取菜单栏图标。

## 隔离预览的启动参数

都要与 `--memory-preview <目录>` 一起用（`./scripts/memory-preview.sh` 会建临时目录并补上它）；预览不打开任何数据库，读内存里的合成数据（修改只在这次启动里有效），不读写真实数据、配置与钥匙串，不启动采集、记忆生成或模型调用。

| 参数 | 用途 |
|---|---|
| `--memory-preview-tour <输出目录>`、`--tour-appearance light\|dark`、`--tour-only <前缀>` | 截取主窗口各页面；`--tour-only flow` 走查交互，`--tour-only people` 只截人物相关画面 |
| `--preview-scale empty\|large`、`--preview-recording paused\|generation-off`、`--preview-identify fail` | 换合成数据的规模、活动页的状态、识别人物失败的样子 |
| `--onboarding-tour <输出目录>` | 截取首次使用引导的每一步（升级窗口与 `--upgrade-tour` 2026-12-20 随应用内迁移删除） |
| `-preview-model-source apiKey\|chatgptPlan\|claudeCode`、`-preview-claude ok\|loggedOut\|missing` | 模型页直接选中一个来源、给出 Claude Code 的检测结果（单连字符的"键 值"写法） |
| `--menubar-tour <输出目录>`、`--preview-update <版本>` | 菜单栏图标与"有新版本"的菜单 |

2026-12-20 删除的参数：`--inference-check`、`--assistant-check`、`--assistant-access-check`（见"发布前的推理检查"）；`--upgrade-tour`（随应用内迁移删除）。`-preview-model-source` 的取值 `local` 现在表示"未配置"（本地模型已删除），不再列出。

v0.3.0 删除的参数：`--memory-preview-legacy`（旧窗口）、`--consolidate-today`、`--update-general`、`--memory-eval`（旧整理与它的评测；评测改用 `amai-memory eval` 与 `amai-bench`）。

## 签名与公证

- 签名身份与开发构建相同（`bundle.sh`：`AMAI_SIGN_IDENTITY` → Apple Development → 自签名 → ad-hoc）。签名身份保持不变，用户升级后屏幕录制授权与钥匙串授权才能继续有效。
- 签名信息（证书名称、团队 ID）会随 App 分发，任何人都可以用 `codesign -dvv` 看到。
- 目前**没有公证**：Gatekeeper 会拦截带隔离属性的 App。cask 在安装后用 `postflight_steps` 去掉隔离属性；手动下载 zip 的用户需要执行 `xattr -dr com.apple.quarantine /Applications/Amai.app`。
- `amai-hub` 与 `amai-mcp` 逐个签名（Go 的可执行文件不在嵌套 bundle 里，`--deep` 不会补签）。2026-12-16 只用 ad-hoc 签名验证过
  （`verify-bundle.sh` 的 `codesign --verify --strict`）。
- 将来公证的步骤（**没有实际执行过**）：
  1. 用 Developer ID Application 证书与 hardened runtime 签名：`AMAI_VARIANT=official AMAI_SIGN_IDENTITY="Developer ID Application: …" AMAI_CODESIGN_FLAGS="--options runtime --timestamp" ./scripts/bundle.sh release`；
  2. `ditto -c -k --keepParent .build/dist/Amai.app Amai.zip && xcrun notarytool submit Amai.zip --keychain-profile <配置> --wait`；
  3. `xcrun stapler staple .build/dist/Amai.app`，重新打 zip。
  hardened runtime 下 `Amai` 是否需要额外的 entitlement 没有验证过；Go 的 `amai-hub` 不需要 JIT。

## 卸载时删除与保留的数据

| 命令 | 删除 | 保留 |
|---|---|---|
| `brew uninstall --cask amai` | App（cask 的 `uninstall quit` 会先退出 Amai，让录制正常收尾） | 全部数据 |
| `brew uninstall --zap --cask amai` | 另外把 `~/Library/Application Support/Amai` 移到废纸篓——**包括主数据库：屏幕记录、活动记录与记忆**，以及配置、原始缓冲、索引、助手的对话记录、升级前的备份——和缓存、偏好设置 | 记忆目录（默认 `~/.amai/memory`）里的 Markdown 导出 |

- v0.3.0 起记忆的真相在主数据库里，`--zap` 会把它移走；这与 0.2.x 不同（那时记忆就是 `~/.amai/memory` 里的文件，任何卸载方式都不删）。
- `--zap` 之后记忆目录里留下的是最后一次 Markdown 导出。v0.3.0 重新安装时会把它当作待迁移的旧数据，经升级流程重新导入；v0.3.0 之后的版本没有应用内迁移：
  - 导出目录里有标记文件 `.amai-export.json`（列出导出写下的文件与哈希，每轮导出更新）时，对得上的文件不算 v0.2 的数据，照常从空的数据库开始。它们原样留着，也不会导入；新的导出不覆盖它们，同名的写进 `.conflicts/`；
  - 没有标记的（v0.3.0 的导出）、之后被改过的、不是导出写下的 `.md`，照旧当作 v0.2 的数据、拒绝接管（要导入只能先装 v0.3.x，不要的话先移走目录）。
- 屏幕记录、证据关联、隐私等级与人物档案不在 Markdown 里，无法恢复。
- 带内置推理的版本（v0.3.x 与 `refactor/host-client` 的构建）下载的本地模型在 Hugging Face 缓存中，与其他应用共用，不会删除；之后的版本不再使用也不碰它们。
