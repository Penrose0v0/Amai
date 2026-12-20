import Foundation

/// `config.json` 的 `observations` 段：感知数据的持久化（ADR-0013 / 0014）。
public struct ObservationConfiguration: Codable, Sendable, Equatable {
    /// 是否把感知数据写入主数据库。v0.3.0 起应用不再读取这一项（只有新架构，感知数据总是入库）；
    /// 键保留在配置文件里只为兼容旧文件。
    public var enabled: Bool
    /// 感知文本的保留天数；nil 表示永久保留（默认）。图像的期限在图像入库后单独设置。
    public var textRetentionDays: Int?
    /// 首次运行时从旧原始缓冲回填多久之前的画面（小时）。之后按水位续读。
    public var backfillHours: Int
    /// 文字识别占用时间的上限（识别耗时 / 总时间）。实时画面远低于它；它限制的是回填积压时的速度。
    public var ocrDutyCycle: Double
    /// 是否允许把图像发给用户选定的云端引擎（记忆生成、助手）。默认关闭；图像入库之前这个开关不起作用（ADR-0015）。
    public var cloudEngineImages: Bool
    /// 感知数据从哪里来。v0.3.0 起应用固定使用 `windows`，不再读取这一项；`spool` 只剩开发工具
    /// 与升级时读完旧缓冲（`ObservationSourceHandoff`）在用。
    public var source: Source
    /// 是否保存画面（永久脱敏之后，单张 HEIC，同屏去重；D2）。
    public var storesImages: Bool
    /// 画面的保留天数；nil 表示永久保留。默认 30 天（D2：图像与文本分别设置，文本默认永久）。
    public var imageRetentionDays: Int?

    public enum Source: String, Codable, Sendable {
        /// 从旧原始缓冲读取整屏的画面，事后识别（`LegacySpoolFeeder`）。
        case spool
        /// 采集时逐窗口识别文字、读辅助功能，批次直接推给 Bridge（ADR-0013 的目标形态）。
        case windows
    }

    public static let `default` = ObservationConfiguration(
        enabled: true, textRetentionDays: nil, backfillHours: 24, ocrDutyCycle: 0.3
    )

    public init(enabled: Bool, textRetentionDays: Int?, backfillHours: Int, ocrDutyCycle: Double, cloudEngineImages: Bool = false, source: Source = .windows) {
        self.enabled = enabled
        self.textRetentionDays = textRetentionDays
        self.backfillHours = backfillHours
        self.ocrDutyCycle = ocrDutyCycle
        self.cloudEngineImages = cloudEngineImages
        self.source = source
        self.storesImages = true
        self.imageRetentionDays = Self.defaultImageRetentionDays
    }

    public static let defaultImageRetentionDays = 30

    private enum CodingKeys: String, CodingKey {
        case enabled, textRetentionDays, backfillHours, ocrDutyCycle, cloudEngineImages, source, storesImages, imageRetentionDays
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        textRetentionDays = try c.decodeIfPresent(Int.self, forKey: .textRetentionDays)
        backfillHours = try c.decodeIfPresent(Int.self, forKey: .backfillHours) ?? d.backfillHours
        ocrDutyCycle = try c.decodeIfPresent(Double.self, forKey: .ocrDutyCycle) ?? d.ocrDutyCycle
        cloudEngineImages = try c.decodeIfPresent(Bool.self, forKey: .cloudEngineImages) ?? false
        // 认不出的取值按默认处理，不因为一个新字段让整份配置失效。
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? d.source
        storesImages = try c.decodeIfPresent(Bool.self, forKey: .storesImages) ?? d.storesImages
        // 键不存在时取默认的 30 天；显式写成 null 表示永久保留。
        if c.contains(.imageRetentionDays) {
            imageRetentionDays = try c.decodeIfPresent(Int.self, forKey: .imageRetentionDays)
        } else {
            imageRetentionDays = d.imageRetentionDays
        }
    }

    public enum ValidationError: Error, Equatable {
        case retentionTooShort(Int)
        case backfillOutOfRange(Int)
        case dutyCycleOutOfRange(Double)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(textRetentionDays, forKey: .textRetentionDays)
        try c.encode(backfillHours, forKey: .backfillHours)
        try c.encode(ocrDutyCycle, forKey: .ocrDutyCycle)
        try c.encode(cloudEngineImages, forKey: .cloudEngineImages)
        try c.encode(source, forKey: .source)
        try c.encode(storesImages, forKey: .storesImages)
        // 永久保留写成 null：键缺失会被读成默认的 30 天。
        if let imageRetentionDays { try c.encode(imageRetentionDays, forKey: .imageRetentionDays) } else { try c.encodeNil(forKey: .imageRetentionDays) }
    }

    public func validate() throws {
        if let days = textRetentionDays, days < 1 { throw ValidationError.retentionTooShort(days) }
        if let days = imageRetentionDays, days < 1 { throw ValidationError.retentionTooShort(days) }
        guard (0...72).contains(backfillHours) else { throw ValidationError.backfillOutOfRange(backfillHours) }
        guard ocrDutyCycle > 0, ocrDutyCycle <= 1 else { throw ValidationError.dutyCycleOutOfRange(ocrDutyCycle) }
    }
}
