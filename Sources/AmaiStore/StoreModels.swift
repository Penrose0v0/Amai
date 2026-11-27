import AmaiCore
import Foundation

// MARK: - 写入

/// 一个已经脱敏的内容块。主数据库只接受脱敏后的内容：未脱敏的文字不落盘（ADR-0015），
/// 构造它是 Bridge 完成脱敏与分类之后的事。
public struct BlockWrite: Sendable, Equatable {
    /// ocr_line | ax_node | vlm_paragraph
    public var kind: String
    public var text: String
    /// 相对所在面的图像，归一化，原点左上。没有位置时为 nil。
    public var box: OCRBox?
    public var confidence: Float?
    /// 等级：本地检测为 L4 时在这里给出；nil 表示还没有做 L0–L3 的分类（常态，之后由模型或用户给出）。
    public var privacy: PrivacyVerdict?
    /// 经过了哪个版本的本地 L4 检测。**为 nil 时存储层把这个块按 L4 保存**（没检测过的内容不给任何模型）：
    /// 写入方必须明确声明"检测过了"，漏掉这一步的后果是内容对引擎不可见，而不是未经检查就可见。
    public var cloudCheck: String?
    /// 辅助功能节点的角色（`AXStaticText`、`AXTextArea` 等，标准角色名）。识别文字为 nil。
    /// 结构信息，不含内容；随块去重（进入块的哈希），对引用这个块的每条感知数据都成立。
    public var role: String?

    public init(
        kind: String = "ocr_line", text: String, box: OCRBox? = nil, confidence: Float? = nil,
        privacy: PrivacyVerdict? = nil, cloudCheck: String? = nil, role: String? = nil
    ) {
        self.role = role
        self.kind = kind
        self.text = text
        self.box = box
        self.confidence = confidence
        self.privacy = privacy
        self.cloudCheck = cloudCheck
    }
}

/// 窗口元数据与它的字段级隐私等级。
public struct ContextWrite: Sendable, Equatable {
    public var appName: String?
    public var bundleId: String?
    /// 已脱敏。
    public var windowTitle: String?
    public var appPrivacy: PrivacyVerdict?
    public var titlePrivacy: PrivacyVerdict?
    /// 标题经过了哪个版本的本地 L4 检测。为 nil 且有标题时，标题按 L4 保存（同 `BlockWrite.cloudCheck`）。
    public var cloudCheck: String?

    public init(
        appName: String? = nil, bundleId: String? = nil, windowTitle: String? = nil,
        appPrivacy: PrivacyVerdict? = nil, titlePrivacy: PrivacyVerdict? = nil, cloudCheck: String? = nil
    ) {
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.appPrivacy = appPrivacy
        self.titlePrivacy = titlePrivacy
        self.cloudCheck = cloudCheck
    }
}

public struct ObservationWrite: Sendable, Equatable {
    public var id: String
    public var scope: String
    public var displayId: UInt32?
    public var windowId: UInt32?
    public var context: ContextWrite
    public var isFocused: Bool
    /// 这一面的文字内容块，按阅读顺序。nil 或空表示没有文字。
    public var blocks: [BlockWrite]?
    public var redactionCount: Int
    public var truncated: Bool
    /// fresh | reused | empty | skipped:<原因> | failed | deferred（待事后识别，须同时给出 `deferred`）
    public var ocrState: String
    public var rawRef: String?
    /// `ocrState == "deferred"` 时：事后识别所需的信息，写进 `deferred_ocr`。
    public var deferred: DeferredOCRWrite?
    public var redactionVersion: Int
    /// 窗口级的面：窗口的完整范围（全局坐标，点）、同一批里的前后次序、层级与可见比例。
    public var frame: CGRect?
    public var zOrder: Int?
    public var layer: Int?
    public var visibleFraction: Double?
    /// 辅助功能读到的内容块（`kind = "ax_node"`），按文档顺序；坐标相对窗口的完整范围。nil 或空表示没有。
    public var axBlocks: [BlockWrite]?
    public var axRedactionCount: Int
    public var axTruncated: Bool
    /// none | fresh | reused | empty | skipped:<原因> | unavailable:<原因> | failed
    public var axState: String
    /// 辅助功能报告的键盘焦点元素（只有结构，没有文字）。nil 表示没有读到焦点。
    public var axFocus: AXFocusWrite?

    public init(
        id: String, scope: String, displayId: UInt32? = nil, windowId: UInt32? = nil,
        context: ContextWrite = ContextWrite(), isFocused: Bool = false,
        blocks: [BlockWrite]? = nil, redactionCount: Int = 0, truncated: Bool = false,
        ocrState: String, rawRef: String? = nil, redactionVersion: Int,
        frame: CGRect? = nil, zOrder: Int? = nil, layer: Int? = nil, visibleFraction: Double? = nil,
        axBlocks: [BlockWrite]? = nil, axRedactionCount: Int = 0, axTruncated: Bool = false, axState: String = "none",
        deferred: DeferredOCRWrite? = nil, axFocus: AXFocusWrite? = nil
    ) {
        self.axFocus = axFocus
        self.deferred = deferred
        self.id = id
        self.scope = scope
        self.displayId = displayId
        self.windowId = windowId
        self.context = context
        self.isFocused = isFocused
        self.blocks = blocks
        self.redactionCount = redactionCount
        self.truncated = truncated
        self.ocrState = ocrState
        self.rawRef = rawRef
        self.redactionVersion = redactionVersion
        self.frame = frame
        self.zOrder = zOrder
        self.layer = layer
        self.visibleFraction = visibleFraction
        self.axBlocks = axBlocks
        self.axRedactionCount = axRedactionCount
        self.axTruncated = axTruncated
        self.axState = axState
    }
}

/// 一次辅助功能读取里有键盘焦点的元素。不含文字：文字（如果有）就是 `axBlocks[blockOrdinal]`。
public struct AXFocusWrite: Sendable, Equatable {
    /// 焦点元素的角色（标准角色名）。
    public var role: String
    /// 焦点元素对应的内容块在 `axBlocks` 里的位置；元素没有文字（空的输入框）或对不上时为 nil。
    public var blockOrdinal: Int?

    public init(role: String, blockOrdinal: Int? = nil) {
        self.role = role
        self.blockOrdinal = blockOrdinal
    }
}

/// 一条待事后识别的感知数据所需的信息（`deferred_ocr` 的一行）。只有位置与几何，没有图像与文字。
public struct DeferredOCRWrite: Sendable, Equatable {
    /// deferred | backlog
    public var reason: String
    /// 旧原始缓冲里那一帧整屏画面的位置（`分段#帧号`）。
    public var rawRef: String
    /// 窗口画面在整屏图像上的范围（归一化，原点左上）。
    public var region: OCRBox
    /// `region` 里属于这个窗口的部分（相对 `region` 归一化）；空表示整块。
    public var visibleParts: [OCRBox]
    /// `region` 对应的全局坐标范围；识别出的坐标经它换回窗口的完整范围（`ObservationWrite.frame`）。
    public var coverage: CGRect
    /// 同一个窗口、画面相同的更早一条待识别的感知数据：只识别一次，结果一并填上。
    /// 那一条已经不在等待中（已识别、已删除）时这一条自己排队。
    public var sameAs: String?

    public init(reason: String, rawRef: String, region: OCRBox, visibleParts: [OCRBox] = [], coverage: CGRect, sameAs: String? = nil) {
        self.reason = reason
        self.rawRef = rawRef
        self.region = region
        self.visibleParts = visibleParts
        self.coverage = coverage
        self.sameAs = sameAs
    }
}

/// 一个事后识别任务：一帧画面里一个窗口的范围，识别一次，结果填给 `targets` 里的每一条感知数据。
public struct DeferredRecognitionTask: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public let observationId: String
        public let wallTime: Date
        /// 这条感知数据的上下文（标题已脱敏）：L4 检测按各自的上下文做，与正常入库相同。
        public let context: PrivacyContext

        public init(observationId: String, wallTime: Date, context: PrivacyContext) {
            self.observationId = observationId
            self.wallTime = wallTime
            self.context = context
        }
    }

    /// 要识别的那一条（`targets` 的第一个）。
    public let observationId: String
    public let wallTime: Date
    public let reason: String
    public let rawRef: String
    public let region: OCRBox
    public let visibleParts: [OCRBox]
    public let coverage: CGRect
    /// 窗口的完整范围（全局坐标）。识别出的坐标相对它归一化保存。
    public let frame: CGRect
    /// 已经失败过的次数（识别出错、超时）。
    public let attempts: Int
    /// 要识别的那一条在前，之后是指向它的各条（按时间）。
    public let targets: [Target]

    public init(
        observationId: String, wallTime: Date, reason: String, rawRef: String, region: OCRBox, visibleParts: [OCRBox],
        coverage: CGRect, frame: CGRect, attempts: Int, targets: [Target]
    ) {
        self.observationId = observationId
        self.wallTime = wallTime
        self.reason = reason
        self.rawRef = rawRef
        self.region = region
        self.visibleParts = visibleParts
        self.coverage = coverage
        self.frame = frame
        self.attempts = attempts
        self.targets = targets
    }
}

/// 事后识别的结果，填给一条待识别的感知数据。文字已经脱敏、做过 L4 检测（与 `ObservationWrite` 相同的要求）。
public struct DeferredTextWrite: Sendable, Equatable {
    public var observationId: String
    /// fresh | empty | failed:<原因> | skipped:<原因>
    public var ocrState: String
    public var blocks: [BlockWrite]?
    public var redactionCount: Int
    public var truncated: Bool

    public init(observationId: String, ocrState: String, blocks: [BlockWrite]? = nil, redactionCount: Int = 0, truncated: Bool = false) {
        self.observationId = observationId
        self.ocrState = ocrState
        self.blocks = blocks
        self.redactionCount = redactionCount
        self.truncated = truncated
    }
}

public struct DeferredCompletionOutcome: Sendable, Equatable {
    /// 填上了结果的感知数据条数。
    public var completed = 0
    /// 已经不在等待中的条数：用户删除了、落在墓碑里、已经被填过。这些不写，不复活。
    public var gone = 0
    /// 新增的内容块数。
    public var newBlocks = 0

    public init() {}
}

public struct CaptureWrite: Sendable, Equatable {
    public var id: String
    public var wallTime: Date
    public var monoTime: UInt64
    public var triggerKind: String
    public var triggerDetail: String?
    public var idleSeconds: Double?
    /// 距上次键盘按键的秒数（不含键值与次数）。旧原始缓冲供数没有这项，为 nil。
    public var keyIdleSeconds: Double?
    public var skipReason: String?
    /// 数据从哪条路径进来：`legacy-spool`（旧原始缓冲）或 `batch`（感知层直接推送）。
    public var origin: String
    public var observations: [ObservationWrite]

    public init(
        id: String, wallTime: Date, monoTime: UInt64, triggerKind: String, triggerDetail: String? = nil,
        idleSeconds: Double? = nil, skipReason: String? = nil, origin: String, observations: [ObservationWrite] = [],
        keyIdleSeconds: Double? = nil
    ) {
        self.keyIdleSeconds = keyIdleSeconds
        self.id = id
        self.wallTime = wallTime
        self.monoTime = monoTime
        self.triggerKind = triggerKind
        self.triggerDetail = triggerDetail
        self.idleSeconds = idleSeconds
        self.skipReason = skipReason
        self.origin = origin
        self.observations = observations
    }
}

public enum WriteOutcome: Sendable, Equatable {
    /// 写入成功；`newBlocks` 是这次新增的内容块数（其余命中了去重）。
    case written(observations: Int, newBlocks: Int)
    /// 这个批次已经写过（按批次标识幂等）。
    case duplicate
    /// 落在已删除的时间段内，丢弃。
    case tombstoned
}

// MARK: - 查询

public struct ObservationQuery: Sendable, Equatable {
    public enum Match: Sendable { case all, any }

    public var from: Date?
    public var to: Date?
    public var bundleIds: [String] = []
    /// 应用名，子串匹配，不区分大小写。
    public var appName: String?
    /// 窗口标题，子串匹配，不区分大小写。
    public var windowTitle: String?
    public var keywords: String?
    /// 关键词之间取交集（默认）还是并集。
    public var match: Match = .all
    public var triggerKind: String?
    public var limit = 20
    public var offset = 0

    public init() {}
}

/// 一条检索结果：同一份内容在同一个上下文里**连续**出现多次时合并成一条，带首次、末次时间与次数；
/// 隔了一段时间（几分钟以上）再次出现是另一条。首末时间之间画面一直是这份内容。
/// 所有字段都已按访问主体过滤：看不到的应用、标题为 nil，摘录只由看得到的内容块拼成。
public struct ObservationHit: Sendable, Equatable, Identifiable {
    /// 这一组里最新的一条感知数据。
    public let id: String
    public let firstSeen: Date
    public let lastSeen: Date
    public let count: Int
    public let scope: String
    public let appName: String?
    public let bundleId: String?
    public let windowTitle: String?
    /// 命中处附近的摘录；没有关键词时是开头的一段。
    public let excerpt: String
    /// 访问主体可见的文字字节数。
    public let visibleBytes: Int
    /// 这一组里有访问主体看不到的内容（内容块、应用或标题）。
    public let isPartial: Bool
    /// 返回给访问主体的内容（可见的内容块、应用、标题）里的最高隐私等级与是否含未分类的内容。
    /// 派生数据的等级继承据此计算（方案 §4.9）：读到过什么由宿主记录，不由 Agent 声明。
    public let disclosure: Disclosure
}

/// 一次读取向访问主体披露的内容的隐私概况。
public struct Disclosure: Sendable, Equatable {
    public var maxLevel: PrivacyLevel?
    public var includesUnclassified: Bool

    public init(maxLevel: PrivacyLevel? = nil, includesUnclassified: Bool = false) {
        self.maxLevel = maxLevel
        self.includesUnclassified = includesUnclassified
    }

    public static let nothing = Disclosure()

    /// 并入一段被披露的内容的等级（nil 表示未分类）。
    public mutating func include(_ level: PrivacyLevel?) {
        guard let level else {
            includesUnclassified = true
            return
        }
        maxLevel = max(maxLevel ?? level, level)
    }

    public mutating func merge(_ other: Disclosure) {
        if let level = other.maxLevel { include(level) }
        includesUnclassified = includesUnclassified || other.includesUnclassified
    }
}

/// 读取时返回的内容块。
public struct ObservationBlock: Sendable, Equatable, Identifiable {
    /// 稳定的块标识，来源关联引用它。
    public let id: Int64
    public let kind: String
    public let text: String
    public let box: OCRBox?
    public let confidence: Float?
    public let privacyLevel: PrivacyLevel?
    public let privacyBasis: PrivacyBasis?
    /// 辅助功能节点的角色；识别文字为 nil。
    public var role: String? = nil

    /// 可编辑的文字角色（输入框、文本区）。判断只用标准角色名，与 `AXNode.editableRoles` 相同。
    public var isEditable: Bool { role.map { ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains($0) } ?? false }
}

/// 一条感知数据里有键盘焦点的元素（辅助功能报告）。
public struct ObservationFocus: Sendable, Equatable {
    public let role: String
    /// 焦点元素的内容块，且访问主体可见；元素没有文字、对不上或不可见时为 nil。
    public let blockId: Int64?
    /// 焦点元素没有文字（例如刚清空的输入框）。不可见与没有文字区分开：不可见时为 false、`blockId` 为 nil。
    public let isEmpty: Bool

    public init(role: String, blockId: Int64?, isEmpty: Bool) {
        self.role = role
        self.blockId = blockId
        self.isEmpty = isEmpty
    }

    public var isEditable: Bool { ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) }
}

public struct ObservationDetail: Sendable, Equatable, Identifiable {
    public let id: String
    public let captureId: String
    public let wallTime: Date
    public let triggerKind: String
    public let idleSeconds: Double?
    /// 距上次键盘按键的秒数；没有记录时为 nil。
    public var keyIdleSeconds: Double? = nil
    /// 辅助功能报告的焦点元素；没有读到时为 nil。
    public var axFocus: ObservationFocus? = nil
    public let scope: String
    public let displayId: UInt32?
    public let windowId: UInt32?
    public let appName: String?
    public let bundleId: String?
    public let windowTitle: String?
    public let appPrivacyLevel: PrivacyLevel?
    public let titlePrivacyLevel: PrivacyLevel?
    public let isFocused: Bool
    public let ocrState: String
    /// 访问主体可见的文字识别内容块（`ocr_line`），按阅读顺序。
    public let blocks: [ObservationBlock]
    /// 辅助功能的状态：none | fresh | reused | empty | skipped:<原因> | unavailable:<原因> | failed
    public let axState: String
    /// 访问主体可见的辅助功能内容块（`ax_node`），按文档顺序。它们多于屏幕上看得到的文字，不等同于"用户看到的内容"。
    public let axBlocks: [ObservationBlock]
    /// 辅助功能的内容超出了存储上限，被截短。
    public let axTruncated: Bool
    /// 窗口级的面：窗口的完整范围（全局坐标，点）、前后次序、层级与可见比例。
    public let frame: CGRect?
    public let zOrder: Int?
    public let layer: Int?
    public let visibleFraction: Double?
    /// 有内容因权限被略去（内容块、应用或标题）。
    public let isPartial: Bool
    public let redactionCount: Int
    public let truncated: Bool
    public let rawRef: String?
    public let redactionVersion: Int
    /// 这次读取披露的内容的隐私概况（可见的内容块、应用、标题）。
    public let disclosure: Disclosure

    /// 可见内容块的文字，按行拼接。
    public var text: String? {
        blocks.isEmpty ? nil : blocks.map(\.text).joined(separator: "\n")
    }

    /// 可见的辅助功能内容块的文字，每个节点一段。
    public var axText: String? {
        axBlocks.isEmpty ? nil : axBlocks.map(\.text).joined(separator: "\n")
    }
}

/// 待重新做本地 L4 检测的内容块。
public struct BlockForClassification: Sendable, Equatable {
    public let id: Int64
    public let text: String
    public let context: PrivacyContext
}

/// 待重新做本地 L4 检测的窗口标题。
public struct ContextForClassification: Sendable, Equatable {
    public let id: Int64
    public let context: PrivacyContext
}

public struct AccessGrant: Sendable, Equatable {
    public let principal: String
    public let scope: String
    public let maxLevel: PrivacyLevel
    public let sensitiveConfirmed: Bool
    public let allowsImages: Bool

    public init(principal: String, scope: String, maxLevel: PrivacyLevel, sensitiveConfirmed: Bool = false, allowsImages: Bool = false) {
        self.principal = principal
        self.scope = scope
        self.maxLevel = maxLevel
        self.sensitiveConfirmed = sensitiveConfirmed
        self.allowsImages = allowsImages
    }
}

public struct EraseReport: Sendable, Equatable {
    public var captures = 0
    public var observations = 0
    /// 随之删除的内容块（时间段外没有其他引用的那些）。
    public var blocks = 0

    public init() {}
}

/// 容量统计，供状态显示与存储实验（E4）使用。只有数量与字节数。
public struct StoreStatistics: Sendable, Equatable {
    public var captures = 0
    public var skippedCaptures = 0
    public var observations = 0
    public var observationsWithText = 0
    /// 带辅助功能内容的感知数据条数。
    public var observationsWithAX = 0
    public var contexts = 0
    /// 去重后的提取结果数。
    public var contents = 0
    /// 其中辅助功能的提取结果数。
    public var axContents = 0
    /// 去重后的内容块数与它们的文字字节数。
    public var blocks = 0
    public var blockBytes: Int64 = 0
    /// 内容到内容块的引用行数（去重前的块数）。
    public var blockReferences = 0
    /// 辅助功能内容块（`ax_node`）：去重后的个数、文字字节数、去重前的引用行数。其余是文字识别的。
    public var axBlocks = 0
    public var axBlockBytes: Int64 = 0
    public var axBlockReferences = 0
    public var unclassifiedBlocks = 0
    /// 各等级的内容块数，下标即等级（0–3 是语义等级，4 是 L4）。
    public var blocksByLevel = [0, 0, 0, 0, 0]
    /// 已存的图像数（去重后）与它们的文件字节数。
    public var images = 0
    public var imageBytes: Int64 = 0
    /// 有图像的感知数据数（去重前）；图像因脱敏失败没有保存的、图像已过保留期限的感知数据数。
    public var observationsWithImage = 0
    public var withheldImages = 0
    public var expiredImages = 0
    /// 等待事后识别的感知数据条数（`ocr_state = deferred`），以及其中需要真正识别的条数（其余指向同一张画面的更早一条）。
    public var deferredObservations = 0
    public var deferredRecognitions = 0
    /// 全文索引占用的字节数；取不到时为 nil。
    public var indexBytes: Int64?
    /// 数据库文件（含 WAL）的字节数；内存数据库为 nil。
    public var fileBytes: Int64?
    public var earliest: Date?
    public var latest: Date?

    public init() {}
}
