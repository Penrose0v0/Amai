import CoreGraphics
import Foundation

/// 一次感知的全部产物：同一时刻的若干个"面"（整块显示器、单个窗口，或只有应用信息的切换事件）共用一个批次标识。
/// 由感知侧产生，交给封装（AmaiSealing 的 `Sealer`）脱敏、做 L4 判定，成为 `SealedBatch` 之后才入库（ADR-0013、ADR-0020）。
/// 只存在于内存里：里面的文字与画面尚未脱敏，不得落盘、不得离开进程。
///
/// 窗口级的面带窗口的位置、层级、可见区域与辅助功能的提取结果；重新识别过文字的窗口另带它的画面（`CapturedSurface.image`）。
public struct CaptureBatch: Sendable, Equatable {
    public let id: UUID
    public let wallTime: Date
    public let monoTime: UInt64
    public let trigger: CaptureTrigger
    public let idleSeconds: Double?
    /// 距上次键盘按键的秒数（零权限的系统状态；没有键值，也没有次数）。没有读时为 nil（旧原始缓冲供数）。
    /// 用途是归属判断：一段文字出现在屏幕上、而这段时间里这台 Mac 没有键盘输入，它就不是此刻由本人在这台 Mac 上键入的。
    public let keyIdleSeconds: Double?
    /// 被隐私策略跳过时的原因。此时 `surfaces` 为空：不含任何内容与应用信息。
    public let skipReason: String?
    public let surfaces: [CapturedSurface]
    /// 这一批截到的显示器。窗口用的是全局坐标，换算到显示器图像上需要显示器的范围。旧原始缓冲供数的批次为空。
    public let displays: [CapturedDisplay]
    /// 被窗口级隐私规则排除的窗口个数。只有个数：被排除的窗口不留任何元数据。
    public let excludedWindowCount: Int

    public init(
        id: UUID, wallTime: Date, monoTime: UInt64, trigger: CaptureTrigger,
        idleSeconds: Double? = nil, skipReason: String? = nil, surfaces: [CapturedSurface] = [],
        displays: [CapturedDisplay] = [], excludedWindowCount: Int = 0, keyIdleSeconds: Double? = nil
    ) {
        self.keyIdleSeconds = keyIdleSeconds
        self.id = id
        self.wallTime = wallTime
        self.monoTime = monoTime
        self.trigger = trigger
        self.idleSeconds = idleSeconds
        self.skipReason = skipReason
        self.surfaces = surfaces
        self.displays = displays
        self.excludedWindowCount = excludedWindowCount
    }

    /// 时间有序的批次标识（UUIDv7：前 48 位是毫秒时间戳，其余随机）。同一次感知的各个面共用它。
    public static func makeId(at wallTime: Date) -> UUID {
        let milliseconds = UInt64(max(0, wallTime.timeIntervalSince1970 * 1000))
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8(truncatingIfNeeded: milliseconds >> UInt64(8 * (5 - index))) }
        for index in 6..<16 { bytes[index] = UInt8.random(in: .min ... .max) }
        bytes[6] = (bytes[6] & 0x0F) | 0x70
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// 批次的接收方。感知侧每完成一批就交给它；Bridge 实现它（先封装，再入库）。
///
/// 抛错表示这一批没有被接收。感知侧只记数与日志，不重试、不缓存：下一批照常送来。
public protocol CaptureBatchSink: Sendable {
    func receive(_ batch: CaptureBatch) async throws
}

/// 批次里的一块显示器。
public struct CapturedDisplay: Sendable, Equatable {
    public let displayId: UInt32
    /// 全局坐标（主显示器左上角为原点，y 向下，单位是点）。
    public let bounds: CGRect
    /// 识别文字所用截图的像素尺寸。
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(displayId: UInt32, bounds: CGRect, pixelWidth: Int, pixelHeight: Int) {
        self.displayId = displayId
        self.bounds = bounds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct CaptureTrigger: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case timer, appSwitch, windowFocus, click, typingPause, scrollStop, clipboard, visualChange, manual
    }

    public let kind: Kind
    public let detail: String?

    public init(_ kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }
}

public struct CapturedSurface: Sendable, Equatable {
    public enum Scope: String, Sendable {
        case display, window
        /// 没有内容，只记录此刻前台是哪个应用。
        case app
    }

    public let id: UUID
    public let scope: Scope
    public let displayId: UInt32?
    public let windowId: UInt32?
    public let appName: String?
    public let bundleId: String?
    public let windowTitle: String?
    public let isFocused: Bool
    /// `scope == .window` 时各行的坐标是**窗口内**归一化坐标（相对 `window.frame`，原点左上）；
    /// `scope == .display` 时是整屏图像的归一化坐标。
    public let text: TextExtraction
    /// 过渡期：这一面的画面在旧原始缓冲中的位置（分段 + 帧号）。不是图像本身。
    public let rawRef: String?
    /// 窗口级的面才有：位置、层级、可见区域。
    public let window: WindowSurface?
    /// 辅助功能的提取结果。显示器级与应用级的面恒为 `.skipped("none")`。
    public let accessibility: AccessibilityExtraction
    /// 这个面的画面（**未脱敏**，只在内存里）。只有窗口级的面、并且这一批对它**重新识别**了文字（`text` 为 `.fresh`）时才带：
    /// 画面与入库的文字必须出自同一张图，永久脱敏才有依据。由封装（`ImageSealing`）脱敏后入库或放弃，不得以任何形式落盘。
    public let image: CapturedImage?

    public init(
        id: UUID, scope: Scope, displayId: UInt32? = nil, windowId: UInt32? = nil,
        appName: String? = nil, bundleId: String? = nil, windowTitle: String? = nil,
        isFocused: Bool = false, text: TextExtraction = .skipped("none"), rawRef: String? = nil,
        window: WindowSurface? = nil, accessibility: AccessibilityExtraction = .skipped("none"),
        image: CapturedImage? = nil
    ) {
        self.id = id
        self.scope = scope
        self.displayId = displayId
        self.windowId = windowId
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.isFocused = isFocused
        self.text = text
        self.rawRef = rawRef
        self.window = window
        self.accessibility = accessibility
        self.image = image
    }

    /// 必须在这个面的图像上强制遮挡的范围：密码框的位置（全局坐标）。
    ///
    /// nil 表示**不知道**——这一批没有读到辅助功能树（没读、读不到、与截图解除了配对），或者有密码框没有报告位置。
    /// 这与"确认没有密码框"（空数组）不同：为 nil 时不能把图像当作检查过密码框的。
    public var secureFieldFrames: [CGRect]? {
        guard let snapshot = accessibility.snapshot, !snapshot.hasUnlocatedSecureField, !snapshot.truncated else { return nil }
        return snapshot.secureFieldFrames
    }
}

/// 窗口级的面的几何信息。坐标都是全局坐标。
public struct WindowSurface: Sendable, Equatable {
    public enum ImageState: String, Sendable {
        case changed, unchanged
    }

    public let pid: Int32
    /// 窗口的完整范围。`CapturedSurface.text` 与辅助功能节点入库时的坐标相对于它归一化。
    public let frame: CGRect
    public let layer: Int
    /// 同一批里的前后次序，0 最靠前。
    public let zOrder: Int
    /// 可见区域：被上层窗口遮挡、被屏幕边界裁掉之后剩下的部分，互不重叠。
    public let visibleRegion: [CGRect]
    /// 可见区域占窗口面积的比例，0–1。
    public let visibleFraction: Double
    /// 窗口的画面相对于得出 `text` 时的那张画面是否变化。
    public let imageState: ImageState
    /// 这一批里窗口图像覆盖的范围；窗口在截图上不可见时为 nil。画面本身（重新识别过文字时）在 `CapturedSurface.image`。
    public let imageCoverage: CGRect?

    public init(
        pid: Int32, frame: CGRect, layer: Int = 0, zOrder: Int = 0, visibleRegion: [CGRect], visibleFraction: Double,
        imageState: ImageState = .changed, imageCoverage: CGRect? = nil
    ) {
        self.pid = pid
        self.frame = frame
        self.layer = layer
        self.zOrder = zOrder
        self.visibleRegion = visibleRegion
        self.visibleFraction = visibleFraction
        self.imageState = imageState
        self.imageCoverage = imageCoverage
    }
}

/// 一个面随批次交给 Bridge 的画面。窗口级：从整屏截图按可见区域裁出（被排除的窗口、上层窗口盖住的部分已涂黑），
/// 覆盖范围是 `WindowSurface.imageCoverage`；就是送去识别文字的那份 JPEG，文字的坐标因此与它严格对应。
///
/// 未脱敏：只存在于内存里（采集侧的提取队列与 Bridge 的图像队列都有上限），不写日志、不落盘。
public struct CapturedImage: Sendable, Equatable {
    public let jpeg: Data
    /// 截图所在显示器的像素高度（识别所用的分辨率）。Bridge 据此把存储用的图像缩到与旧缓冲相同的清晰度。
    public let displayPixelHeight: Int

    public init(jpeg: Data, displayPixelHeight: Int) {
        self.jpeg = jpeg
        self.displayPixelHeight = displayPixelHeight
    }
}

/// 一个面的辅助功能提取结果。
public enum AccessibilityExtraction: Sendable, Equatable {
    /// 这一次重新读取的结果。
    case fresh(AXSnapshot)
    /// 沿用上一次的结果。**带着值**，与 `TextExtraction.reused` 相同。
    case reused(AXSnapshot)
    /// 没有读，附原因：`budget`（预算）、`unpaired`（截图与读取之间焦点变了，结果不属于这张图）、`none`（这类面不读）。
    case skipped(String)
    /// 读不到，附原因（`AXUnavailableReason` 的原始值）。
    case unavailable(String)

    public var snapshot: AXSnapshot? {
        switch self {
        case .fresh(let snapshot), .reused(let snapshot): snapshot
        case .skipped, .unavailable: nil
        }
    }
}

/// 一个面的文字提取结果。
public enum TextExtraction: Sendable, Equatable {
    /// 这一次重新识别的结果。
    case fresh(OCRResult)
    /// 画面未变，沿用上一次的结果。**带着值**：上一次是否写入成功不影响这一次的完整性。
    case reused(OCRResult)
    /// 没有做识别，附原因（如画面已过期、这类面不识别）。
    case skipped(String)
    case failed
    /// 现在不能识别（省电、助手占用、识别积压），留待事后从旧原始缓冲里那一帧补做。带着补做所需的信息；
    /// 入库为 `ocr_state = deferred`，由 `DeferredRecognizer` 补上文字。
    case deferred(DeferredRecognition)

    public var result: OCRResult? {
        switch self {
        case .fresh(let result), .reused(let result): result
        case .skipped, .failed, .deferred: nil
        }
    }
}

/// 一个窗口的文字识别推迟到事后时，补做所需的信息。不含图像：只指向旧原始缓冲里**已经保存**的那一帧整屏画面。
///
/// 代价（如实）：旧原始缓冲的帧按 `targetHeight` 保存（低于实时识别用的 `recognitionHeight`），事后识别的质量会低一些；
/// 超过旧原始缓冲保留期（默认 72 小时）仍未补做的，那一帧已经不在，文字就没有了（记为 `failed:frame-expired`）。
public struct DeferredRecognition: Sendable, Equatable {
    /// 为什么推迟：`deferred`（现在不允许做重活：省电、用户正在用助手）或 `backlog`（识别积压，队列不再保留画面）。
    public let reason: String
    /// 同一批里这块显示器的整屏画面在旧原始缓冲中的位置（`分段#帧号`，同 `CapturedSurface.rawRef`）。
    public let rawRef: String
    /// 窗口画面在这块显示器整屏图像上的范围（归一化，原点左上）。由 `WindowSurface.imageCoverage` 与 `CapturedDisplay.bounds` 换算。
    public let region: OCRBox
    /// `region` 里真正属于这个窗口的部分（相对 `region` 归一化）。为空表示整块都是；否则其余部分识别前涂黑，
    /// 与实时识别的裁剪（`WindowImageCropper`）一致：上层窗口盖住的内容不混进这个窗口的文字。
    public let visibleParts: [OCRBox]
    /// `region` 对应的全局坐标范围（实时识别时的 `imageCoverage`）。识别出的坐标经它换回窗口完整范围（`WindowSurface.frame`）。
    public let coverage: CGRect
    /// 同一个窗口、画面指纹没变的更早的那个面（它也在等事后识别）：只识别一次，结果一并填上。nil 表示自己就是要识别的那个。
    public let sameAs: UUID?

    public init(reason: String, rawRef: String, region: OCRBox, visibleParts: [OCRBox] = [], coverage: CGRect, sameAs: UUID? = nil) {
        self.reason = reason
        self.rawRef = rawRef
        self.region = region
        self.visibleParts = visibleParts
        self.coverage = coverage
        self.sameAs = sameAs
    }

    /// 由窗口的可见区域、画面覆盖范围与显示器的范围（都是全局坐标）算出。覆盖范围不在这块显示器上时返回 nil。
    public static func locate(
        reason: String, rawRef: String, coverage: CGRect, visibleRegion: [CGRect], display: CGRect, sameAs: UUID? = nil
    ) -> DeferredRecognition? {
        guard display.width > 0, display.height > 0, coverage.width > 0, coverage.height > 0,
              display.intersects(coverage) else { return nil }
        let pieces = visibleRegion.map { $0.intersection(coverage) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        // 只有一块、且基本铺满覆盖范围时不需要涂黑（与实时裁剪只有一块时不做遮罩相同）。
        let covers = pieces.count == 1 && pieces[0].width >= coverage.width - 1 && pieces[0].height >= coverage.height - 1
        return DeferredRecognition(
            reason: reason, rawRef: rawRef, region: OCRBox(coverage, in: display).clampedToUnit,
            visibleParts: covers ? [] : pieces.map { OCRBox($0, in: coverage).clampedToUnit },
            coverage: coverage, sameAs: sameAs
        )
    }
}

/// 落盘前的文本脱敏。失败必须抛错：调用方据此不保存该段文字，而不是退回未脱敏的原文。
public protocol TextRedacting: Sendable {
    /// 规则集的版本。写入每条感知数据，规则升级后可据此回扫。
    var version: Int { get }
    func redact(_ text: String) throws -> (text: String, count: Int)
}

/// 默认实现：`SecretRedactor` 的凭据规则。
public struct RuleTextRedactor: TextRedacting {
    /// 2：卡号与连接串规则不再依赖单词边界（紧跟中日文时也命中）。
    public let version = 2

    public init() {}

    public func redact(_ text: String) throws -> (text: String, count: Int) {
        SecretRedactor.redact(text)
    }
}
