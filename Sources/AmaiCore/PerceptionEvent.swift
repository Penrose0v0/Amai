import Foundation

/// 感知层的输出单元。只描述"采到了什么、何时、来自哪里"，不包含任何理解。
/// 字段定义见 docs/architecture.md §3。
public struct PerceptionEvent: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    /// 墙钟时间，用于人类可读的时间线与跨会话对齐。
    public let wallTime: Date
    /// 单调时钟（纳秒），用于排序与跨模态对齐；不受系统时间调整影响。
    public let monoTime: UInt64
    public let source: PerceptionSource
    public let kind: PerceptionKind
    /// 原始数据在 RawSpool 中的引用（相对路径或 blob id）。被跳过的事件为 nil。
    public let payloadRef: String?
    public let metadata: PerceptionMetadata
    public let sensitivity: Sensitivity

    public init(
        id: UUID = UUID(),
        wallTime: Date,
        monoTime: UInt64,
        source: PerceptionSource,
        kind: PerceptionKind,
        payloadRef: String?,
        metadata: PerceptionMetadata = PerceptionMetadata(),
        sensitivity: Sensitivity = .normal
    ) {
        self.id = id
        self.wallTime = wallTime
        self.monoTime = monoTime
        self.source = source
        self.kind = kind
        self.payloadRef = payloadRef
        self.metadata = metadata
        self.sensitivity = sensitivity
    }
}

public enum PerceptionSource: String, Codable, Sendable {
    case screen
    case audio
    case interaction
    case system
}

public enum PerceptionKind: String, Codable, Sendable {
    case screenFrame
    case audioChunk
    case interaction
    case focusChange
    case permissionChange
}

/// `skipped`：被 PrivacyPolicy 跳过（安全输入、排除应用、用户暂停）。
/// 只保留占位以维持时间线连续，不含任何内容。
public enum Sensitivity: String, Codable, Sendable {
    case normal
    case skipped
}

/// 事件元数据。这些字段可能出现在记忆与检查器中，但**绝不能进入日志**。
public struct PerceptionMetadata: Codable, Sendable, Equatable {
    public var app: String?
    public var bundleId: String?
    public var windowTitle: String?
    public var displayId: UInt32?
    /// 截图时的焦点屏（前台应用主窗口所在显示器）。`displayId == focusDisplayId` 表示这一帧来自焦点屏。
    /// 只说明用户在哪块屏幕上操作，不代表用户在专注看它。为 nil 时（单屏或旧数据）视为焦点屏。
    public var focusDisplayId: UInt32?
    public var durationMs: Int?
    /// 截图时距上次用户输入的秒数。空闲判定留给抽取层。
    public var idleSeconds: Double?
    /// `sensitivity == .skipped` 时的原因（userPaused / secureInput / excludedApp ...）。
    public var skipReason: String?
    /// 画面与此前某一帧相同（感知哈希判定）时指向该帧。帧仍会编码进视频段，
    /// 此字段只是给抽取层"可跳过"的提示。
    public var duplicateOf: UUID?
    /// 截图帧在视频分段（`payloadRef`）中的帧号。
    public var frameIndex: Int?
    /// 截图帧的感知哈希（dHash），十六进制。
    public var imageHash: String?
    /// 与同一显示器上一帧的哈希距离（0–64），表示画面变化程度。该屏的第一帧为 nil。
    public var changeDistance: Int?
    /// 这次截图的触发原因（`CaptureTrigger.Kind` 的原始值）。旧数据没有这个字段，视为定时触发。
    public var trigger: String?

    /// 来自焦点屏，或无法区分（单屏 / 旧数据）。
    public var isOnFocusDisplay: Bool {
        guard let focusDisplayId, let displayId else { return true }
        return focusDisplayId == displayId
    }

    public init(
        app: String? = nil,
        bundleId: String? = nil,
        windowTitle: String? = nil,
        displayId: UInt32? = nil,
        focusDisplayId: UInt32? = nil,
        durationMs: Int? = nil,
        idleSeconds: Double? = nil,
        skipReason: String? = nil,
        duplicateOf: UUID? = nil,
        frameIndex: Int? = nil,
        imageHash: String? = nil,
        changeDistance: Int? = nil,
        trigger: String? = nil
    ) {
        self.app = app
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.displayId = displayId
        self.focusDisplayId = focusDisplayId
        self.durationMs = durationMs
        self.idleSeconds = idleSeconds
        self.skipReason = skipReason
        self.duplicateOf = duplicateOf
        self.frameIndex = frameIndex
        self.imageHash = imageHash
        self.changeDistance = changeDistance
        self.trigger = trigger
    }
}
