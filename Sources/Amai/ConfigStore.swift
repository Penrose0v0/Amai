import AmaiBridge
import AmaiCloud
import AmaiCore
import AmaiExtraction
import AmaiMemory
import AmaiPerception
import Foundation

/// `config.json` 的完整内容：感知层字段在顶层（兼容 M1 的文件格式），
/// 抽取层在 `extraction` 下，记忆层在 `memory` 下。
struct AppConfiguration: Codable, Equatable {
    var perception: PerceptionConfiguration
    var extraction: ExtractionConfiguration
    var memory: MemoryConfiguration
    var consolidationModel: ConsolidationModelConfiguration
    /// 只读 MCP Server 的开关与可读分区（ADR-0008）。App 不使用，只负责原样保留；amai-mcp 每次调用时读取。
    var mcp: MCPConfiguration = .default
    /// 内置助手：Agent 模型、可读的记忆分区与快捷键。
    var assistant: AssistantConfiguration = .default
    /// 感知数据的持久化（主数据库）：开关、文本保留期限、回填范围。
    var observations: ObservationConfiguration = .default
    /// 新的记忆生成任务（P5 影子模式）：默认关闭。
    var memoryGeneration: MemoryGenerationConfiguration = .default

    static let `default` = AppConfiguration(
        perception: .default, extraction: .default, memory: .default, consolidationModel: .default
    )

    init(
        perception: PerceptionConfiguration,
        extraction: ExtractionConfiguration,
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
        extraction = try c.decodeIfPresent(ExtractionConfiguration.self, forKey: .extraction) ?? .default
        memory = try c.decodeIfPresent(MemoryConfiguration.self, forKey: .memory) ?? .default
        consolidationModel = try c.decodeIfPresent(ConsolidationModelConfiguration.self, forKey: .consolidationModel) ?? .default
        mcp = try c.decodeIfPresent(MCPConfiguration.self, forKey: .mcp) ?? .default
        assistant = try c.decodeIfPresent(AssistantConfiguration.self, forKey: .assistant) ?? .default
        observations = try c.decodeIfPresent(ObservationConfiguration.self, forKey: .observations) ?? .default
        memoryGeneration = try c.decodeIfPresent(MemoryGenerationConfiguration.self, forKey: .memoryGeneration) ?? .default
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

/// `config.json` 的 `memoryGeneration` 段：记忆生成 Agent 的定时运行（重构 P5 影子模式）。
///
/// 切换（§9 第 5 步）之前 Markdown 记忆是真相：这里写进主数据库的活动与记忆只是影子，用来与旧管线对照，
/// 不被任何对外功能读取。所以默认关闭；开启后引擎沿用「记忆整理」选的模型。
struct MemoryGenerationConfiguration: Codable, Equatable {
    var enabled = false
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
/// - 缺字段 / 多字段：各配置类型的解码器补默认值、忽略未知键，加载后按当前格式重写文件。
/// - JSON 损坏或值非法：不静默接受，回退默认值并返回简短错误供 UI 提示。
enum ConfigStore {
    struct LoadResult {
        var configuration: AppConfiguration
        var error: String?
    }

    static func load(from url: URL) -> LoadResult {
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
        try? save(config, to: url)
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
        case ExtractionConfiguration.ValidationError.maxFramesOutOfRange(let v):
            String(localized: "每个窗口的帧数 \(v) 必须在 1 到 40 之间")
        case ExtractionConfiguration.ValidationError.emptyModelTag:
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
