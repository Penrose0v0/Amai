import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// 图像的编码、解码、缩小与内容哈希（ImageIO / CoreGraphics）。
///
/// 存储用 HEIC（方案 D2：单张 HEIC + 同屏去重）；JPEG / PNG 只用于交给 Agent 工具结果。
/// 在 AmaiCore：图像的永久脱敏与编码在采集设备上做（AmaiSealing），读取时的解码与按权限遮挡在存储层做，两边共用。
/// 任何一步失败都返回 nil：调用方必须把它当作"做不到"，这里不会悄悄换一种格式或退回原图。
public enum ImageCodec {
    public enum Format: String, Sendable, CaseIterable {
        case heic, jpeg, png

        package var typeIdentifier: String {
            switch self {
            case .heic: "public.heic"
            case .jpeg: "public.jpeg"
            case .png: "public.png"
            }
        }

        /// 存储文件的扩展名。
        package var fileExtension: String {
            switch self {
            case .heic: "heic"
            case .jpeg: "jpg"
            case .png: "png"
            }
        }
    }

    /// E4 的结论：HEIC 质量 0.3–0.5 之间解码后的可读性分不出高下，取 0.5。
    public static let defaultHEICQuality = 0.5

    /// 编码成指定格式。`quality` 只对有损格式（HEIC、JPEG）有意义，取值 0–1。
    public static func encode(_ image: CGImage, as format: Format, quality: Double = defaultHEICQuality) -> Data? {
        guard image.width > 0, image.height > 0, quality.isFinite else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.typeIdentifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if format != .png {
            options[kCGImageDestinationLossyCompressionQuality] = min(1, max(0, quality))
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0 else { return nil }
        return data as Data
    }

    public static func heic(_ image: CGImage, quality: Double = defaultHEICQuality) -> Data? {
        encode(image, as: .heic, quality: quality)
    }

    public static func jpeg(_ image: CGImage, quality: Double = 0.7) -> Data? {
        encode(image, as: .jpeg, quality: quality)
    }

    public static func png(_ image: CGImage) -> Data? {
        encode(image, as: .png)
    }

    /// 解码。给出 `expecting` 时，数据的实际格式必须与它一致（存储里记的格式与文件内容对不上时不解码）。
    public static func decode(_ data: Data, expecting format: Format? = nil) -> CGImage? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let format {
            guard let type = CGImageSourceGetType(source), (type as String) == format.typeIdentifier else { return nil }
        }
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 按最大高度等比缩小。本来就不超过 `maxHeight` 时返回原图；不放大。
    public static func downscaled(_ image: CGImage, maxHeight: Int) -> CGImage? {
        guard maxHeight > 0, image.width > 0, image.height > 0 else { return nil }
        guard image.height > maxHeight else { return image }
        let scale = Double(maxHeight) / Double(image.height)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: maxHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
              )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: maxHeight))
        return context.makeImage()
    }

    /// 图像内容的哈希：把像素画进固定格式（sRGB、8 位、预乘 RGBA、无行填充）的位图，对尺寸与全部像素取 SHA-256。
    ///
    /// 同屏去重用它判断"两张图是不是同一幅画面"。**只对已经永久脱敏的图像调用**：未脱敏内容的哈希不保存（方案 §4.3）。
    /// 逐像素相等才算相同——光标闪烁、时钟跳秒都会得到不同的哈希；这是有意的保守：宁可多存一张，不把不同的画面当成同一张。
    package static func pixelHash(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bytesPerRow = width * 4
        let (count, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !overflow else { return nil }
        // 自己分配并清零：位图里不能有未初始化的字节，否则同一张图会算出不同的哈希。
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: count)
        guard let context = CGContext(
            data: buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var hasher = SHA256()
        withUnsafeBytes(of: UInt64(width).littleEndian) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: UInt64(height).littleEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
        return Data(hasher.finalize())
    }
}
