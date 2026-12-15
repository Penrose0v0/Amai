# Amai Host（Go）

Host 是 Amai 的中心权威数据源：摄入与复检、去重、主数据库、记忆生成、检索、人物、隐私分类、访问控制、对外接口（ADR-0019）。设计见 `docs/host-client-architecture.md` §7。

- 模块路径：`github.com/Penrose0v0/Amai/host`。Go 1.27。
- 只有 `internal/store` 可以导入数据库驱动；模型调用只经 `internal/llm`。
- 与 Client 必须一致的确定性逻辑在 `internal/textrules`，一致性由仓库根目录 `spec/` 下的向量测试保证。

```sh
cd host && go vet ./... && go test ./...
```

## amai-host

`cmd/amai-host` 是 Host 的可执行文件。目前包含传输层、设备认证与摄入（接收已封装的批次与图像并写入主数据库）；记忆生成、检索等还没有接进来。

```sh
go build -o amai-host ./cmd/amai-host
amai-host serve      # 启动。默认数据目录是 Amai-Host（不是 Swift 应用的 Amai），默认只开本机 Unix socket
amai-host pair       # 让运行中的 Host 生成配对码，打印地址、Host 证书指纹与配对码
amai-host doctor     # 打印不含内容的诊断状态：完整性检查、各设备的水位与积压、缺口、墓碑确认情况
amai-host version
```

- 启动配置：文件（TOML 的子集，见 `cmd/amai-host/config.go`）、环境变量 `AMAI_HOST_*`、命令行，后者覆盖前者；读不出来时拒绝启动。
- 其他设备要连接时设置 `listen`（TLS 1.3，自签证书，Client 按指纹固定）。同机的 Client 经 Unix socket 与数据目录里的本地令牌连接，不需要配对。
- 数据目录里是 Swift 应用的数据库时拒绝启动，除非带 `--adopt-swift-database`（接管流程本身另行设计）。
- 包的分工：`internal/auth`（Host 身份、设备、配对、挑战与令牌、同机对端校验）、`internal/transport`（监听、拦截器、会话服务、图像上传与管理端点）、`internal/ingest`（`IngestService`）、`internal/app`（装配与生命周期）。
- 端到端测试在 `internal/app`，进程级的崩溃测试在 `cmd/amai-host`。Swift 互操作测试默认跳过：`AMAI_TEST_SWIFT_INTEROP=1 go test -run TestSwiftInterop ./internal/app/`（需要 `swiftc`）。
