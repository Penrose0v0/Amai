import AmaiBridge
import AmaiCore
import AmaiMemory
import AmaiPerception
import Foundation

/// `config.json` 里 App 自己用的部分：感知层字段在顶层（兼容 M1 的文件格式），记忆目录与语言在 `memory` 下，
/// 助手的访问授权与快捷键在 `assistant` 下。
///
/// 记忆模型、记忆生成、本地模型（`extraction`）等设置归 Hub（接管时从这个文件导入一次）：App 不再读它们，
/// 保存时也原样保留文件里的这些段（`ConfigStore.save` 只改写下面这些键），回滚到 v0.3.x 时它们仍然有效。
struct AppConfiguration: Codable, Equatable {
    var perception: PerceptionConfiguration
    var memory: MemoryConfiguration
    /// 只读 MCP Server 的开关与可读分区（ADR-0008）。App 不使用，只负责原样保留。
    var mcp: MCPConfiguration = .default
    /// 内置助手：访问授权与快捷键（模型与云端确认以 Hub 为准）。
    var assistant: AssistantConfiguration = .default
    /// 感知数据：文字识别的占用比例、回填范围与是否保存画面（保留期限等以 Hub 为准）。
    var observations: ObservationConfiguration = .default

    static let `default` = AppConfiguration(perception: .default, memory: .default)

    init(perception: PerceptionConfiguration, memory: MemoryConfiguration) {
        self.perception = perception
        self.memory = memory
    }

    private enum CodingKeys: String, CodingKey {
        case screen, exclusions, spool, memory, mcp, assistant, observations
    }

    init(from decoder: any Decoder) throws {
        perception = try PerceptionConfiguration(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memory = try c.decodeIfPresent(MemoryConfiguration.self, forKey: .memory) ?? .default
        mcp = try c.decodeIfPresent(MCPConfiguration.self, forKey: .mcp) ?? .default
        assistant = try c.decodeIfPresent(AssistantConfiguration.self, forKey: .assistant) ?? .default
        observations = try c.decodeIfPresent(ObservationConfiguration.self, forKey: .observations) ?? .default
        // v0.3.0 起只有新架构：感知数据总是入库，来源固定为窗口级采集。旧文件里的取值在下次保存时改写。
        observations.enabled = true
        observations.source = .windows
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(perception.screen, forKey: .screen)
        try c.encode(perception.exclusions, forKey: .exclusions)
        try c.encode(perception.spool, forKey: .spool)
        try c.encode(memory, forKey: .memory)
        try c.encode(mcp, forKey: .mcp)
        try c.encode(assistant, forKey: .assistant)
        try c.encode(observations, forKey: .observations)
    }

    func validate() throws {
        try perception.validate()
        try memory.validate()
        try observations.validate()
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

    /// 只改写 App 自己的键（`AppConfiguration` 编码出来的那些），文件里的其他段原样保留（记忆模型等归 Hub 的设置、
    /// 旧版本写下的段）。原文件读不出或不是 JSON 对象时整个按当前内容写。
    static func save(_ configuration: AppConfiguration, to url: URL) throws {
        let encoded = try JSONEncoder().encode(configuration)
        var object = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let own = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] ?? [:]
        object.merge(own) { _, new in new }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: url, options: .atomic)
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
        case MemoryConfiguration.ValidationError.emptyRoot:
            String(localized: "记忆目录不能为空")
        case MemoryConfiguration.ValidationError.relativeRoot(let p):
            String(localized: "记忆目录必须是绝对路径或以 ~ 开头：\(p)")
        case ObservationConfiguration.ValidationError.retentionTooShort(let v):
            String(localized: "感知文本的保留天数 \(v) 不能小于 1")
        case ObservationConfiguration.ValidationError.backfillOutOfRange(let v):
            String(localized: "回填范围 \(v) 小时必须在 0 到 72 之间")
        case ObservationConfiguration.ValidationError.dutyCycleOutOfRange:
            String(localized: "文字识别的占用比例必须大于 0 且不超过 1")
        default:
            String(describing: error)
        }
    }
}
