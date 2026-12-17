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
| `packaging/homebrew/amai.rb.template` | cask 模板；`release.sh` 填入版本与 sha256 |
| `scripts/release.sh` | Release 构建、检查、打包、生成 cask 与发布说明，打印发布命令；**不发布** |
| `scripts/verify-bundle.sh` | 检查 App 是否完整可分发 |
| `scripts/build-host.sh` | 构建随 App 分发的 Go Host（正式构建，检查没有测试代码；`bundle.sh` 调用） |
| `scripts/verify-host-adoption.sh` | Host 接管 Swift 主数据库的三种安装情形（全新、从 v0.3.x 升级、升级中途被杀），隔离实例、合成数据 |
| `scripts/verify-instance.sh` | 在隔离环境里验证全新安装与升级（见「安装与升级的验证」） |
| `scripts/set-version.sh` | 设置版本号 |
| `docs/releases/vX.Y.Z.md` | 手写的发布说明（可选）。存在时 `release.sh` 原样使用它，否则由上一个 tag 以来的提交记录生成 |

## 发布一个版本

1. 设置版本号（唯一来源是 `Resources/Info.plist`；`amai-mcp` 从 App 的 Info.plist 读取同一版本）：

   ```bash
   ./scripts/set-version.sh 0.2.0     # 版本号设为 0.2.0，构建号加 1
   git commit -am "chore: release v0.2.0"
   ```

2. 构建并打包（要求工作区干净；本地试打包可加 `--allow-dirty`）：

   ```bash
   ./scripts/release.sh
   ```

   - App 组装在 `.build/dist/Amai.app`，不退出、不替换正在运行的开发版，不读写用户数据。
   - 依次执行 `bundle.sh release`（MLX metallib、`amai-mcp`、`amai-agent-relay`、界面翻译、SwiftPM 资源 bundle、Swift 运行库、签名）→ `verify-bundle.sh` → `ditto` 打包。
   - 产出 `dist/Amai-X.Y.Z.zip`、`dist/amai.rb`、`dist/RELEASE_NOTES-X.Y.Z.md`（`dist/` 不提交）。发布说明取自 `docs/releases/vX.Y.Z.md`（有的话；v0.3.0 有），否则列出提交记录。

3. 按脚本最后打印的命令发布：推送 tag → `gh release create` 上传 zip → 把 `dist/amai.rb` 复制到 tap 仓库的 `Casks/amai.rb` 并推送。

## App 里的程序（阶段 5 起）

| `Contents/MacOS/` | 说明 |
|---|---|
| `Amai` | App |
| `amai-mcp`、`amai-agent-relay` | 外部 MCP 的入口、Claude Code 引擎的内部转接 |
| `amai-host` | Go Host（`scripts/build-host.sh`：darwin/arm64、纯 Go、`-trimpath`、版本号与 App 相同；不带 `amai_testcontrol` / `amai_faultinject` 标签，构建后检查） |
| `amai-inference` | 本地推理服务；与 `mlx.metallib` 同目录 |

开关 `hostReadPath` 打开时 App 以子进程启动并监管 `amai-host` 与 `amai-inference`（docs/host-client-architecture.md §8.8）。构建需要 `go`（`brew install go`）。
`bundle.sh` 缺省打**开发变体**（"Amai Dev"，`com.amai.app.dev`，`.build/dev/Amai Dev.app`，数据与钥匙串和正式安装分开），`AMAI_VARIANT=official` 才是正式身份；不再写 `.build/Amai.app`（见 [switch-to-host.md](switch-to-host.md)「实例隔离」）。开发时打到别的目录：`AMAI_VARIANT=official AMAI_APP_DIR=.build/host-client-bundle/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh release`。

## verify-bundle.sh 检查的内容

- 版本号与预期一致；`Amai`、`amai-mcp`、`amai-agent-relay`、`amai-inference`、`amai-host` 为 arm64，签名有效；
- `amai-host` 是正式构建（构建标签、二进制里没有测试控制服务与故障注入、`version` 不报告测试构建），版本与 App 相同；在临时目录里启动，
  `SessionService.Hello` 的协议版本与 App 兼容，SIGTERM 后正常退出；`amai-inference --help` 能启动（不加载模型）；
- `mlx.metallib` 在可执行文件旁边（MLX 在那里查找）；
- `zh-Hans` / `en` / `ja` 的界面翻译与权限说明；SwiftPM 资源 bundle 都有 Info.plist；
- 动态库只链接系统库与 `Contents/Frameworks`，rpath 不含 Xcode 或 `/Users/` 路径；
- 代码签名完整有效（`codesign --verify --strict --deep`）；
- `amai-mcp` 能完成 MCP 握手、列出五个工具（`search_memory`、`get_timeline`、`get_memory`、`search_observations`、`get_observation`）、版本号与 App 一致，默认关闭（使用临时配置，不读取任何记忆）。

## 安装与升级的验证

v0.3.0 起启动时按安装状态分三条路（ADR-0017，architecture.md §2.8），发布前三种情形都要在隔离环境里走一遍，不碰正式安装的数据：

| 情形 | 起点 | 应当看到 |
|---|---|---|
| 全新安装 | 空的替身主目录 | 出现首次使用引导，没有升级窗口；启动时主数据库已建、真相标记已写（先于第一次 Markdown 导出）；点"开始记录"之前不采集 |
| 从 v0.2.1 升级 | `fixture` 写入的 v0.2.1 格式数据（Markdown 记忆、`extracted/`、不含新段落的 `config.json`） | 只有升级窗口，不采集；迁移后记忆、活动、笔记的数量与源数据对得上，备份与归档都在，源文件未被改动；记忆生成在确认模型之前是关闭的 |
| 已经迁移过的安装升级 | 主数据库里已有真相标记的替身主目录（上一情形完成后的同一个目录；用 `amai-store memory-switch` 切换过的开发实例属于这种情形） | 直接正常启动，不出现升级窗口；Markdown 导出照常更新 |

另外在第二种情形里检查失败与中断：迁移途中强制退出后再启动，应当先恢复到迁移前的状态再继续。

引导是否出现由偏好设置决定（`amai.onboardingCompleted`，或记录过采集状态 `amai.captureIntent`）：真实的升级用户已经有采集状态，升级后不会看到引导；隔离实例的偏好设置一开始是空的，迁移之后会看到引导。要模拟已经用过的用户，写 `amai.onboardingCompleted`（`defaults write com.amai.app.verify amai.onboardingCompleted -bool true`），不要写 `amai.captureIntent`（见下面的注意事项）。

`scripts/verify-instance.sh` 提供隔离的实例：

- 验证用的包另取标识符 `com.amai.app.verify`：偏好设置、屏幕录制授权与钥匙串前缀都与正式安装分开（只换主目录不够，偏好设置不跟着主目录走，隔离实例会读到正式安装的"已完成引导、正在记录"）。
- **不要让隔离实例开始记录**：从终端直接启动的进程会沿用终端自己的屏幕录制授权。验证时不要给隔离实例设置"正在记录"的状态（偏好设置 `amai.captureIntent`），也不要在它的引导里点「开始记录」——没有这个状态它不会开始采集。
- 数据目录与记忆目录经 `CFFIXED_USER_HOME` 指到替身主目录。

```bash
AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app ./scripts/bundle.sh       # 先打一个包（不替换日常运行的实例）
./scripts/verify-instance.sh build                              # 复制成 .build/verify/Amai.app 并改标识符、重新 ad-hoc 签名
H=$(mktemp -d)
./scripts/verify-instance.sh fixture "$H" zh                    # 可选：写入 v0.2.1 格式的合成数据（zh | en | ja）；全新安装跳过这一步
./scripts/verify-instance.sh run "$H"                           # 在替身主目录里启动（前台）
./scripts/verify-instance.sh state "$H"                         # 只打印数量：标记、各表行数、记忆文件数、备份与迁移日志
./scripts/verify-instance.sh defaults read                      # 隔离实例自己的偏好设置；另有 defaults write <键> <值> 与 defaults reset
```

`run` 后面的参数原样传给 App。下面三个参数**只在变体包里生效**（包标识符形如 `com.amai.app.*`，正式的包忽略它们；`Sources/Amai/VerifyRun.swift`）：

| 参数 | 作用 |
|---|---|
| `--verify-report <目录>` | 启动几秒后把这次启动的状态写成 `report.txt`（安装状态、是否显示引导或升级窗口、采集与记忆生成的状态、数据库里的数量与标记；没有任何内容），截下本应用自己打开的窗口，然后退出 |
| `--verify-migrate` | 处在"需要迁移"状态时，像用户点了「备份并迁移」一样执行迁移，把结果（数量、是否恢复、诊断信息）写进报告 |
| `--verify-finish-later` | 迁移成功后像用户选了「稍后设置」一样走完升级窗口，不重新启动，直接退出 |
| `--verify-allow-heavy-work` | 用合成的屏幕记录验证记忆模型的各个来源时用：不看电源档位（它要到开始记录时才开始监测），允许记忆生成运行；同时「继续记录」不起作用，保证这个实例里不会混进真实的屏幕内容（做法见 `eval/experiments/E17-memory-model-sources/`） |
| `--verify-open-settings <页>` | 启动后打开设置窗口的这一页（`general`、`perception`、`model`、`assistant`、`privacy`、`status`、`advanced`）。隔离实例的菜单栏图标与正式安装的一模一样；需要人在这个实例里操作（例如登录 ChatGPT）时直接把窗口打开 |

v0.3.0 的验证记录在 roadmap.md「v0.3.0 发布准备」。在真实数据的副本上演练时，副本的配置里必须先把 `memoryGeneration.enabled` 设为 `false`、`memory.root` 设为 `~/.amai/memory`（否则隔离实例会用配置里的云端模型处理真实数据，或把导出写进真实的记忆目录），并且只输出数量与哈希，用完立即删除。

### 需要人手检查的部分

隔离实例覆盖不到下面这些，发布前在一台干净的 Mac（或新的 macOS 用户）上用 `dist/Amai-X.Y.Z.zip` 走一遍：

1. **屏幕录制权限**：引导的权限页点「授权」→ 系统弹窗 → 在系统设置里打开开关 → 回到引导，状态变为已授权；完成引导时自动重新启动，重新启动后开始记录（菜单栏图标变为记录中）。
2. **辅助功能权限**：点「授权」出现系统弹窗；授权后状态即时变为已授权，不需要重新启动；不授权也能完成引导并记录。
3. **记忆模型的四种来源**，各自从"什么都没装 / 没登录"的状态开始：
   - 本地模型：下载（进度、取消后续传）、选用、保存并应用；
   - API Key：保存 Key、测试连接、保存并应用时出现发送范围的确认；
   - ChatGPT 订阅：浏览器登录、选模型、保存并应用时的确认；
   - Claude 订阅：没装 Claude Code、装了没登录、已登录三种状态下的提示，保存并应用时的确认。
4. **「稍后设置」**：完成引导后只保存屏幕记录；活动页说明记忆生成没有开启；之后在「设置 → 模型」里选好并打开开关，开始生成。
5. **从 0.2.1 升级**（先装 0.2.1 用一会儿，再 `brew upgrade` 或替换 App）：升级窗口出现、迁移成功、确认模型后重新启动，按原来的状态继续记录；「设置 → 高级」里能看到旧版数据与备份的大小。
6. **界面语言**：英文、日文下把引导与升级窗口各走一遍，看有没有截断或没翻译的文字。

## Host 接管的隔离验证（阶段 5）

`scripts/verify-host-adoption.sh` 用打包好的 `amai-host`，在 `/tmp` 下的临时目录里（`HOME` 也指过去，凭据存文件、不做定时备份、不运行记忆生成、
不启动推理服务）走三种情形：全新安装；`amai-agent synth` 写的合成库（v0.3.x 形态）的接管、经协议读、接管后删除再按快照回滚、不写入按 reverse 回滚；
故障注入的构建在 13 个检查点各 kill -9 一次之后的恢复与再接管。每种情形断言接管前后逐表等价（基线表的行数与内容摘要）、全文索引重建后
检索结果一致、回滚之后回到原状（或者删除的数据不回来），回滚后的库能被 Swift 的 `amai-store` 打开。不碰 `~/Library/Application Support/Amai`。

```bash
AMAI_VARIANT=official AMAI_APP_DIR=.build/host-client-bundle/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh release
./scripts/verify-host-adoption.sh --app .build/host-client-bundle/Amai.app
```

## 从 0.2.x 升级到 0.3.0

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
- 开发者的事后回滚工具：`amai-store memory-switch rollback`（要求应用已退出；不随 App 分发）。

## 发布前的推理检查

`verify-bundle.sh` 不加载模型。每次升级 mlx-swift-lm / mlx-swift 或发布前，用组装好的 App 在隔离预览模式下检查本地推理：

```bash
DIR=$(mktemp -d); mkdir -p "$DIR/memory"
.build/dist/Amai.app/Contents/MacOS/Amai --memory-preview "$DIR" \
    --inference-check <输出目录> --inference-model mlx-community/gemma-4-e4b-it-4bit
cat <输出目录>/inference.json
```

- 在本进程中加载模型（只读 Hugging Face 缓存中的权重），依次做纯文本生成与三项视觉对照：读出合成图片上的文字、说出纯色图片的颜色、同一问题不带图时答不出图中文字。`ok` 为 true 才说明图片真正进入了模型。
- 预览模式不读写真实记忆、配置与原始数据，不启动采集，不影响正在运行的 Amai。
- 加 `--inference-download` 时，未安装的模型先用设置中的同一个下载器下载。

### 助手检查（2026-11-18）

与推理检查同一类：隔离预览模式下用合成记忆和本地模型走一遍助手的真实装配路径，不影响正在运行的 Amai。

```bash
DIR=$(mktemp -d); mkdir -p "$DIR/memory" "$DIR/support/extracted"
cp -R samples/memory-preview/. "$DIR/memory/"
.build/dist/Amai.app/Contents/MacOS/Amai --memory-preview "$DIR" \
    --assistant-check <输出目录> [--assistant-model <模型标签>]
cat <输出目录>/assistant.json
```

- 依次检查：交互式屏幕读取（焦点、显示器与前台窗口截图、OCR；只记录尺寸与耗时）、记忆的向量索引、记忆问答（后端检索并带来源，全程没有工具调用）、追问（"那天"的指代、KV cache 复用）、措辞不同的问题能否靠语义检索答对。`ok` 为 true 表示全部通过。
- 同一个问题问两次并记录各阶段耗时：`coldSubmit` 是不做任何准备直接提交；`conversation[0]` 是先按面板唤出时的流程准备（`prepare`）再提交。`preparedIsFaster`、`prefillHit`、`preparedContextUsed` 三项确认预填充确实被用上。
- 语义检索模型没有下载时 `semanticRecall` 会失败（`memory.embedderInstalled` 为 false）；它是可选的，这种情况下只说明走的是关键词检索。
- 同时截下聊天面板（`chat.png`），只截本应用自己的窗口。
- 屏幕读取需要屏幕录制权限；窗口标题需要辅助功能权限，没有时相应字段为 false，不算失败。
- 本地模型的集成测试：把 `mlx.metallib` 复制到 xctest 可执行文件旁，运行 `AMAI_MLX_INTEGRATION=1 swift test --filter "MLXIntegrationTests|EmbedderIntegration|RetrievalEval"`。分别验证对话的缓存复用与预填充（包括多轮工具调用：每一轮只处理新增的 token，接着缓存算的回答与从头算的一致）、向量模型、以及合成记忆库上的检索质量（关键词与混合检索的对比）。

### 助手的访问控制检查（2026-12-08）

```bash
.build/preview/Amai.app/Contents/MacOS/Amai --memory-preview "$(mktemp -d)" \
    --assistant-access-check <输出目录> [--assistant-access-model sonnet]
cat <输出目录>/access.md
```

- 只用合成数据：旧版配置（`memoryCategories`）经 `ConfigStore` 读取、重写；新建一个合成的主数据库，六个主题、活动、笔记与屏幕文字各有 L0–L4 与未分类的条目，每条带唯一的标记。助手与按需分类都用本机已登录的 Claude Code（合成内容会发给 Anthropic），与 App 同一套装配；不读真实屏幕，不加载向量模型。
- 分三段提问：分类器未授权、迁移后的授权、提高部分上限之后。每段按数据库里的最终等级算出助手应当读得到的标记，检查发给模型的全部内容里没有越权的标记，并逐条按助手的主体直接读一遍存储层作对照。`access.md` 末尾为"全部通过"才算通过；`<段名>-sent.txt` 是发给模型的原文。

### 设置页截图（2026-12-08）

`--memory-preview <目录> --settings-tour <输出目录> [-tour-expand-examples YES] -AppleLanguages '(en)'`：把助手设置的前半部分（模型、可读取的内容与等级示例、隐私）与隐私设置页放在检查自己的窗口里（与设置窗口同宽），从上到下逐屏截图。`--onboarding-tour` 也逐屏截取能滚动的步骤。不切换设置窗口的标签：预览与正式安装共用偏好设置。

## 应用内更新（2026-11-18）

参考 Eira：`UpdateController`（App）与 `AppUpdate`（AmaiCore，纯逻辑与测试）。

- 启动 15 秒后检查一次 `https://api.github.com/repos/Penrose0v0/Amai/releases/latest`，之后每 6 小时一次；只读取公开的版本号，不发送用户数据，失败时静默跳过。草稿与预发布不算新版本。隔离预览模式不联网检查。
- 有新版本：菜单栏图标换成蓝色（非模板图片：Amai 符号着色为蓝色，警告符号用调色板符号），菜单最上方出现「更新到 vX」。
- Homebrew 安装的副本（在「应用程序」文件夹，且 Caskroom 中有 amai）：确认后像退出一样收尾（视频分段正常结束），由独立的 `/bin/sh` 运行 `brew upgrade --cask amai`，输出写入日志文件，结束后无论成败都重新打开 App。不能在 Amai 进程内等待：cask 的 `uninstall quit` 会在升级时退出 Amai。
- 重新打开后读取升级记录（`$TMPDIR/amai-update/`）：退出码为 0 且版本确实变新才算成功；否则菜单中显示「更新到 vX 失败」与 brew 输出的最后几行，并提供「打开下载页面」。「更新到 vX」按钮同时就是重试。
- 其他副本（开发构建、手动下载）不能原地升级，点击后打开下载页面。
- 在预览中查看效果：`--memory-preview <目录> --preview-update 0.2.0`；`--menubar-tour <输出目录>` 截取菜单栏图标。

## 隔离预览的启动参数

都要与 `--memory-preview <目录>` 一起用（`./scripts/memory-preview.sh` 会建临时目录并补上它）；预览不读写真实数据、配置与钥匙串，不启动采集、记忆生成或模型调用。

| 参数 | 用途 |
|---|---|
| `--memory-preview-tour <输出目录>`、`--tour-appearance light\|dark`、`--tour-only <前缀>` | 截取主窗口各页面；`--tour-only flow` 走查交互，`--tour-only people` 只截人物相关画面 |
| `--preview-scale empty\|large`、`--preview-recording paused\|generation-off`、`--preview-identify fail` | 换合成数据的规模、活动页的状态、识别人物失败的样子 |
| `--onboarding-tour <输出目录>`、`--upgrade-tour <输出目录>` | 截取首次使用引导的每一步；截取升级窗口的每一步与迁移的各种结果（只摆状态，不执行迁移） |
| `-preview-model-source local\|apiKey\|chatgptPlan\|claudeCode`、`-preview-claude ok\|loggedOut\|missing` | 模型页直接选中一个来源、给出 Claude Code 的检测结果（单连字符的"键 值"写法） |
| `--menubar-tour <输出目录>`、`--preview-update <版本>` | 菜单栏图标与"有新版本"的菜单 |
| `--inference-check …`、`--assistant-check …` | 见上面两节 |

v0.3.0 删除的参数：`--memory-preview-legacy`（旧窗口）、`--consolidate-today`、`--update-general`、`--memory-eval`（旧整理与它的评测；评测改用 `amai-memory eval` 与 `amai-bench`）。

## 签名与公证

- 签名身份与开发构建相同（`bundle.sh`：`AMAI_SIGN_IDENTITY` → Apple Development → 自签名 → ad-hoc）。签名身份保持不变，用户升级后屏幕录制授权与钥匙串授权才能继续有效。
- 签名信息（证书名称、团队 ID）会随 App 分发，任何人都可以用 `codesign -dvv` 看到。
- 目前**没有公证**：Gatekeeper 会拦截带隔离属性的 App。cask 在安装后用 `postflight_steps` 去掉隔离属性；手动下载 zip 的用户需要执行 `xattr -dr com.apple.quarantine /Applications/Amai.app`。
- `amai-host` 与 `amai-inference` 与其他辅助程序一样逐个签名（Go 的可执行文件不在嵌套 bundle 里，`--deep` 不会补签）。2026-12-16 只用 ad-hoc 签名验证过
  （`verify-bundle.sh` 的 `codesign --verify --strict`）。
- 将来公证的步骤（**没有实际执行过**）：
  1. 用 Developer ID Application 证书与 hardened runtime 签名：`AMAI_VARIANT=official AMAI_SIGN_IDENTITY="Developer ID Application: …" AMAI_CODESIGN_FLAGS="--options runtime --timestamp" ./scripts/bundle.sh release`；
  2. `ditto -c -k --keepParent .build/dist/Amai.app Amai.zip && xcrun notarytool submit Amai.zip --keychain-profile <配置> --wait`；
  3. `xcrun stapler staple .build/dist/Amai.app`，重新打 zip。
  hardened runtime 下 `amai-inference`（MLX、Metal）与 `Amai` 是否需要额外的 entitlement 没有验证过；Go 的 `amai-host` 不需要 JIT。

## 卸载时删除与保留的数据

| 命令 | 删除 | 保留 |
|---|---|---|
| `brew uninstall --cask amai` | App（cask 的 `uninstall quit` 会先退出 Amai，让录制正常收尾） | 全部数据 |
| `brew uninstall --zap --cask amai` | 另外把 `~/Library/Application Support/Amai` 移到废纸篓——**包括主数据库：屏幕记录、活动记录与记忆**，以及配置、原始缓冲、索引、助手的对话记录、升级前的备份——和缓存、偏好设置 | 记忆目录（默认 `~/.amai/memory`）里的 Markdown 导出 |

- v0.3.0 起记忆的真相在主数据库里，`--zap` 会把它移走；这与 0.2.x 不同（那时记忆就是 `~/.amai/memory` 里的文件，任何卸载方式都不删）。
- `--zap` 之后记忆目录里留下的是最后一次 Markdown 导出。以后重新安装时，应用会把它当作待迁移的旧数据，经升级流程重新导入；屏幕记录、证据关联、隐私等级与人物档案不在 Markdown 里，无法恢复。
- 下载的本地模型在 Hugging Face 缓存中，与其他应用共用，不会删除。
