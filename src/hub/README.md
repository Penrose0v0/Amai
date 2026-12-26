# Amai Hub（Go）

Hub 是 Amai 的中心权威数据源：摄入与复检、去重、主数据库、记忆生成、检索、人物、隐私分类、访问控制、全部模型调用、对外接口（ADR-0019；名称见 ADR-0022，模型接入见 ADR-0023）。设计见 `docs/host-client-architecture.md` §7（写于改名之前，那里叫 Host），现状见 `docs/architecture.md` §11。

- 模块路径：`github.com/Penrose0v0/Amai/src/hub`。Go 1.27。
- 只有 `internal/store` 可以导入数据库驱动；模型调用只经 `internal/llm`（Claude Code 经 `internal/claudecode`）。
- 与 Node 必须一致的确定性逻辑在 `internal/textrules`，一致性由 `src/proto/conformance/` 下的向量测试保证；只由 Hub 使用的冻结参照在 `testdata/spec/`。
- 记忆生成的 Agent 运行时是 `internal/toolloop`，Claude Code 执行器是 `internal/claudecode`（原来的 `internal/agent`、`internal/agentmcp`；错误字符串里的 `agent:`、`agentmcp:` 前缀没有改）。
- 磁盘、数据库、钥匙串与线上协议里的 `host` 旧名（`host.json`、`host.lock`、`host_settings`、`com.amai.host`、`HostSettings` 等）是持久化的名字，不改：对照表在 `docs/architecture.md` §11.6。

```sh
cd src/hub && go vet ./... && go test ./...
```

## amai-hub

`cmd/amai-hub` 是 Hub 的可执行文件：传输层、设备认证与摄入、查询服务、助手 RPC、按需分类、检索、对外 MCP、定时导出、后台任务、备份与恢复、记忆生成。

```sh
go build -o amai-hub ./cmd/amai-hub
amai-hub serve        # 启动。默认数据目录是 Amai-Host（不是 macOS 应用的 Amai），默认只开本机通道（Unix socket，Windows 上是命名管道）
amai-hub serve --memory-generation=off   # 本次进程不运行记忆生成（接管演练、截图比对）；设置表不变
amai-hub serve --exit-when-idle 10m      # 按需启动：没有连接、持续 10 分钟后自行退出（host.json 里 on_demand）
amai-hub serve --exit-with-parent        # 启动它的进程关掉给它的标准输入（管道）、或者退出之后，优雅退出
amai-hub stop         # 让运行中的 Hub 优雅退出（与 SIGTERM 相同），等到它放开数据目录才返回
amai-hub mcp --token-file t --start-hub --hub-socket … [--app-lock …] [--swift-root …]   # App 不在时按需起只读的 Hub
amai-hub pair         # 让运行中的 Hub 生成配对码，打印地址、Hub 证书指纹与配对码
amai-hub mcp --url https://<地址>:<端口>/mcp --fingerprint <指纹> --token-file token.txt   # 另一台机器上的 Hub 的 MCP（ADR-0027）
amai-hub devices list | revoke <标识>   # 登记过的设备；吊销立即生效（令牌、登录、开着的流），已上报的数据保留
amai-hub doctor       # 不含内容的诊断状态：完整性、水位与积压、缺口、墓碑确认、后台任务、备份、MCP、助手
amai-hub settings --mcp on --export-dir /abs/path --backup on   # 契约里还没有的 Hub 设置与定时备份的开关（经运行中的 Hub）
amai-hub mcp-token issue --client claude-desktop --out token.txt   # 对外 MCP 的令牌（list / revoke <标识>）
amai-hub mcp --token-file token.txt                 # 外部 Agent 以子进程启动：stdio 薄转发到运行中的 Hub
amai-hub backup       # 手动备份（不受定时备份的开关影响）：Hub 运行时经它生成；停着时直接生成（--dir、--keep、--list）
amai-hub restore --from <备份目录>   # 要求 Hub 已停止；中途失败后再执行一次即可继续
amai-hub adoption run --data-dir <Amai>/store [--swift-root <Amai>] [--memory-dir …]   # 接管 v0.3.x（Swift 应用）的主数据库（备份、演练、核对、提交点）
amai-hub adoption status | recover | rollback [--mode reverse|snapshot]               # 状态、恢复中断的接管、回到 v0.3.x 能打开的状态
amai-hub version
```

- 启动配置：文件（TOML 的子集，见 `cmd/amai-hub/config.go`；一体形态下是 `host-run/host.toml`）、环境变量 `AMAI_HUB_*`、命令行，后者覆盖前者；读不出来时拒绝启动。
  凭据 `secrets`（keyring | file）与 `keyring_prefix`、对外 MCP `mcp_listen`、备份 `backup_dir` / `backup_keep` / `backup_interval_hours` / `backup_after_erase` 也在这里。
  已移除的内置推理服务的 `inference` / `inference_token_file`（与环境变量 `AMAI_HUB_INFERENCE`、`AMAI_HUB_INFERENCE_TOKEN_FILE`）仍然认得：读到时忽略，
  启动时记一条警告（旧的配置不报错）。模型都是外部服务，由 Hub 按设置直接调用（见下面的"模型"）。
- 其他设备要连接时设置 `listen`（TLS 1.3，自签证书，Node 按指纹固定），或在运行中用 `PUT /v1/admin/network {"listen": "<地址>:<端口>"}` 打开、改换与关闭（空字符串；
  只接受本机 socket 上的 owner；地址打不开是 409，不影响正在用的本机 socket；不保存，重启后回到启动配置）。App 用的是后一种。同机的 Node 经本机通道与数据目录里的本地令牌连接，不需要配对。
- 数据目录里是 v0.3.x（Swift 应用）的数据库时拒绝启动，除非带 `--adopt-swift-database`：它走与 `adoption run` 相同的完整流程（`internal/adopt`，
  docs/host-client-architecture.md §8.8）。有一次没有完成的接管时 serve 以退出码 2 拒绝启动。只有 v0.2.x 的旧数据（Markdown 记忆、旧的抽取结果）而没有数据库，
  或 Swift 的库还没有"数据库是记忆的真相"的标记而有旧数据时，`adoption run` 以**退出码 4** 拒绝（`adopt.ErrLegacyData`），不建库、不动旧数据：要先用 v0.3.x 完成迁移。
  全新安装（没有数据库、没有旧数据）时建库、从 `config.json` 导入已有的设置，并写下真相标记。故障注入的测试构建：`-tags amai_faultinject`
  （`AMAI_ADOPT_KILL_AT=<检查点>` 时在那里 kill -9 自己；不要部署）。
- 管理端点 `POST /v1/admin/secrets/import`（owner）：接管时 App 把钥匙串里的 API Key 与 ChatGPT 登录交给 Hub，只填空。
- 包的分工：`internal/auth`（Hub 身份、设备、配对、挑战与令牌、同机对端校验）、`internal/transport`（监听、拦截器、会话服务、图像上传与管理端点）、
  `internal/ingest`（`IngestService`）、`internal/query`（查询与管理服务）、`internal/assistantrpc`（`AssistantService`）、
  `internal/jobs`（后台任务的调度器）、`internal/backup`（备份与恢复）、`internal/app`（装配、启动顺序、后台任务清单、管理端点）。全部包见 `docs/architecture.md` §11.2。
- 备份 = 数据库快照（`VACUUM INTO`）+ 快照引用的图像 + 对话记录 + 清单（哈希、墓碑编号、发件流水位）；不含凭据与可重建的索引。
  恢复时用**当前的**墓碑日志重放备份之后的删除，所以恢复不会让已删除的数据重新出现。
- **定时备份默认关闭**（2026-12-17 用户决定）。开关、份数与间隔在 Hub 的设置表里（Go 的 `store.HubSettings.Backup`：`enabled`、`keep`、
  `interval_hours`，以及只读的 `directory`；契约里是 `HostSettings.backup`），经 `SettingsService.UpdateSettings`（`backup` / `backup.enabled` / `backup.keep` /
  `backup.interval_hours`）、`amai-hub settings --backup on|off` 或 App 的隐私设置页修改，保存后立即生效（开启时立即检查一次：
  没有备份或最近一份比间隔更旧时现在就备份）。启动配置的 `backup_dir` 只表示**位置**；`backup_keep`、`backup_interval_hours` 是设置表里
  没有设置过时的缺省（7 份、24 小时）。设置表里没有选过开关时：
  - 一体形态（App 的监管器启动 Hub，不传备份目录，位置是缺省的 `<数据目录>-backups`，即 `Amai/store-backups`）：关闭；
  - 独立形态显式给出了备份目录（`--backup-dir`、`AMAI_HUB_BACKUP_DIR` 或配置文件的 `backup_dir`）：开启，保持原来"给了目录就定时备份"的语义；
    没有显式给出时与一体形态相同，关闭。
  用户选过以后以设置表为准。接管 v0.3.x 时写成关闭（v0.3.x 没有定时备份）。手动备份（管理端点、`amai-hub backup`）不看开关。
  每份备份约一个数据库大小，图像在同一文件系统上用 clone（其他文件系统硬链接），不额外占空间；已删除的内容留在较早的备份里，
  直到按份数轮换掉（docs/host-client-architecture.md §11.4 的 B7）。
- `--memory-generation=off`（默认 `on`）：只影响本次进程，不写设置表、不进配置文件。记忆生成不启动：不调用模型、
  不写兜底时间线，摄入照常；`StatusService.GetStatus` 里 `enabled` 仍是设置表的值、`running` 为 false、`engine_readiness`
  不设置；"识别人物"返回 `GENERATION_DISABLED`；立即运行的管理端点返回 501；`doctor` 里有 `memory_generation_off_for_process`。
  下一次不带参数启动时照设置表运行。
- **模型**（`internal/llm/modelconfig`，ADR-0023）：来源是 API Key（Anthropic；OpenAI 兼容接口，包括自定义地址的外部模型服务——Ollama、llama.cpp、
  LM Studio 等，自定义地址时 API Key 可以不填）、ChatGPT 订阅、Claude 订阅（Claude Code），以及"未配置"（空值；旧设置里的 `local`、未知取值也读作未配置，
  不改写数据库）。内置的本机模型（MLX、`amai-inference`）已移除。会不会把内容发出本机按地址判定（`domain.IsOnDeviceURL`：`localhost` 与回环地址
  127.0.0.0/8、`::1` 是本机，其他地址包括局域网都是远程）：指向本机的外部模型服务，访问主体是本机引擎、请求不经外发闸门改写、不需要确认；其余来源与云端相同。
- **向量**（可选）：设置表的 `embedding`（`base_url`、`model`、`confirmed_remote`）与凭据 `embedding`（可空）；`openaicompat.EmbeddingClient`
  （`POST {base}/embeddings`）+ `retrieval.ServiceEmbedder`（标识 `embed:<模型>`，远程时经外发闸门）。没有配置、服务不可用、远程服务还没确认（按地址确认，换地址要重新确认）
  时检索只用关键词；换模型后索引里的向量由后台任务 `recall.embed` 重算。助手与对外 MCP 共用同一套混合检索，每个访问主体一个索引文件：
  助手是 `index/assistant-recall.sqlite`，MCP 客户端是 `index/recall/<主体标识的散列>.sqlite`（`internal/app/recall.go`）。
- 模型账户（`ModelAccountService`，`internal/query/model_accounts.go`）：Hub 里只有一个 ChatGPT 会话（`chatgptplan.Session`，
  令牌在 Hub 的凭据存储里），记忆生成、助手、按需分类与登录界面共用。`SignInChatGPT` 是服务端流：Hub 在**它自己所在机器的**
  127.0.0.1 上临时监听回调、先发授权页地址，Node 用浏览器打开，回调到达后换令牌、最后发登录状态；客户端断开即放弃（监听随之关闭）。
  **限制**：SIWC 要求回调到浏览器所在机器的 127.0.0.1，所以只在 Node 与 Hub 同机时可用；跨设备时需要 Node 在自己机器上监听回调、
  把查询参数交给 Hub（`Session.BeginSignIn` / `CompleteSignIn` 已经拆成两步，契约另行追加）。`DetectClaudeCode` 在 Hub 所在机器上
  查找 Claude Code（工作目录 `<数据目录>/claude-cli`），`TestModelConnection` 从 Hub 发一个极小的请求（可以带设置页里还没保存的 Key，
  不写进凭据存储），`DescribeMemoryEngine` 对还没保存的模型设置给出主体名（与 `GetSettings` 同一个推导）。
- 对外 MCP 的 stdio 转发（`amai-hub mcp`）：客户端身份只由令牌决定（每个客户端一个令牌，主体 `external:mcp:<名称>`，只读）。
  兼容新旧两版规范：2025-06-18 / 2025-11-25 的 `initialize` 握手，2026-07-28 的 `server/discover` 与 `_meta` 版本声明
  （转发进程按帧补上 `Mcp-Method` / `Mcp-Name` 标准请求头，缺了 Hub 以 -32020 拒绝），以及 OpenAI Secure MCP Tunnel 在同一个
  stdio 子进程上反复发 `server/discover` 与 `initialize` 的用法（Hub 的端点是无状态的，重复握手不改变身份；吊销的令牌照旧被拒）。
  测试：`internal/mcpserver/forward_compat_test.go`（原始帧）、`e2e/mcp_compat_test.go`（真实进程回放 E22 的隧道收发记录）。
  macOS Node 的 `amai-mcp --client <名称>` 把进程换成 `amai-hub mcp --token-file <令牌>`（外部客户端的配置不用改；改名之前的 `--host-binary`、
  `AMAI_HOST_*` 照样接受）；令牌文件的约定位置是 `<数据目录>/mcp-tokens/<名称>.token`：
  `amai-hub mcp-token issue --client <名称> --out "<数据目录>/mcp-tokens/<名称>.token"`。端到端测试在 Swift 的 `HubMCPForwardingTests`。
  App 的隐私设置页替用户做这一步：给 MCP 客户端加第一条授权时经 `POST /v1/admin/mcp-tokens` 签发并写到这个位置
  （目录 0700、文件 0600），撤销它的最后一条授权时经 `DELETE /v1/admin/mcp-tokens/{id}` 吊销并删掉文件（`AmaiHubReadPath/HubMCPTokens.swift`）。
  `search_memory` 与助手用同一套混合检索（见上面的"向量"），结果按得分排序；没有索引时退回关键词检索（`docs/mcp.md`）。
- 助手（`AssistantService`）用设置表里**助手自己的**模型（`assistant.agent`，契约的 `HostSettings.assistant.model`），不是记忆模型：
  没有选时不可用（没有默认值）；会发出本机的来源要助手自己的确认 `assistant.cloudAcknowledged`（与 `confirmedCloudEngine` 无关），
  指向本机地址的外部模型服务不需要确认；Claude 订阅经 `claudecode.ClaudeCodeClient` 的流式对话（无工具）；
  API Key 与 ChatGPT 订阅与记忆模型共用凭据。`assistant.screenUserInput`（缺省开）决定用户亲手输入的问题是否也经过 L4 检测，
  在 Hub 组装提示词时执行（屏幕上下文与检索到的记忆始终检测）。`GetSettings` / `UpdateSettings` 的 `assistant_status` 给出
  能不能用与原因（`internal/app/services.go` 的 `selectAssistantModel`）。设置表里这三项的键与 `config.json` 的 `assistant` 段相同；
  Hub 运行时不读 `config.json`：建库或接管时由 `adoption run` 导入一次（`internal/adopt/config.go`），之后由 Node 在设置页保存时写入（与记忆模型相同）。
- 数据目录的锁：`serve`、`adoption`、回滚、离线恢复都先锁住 `<数据目录>/host.lock`（flock，Windows 上是 LockFileEx；进程死亡时系统释放）；拿不到时
  `serve` 与 `adoption` 以**退出码 3** 拒绝，什么都不打开。按需启动的 Hub（`mcp --start-hub` 起的 `serve --memory-generation=off
  --exit-when-idle`）不运行记忆生成；App 的监管者启动时让它退出、等锁放开后才起自己的（docs/host-client-architecture.md §8.8）。
- 摄入的 Node 一侧在 Swift 的 `AmaiHubIngest`：持久化的发件箱、`HEAD` / `PUT /v1/blobs` 之后 `Submit`、逐条结论、连续确认、
  待执行的删除（`EraseRange` 或只删这台设备的 `EraseDeviceRange`，ADR-0025）、缺口声明（原因除 `capacity` / `retention` / `failure` 之外还有 `erased`：用户删除或墓碑命中的发件箱记录）、墓碑的清除与确认。
  `HEAD /v1/blobs` 只看暂存：图像被批次引用之后就不在暂存里了。同一批里几个面引用同一个文件时，暂存留到最后一个引用才用掉
  （`store.AttachImageKeepingUpload`），一次上传一轮附完。
  起真实 Hub 的故障与对照测试在 `src/node/macos/Tests/AmaiHubIngestTests`。
- `PrivacyService.SyncAssistantGrants`：整体替换助手（`assistant`）的授权，一个事务（`store.SyncAssistantGrants`）。
- `GetStatus` 的 `memory_generation.engine_readiness`：没有选记忆模型是 `NOT_CONFIGURED`；造不出引擎（缺 Key、没登录、找不到 Claude Code 等）是
  `UNAVAILABLE`；不发出本机的引擎或已确认的云端引擎是 `READY`；否则是 `CLOUD_NOT_CONFIRMED`。缓存 5 秒；另有本次进程的运行计数、
  连续失败次数与最近一次运行的时刻。
- 记忆生成：`internal/app/memorygen.go` 是接线接口，缺省实现是 `internal/app/memorygen_adapter.go`（`DefaultMemoryGeneration`，
  包装 `memorygen.Scheduler`；`NoMemoryGeneration` 是测试用的空实现）。
  - 开关是设置表里的 `memoryGenerationEnabled`（契约的 `memory_generation_enabled`），缺字段时按开启（与 v0.3 的 `memoryGeneration.enabled` 相同）。
    关闭时停掉定时运行、撤销云端引擎的授权，"识别人物"返回 `GENERATION_DISABLED`；每次保存设置后同步一次（授权、开关）。
  - 引擎每次运行前按设置现取（`memorygen.EngineFactory`：API Key 与外部模型服务、ChatGPT 订阅走原生循环，一律经外发闸门；Claude 订阅走
    `claudecode.ClaudeCodeExecutor`），会发出本机的引擎没有确认发送范围、或没有选模型时跑兜底时间线。读后分类接 Hub 唯一的 `privacy.Service`（分类器可用时）；
    入库水位是各设备的确认状态（`StoreIngestWatermark`）；"一天"按设置的主时区（没有设置时是进程的本地时区）；初次回填的小时数在启动时读一次。
  - 同机资源避让：同机的 Node 经 `SessionService.ReportRuntimeHints` 上报电源档位与"用户是否在用助手"（只接受本机 socket 上
    同一用户的连接，提示 2 分钟内有效）；Hub 自己的助手正在回答（及结束后 30 秒内）时同样推迟。
    兜底时间线与用户发起的"识别人物"不受限制。
  - `POST /v1/admin/memory-generation/run`（owner，本机 socket）立即查看一次，返回不含内容的结局（诊断、测试）。
- 端到端测试在 `internal/app`（进程内）与 `e2e`（子进程启动真实的 `amai-hub serve`，模型是回环地址上的假 OpenAI 兼容服务：对话与向量），进程级的崩溃测试在 `cmd/amai-hub`。
  Swift 互操作测试默认跳过：`AMAI_TEST_SWIFT_INTEROP=1 go test -run TestSwiftInterop ./internal/app/`（需要 `swiftc`）。
- **Windows**：`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build ./cmd/amai-hub`，与其他平台的差别见 `docs/architecture.md` §11.1。
  没有装 Go 的 Windows 上也能跑测试：`GOOS=windows go test -c` 编出测试程序，连同包里的 `testdata`、`src/proto/conformance` 与 `testdata/spec` 按仓库里的相对位置放好，
  在包目录里运行。要读 Go 源文件或调用 `go` 的几项在那里跑不了；真实的凭据存储（`TestRealKeychain`）要在登录的桌面会话里跑，SSH 会话里没有它。
  时区数据用的是 Go 自带的版本，与录制向量的机器不同时，规则改过的时区（例如 `America/Havana`）的向量会不一致。

## 测试构建

`go build -tags amai_testcontrol ./cmd/amai-hub` 是给统一 Benchmark（`amai-bench run`，只有 Hub 驱动；缺省自己构建这个测试构建，`--hub-binary` 可以给出已构建好的）用的测试构建：serve 时另外装上
测试控制服务（`internal/testcontrol`，契约 `src/proto/amai/v1/testcontrol.proto`）、
摄入计数、查询服务上的读取主体切换（请求头 `Amai-Test-Principal`）与服务端耗时（`app.TestBuildHooks`）。`amai-hub version` 会注明是测试构建。**不要部署它。**

- 环境变量 `AMAI_HUB_TEST_ASSISTANT_MODEL=scripted`（只在测试构建里有效）：助手设置通过"选了模型、云端已确认"的检查之后，不按设置构造模型，改用确定的假模型
  （`testcontrol.ScriptedAssistantModel`，不联网、不支持图像）。回答分三段流式给出，段间隔 20 毫秒：
  `"Scripted "`、`"answer "`、`"to: <问题>"`（问题是最后一条用户消息的最后一行）；用户消息里含 `[hold]` 时只给出第一段，然后一直等到
  调用被取消（测试"回答到一半时取消"）。Swift 经 `AssistantService` 的端到端测试用它。
正式构建的二进制里没有 `internal/testcontrol` 的任何符号：`cmd/amai-hub` 的 `TestProductionBinaryHasNoTestControl` 构建两种二进制并用
`go tool nm` 检查。测试构建自己的测试：`go test -race -tags amai_testcontrol ./internal/testcontrol/`。
