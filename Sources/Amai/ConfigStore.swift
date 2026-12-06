import AmaiBridge
import AmaiCloud
import AmaiCore
import AmaiInference
import AmaiMemory
import AmaiPerception
import Foundation

/// `config.json` 的完整内容：感知层字段在顶层（兼容 M1 的文件格式），
/// 本地模型在 `extraction` 下（旧架构的键名，为兼容保留），记忆层在 `memory` 下。
struct AppConfiguration: Codable, Equatable {
    var perception: PerceptionConfiguration
    var extraction: LocalModelConfiguration
    var memory: MemoryConfiguration
    var consolidationModel: ConsolidationModelConfiguration
    /// 只读 MCP Server 的开关与可读分区（ADR-0008）。App 不使用，只负责原样保留；amai-mcp 每次调用时读取。
    var mcp: MCPConfiguration = .default
    /// 内置助手：Agent 模型、可读的记忆分区与快捷键。
    var assistant: AssistantConfiguration = .default
    /// 感知数据的持久化（主数据库）：开关、文本保留期限、回填范围。
    var observations: ObservationConfiguration = .default
    /// 记忆生成：是否运行、确认过发送范围的云端模型。
    var memoryGeneration: MemoryGenerationConfiguration = .default

    static let `default` = AppConfiguration(
        perception: .default, extraction: .default, memory: .default, consolidationModel: .default
    )

    init(
        perception: PerceptionConfiguration,
        extraction: LocalModelConfiguration,
        memory: MemoryConfiguration,
        consolidationModel: ConsolidationModelConfiguration
    ) {
        self.perception = perception
        self.extraction = extraction
        self.memory = memory
        self.consolidationModel = consolidationModel
    }

    private enum CodingKeys: String, CodingKey {
        case screen, exclusions, spool, extraction, memory, consolidationModel, mcp, assistant, observations, memoryGeneration
    }

    init(from decoder: any Decoder) throws {
        perception = try PerceptionConfiguration(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        extraction = try c.decodeIfPresent(LocalModelConfiguration.self, forKey: .extraction) ?? .default
        memory = try c.decodeIfPresent(MemoryConfiguration.self, forKey: .memory) ?? .default
        consolidationModel = try c.decodeIfPresent(ConsolidationModelConfiguration.self, forKey: .consolidationModel) ?? .default
        mcp = try c.decodeIfPresent(MCPConfiguration.self, forKey: .mcp) ?? .default
        assistant = try c.decodeIfPresent(AssistantConfiguration.self, forKey: .assistant) ?? .default
        observations = try c.decodeIfPresent(ObservationConfiguration.self, forKey: .observations) ?? .default
        memoryGeneration = try c.decodeIfPresent(MemoryGenerationConfiguration.self, forKey: .memoryGeneration) ?? .default
        // v0.3.0 起只有新架构：感知数据总是入库，来源固定为窗口级采集。旧文件里的取值在下次保存时改写。
        observations.enabled = true
        observations.source = .windows
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(perception.screen, forKey: .screen)
        try c.encode(perception.exclusions, forKey: .exclusions)
        try c.encode(perception.spool, forKey: .spool)
        try c.encode(extraction, forKey: .extraction)
        try c.encode(memory, forKey: .memory)
        try c.encode(consolidationModel, forKey: .consolidationModel)
        try c.encode(mcp, forKey: .mcp)
        try c.encode(assistant, forKey: .assistant)
        try c.encode(observations, forKey: .observations)
        try c.encode(memoryGeneration, forKey: .memoryGeneration)
    }

    func validate() throws {
        try perception.validate()
        try extraction.validate()
        try memory.validate()
        try observations.validate()
        try memoryGeneration.validate()
    }
}

/// `config.json` 的 `extraction` 段。键名来自旧架构的抽取层（v0.2.1 及更早用本地视觉模型理解截图）；
/// v0.3.0 起只剩 `modelTag` 有用：它是「本地模型」这个记忆模型来源使用的模型。
/// 另外两个字段原样读写，让同一份配置文件在旧版本里仍然有效。
struct LocalModelConfiguration: Codable, Equatable {
    var enabled: Bool
    var modelTag: String
    var maxFramesPerBatch: Int

    static let `default` = LocalModelConfiguration(enabled: true, modelTag: LocalInferenceBackend.defaultModelTag, maxFramesPerBatch: 15)

    init(enabled: Bool, modelTag: String, maxFramesPerBatch: Int) {
        self.enabled = enabled
        self.modelTag = modelTag
        self.maxFramesPerBatch = maxFramesPerBatch
    }

    private enum CodingKeys: String, CodingKey { case enabled, modelTag, maxFramesPerBatch }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        modelTag = try c.decodeIfPresent(String.self, forKey: .modelTag) ?? d.modelTag
        maxFramesPerBatch = try c.decodeIfPresent(Int.self, forKey: .maxFramesPerBatch) ?? d.maxFramesPerBatch
    }

    enum ValidationError: Error, Equatable {
        case emptyModelTag
    }

    func validate() throws {
        guard !modelTag.trimmingCharacters(in: .whitespaces).isEmpty else { throw ValidationError.emptyModelTag }
    }
}

/// `config.json` 的 `memoryGeneration` 段：记忆生成 Agent 的定时运行。
///
/// 引擎是「记忆模型」选的那个来源。云端模型只有在用户确认过发送范围之后才会被调用（`confirmedCloudEngine`）；
/// 没有可用的模型时只按屏幕记录写无模型的占位时间线。
struct MemoryGenerationConfiguration: Codable, Equatable {
    /// 是否生成记忆。引导与升级流程在用户选好模型时写为 true、选择"稍后设置"时写为 false；
    /// 文件里没有这一项时按开启处理（云端模型仍要先确认发送范围）。
    var enabled = true
    /// 用户在设置里确认过发送范围的云端引擎（访问主体名，例如 `claude-code:opus`、`anthropic:<模型>`）。
    /// 只有它与当前选的云端模型一致时才写引擎授权；换了模型要重新确认。本机模型不需要确认。
    var confirmedCloudEngine: String?
    /// 第一次运行时往回处理多少小时（0–168）。
    var initialBackfillHours = 24

    static let `default` = MemoryGenerationConfiguration()

    init() {}

    private enum CodingKeys: String, CodingKey { case enabled, confirmedCloudEngine, initialBackfillHours }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        confirmedCloudEngine = try? c.decodeIfPresent(String.self, forKey: .confirmedCloudEngine)
        initialBackfillHours = (try? c.decodeIfPresent(Int.self, forKey: .initialBackfillHours)) ?? d.initialBackfillHours
    }

    enum ValidationError: Error, Equatable {
        case backfillOutOfRange(Int)
    }

    func validate() throws {
        guard (0...168).contains(initialBackfillHours) else { throw ValidationError.backfillOutOfRange(initialBackfillHours) }
    }
}

/// `config.json` 的读写。
/// - 文件不存在：写入默认值。
/// - 缺字段 / 多字段：各配置类型的解码器补默认值、忽略未知键；`rewrite` 为 true 时加载后按当前格式重写文件。
///   启动时先不重写：旧版数据还没迁移的安装，配置文件要保持旧版本写下的样子，直到迁移成功（见 `AppModel.init`）。
/// - JSON 损坏或值非法：不静默接受，回退默认值并返回简短错误供 UI 提示。
enum ConfigStore {
    struct LoadResult {
        var configuration: AppConfiguration
        var error: String?
    }

    static func load(from url: URL, rewrite: Bool = true) -> LoadResult {
        guard let data = try? Data(contentsOf: url) else {
            try? save(.default, to: url)
            return LoadResult(configuration: .default, error: nil)
        }
        let config: AppConfiguration
        do {
            config = try JSONDecoder().decode(AppConfiguration.self, from: data)
        } catch {
            return LoadResult(configuration: .default, error: String(localized: "配置文件不是有效的 JSON，已使用默认值"))
        }
        do {
            try config.validate()
        } catch {
            return LoadResult(configuration: .default, error: String(localized: "配置值非法（\(describe(error))），已使用默认值"))
        }
        if rewrite { try? save(config, to: url) }
        return LoadResult(configuration: config, error: nil)
    }

    static func save(_ configuration: AppConfiguration, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try encoder.encode(configuration).write(to: url, options: .atomic)
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case ScreenCaptureConfiguration.ValidationError.intervalNotAllowed(let v):
            String(localized: "截图间隔 \(Int(v)) 秒不在允许范围 \(ScreenCaptureConfiguration.allowedIntervals.map { Int($0) })")
        case ScreenCaptureConfiguration.ValidationError.heightNotAllowed(let v):
            String(localized: "分辨率高度 \(v) 不在允许范围 \(ScreenCaptureConfiguration.allowedHeights)")
        case ScreenCaptureConfiguration.ValidationError.qualityOutOfRange(let v):
            String(localized: "编码质量 \(v) 必须在 0 到 1 之间")
        case RawSpoolLimits.ValidationError.maxBytesTooSmall:
            String(localized: "缓冲容量上限不能低于 64 MB")
        case RawSpoolLimits.ValidationError.maxAgeTooShort:
            String(localized: "缓冲保留时间不能短于 10 分钟")
        case LocalModelConfiguration.ValidationError.emptyModelTag:
            String(localized: "模型名称不能为空")
        case MemoryConfiguration.ValidationError.emptyRoot:
            String(localized: "记忆目录不能为空")
        case MemoryConfiguration.ValidationError.relativeRoot(let p):
            String(localized: "记忆目录必须是绝对路径或以 ~ 开头：\(p)")
        case ObservationConfiguration.ValidationError.retentionTooShort(let v):
            String(localized: "感知文本的保留天数 \(v) 不能小于 1")
        case ObservationConfiguration.ValidationError.backfillOutOfRange(let v):
            String(localized: "回填范围 \(v) 小时必须在 0 到 72 之间")
        case MemoryGenerationConfiguration.ValidationError.backfillOutOfRange(let v):
            String(localized: "记忆生成的首次回溯范围 \(v) 小时必须在 0 到 168 之间")
        case ObservationConfiguration.ValidationError.dutyCycleOutOfRange:
            String(localized: "文字识别的占用比例必须大于 0 且不超过 1")
        default:
            String(describing: error)
        }
    }
}
