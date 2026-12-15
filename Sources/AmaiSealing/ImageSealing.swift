import AmaiCore
import CoreGraphics
import CryptoKit
import Foundation

// 图像的封装（方案 §4.10，ADR-0020）：未脱敏的画面 → 放上与窗口对齐的画布 → 永久脱敏（凭据行与密码框涂黑）→ HEIC 编码，
// 得到可以落盘、可以离开这台设备的 `SealedImage`；做不成就是 withheld 与原因。
// 未脱敏的画面只在这一次调用的内存里，不落盘、不进日志。逻辑原样来自原来的 `WindowImageStorage` 与 `storeRedacted`。

public enum ImageSealing {
    /// 存储用画面的清晰度上限：按"整块显示器缩到这个高度"的比例缩小（与旧原始缓冲的 `targetHeight` 默认值相同，
    /// E4 的存储估算就是在这个清晰度上做的）。实时识别用更高的分辨率，存储不需要。
    public static let defaultMaxDisplayHeight = 1080
    /// 画布的边长上限（像素）。窗口大部分在屏幕外时画布按窗口完整范围铺开，不让它失控。
    public static let maxCanvasSide = 8192

    /// 封装做不成、而且不是"不该保存"（那是 withheld）的情况：算不出像素摘要、编码失败。这张图没有结论，不保存。
    public enum Failure: Error, Equatable, Sendable {
        case hashingFailed
        case encodingFailed
    }

    /// 这张画面上密码框的情况（来自辅助功能，全局坐标）。
    public enum SecureFields: Sendable, Equatable {
        /// 读到了完整的辅助功能树：这些位置强制涂黑（可以为空：确认没有密码框）。
        case known([CGRect])
        /// 读到了有密码框、但它没有报告位置：不知道该遮哪里，这张图不保存（`unlocated_secret`）。
        case unlocated
        /// 这一批没有读到（预算、读不到、与截图解除配对、树没读完）。只按文字识别的结果遮挡——与旧缓冲供数的画面同一个保证。
        /// 密码框在画面上本来只显示圆点，这一层是额外的防护；缺了它，靠的是识别出的凭据行整行涂黑。
        case unknown
    }

    /// 由批次里的辅助功能结果得出密码框的情况。
    public static func secureFields(of surface: CapturedSurface) -> SecureFields {
        guard let snapshot = surface.accessibility.snapshot else { return .unknown }
        if snapshot.hasUnlocatedSecureField { return .unlocated }
        if snapshot.truncated { return .unknown }
        return .known(snapshot.secureFieldFrames)
    }

    /// 一个窗口交出的、可以存图的画面与它的依据（都未脱敏，只在内存里）。
    public struct Source: @unchecked Sendable {
        public let surfaceId: UUID
        /// 送去识别的那份画面（覆盖 `coverage`）。
        public let image: CapturedImage
        public let coverage: CGRect
        /// 窗口完整范围。`text` 的坐标相对它。
        public let frame: CGRect
        /// 这张画面的识别结果（未脱敏的原文：永久脱敏要按它定位该遮的行）。
        public let text: OCRResult
        public let secureFields: SecureFields
    }

    /// 一个面能不能、以什么依据存图。只有窗口级、这一批重新识别了文字、并且带着画面的面才行。
    public static func source(for surface: CapturedSurface) -> Source? {
        guard surface.scope == .window, let image = surface.image, case .fresh(let text) = surface.text,
              let window = surface.window, let coverage = window.imageCoverage else { return nil }
        return Source(
            surfaceId: surface.id, image: image, coverage: coverage, frame: window.frame, text: text,
            secureFields: secureFields(of: surface)
        )
    }

    public static func seal(_ source: Source, maxDisplayHeight: Int = defaultMaxDisplayHeight) throws -> SealedImage {
        try sealWindow(
            jpeg: source.image.jpeg, coverage: source.coverage, frame: source.frame, text: source.text, secureFields: source.secureFields,
            scale: storageScale(displayPixelHeight: source.image.displayPixelHeight, maxDisplayHeight: maxDisplayHeight)
        )
    }

    /// 一个窗口的画面：放上画布 → 永久脱敏（这张画面自己的识别结果 + 密码框）→ 编码；做不成就是 withheld。
    ///
    /// - Parameters:
    ///   - jpeg: 送去识别的那份画面（覆盖 `coverage`）。
    ///   - text: 这张画面的识别结果，坐标相对窗口完整范围（`frame`）。
    public static func sealWindow(
        jpeg: Data, coverage: CGRect, frame: CGRect, text: OCRResult, secureFields: SecureFields, scale: CGFloat
    ) throws -> SealedImage {
        if case .unlocated = secureFields { return .withheld(.unlocatedSecret) }
        guard let decoded = ImageCodec.decode(jpeg) else { return .withheld(.encodingFailed) }
        guard let placed = canvas(decoded, coverage: coverage, frame: frame, scale: scale) else { return .withheld(.maskingFailed) }
        var boxes: [OCRBox] = []
        if case .known(let frames) = secureFields {
            boxes = frames.map { OCRBox($0, in: frame).clampedToUnit }.filter { $0.width > 0 && $0.height > 0 }
        }
        return try seal(placed, text: text, secureFields: boxes)
    }

    /// 一张整屏或窗口的画面（JPEG），按它自己的识别结果永久脱敏后编码。解不开时是 withheld（`encoding_failed`）。
    public static func seal(jpeg: Data, text: OCRResult, secureFields: [OCRBox] = []) throws -> SealedImage {
        guard let image = ImageCodec.decode(jpeg) else { return .withheld(.encodingFailed) }
        return try seal(image, text: text, secureFields: secureFields)
    }

    /// 永久脱敏 → 编码的共用一段。检查过的图像与编码的图像一定是同一张。
    ///
    /// 这张图没有文字识别结果（识别失败或被跳过）时不要调用——没有依据判断它干净。
    public static func seal(_ image: CGImage, text: OCRResult, secureFields: [OCRBox] = []) throws -> SealedImage {
        switch PermanentRedaction.apply(to: image, text: text, secureFields: secureFields) {
        case .withheld(let reason):
            return .withheld(reason.storageReason)
        case .clean:
            return .encoded(try encode(image, state: .noneNeeded, regions: 0))
        case .masked(let masked, let regions):
            return .encoded(try encode(masked, state: .masked, regions: regions))
        }
    }

    /// 已脱敏的像素 → HEIC。像素摘要对脱敏之后的像素计算（同屏去重用）；未脱敏内容的摘要不产生。
    static func encode(_ image: CGImage, state: ImageRedactionState, regions: Int) throws -> EncodedImage {
        guard let digest = ImageCodec.pixelHash(image) else { throw Failure.hashingFailed }
        guard let data = ImageCodec.heic(image, quality: ImageCodec.defaultHEICQuality) else { throw Failure.encodingFailed }
        return .alreadyRedacted(
            data: data, format: .heic, width: image.width, height: image.height,
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), pixelDigest: digest,
            redactionState: state, redactionVersion: PermanentRedaction.version, redactionRegions: regions
        )
    }

    // MARK: - 几何

    /// 把窗口的画面（只覆盖 `coverage`）放到与窗口完整范围（`frame`）对齐的画布上：`coverage` 之外涂黑。
    ///
    /// 为什么要这样：这条感知数据的内容块坐标都相对窗口的完整范围（`CapturedSurface.text` 的约定），
    /// 主数据库在读图时按这些坐标做按权限的遮挡（`observationImage`）。图像与坐标必须在同一个坐标系里，否则遮错地方。
    /// 同时按 `scale` 缩小到存储用的清晰度。窗口完全在 `coverage` 里且不缩小时原样返回。
    public static func canvas(_ image: CGImage, coverage: CGRect, frame: CGRect, scale requested: CGFloat) -> CGImage? {
        guard coverage.width > 0, coverage.height > 0, frame.width > 0, frame.height > 0, image.width > 0, image.height > 0 else { return nil }
        let pxX = CGFloat(image.width) / coverage.width, pxY = CGFloat(image.height) / coverage.height
        var scale = min(1, max(0.01, requested))
        let longest = max(frame.width * pxX, frame.height * pxY) * scale
        if longest > CGFloat(maxCanvasSide) { scale *= CGFloat(maxCanvasSide) / longest }
        let aligned = abs(coverage.minX - frame.minX) < 1 && abs(coverage.minY - frame.minY) < 1
            && abs(coverage.width - frame.width) < 1 && abs(coverage.height - frame.height) < 1
        if aligned && scale >= 0.999 { return image }
        let width = max(1, Int((frame.width * pxX * scale).rounded()))
        let height = max(1, Int((frame.height * pxY * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let x = (coverage.minX - frame.minX) * pxX * scale
        let top = (coverage.minY - frame.minY) * pxY * scale
        let w = coverage.width * pxX * scale, h = coverage.height * pxY * scale
        // CGContext 的原点在左下角。
        context.draw(image, in: CGRect(x: x, y: CGFloat(height) - top - h, width: w, height: h))
        return context.makeImage()
    }

    /// 存储用的缩小比例：整块显示器缩到 `maxDisplayHeight` 时的比例（不放大）。
    public static func storageScale(displayPixelHeight: Int, maxDisplayHeight: Int = defaultMaxDisplayHeight) -> CGFloat {
        guard displayPixelHeight > 0, maxDisplayHeight > 0 else { return 1 }
        return min(1, CGFloat(maxDisplayHeight) / CGFloat(displayPixelHeight))
    }
}
