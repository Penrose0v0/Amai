// swift-tools-version: 6.0
import PackageDescription

// 依赖方向在包层面强制（docs/architecture.md §8）：
//   AmaiCore ← AmaiPerception / AmaiSealing / AmaiStore ← AmaiBridge ← Amai（App）；各层只依赖 AmaiCore 的数据契约。
//   AmaiStore 与 AmaiBridge 不依赖感知层的实现与任何模型。AmaiAgent（Agent 运行时核心）只依赖 AmaiCore。
//   模型运行时 AmaiInference 只依赖 AmaiCore。
// v0.3.0 起（ADR-0017）App 只运行新架构：AmaiExtraction（旧的抽取层）与 AmaiMemory 里的旧整理只被开发用的评测工具链接。
let package = Package(
    name: "Amai",
    // iOS 目前只有 AmaiCore 与 AmaiMemory 可用（供 Apps/AmaiIOSPoC 验证下游流程）；其余 target 仍只面向 macOS。
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "AmaiCore", targets: ["AmaiCore"]),
        .library(name: "AmaiMemory", targets: ["AmaiMemory"]),
        .executable(name: "Amai", targets: ["Amai"]),
        .executable(name: "amai-memory", targets: ["AmaiMemoryCLI"]),
        .executable(name: "amai-extraction", targets: ["AmaiExtractionCLI"]),
        .executable(name: "amai-mcp", targets: ["AmaiMCPServer"]),
        .executable(name: "amai-bench", targets: ["AmaiBenchmarkCLI"]),
        .executable(name: "amai-store", targets: ["AmaiStoreCLI"]),
        .executable(name: "amai-agent", targets: ["AmaiAgentCLI"]),
        .executable(name: "amai-agent-relay", targets: ["AmaiAgentRelay"]),
        .executable(name: "amai-inference", targets: ["AmaiInferenceServer"]),
        .executable(name: "amai-inference-verify", targets: ["AmaiInferenceVerify"]),
    ],
    dependencies: [
        // 记忆层派生索引（SQLite + FTS5）。ADR-0002。
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),

        // 嵌入式本地推理（ADR-0002）。3.32.3 已包含此前 fork 中的 Gemma 4 视觉修复
        // （pooler kernel、保持宽高比缩放、多图逐张编码），以及 E 系列 KV 共享层的 VLM 加载（PR #384）。
        // 锁定确切版本：升级后需重新运行推理检查（docs/release.md）。
        // 注意：SwiftPM 不编译 .metal，运行时需要 scripts/build-mlx-metallib.sh 产出的
        // mlx.metallib（由 scripts/bundle.sh 调用）。
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3"),
        // mlx-swift 是 mlx-swift-lm 的传递依赖；直接列出以便 `import MLX`
        // 使用 GPU 内存管理 API（cacheLimit、clearCache、内存压力处理）。
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.32.3"),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        // MCP 协议实现（官方 Swift SDK，ADR-0008）。AmaiMCP（对外的只读接口）与 AmaiAgentMCP（记忆生成的内部入口）依赖它；
        // App 经 AmaiAgentMCP 链接（Claude Code 作为记忆生成引擎时，内部入口在 App 进程里）。
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1"),
        // Host–Client 契约（proto/amai/v1）的 Swift 生成代码与运行库（AmaiProtocol）。锁定确切版本：生成器 protoc-gen-swift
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

        // 模型运行时：本地 MLX 模型的加载、共享与调度（交互式优先于后台），单次调用与对话两种入口。
        // 抽取、记忆整理、Agent 都经由它使用本地模型；同一个模型标签在进程内只加载一份权重。
        .target(
            name: "AmaiInference",
            dependencies: [
                "AmaiCore",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),

        // 本地推理服务（ADR-0019，host-client-architecture §6.8）的线上格式与最小 HTTP/1.1 封装：
        // `ChatModel` 契约的 JSON 表示。服务端与 Swift 客户端共用；只依赖 AmaiCore。
        .target(name: "AmaiInferenceWire", dependencies: ["AmaiCore"]),

        // 推理服务的 Swift 客户端：`RemoteChatModel` 实现 `ChatModel`，经服务使用本地模型。不依赖 MLX。
        // App 目前不链接它（装配未改）；过渡期与 Go 的 Host 走同一个接口。
        .target(name: "AmaiInferenceClient", dependencies: ["AmaiCore", "AmaiInferenceWire"]),

        // 推理服务的服务端逻辑：HTTP 入口、鉴权、流式输出、断开即取消；模型运行时原样使用 AmaiInference。
        .target(name: "AmaiInferenceService", dependencies: ["AmaiCore", "AmaiInference", "AmaiInferenceWire"]),

        // amai-inference：独立的本地推理服务进程（同机 Unix socket 与/或 TCP）。运行时需要同目录下的 mlx.metallib。
        .executableTarget(name: "AmaiInferenceServer", dependencies: ["AmaiInferenceService"]),

        // amai-inference-verify：E20 的验证程序，同一组合成请求分别走进程内的 MLXChatModel 与服务 + RemoteChatModel。
        // 只在开发时使用，App 不链接。
        .executableTarget(
            name: "AmaiInferenceVerify",
            dependencies: ["AmaiCore", "AmaiInference", "AmaiInferenceClient", "AmaiInferenceWire"]
        ),

        // 抽取层：时间窗口聚合、观察抽取、活动识别。模型经 AmaiInference 的 ModelProvider 调用。
        .target(
            name: "AmaiExtraction",
            dependencies: ["AmaiCore", "AmaiInference"]
        ),

        // 主数据库（ADR-0014）：感知数据、活动记录、长期记忆、来源关联、隐私等级与授权的存储；检索、保留与删除。
        // 唯一直接读写主数据库的模块；不依赖任何模型。感知数据、活动记录、长期记忆与人物都在这里。
        .target(
            name: "AmaiStore",
            dependencies: [
                "AmaiCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // 封装（ADR-0020，host-client-architecture §8.3 的 1.5、1.6）：采集设备上把未脱敏的批次变成已封装的批次——
        // 凭据脱敏、L4 判定、存储上限、图像的永久脱敏与编码，以及与 `proto/amai/v1` 的编解码；事后识别（读设备的原始缓冲）
        // 也在这一侧，补写经 `RecognitionCompletionSink` 交出。未脱敏的数据到这里为止。
        // 只依赖 AmaiCore：不依赖存储、感知层的实现与任何模型。
        .target(name: "AmaiSealing", dependencies: ["AmaiCore"]),

        // Host–Client 契约（proto/amai/v1，ADR-0019）的 Swift 消息类型：由 buf + protoc-gen-swift 生成（scripts/generate-swift-protos.sh），
        // 不手改。AmaiHostClient（macOS 应用的读路径与 amai-bench 的 Host 驱动）使用。AmaiSealing 的摄入消息仍是手写的编解码（已与 Go 交叉核对），
        // 两者的线格式相同。只依赖 SwiftProtobuf。
        .target(
            name: "AmaiProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),

        // Host 的协议客户端（host-client-architecture §8.3 阶段 4）：同机 Unix socket 上的 Connect 一元调用与服务端流、
        // `Amai-Protocol-Version`、设备身份（本地令牌；或设备密钥：本机配对、挑战登录、令牌续期，密钥在钥匙串）、错误类型、超时与取消。
        // 只用系统框架（Network、CryptoKit、Security）与 swift-protobuf。macOS 应用的读路径、amai-bench 的 Host 驱动共用它。
        .target(
            name: "AmaiHostClient",
            dependencies: ["AmaiCore", "AmaiProtocol", .product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),

        // 阶段 5 的摄入 Client（host-client-architecture §5.5、§8.3 阶段 5）：采集设备上的持久化发件箱（只存已封装的内容）、
        // 上传器（图像先上传、逐条结论、连续确认、缺口声明、墓碑）、采集管线的接收方与事后识别的设备侧队列。
        // 不放进 AmaiHostClient：那是 amai-mcp、amai-bench 也链接的纯传输库，这里多了本机持久化（GRDB）与封装（AmaiSealing）。
        .target(
            name: "AmaiHostIngest",
            dependencies: [
                "AmaiCore", "AmaiSealing", "AmaiHostClient", "AmaiProtocol",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // 阶段 5 的一体形态：App 启动并监管包里的 amai-host 与 amai-inference（子进程、崩溃重启的退避、接管、握手），
        // host-client-architecture §8.8。只依赖协议客户端与系统框架。
        .target(name: "AmaiHostSupervisor", dependencies: ["AmaiHostClient"]),

        // 阶段 4 的读路径：界面接口（AmaiMemoryUI 的四组闭包）的协议实现，把 Host 的回复还原成存储层的类型交给不变的界面代码。
        // 导出在这台设备上落盘（冲突判定与进程内相同）。读取方清单见 host-client-architecture §8.7。
        .target(
            name: "AmaiHostReadPath",
            dependencies: [
                "AmaiCore", "AmaiHostClient", "AmaiProtocol", "AmaiStore", "AmaiMemoryUI", "AmaiMemoryMigration",
                // 设置页经 Host 读写记忆模型与账户（AmaiCloud 的配置与状态类型），助手面板经 AssistantService（AmaiAssistant 的事件与记录类型）。
                "AmaiCloud", "AmaiAssistant", "AmaiMemory",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),

        // Bridge（ADR-0013）：进程内的入库路径——批次先经 AmaiSealing 封装，再交给主数据库；图像队列、旧缓冲供数；
        // 事后识别的补写在这里入库（实现 `RecognitionCompletionSink`）。
        // 只面向 AmaiCore 的契约（PerceptionReading、TextRecognizer），不依赖感知层的实现与任何模型。
        .target(
            name: "AmaiBridge",
            dependencies: ["AmaiCore", "AmaiSealing", "AmaiStore"]
        ),

        // L0–L3 隐私分类（ADR-0015，2026-11-27 第三次调整）：分类器接口、标准与提示词、Memory 层与下游 API 共用的按需分类服务。
        // Bridge 不做 LLM 分类；分类在 Memory 层生成活动记录时、以及下游 Agent 读到未分类数据时进行。
        .target(name: "AmaiPrivacy", dependencies: ["AmaiCore", "AmaiStore", "AmaiCloud"]),

        // Agent 运行时核心（ADR-0013，refactor-plan §5.5）：工具目录与参数校验、宿主强制的预算与访问主体、
        // 工具结果的"不可信数据"封装、`AgentExecutor` 协议、建在 `ChatModel` 上的原生循环、脚本化的假执行器。
        // 只依赖 AmaiCore：工具的具体内容与运行记录的持久化由上层装配。
        .target(name: "AmaiAgent", dependencies: ["AmaiCore"]),

        // 记忆生成 Agent 的工具与任务（ADR-0013）：把主数据库的读写接口包装成 Agent 工具，
        // 记录每次运行读到过什么等级的内容（等级继承的依据）。运行时本身在 AmaiAgent。
        .target(name: "AmaiMemoryAgent", dependencies: ["AmaiCore", "AmaiAgent", "AmaiStore"]),

        // 记忆层：Markdown 存储、写入规则、派生索引、检索。
        .target(
            name: "AmaiMemory",
            dependencies: [
                "AmaiCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // 记忆迁移（重构 §9）：把 Markdown 记忆导入主数据库、从主数据库导出 Markdown、往返校验与归档恢复。
        // 单独成 target：AmaiMemory 仍不依赖主数据库（iOS 原型只链接 AmaiMemory）。
        .target(
            name: "AmaiMemoryMigration",
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiStore", .product(name: "GRDB", package: "GRDB.swift")]
        ),

        // 升级（v0.3.0）：启动时判定安装状态（全新 / 需要迁移 / 已在新架构），以及旧版用户的应用内数据迁移
        // （备份、演练与往返校验、导入、完整性校验、失败回滚）。App 与 amai-store 共用。
        .target(
            name: "AmaiUpgrade",
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiStore", "AmaiMemoryMigration", "AmaiMemoryAgent"]
        ),

        // 记忆整理评测：用合成场景测量路由召回、准确率、遗漏、错误归属、跨天矛盾与过时处理。
        // 评的是旧的 Markdown 整理（基线）；只在开发时由 amai-memory / amai-bench 调用，App 不链接。
        .target(
            name: "AmaiMemoryEval",
            dependencies: ["AmaiCore", "AmaiMemory"]
        ),

        // 真实记忆问答评测：从记忆副本出题，经助手的问答管线（AssistantSession）作答，独立 Judge 按原始证据评分。
        // 只在开发时由 amai-memory qa-eval 调用；记忆副本只读，不接触真实记忆目录、配置与会话记录。
        .target(
            name: "AmaiQAEval",
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiAssistant"]
        ),

        // 统一 Benchmark（docs/benchmark.md）：四个维度、十五个评价项，用合成场景与压力实验驱动各层的正式代码
        // （窗口级采集、Bridge、主数据库、记忆生成、助手），每个指标标明 Ground Truth 来源；支持重复运行、版本对比与回归检测。
        // `Legacy/` 是旧版评测与 v0.2.1 的旧管线基线（复用 AmaiMemoryEval、AmaiQAEval）。只在开发时由 amai-bench 调用，App 不链接。
        .target(
            name: "AmaiBenchmark",
            dependencies: [
                "AmaiCore", "AmaiPerception", "AmaiInference", "AmaiExtraction", "AmaiMemory", "AmaiMemoryEval",
                "AmaiAssistant", "AmaiQAEval",
                // 新管线（感知 → Bridge → 主数据库 → 记忆生成 Agent → Markdown 导出）的对照评测。
                "AmaiStore", "AmaiSealing", "AmaiBridge", "AmaiAgent", "AmaiAgentMCP", "AmaiMemoryAgent", "AmaiMemoryMigration",
                // 记忆生成时"读到才分类"的消耗（--read-classification）。
                "AmaiPrivacy", "AmaiCloud",
                // 隐私分类器的评测数据集与评分（E11），由 Privacy 评价项复用。
                "AmaiPrivacyEval",
                // Host 驱动（--driver host）：经协议驱动 Go Host 的契约类型；SUT/Generated 里是测试控制服务的生成代码。
                "AmaiProtocol", "AmaiHostClient", .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),

        // 主窗口的 SwiftUI 视图：活动、记忆、屏幕记录三个页面与它们的视图模型（读主数据库），隐私设置页，
        // 导出（依赖 AmaiMemoryMigration 的 Markdown / JSON 导出器）。通过回调与 App 交互，便于在测试中渲染检查。
        .target(
            name: "AmaiMemoryUI",
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiStore", "AmaiMemoryMigration"]
        ),

        // 云端文本模型客户端（Anthropic / OpenAI）与钥匙串。记忆模型与助手使用（ADR-0004、ADR-0010）。
        // 只依赖 AmaiCore 的对话契约（ChatModel），不依赖任何层；由 App 适配到记忆层的 MemoryLanguageModel。
        .target(name: "AmaiCloud", dependencies: ["AmaiCore"]),

        // 内置助手的逻辑（不含界面）：Agent 循环、每轮上下文的组装、记忆与屏幕工具、会话存储、快速文本操作。
        // 只面向 AmaiCore 的契约（ChatModel、LiveContextReading）与记忆层的只读 MemoryAPI；
        // 不依赖感知层、抽取层和具体的模型实现，这些由 App 装配。
        .target(
            name: "AmaiAssistant",
            // AmaiStore：助手从主数据库检索（ADR-0014 之后）。
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiStore", .product(name: "GRDB", package: "GRDB.swift")]
        ),

        // 菜单栏应用。只通过各层公开接口工作，不含业务逻辑。
        .executableTarget(
            name: "Amai",
            dependencies: [
                "AmaiCore", "AmaiPerception", "AmaiInference", "AmaiMemory",
                "AmaiMemoryUI", "AmaiCloud", "AmaiAssistant", "AmaiStore", "AmaiSealing", "AmaiBridge", "AmaiPrivacy",
                // 记忆生成任务的定时运行。
                "AmaiAgent", "AmaiAgentMCP", "AmaiMemoryAgent",
                // 把主数据库定期导出为 Markdown（ADR-0014）。
                "AmaiMemoryMigration",
                // 安装状态的判定与旧版数据的应用内迁移。
                "AmaiUpgrade",
                // 阶段 4 的读路径（开关 hostReadPath，默认关闭）：界面经协议读写同机的 Go Host。
                "AmaiHostClient", "AmaiHostReadPath",
                // 阶段 5（同一个开关）：采集经发件箱提交给 Host，本机主数据库不再写入感知数据。
                "AmaiHostIngest",
                // 阶段 5：开关打开时启动并监管同机的 amai-host 与 amai-inference。
                "AmaiHostSupervisor",
            ]
        ),

        // CLI 类 Agent Runtime（Claude Code）与这次运行的内部 MCP 入口（方案 §5.6）。与对外的 amai-mcp 分开。
        .target(
            name: "AmaiAgentMCP",
            dependencies: ["AmaiCore", "AmaiAgent", .product(name: "MCP", package: "swift-sdk")]
        ),

        // amai-agent：记忆生成 Agent 的影子运行（只在隔离的数据库上；只输出数量）。
        .executableTarget(
            name: "AmaiAgentCLI",
            dependencies: [
                "AmaiCore", "AmaiStore", "AmaiBridge", "AmaiAgent", "AmaiAgentMCP", "AmaiMemoryAgent", "AmaiInference", "AmaiPrivacyEval", "AmaiPrivacy",
                "AmaiCloud",
            ]
        ),

        // amai-agent-relay：内部 MCP 入口的 stdio 转接进程，由 Claude Code 启动。随 App 打包在 Contents/MacOS。
        .executableTarget(name: "AmaiAgentRelay", dependencies: ["AmaiAgentMCP"]),

        // E11：异步 L0–L3 隐私分类器的评测（合成数据集、指标、规则基线、Apple Foundation Models 的适配）。
        // 驱动 Bridge 的正式分类流程（PrivacyClassificationWorker）；只在开发时由 amai-store / amai-agent 调用，App 不链接。
        .target(name: "AmaiPrivacyEval", dependencies: ["AmaiCore", "AmaiStore", "AmaiBridge", "AmaiPrivacy"]),

        // amai-store：开发用命令行，查看与检索主数据库里的感知数据；fts-eval 子命令做全文检索的对照验证（E10）；
        // privacy-class-eval 做 L0–L3 分类器的评测（E11：规则基线、Claude Code、Apple Foundation Models）。
        .executableTarget(
            name: "AmaiStoreCLI",
            dependencies: [
                "AmaiCore", "AmaiStore", "AmaiSealing", "AmaiBridge", "AmaiPerception", "AmaiCloud", "AmaiPrivacyEval", "AmaiPrivacy", "AmaiMemoryMigration",
                // memory-switch：归档目录的约定（AmaiMemory）与影子数据的合并（AmaiMemoryAgent）；execute 的步骤在 AmaiUpgrade。
                "AmaiMemory", "AmaiMemoryAgent", "AmaiUpgrade",
                // assistant-data-check：助手的主数据库来源。
                "AmaiAssistant",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // 开发用记忆检索命令行：swift run amai-memory search <查询>；eval 子命令用 Claude Code 或本地模型跑记忆整理评测；
        // qa-eval 子命令跑真实记忆问答评测（AmaiQAEval）。
        .executableTarget(
            name: "AmaiMemoryCLI",
            dependencies: ["AmaiMemory", "AmaiMemoryEval", "AmaiCloud", "AmaiExtraction", "AmaiAssistant", "AmaiQAEval"]
        ),

        // 开发用抽取评测命令行：amai-extraction eval，在已录制的原始帧上用指定本地模型重跑抽取，比较速度、内存与切分。
        // 只读原始缓冲，结果写到独立的输出目录。
        .executableTarget(
            name: "AmaiExtractionCLI",
            dependencies: ["AmaiCore", "AmaiPerception", "AmaiExtraction"]
        ),

        // 只读 MCP Server（ADR-0008）：把 MemoryAPI 暴露为 MCP Tools。MCP 只是外部接口，
        // App 内部（今后的 Eira Assistant）直接调用 AmaiMemory 的 MemoryAPI。
        .target(
            name: "AmaiMCP",
            // AmaiHostClient：开关 hostReadPath 打开时 amai-mcp 换成 Host 的薄转发（`HostForwarding`），按与 App 相同的设置找到 Host。
            dependencies: ["AmaiCore", "AmaiMemory", "AmaiStore", "AmaiPrivacy", "AmaiCloud", "AmaiHostClient", .product(name: "MCP", package: "swift-sdk")]
        ),

        // amai-bench：统一 Benchmark 的命令行（run / report / compare / check / baseline / list；legacy 子命令是旧版评测）。
        .executableTarget(
            name: "AmaiBenchmarkCLI",
            dependencies: ["AmaiBenchmark", "AmaiInference"]
        ),

        // amai-mcp：由外部 Agent（Claude Desktop、Atd 等）以 stdio 启动。随 App 打包在 Contents/MacOS。
        .executableTarget(
            name: "AmaiMCPServer",
            dependencies: ["AmaiMCP", "AmaiAgentMCP"]
        ),

        // 测试之间共用的图像比较（HEIC 编码不确定时按解码后的像素与遮挡区域比较）。只有测试 target 依赖它，不进任何产品。
        .target(name: "AmaiImageTesting", dependencies: ["AmaiCore"], path: "Tests/AmaiImageTesting"),

        .testTarget(name: "AmaiCoreTests", dependencies: ["AmaiCore"]),
        .testTarget(name: "AmaiStoreTests", dependencies: ["AmaiStore"]),
        // AmaiCloud：把云端客户端真实抛出的错误类型交给默认配置的执行器（重试判定不靠注入）。
        .testTarget(name: "AmaiAgentTests", dependencies: ["AmaiAgent", "AmaiCore", "AmaiCloud"]),
        .testTarget(name: "AmaiMemoryAgentTests", dependencies: ["AmaiMemoryAgent", "AmaiAgent", "AmaiStore", "AmaiCore"]),
        // Fixtures：改动入库路径之前录下的数据库内容（等价性测试按路径读取，不作为资源打包）。
        .testTarget(name: "AmaiBridgeTests", dependencies: ["AmaiBridge", "AmaiSealing", "AmaiStore", "AmaiPerception", "AmaiImageTesting"], exclude: ["Fixtures"]),
        // Fixtures：协议编码的参照字节（与 Go 生成代码交叉核对过），测试按路径读取。
        .testTarget(name: "AmaiSealingTests", dependencies: ["AmaiSealing", "AmaiCore"], exclude: ["Fixtures"]),
        .testTarget(name: "AmaiPrivacyTests", dependencies: ["AmaiPrivacy", "AmaiPrivacyEval", "AmaiBridge", "AmaiStore", "AmaiCloud"]),
        .testTarget(name: "AmaiPerceptionTests", dependencies: ["AmaiPerception"]),
        .testTarget(name: "AmaiExtractionTests", dependencies: ["AmaiExtraction"]),
        .testTarget(name: "AmaiInferenceTests", dependencies: ["AmaiMemory", "AmaiInference"]),
        .testTarget(
            name: "AmaiInferenceServiceTests",
            dependencies: ["AmaiInferenceService", "AmaiInferenceClient", "AmaiInferenceWire", "AmaiInference", "AmaiCore"]
        ),
        .testTarget(name: "AmaiAssistantTests", dependencies: ["AmaiAssistant", "AmaiMemory", "AmaiStore", "AmaiBridge"]),
        .testTarget(name: "AmaiMemoryTests", dependencies: ["AmaiMemory", "AmaiMemoryEval", "AmaiMemoryUI", "AmaiStore", "AmaiMemoryMigration"]),
        .testTarget(name: "AmaiAgentMCPTests", dependencies: ["AmaiAgentMCP", "AmaiAgent", "AmaiCore", .product(name: "MCP", package: "swift-sdk")]),
        .testTarget(name: "AmaiMemoryMigrationTests", dependencies: ["AmaiMemoryMigration", "AmaiMemory", "AmaiStore"]),
        .testTarget(name: "AmaiUpgradeTests", dependencies: ["AmaiUpgrade", "AmaiMemoryMigration", "AmaiMemoryAgent", "AmaiMemory", "AmaiStore"]),
        .testTarget(name: "AmaiCloudTests", dependencies: ["AmaiCloud"]),
        .testTarget(name: "AmaiQAEvalTests", dependencies: ["AmaiQAEval", "AmaiAssistant", "AmaiMemory"]),
        .testTarget(
            name: "AmaiBenchmarkTests",
            dependencies: [
                "AmaiBenchmark", "AmaiQAEval", "AmaiPerception", "AmaiBridge", "AmaiStore", "AmaiAgent", "AmaiMemoryEval", "AmaiPrivacyEval", "AmaiPrivacy",
                "AmaiProtocol",
                // 读路径的对照测试：同一份数据经进程内实现与协议实现（起真实的 Go Host）取数。
                "AmaiHostClient", "AmaiHostReadPath", "AmaiMemoryUI", "AmaiMemoryMigration",
                // 助手面板经 AssistantService、设置以 Host 为准、amai-mcp 的转发（起真实的 Go Host）。
                "AmaiAssistant", "AmaiCloud", "AmaiMemory",
                // 一体形态：App 的 Host 监管经真实的 amai-host 接管合成库、握手、崩溃重启。
                "AmaiHostSupervisor",
            ],
            // 参照结果（改造前的 harness 产出）是数据文件，测试按路径读取，不作为资源打包。
            exclude: ["Fixtures"]
        ),
        .testTarget(name: "AmaiHostClientTests", dependencies: ["AmaiHostClient", "AmaiProtocol", "AmaiCore"]),
        // 发件箱的单元测试，以及起真实 Go Host 的故障恢复与对照测试（PATH 里没有 go 时跳过）。
        .testTarget(
            name: "AmaiHostIngestTests",
            dependencies: [
                "AmaiHostIngest", "AmaiSealing", "AmaiCore", "AmaiHostClient", "AmaiHostReadPath", "AmaiProtocol", "AmaiBridge", "AmaiStore",
                "AmaiImageTesting",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ]
        ),
        .testTarget(name: "AmaiHostSupervisorTests", dependencies: ["AmaiHostSupervisor", "AmaiHostClient"]),
        .testTarget(name: "AmaiMCPTests", dependencies: ["AmaiMCP", "AmaiHostClient", "AmaiMemory", "AmaiStore", "AmaiPrivacy", .product(name: "MCP", package: "swift-sdk")]),
    ]
)
