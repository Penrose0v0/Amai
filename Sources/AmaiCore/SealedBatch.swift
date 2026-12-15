import CoreGraphics
import Foundation

// 已封装的感知数据（ADR-0020，host-client-architecture §5.3）：一次感知经设备侧的封装（AmaiSealing 的 `Sealer`）之后的样子。
//
// 与 `CaptureBatch` 的区别：这里**没有任何未脱敏的内容**——标题、识别文字、辅助功能文字都已脱敏，每块带 L4 的规则判定，
// 图像已永久脱敏并编码。所以它可以落盘、可以离开进程；`CaptureBatch` 不行。
//
// 字段与 `proto/amai/v1/ingest.proto` 的 `SealedBatch`、`RecognitionCompletion` 一一对应（编解码在 AmaiSealing），
// 只有 `SealedSurface.Local` 与 `SealedText.withheld` 两处例外：它们只在采集设备上有意义（原始缓冲的位置、事后识别的裁剪范围、
// 本机统计），不进入契约，编码时丢掉。阶段 1 的单进程应用里，存储仍从这里读到它们（`raw_ref`、`deferred_ocr` 两处 schema 未变）。
//
// 契约里 proto3 的字符串没有"未设置"：空字符串与 nil 在线上不可区分，解码一律得到 nil。现有的采集不产生空字符串的标题、
// 应用名、触发详情与跳过原因，所以这不改变任何内容；但实现其他平台的 Client 时要按这一条来。

/// 一次感知的全部产物，已封装。
public struct SealedBatch: Sendable, Equatable {
    public enum Modality: String, Sendable, Equatable {
        case screen
    }

    /// 批次标识（UUIDv7），幂等键。
    public var id: UUID
    public var wallTime: Date
    /// 本机单调钟（纳秒）。只在同一次开机内可比较。
    public var monoTime: UInt64
    /// 采集时的 IANA 时区名、相对 UTC 的偏移与开机标识。契约里有，现在的采集还不提供（空字符串 / 0）。
    public var timeZone: String
    public var utcOffsetSeconds: Int
    public var bootId: String
    public var trigger: CaptureTrigger
    public var idleSeconds: Double?
    public var keyIdleSeconds: Double?
    /// 被隐私策略跳过时的原因。此时 `surfaces` 为空。
    public var skipReason: String?
    public var surfaces: [SealedSurface]
    public var displays: [CapturedDisplay]
    public var excludedWindowCount: Int
    /// 文字脱敏规则的版本（`TextRedacting.version`）。
    public var redactionVersion: Int
    /// 本地 L4 规则的版本（`CloudProhibitionDetecting.version`）。nil 表示**没有做 L4 判定**：
    /// 存储层把这一批的全部内容按 L4 保存（没检查过的内容不给任何模型）。
    public var l4RulesVersion: String?
    public var modality: Modality

    public init(
        id: UUID, wallTime: Date, monoTime: UInt64, timeZone: String = "", utcOffsetSeconds: Int = 0, bootId: String = "",
        trigger: CaptureTrigger, idleSeconds: Double? = nil, keyIdleSeconds: Double? = nil, skipReason: String? = nil,
        surfaces: [SealedSurface] = [], displays: [CapturedDisplay] = [], excludedWindowCount: Int = 0,
        redactionVersion: Int, l4RulesVersion: String?, modality: Modality = .screen
    ) {
        self.id = id
        self.wallTime = wallTime
        self.monoTime = monoTime
        self.timeZone = timeZone
        self.utcOffsetSeconds = utcOffsetSeconds
        self.bootId = bootId
        self.trigger = trigger
        self.idleSeconds = idleSeconds
        self.keyIdleSeconds = keyIdleSeconds
        self.skipReason = skipReason
        self.surfaces = surfaces
        self.displays = displays
        self.excludedWindowCount = excludedWindowCount
        self.redactionVersion = redactionVersion
        self.l4RulesVersion = l4RulesVersion
        self.modality = modality
    }

    /// 去掉只在本机有意义的字段之后的样子：这就是契约里能表达的全部内容（协议编解码的往返以它为准）。
    public var contractView: SealedBatch {
        var copy = self
        copy.surfaces = surfaces.map(\.contractView)
        return copy
    }
}

/// 一个"面"（整块显示器、单个窗口，或只有应用信息的切换事件），已封装。
public struct SealedSurface: Sendable, Equatable {
    /// 只在采集设备上有意义的过渡字段，不进入契约（见文件开头）。
    public struct Local: Sendable, Equatable {
        /// 这一面的画面在旧原始缓冲中的位置（`分段#帧号`）。
        public var rawRef: String?
        /// 待事后识别时补做所需的信息（原始缓冲里那一帧、裁剪范围）。只有位置与几何。
        public var deferral: DeferredRecognition?

        public init(rawRef: String? = nil, deferral: DeferredRecognition? = nil) {
            self.rawRef = rawRef
            self.deferral = deferral
        }
    }

    /// 面的标识，成为感知数据的标识。
    public var id: UUID
    public var scope: CapturedSurface.Scope
    public var displayId: UInt32?
    public var windowId: UInt32?
    public var appName: String?
    /// 平台内的应用标识（macOS 的 bundle id）。
    public var bundleId: String?
    /// 已脱敏。脱敏失败时为 nil（标题不保存）。
    public var windowTitle: String?
    /// 标题的 L4 判定（批次带了 `l4RulesVersion` 时才有意义）。
    public var titleL4: Bool
    public var isFocused: Bool
    public var text: SealedText
    public var accessibility: SealedAccessibility
    public var window: SealedWindowGeometry?
    /// 这个面的图像。nil：这个面没有交出图像（不是窗口级的面、这一批没有重新识别、或不保存图像）。
    public var image: SealedImage?
    /// 图像是否确认检查过密码框。false 表示不知道（没有读到辅助功能树、没读完，或有密码框没有报告位置）。
    public var secureFieldsChecked: Bool
    public var local: Local

    public init(
        id: UUID, scope: CapturedSurface.Scope, displayId: UInt32? = nil, windowId: UInt32? = nil, appName: String? = nil,
        bundleId: String? = nil, windowTitle: String? = nil, titleL4: Bool = false, isFocused: Bool = false,
        text: SealedText = SealedText(state: .skipped, reason: "none"),
        accessibility: SealedAccessibility = SealedAccessibility(state: .skipped, reason: "none"),
        window: SealedWindowGeometry? = nil, image: SealedImage? = nil, secureFieldsChecked: Bool = false, local: Local = Local()
    ) {
        self.id = id
        self.scope = scope
        self.displayId = displayId
        self.windowId = windowId
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.titleL4 = titleL4
        self.isFocused = isFocused
        self.text = text
        self.accessibility = accessibility
        self.window = window
        self.image = image
        self.secureFieldsChecked = secureFieldsChecked
        self.local = local
    }

    public var contractView: SealedSurface {
        var copy = self
        copy.local = Local()
        copy.text.withheld = false
        return copy
    }
}

/// 窗口级的面的几何。坐标是设备的全局坐标（macOS：主显示器左上角为原点，单位是点）。
public struct SealedWindowGeometry: Sendable, Equatable {
    public var frame: CGRect
    public var layer: Int
    /// 同一批里的前后次序，0 最靠前。
    public var zOrder: Int
    public var visibleFraction: Double
    public var imageState: WindowSurface.ImageState

    public init(frame: CGRect, layer: Int, zOrder: Int, visibleFraction: Double, imageState: WindowSurface.ImageState) {
        self.frame = frame
        self.layer = layer
        self.zOrder = zOrder
        self.visibleFraction = visibleFraction
        self.imageState = imageState
    }
}

/// 识别文字的结果，已封装。
public struct SealedText: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        /// 这一次重新识别。
        case fresh
        /// 画面未变，沿用上一次的结果（目前按值整份带上）。
        case reused
        /// 识别了，没有文字。
        case empty
        /// 没有做识别（`reason` 给出原因）。
        case skipped
        /// 识别失败，或脱敏失败（这段文字不保存；`reason` 为空）。事后识别放弃时 `reason` 给出原因。
        case failed
        /// 留待事后识别；随后由 `RecognitionCompletion` 补上。
        case deferred
    }

    public var state: State
    /// `skipped`、`deferred`、`failed` 的原因；没有时为空字符串。
    public var reason: String
    public var blocks: [SealedTextBlock]
    /// 脱敏替换的次数；内容是否因超长被截断。
    public var redactionCount: Int
    public var truncated: Bool
    /// 本机统计用，不进入契约：这段文字因脱敏失败没有保存。
    public var withheld: Bool

    public init(
        state: State, reason: String = "", blocks: [SealedTextBlock] = [], redactionCount: Int = 0, truncated: Bool = false,
        withheld: Bool = false
    ) {
        self.state = state
        self.reason = reason
        self.blocks = blocks
        self.redactionCount = redactionCount
        self.truncated = truncated
        self.withheld = withheld
    }

    /// 每个块都有坐标。为 false 时无法为这份内容生成按权限遮挡的图像。
    public var layoutComplete: Bool { blocks.allSatisfy { $0.box != nil } }
}

public struct SealedTextBlock: Sendable, Equatable {
    /// 已脱敏。
    public var text: String
    /// 相对所在面的完整范围，归一化，原点左上。没有位置时为 nil。
    public var box: OCRBox?
    /// 识别的置信度（百分数，与主数据库保存的精度相同）。
    public var confidence: Int?
    /// L4 的规则判定。L4 的块照常包含在内，由存储执行访问控制（ADR-0020）。
    public var l4: Bool

    public init(text: String, box: OCRBox? = nil, confidence: Int? = nil, l4: Bool = false) {
        self.text = text
        self.box = box
        self.confidence = confidence
        self.l4 = l4
    }
}

/// 辅助功能读取的结果，已封装。
public struct SealedAccessibility: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case fresh, reused, empty, skipped, unavailable
        /// 脱敏失败：这份内容不保存。
        case failed
    }

    public var state: State
    /// `skipped`、`unavailable` 的原因。这类面不读辅助功能时是 `skipped` + `none`。
    public var reason: String
    public var blocks: [SealedAccessibilityBlock]
    public var redactionCount: Int
    public var truncated: Bool
    /// 有键盘焦点的元素：角色，与它对应的块在 `blocks` 里的位置（没有文字或对不上时为 nil）。
    public var focusRole: String?
    public var focusOrdinal: Int?

    public init(
        state: State, reason: String = "", blocks: [SealedAccessibilityBlock] = [], redactionCount: Int = 0, truncated: Bool = false,
        focusRole: String? = nil, focusOrdinal: Int? = nil
    ) {
        self.state = state
        self.reason = reason
        self.blocks = blocks
        self.redactionCount = redactionCount
        self.truncated = truncated
        self.focusRole = focusRole
        self.focusOrdinal = focusOrdinal
    }
}

public struct SealedAccessibilityBlock: Sendable, Equatable {
    /// 已脱敏。
    public var text: String
    /// 节点范围相对窗口完整范围的归一化值。
    public var box: OCRBox?
    /// 平台原始的角色名（macOS 的 `AXStaticText` 等）。平台无关的角色类别尚未定义（契约的 `role` 留空）。
    public var role: String?
    public var l4: Bool

    public init(text: String, box: OCRBox? = nil, role: String? = nil, l4: Bool = false) {
        self.text = text
        self.box = box
        self.role = role
        self.l4 = l4
    }
}

/// 图像永久脱敏的结论（`blob.redaction_state`）。
public enum ImageRedactionState: String, Sendable, Equatable {
    /// 检查过，没有需要遮挡的内容。
    case noneNeeded = "none_needed"
    /// 已涂黑。
    case masked
}

/// 一张图像没有保存的原因。只有枚举值，不含任何内容。
public enum ImageWithheldReason: String, Sendable, Equatable, CaseIterable {
    /// 有需要遮挡的内容，但不知道它在图上的位置。
    case unlocatedSecret = "unlocated_secret"
    /// 涂黑这一步失败。
    case maskingFailed = "masking_failed"
    /// 这张图没有可用的文字识别结果，无从判断上面有没有该遮的内容。
    case textUnavailable = "text_unavailable"
    /// 编码或写文件失败。
    case encodingFailed = "encoding_failed"
    /// 规则升级后的回扫判定这张已存的图像不能保留。
    case rescanRejected = "rescan_rejected"
}

/// 一个面的图像，已封装：已永久脱敏并编码好的字节，或不保存的原因。
public enum SealedImage: Sendable, Equatable {
    case encoded(EncodedImage)
    case withheld(ImageWithheldReason)
}

/// 一张**已经过永久脱敏**、编码好的图像（凭据行与密码框已涂黑；L4 的内容不在这里遮，由存储在读取时按主体遮挡）。
///
/// 没有公开的成员构造器：唯一的入口是 `alreadyRedacted(...)`，名字就是调用方作出的声明（同 AmaiStore 的 `RedactedImage`）。
/// 正式路径由 AmaiSealing 的 `ImageSealing` 产出；协议解码时由收到的已封装批次声明。
public struct EncodedImage: Sendable, Equatable {
    public let data: Data
    public let format: ImageCodec.Format
    public let width: Int
    public let height: Int
    /// 文件字节的 SHA-256（十六进制），契约里图像的标识。
    public let sha256: String
    /// 同屏去重用的像素摘要（`ImageCodec.pixelHash`，对脱敏之后的像素计算）。只在同一设备的同一个面内比较。
    public let pixelDigest: Data
    public let redactionState: ImageRedactionState
    public let redactionVersion: Int
    /// 涂黑了几处。只是数量。
    public let redactionRegions: Int

    private init(
        data: Data, format: ImageCodec.Format, width: Int, height: Int, sha256: String, pixelDigest: Data,
        redactionState: ImageRedactionState, redactionVersion: Int, redactionRegions: Int
    ) {
        self.data = data
        self.format = format
        self.width = width
        self.height = height
        self.sha256 = sha256
        self.pixelDigest = pixelDigest
        self.redactionState = redactionState
        self.redactionVersion = redactionVersion
        self.redactionRegions = redactionRegions
    }

    /// 声明这些字节是已经做完永久脱敏的图像。**调用者对这句话负责**：字节会原样落盘。
    public static func alreadyRedacted(
        data: Data, format: ImageCodec.Format, width: Int, height: Int, sha256: String, pixelDigest: Data,
        redactionState: ImageRedactionState, redactionVersion: Int, redactionRegions: Int
    ) -> EncodedImage {
        EncodedImage(
            data: data, format: format, width: width, height: height, sha256: sha256, pixelDigest: pixelDigest,
            redactionState: redactionState, redactionVersion: redactionVersion,
            redactionRegions: redactionState == .masked ? max(0, redactionRegions) : 0
        )
    }
}

/// 一张已封装图像入库的结果。
public enum ImageIngestOutcome: Sendable, Equatable {
    case stored
    /// 同屏去重：复用了已存的图像。
    case reused
    /// 永久脱敏没有做成（要遮的行没有坐标、涂黑失败）或画面解不开：不保存，记下原因。
    case withheld(ImageWithheldReason)
    /// 没有写：这条感知数据已不存在、在删除过的时间段里、已经有图像，或数据库没有图像目录。
    case skipped
}

/// 事后识别的补写：之前以 `deferred` 入库的面，现在补上文字（或报告放弃的原因）。对应契约的 `RecognitionCompletion`。
public struct RecognitionCompletion: Sendable, Equatable {
    /// 面的标识（感知数据的标识）。
    public var surfaceId: String
    /// `fresh` / `empty`（补上了）、`failed`（脱敏失败，或带原因的放弃）、`skipped`（按现在的规则已被排除）。
    public var text: SealedText
    public var image: SealedImage?
    /// 补上的文字所用的 L4 规则版本。nil：没有做 L4 判定，存储把补上的内容按 L4 保存。
    public var l4RulesVersion: String?
    /// 补写所用的脱敏规则版本（契约字段 5）。nil：没有声明，Host 不检查脱敏版本。
    public var redactionVersion: Int?

    public init(
        surfaceId: String, text: SealedText, image: SealedImage? = nil, l4RulesVersion: String?, redactionVersion: Int? = nil
    ) {
        self.surfaceId = surfaceId
        self.text = text
        self.image = image
        self.l4RulesVersion = l4RulesVersion
        self.redactionVersion = redactionVersion
    }
}
