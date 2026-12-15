# Amai Host（Go）

Host 是 Amai 的中心权威数据源：摄入与复检、去重、主数据库、记忆生成、检索、人物、隐私分类、访问控制、对外接口（ADR-0019）。设计见 `docs/host-client-architecture.md` §7。

- 模块路径：`github.com/Penrose0v0/Amai/host`。Go 1.27。
- 只有 `internal/store` 可以导入数据库驱动；模型调用只经 `internal/llm`。
- 与 Client 必须一致的确定性逻辑在 `internal/textrules`，一致性由仓库根目录 `spec/` 下的向量测试保证。

```sh
cd host && go vet ./... && go test ./...
```

## amai-host

`cmd/amai-host` 是 Host 的可执行文件：传输层、设备认证与摄入、查询服务、助手 RPC、按需分类、检索、对外 MCP、定时导出、后台任务、备份与恢复、记忆生成。

```sh
go build -o amai-host ./cmd/amai-host
amai-host serve        # 启动。默认数据目录是 Amai-Host（不是 Swift 应用的 Amai），默认只开本机 Unix socket
amai-host pair         # 让运行中的 Host 生成配对码，打印地址、Host 证书指纹与配对码
amai-host doctor       # 不含内容的诊断状态：完整性、水位与积压、缺口、墓碑确认、后台任务、备份、MCP、助手
amai-host settings --mcp on --export-dir /abs/path   # 契约里还没有的 Host 设置（经运行中的 Host）
amai-host mcp-token issue --client claude-desktop --out token.txt   # 对外 MCP 的令牌（list / revoke <标识>）
amai-host mcp --token-file token.txt                 # 外部 Agent 以子进程启动：stdio 薄转发到运行中的 Host
amai-host backup       # Host 运行时经它生成；停着时直接生成（--dir、--keep、--list）
amai-host restore --from <备份目录>   # 要求 Host 已停止；中途失败后再执行一次即可继续
amai-host version
```

- 启动配置：文件（TOML 的子集，见 `cmd/amai-host/config.go`）、环境变量 `AMAI_HOST_*`、命令行，后者覆盖前者；读不出来时拒绝启动。
  推理服务 `inference`（`unix:<路径>` 或回环地址，由部署负责启动）、凭据 `secrets`（keyring | file）、对外 MCP `mcp_listen`、
  备份 `backup_dir` / `backup_keep` / `backup_interval_hours` / `backup_after_erase` 也在这里。
- 其他设备要连接时设置 `listen`（TLS 1.3，自签证书，Client 按指纹固定）。同机的 Client 经 Unix socket 与数据目录里的本地令牌连接，不需要配对。
- 数据目录里是 Swift 应用的数据库时拒绝启动，除非带 `--adopt-swift-database`（接管流程本身另行设计）。
- 包的分工：`internal/auth`（Host 身份、设备、配对、挑战与令牌、同机对端校验）、`internal/transport`（监听、拦截器、会话服务、图像上传与管理端点）、
  `internal/ingest`（`IngestService`）、`internal/query`（查询与管理服务）、`internal/assistantrpc`（`AssistantService`）、
  `internal/jobs`（后台任务的调度器）、`internal/backup`（备份与恢复）、`internal/app`（装配、启动顺序、后台任务清单、管理端点）。
- 备份 = 数据库快照（`VACUUM INTO`）+ 快照引用的图像 + 对话记录 + 清单（哈希、墓碑编号、发件流水位）；不含凭据与可重建的索引。
  恢复时用**当前的**墓碑日志重放备份之后的删除，所以恢复不会让已删除的数据重新出现。
- 记忆生成：`internal/app/memorygen.go` 是接线接口，缺省实现是 `internal/app/memorygen_adapter.go`（`DefaultMemoryGeneration`，
  包装 `memorygen.Scheduler`；`NoMemoryGeneration` 是测试用的空实现）。
  - 开关是设置表里的 `memoryGenerationEnabled`（契约的 `memory_generation_enabled`），缺字段时按开启（与 Swift 的 `memoryGeneration.enabled` 相同）。
    关闭时停掉定时运行、撤销云端引擎的授权，"识别人物"返回 `GENERATION_DISABLED`；每次保存设置后同步一次（授权、开关）。
  - 引擎每次运行前按设置现取（`memorygen.EngineFactory`：本机模型经推理服务、API Key、Claude Code；原生循环一律经外发闸门），
    云端引擎没有确认发送范围时跑兜底时间线。读后分类接 Host 唯一的 `privacy.Service`（分类器可用时）；入库水位是各设备的确认状态
    （`StoreIngestWatermark`）；"一天"按设置的主时区（没有设置时是进程的本地时区）；初次回填的小时数在启动时读一次。
  - 同机资源避让：同机的 Client 经 `SessionService.ReportRuntimeHints` 上报电源档位与"用户是否在用助手"（只接受本机 socket 上
    同一用户的连接，提示 2 分钟内有效）；Host 自己的助手正在回答（及结束后 30 秒内）、推理服务报告最近有交互式请求时同样推迟。
    兜底时间线与用户发起的"识别人物"不受限制。
  - `POST /v1/admin/memory-generation/run`（owner，本机 socket）立即查看一次，返回不含内容的结局（诊断、测试）。
- 端到端测试在 `internal/app`（进程内）与 `e2e`（子进程启动真实的 `amai-host serve`，假推理服务），进程级的崩溃测试在 `cmd/amai-host`。
  Swift 互操作测试默认跳过：`AMAI_TEST_SWIFT_INTEROP=1 go test -run TestSwiftInterop ./internal/app/`（需要 `swiftc`）。

## 测试构建

`go build -tags amai_testcontrol ./cmd/amai-host` 是给统一 Benchmark（`amai-bench run --driver host`）用的测试构建：serve 时另外装上
测试控制服务（`internal/testcontrol`，契约 `proto/amai/v1/testcontrol.proto`）、
摄入计数、查询服务上的读取主体切换（请求头 `Amai-Test-Principal`）与服务端耗时（`app.TestBuildHooks`）。`amai-host version` 会注明是测试构建。**不要部署它。**
正式构建的二进制里没有 `internal/testcontrol` 的任何符号：`cmd/amai-host` 的 `TestProductionBinaryHasNoTestControl` 构建两种二进制并用
`go tool nm` 检查。测试构建自己的测试：`go test -race -tags amai_testcontrol ./internal/testcontrol/`。
