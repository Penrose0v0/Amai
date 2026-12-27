// swift-tools-version: 6.0
import PackageDescription

// macOS Node（ADR-0019：Node）。Hub 是 hub/ 下的 Go 程序；这里只有采集、封装、发件箱、界面与对 Hub 的协议客户端。
// 依赖方向在包层面强制（docs/architecture.md §8）：各层只依赖 AmaiCore 的数据契约与 AmaiModels 的值类型；
// 界面经 AmaiHubReadPath 读写 Hub，采集经 AmaiHubIngest 提交给 Hub。Node 不打开主数据库、不调用任何模型。
let package = Package(
    name: "Amai",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Amai", targets: ["Amai"]),
        .executable(name: "amai-mcp", targets: ["AmaiMCPServer"]),
        .executable(name: "amai-bench", targets: ["AmaiBenchmarkCLI"]),
        .executable(name: "amai-node-probe", targets: ["AmaiNodeProbe"]),
    ],
    dependencies: [
        // 发件箱的本机持久化（AmaiHubIngest）。
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        // Hub–Node 契约（src/proto/amai/v1）的 Swift 生成代码与运行库（AmaiProtocol）。锁定确切版本：生成器 protoc-gen-swift
        // 从同一份依赖构建（scripts/generate-swift-protos.sh），生成代码与运行库的版本必须一致；升级后重新生成。
        .package(url: "https://github.com/apple/swift-protobuf", exact: "1.42.1"),
    ],
    targets: [
        // 数据契约、时钟、日志约定。无平台依赖、无第三方依赖。
        .target(name: "AmaiCore"),

        // 感知层：屏幕 / 音频 / 键鼠采集、权限、原始缓冲、隐私策略。
        .target(
            name: "AmaiPerception",
            dependencies: ["AmaiCore"]
        ),

        // 封装（ADR-0020，host-client-architecture §8.3 的 1.5、1.6）：采集设备上把未脱敏的批次变成已封装的批次——
        // 凭据脱敏、L4 判定、存储上限、图像的永久脱敏与编码，以及与 `src/proto/amai/v1` 的编解码；事后识别（读设备的原始缓冲）
        // 也在这一侧，补写经 `RecognitionCompletionSink` 交出。未脱敏的数据到这里为止。
        // 只依赖 AmaiCore：不依赖存储、感知层的实现与任何模型。
        .target(name: "AmaiSealing", dependencies: ["AmaiCore"]),

        // Hub–Node 契约（src/proto/amai/v1，ADR-0019）的 Swift 消息类型：由 buf + protoc-gen-swift 生成（scripts/generate-swift-protos.sh），
        // 不手改。AmaiHubClient（macOS 应用的读路径与 amai-bench 的 Hub 驱动）使用。AmaiSealing 的摄入消息仍是手写的编解码（已与 Go 交叉核对），
        // 两者的线格式相同。只依赖 SwiftProtobuf。
        .target(
            name: "AmaiProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),

        // Hub 的协议客户端（host-client-architecture §8.3 阶段 4）：同机 Unix socket 上的 Connect 一元调用与服务端流、
        // `Amai-Protocol-Version`、设备身份（本地令牌；或设备密钥：本机配对、挑战登录、令牌续期，密钥在钥匙串）、错误类型、超时与取消。
        // 只用系统框架（Network、CryptoKit、Security）与 swift-protobuf。macOS 应用的读路径、amai-bench 的 Hub 驱动共用它。
        .target(
            name: "AmaiHubClient",
            dependencies: ["AmaiCore", "AmaiProtocol", .product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),

        // 阶段 5 的摄入 Node（host-client-architecture §5.5、§8.3 阶段 5）：采集设备上的持久化发件箱（只存已封装的内容）、
        // 上传器（图像先上传、逐条结论、连续确认、缺口声明、墓碑）、采集管线的接收方与事后识别的设备侧队列。
        // 不放进 AmaiHubClient：那是 amai-mcp、amai-bench 也链接的纯传输库，这里多了本机持久化（GRDB）与封装（AmaiSealing）。
        .target(
            name: "AmaiHubIngest",
            dependencies: [
                "AmaiCore", "AmaiSealing", "AmaiHubClient", "AmaiProtocol",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // 设备操控的设备一侧（ADR-0031）：连上 Hub 等待操作，在这台 Mac 上读取画面、打开应用与文件、运行命令、点击与输入，再把结果交回去。
        // 屏幕内容复用感知层的读取与隐私规则，交出前经过外发闸门。界面（批准、授权）不在这里。
        .target(
            name: "AmaiDeviceControl",
            dependencies: [
                "AmaiCore", "AmaiPerception", "AmaiSealing", "AmaiProtocol", "AmaiHubClient",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),

        // Amai Agent 的客户端（ADR-0030，amai-agent 的 docs/api.md）：常驻的 WebSocket 与重连、普通请求、配对、安装与登录执行层。
        // Agent 是另一个项目、另一个进程；这里只有它的接口。固定证书的传输与配对的证明复用 AmaiHubClient。
        .target(name: "AmaiAgentClient", dependencies: ["AmaiCore", "AmaiHubClient"]),

        // 一体形态：App 启动并监管包里的 amai-hub（子进程、崩溃重启的退避、接管、握手），host-client-architecture §8.8。
        // 只依赖协议客户端与系统框架。
        .target(name: "AmaiHubSupervisor", dependencies: ["AmaiHubClient"]),

        // 界面与 Hub 之间共用的值类型：感知数据、活动记录、记忆、人物、授权、导出报告、模型设置与错误。
        // 原来分散在已移除的 Swift 后端里（主数据库、记忆层、助手、云端客户端）；字段与编码不变。只依赖 AmaiCore。
        .target(name: "AmaiModels", dependencies: ["AmaiCore"]),

        // 读路径：界面接口（AmaiMemoryUI 的四组闭包）的协议实现，把 Hub 的回复还原成 AmaiModels 的类型交给界面代码。
        // 导出在这台设备上落盘（冲突判定与 Hub 相同）。读取方清单见 host-client-architecture §8.7。
        .target(
            name: "AmaiHubReadPath",
            dependencies: [
                "AmaiCore", "AmaiHubClient", "AmaiProtocol", "AmaiMemoryUI", "AmaiModels",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),

        // 主窗口的 SwiftUI 视图：活动、记忆、屏幕记录三个页面与它们的视图模型，隐私设置页，导出。
        // 数据经闭包取得（App 里由 AmaiHubReadPath 提供），便于在测试中用合成数据渲染检查。
        .target(name: "AmaiMemoryUI", dependencies: ["AmaiCore", "AmaiModels"]),

        // 内存里的合成数据：界面接口（AmaiMemoryUI 的四组闭包）的内存实现，供隔离预览与界面测试使用。不打开任何数据库。
        // 规则照着已移除的 Swift 主数据库写；访问控制不重现，一律是用户本人。
        .target(name: "AmaiPreviewStore", dependencies: ["AmaiCore", "AmaiModels", "AmaiMemoryUI"]),

        // v0.3 升级留下的旧数据与备份：列出占用的空间，由用户在设置里确认后删除。
        .target(name: "AmaiUpgrade", dependencies: ["AmaiCore", "AmaiModels"]),

        // 菜单栏应用。只通过各层公开接口工作，不含业务逻辑。
        .executableTarget(
            name: "Amai",
            dependencies: [
                "AmaiCore", "AmaiPerception", "AmaiSealing", "AmaiModels", "AmaiMemoryUI",
                // 隔离预览（--memory-preview）的内存数据。
                "AmaiPreviewStore",
                // 升级前留下的备份与旧数据（设置的「高级」里列出、由用户删除）。
                "AmaiUpgrade",
                // 界面经协议读写同机的 Hub。
                "AmaiHubClient", "AmaiHubReadPath",
                // 采集经发件箱提交给 Hub。
                "AmaiHubIngest",
                // 执行得到授权的 Agent 经 Hub 发来的操作。
                "AmaiDeviceControl",
                // 助手由 Amai Agent 驱动。
                "AmaiAgentClient",
                // 一体形态：启动并监管同机的 amai-hub。
                "AmaiHubSupervisor",
            ]
        ),

        // amai-mcp（ADR-0008）：外部 Agent（Claude Desktop、Claude Code 等）以 stdio 启动的只读 MCP 入口，
        // 把 stdio 原样转发给 Hub 的 MCP 端点（Hub 执行授权与检索）。随 App 打包在 Contents/MacOS。
        .target(name: "AmaiMCP", dependencies: ["AmaiCore", "AmaiHubClient"]),
        .executableTarget(name: "AmaiMCPServer", dependencies: ["AmaiMCP"]),

        // 统一 Benchmark（docs/benchmark.md）：用合成场景与压力实验经协议驱动 Go Hub（amai-bench --hub-binary），
        // 采集与封装走 Node 的正式代码；每个指标标明 Ground Truth 来源，支持重复运行、版本对比与回归检测。
        // SUT/Generated 里是测试控制服务的生成代码。只在开发时由 amai-bench 调用，App 不链接。
        .target(
            name: "AmaiBenchmark",
            dependencies: [
                "AmaiCore", "AmaiPerception", "AmaiSealing", "AmaiModels",
                "AmaiProtocol", "AmaiHubClient", .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),

        // amai-bench：统一 Benchmark 的命令行（run / report / compare / check / baseline / list）。
        .executableTarget(name: "AmaiBenchmarkCLI", dependencies: ["AmaiBenchmark"]),

        // amai-node-probe：没有界面、只产生合成数据的 Node 测试实例，验证 Node 经 TLS 连接另一台机器上的 Hub
        //（eval/experiments/E23-remote-node）。封装、发件箱、上传与设备认证是正式代码。开发工具，不随 App 打包。
        .executableTarget(
            name: "AmaiNodeProbe",
            dependencies: ["AmaiCore", "AmaiSealing", "AmaiProtocol", "AmaiHubClient", "AmaiHubIngest"]
        ),

        // 测试之间共用的图像比较（HEIC 编码不确定时按解码后的像素与遮挡区域比较）。只有测试 target 依赖它，不进任何产品。
        .target(name: "AmaiImageTesting", dependencies: ["AmaiCore"], path: "Tests/AmaiImageTesting"),

        .testTarget(name: "AmaiCoreTests", dependencies: ["AmaiCore", "AmaiImageTesting"]),
        // Fixtures：协议编码的参照字节（与 Go 生成代码交叉核对过），测试按路径读取。
        .testTarget(name: "AmaiSealingTests", dependencies: ["AmaiSealing", "AmaiCore", "AmaiImageTesting"], exclude: ["Fixtures"]),
        .testTarget(name: "AmaiPerceptionTests", dependencies: ["AmaiPerception"]),
        .testTarget(name: "AmaiMemoryUITests", dependencies: ["AmaiMemoryUI", "AmaiModels", "AmaiPreviewStore"]),
        .testTarget(name: "AmaiUpgradeTests", dependencies: ["AmaiUpgrade"]),
        .testTarget(
            name: "AmaiBenchmarkTests",
            dependencies: [
                "AmaiBenchmark", "AmaiPerception", "AmaiSealing", "AmaiModels", "AmaiProtocol",
                // 读路径、助手面板、设置与 amai-mcp 的转发：起真实的 Go Hub 取数。
                "AmaiHubClient", "AmaiHubReadPath", "AmaiMemoryUI",
                // 一体形态：App 的 Hub 监管经真实的 amai-hub 接管合成库、握手、崩溃重启。
                "AmaiHubSupervisor",
                // 设备操控：Agent 经 Hub 的 MCP 到这台 Mac 上的执行，用户一侧批准。
                "AmaiDeviceControl",
            ],
            // 参照结果与冻结的 v0.3 数据库是数据文件，测试按路径读取，不作为资源打包。
            exclude: ["Fixtures"]
        ),
        .testTarget(name: "AmaiHubClientTests", dependencies: ["AmaiHubClient", "AmaiProtocol", "AmaiCore"]),
        // 发件箱的单元测试，以及起真实 Go Hub 的故障恢复与对照测试（PATH 里没有 go 时跳过）。
        .testTarget(
            name: "AmaiHubIngestTests",
            dependencies: [
                "AmaiHubIngest", "AmaiSealing", "AmaiCore", "AmaiHubClient", "AmaiHubReadPath", "AmaiProtocol", "AmaiModels",
                "AmaiImageTesting",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            // 冻结的进程内参照（投影与图像文件）是数据文件，测试按路径读取，不作为资源打包。
            exclude: ["Fixtures"]
        ),
        .testTarget(name: "AmaiDeviceControlTests", dependencies: ["AmaiDeviceControl", "AmaiPerception", "AmaiHubClient", "AmaiProtocol", "AmaiCore"]),
        // 起真实的 amai-agent（模拟的模型后端）；没有它的源码时跳过，见 AgentServer。
        .testTarget(name: "AmaiAgentClientTests", dependencies: ["AmaiAgentClient", "AmaiHubClient", "AmaiCore"]),
        .testTarget(name: "AmaiHubSupervisorTests", dependencies: ["AmaiHubSupervisor", "AmaiHubClient"]),
        .testTarget(name: "AmaiMCPTests", dependencies: ["AmaiMCP", "AmaiHubClient"]),
    ]
)
