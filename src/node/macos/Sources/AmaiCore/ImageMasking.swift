import CoreGraphics
import Foundation

/// 在图像上做不可恢复的遮挡：把指定区域涂成纯黑（不是模糊——模糊可以被还原）。
/// 永久脱敏（落盘之前）与权限遮挡（读取时按访问主体）共用这一个实现（方案 §4.10）。
public enum ImageMasking {
    /// 框向外扩的比例（相对图像的宽 / 高）。内容块按位置去重时坐标量化到千分之一，
    /// 同一个块在不同截图里的实际位置可能差这么多；外扩必须盖过它，否则文字的边缘会露出来。
    public static let defaultPadding = 0.004

    /// 把 `boxes`（归一化，原点左上）涂黑后的新图像。原图不变。
    /// 任何一步失败都返回 nil：调用方必须把它当作"这张图不能保存 / 不能提供"，而不是退回原图。
    public static func mask(_ image: CGImage, boxes: [OCRBox], padding: Double = defaultPadding) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.setBlendMode(.copy)
        for box in boxes {
            guard box.width.isFinite, box.height.isFinite, box.x.isFinite, box.y.isFinite else { return nil }
            let x = (box.x - padding) * Double(width)
            let w = (box.width + 2 * padding) * Double(width)
            let h = (box.height + 2 * padding) * Double(height)
            // CoreGraphics 的原点在左下角。
            let y = (1 - box.y - box.height - padding) * Double(height)
            // 向外取整到整像素：宁可多遮一行像素。
            let rect = CGRect(x: x.rounded(.down), y: y.rounded(.down), width: (w + 1).rounded(.up), height: (h + 1).rounded(.up))
            let visible = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            // 框完全落在图像之外：多半是坐标系弄错了。返回一张什么都没遮的"已遮挡"图像比失败更危险。
            guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
            context.fill(visible)
        }
        return context.makeImage()
    }
}
