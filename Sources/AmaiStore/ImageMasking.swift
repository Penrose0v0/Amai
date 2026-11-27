import AmaiCore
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

/// 权限遮挡的判定（方案 §4.10）：给定一张图像上的全部内容块与访问主体的可见范围，决定原样提供、遮挡后提供，还是拒绝。
///
/// 图像与文本共用同一份分级数据：遮哪里由内容块的坐标与等级决定。
/// 没有被任何内容块覆盖的像素（图片、图表、没认出来的文字）按 `baseLevel` 处理——它是这张图整体的等级。
public enum PermissionMask {
    public enum Decision: Equatable, Sendable {
        /// 这个主体可以看到整张图。
        case full
        /// 把这些区域涂黑后可以提供。
        case masked([OCRBox])
        case denied(Reason)
    }

    public enum Reason: String, Equatable, Sendable {
        /// 图像整体的等级超出了主体的权限，或尚未分类。
        case imageLevel
        /// 有需要遮挡的内容块没有坐标：遮不掉，也不能假定它安全。
        case unlocatedContent
        /// 这份内容的坐标不完整（脱敏改变了行数等）。
        case incompleteLayout
    }

    public struct Block: Equatable, Sendable {
        public let box: OCRBox?
        public let level: PrivacyLevel?

        public init(box: OCRBox?, level: PrivacyLevel?) {
            self.box = box
            self.level = level
        }
    }

    /// - Parameters:
    ///   - baseLevel: 图像整体的等级（内容块之外的像素）。nil 表示未分类。
    ///   - layoutComplete: 这份内容的每个块是否都有可靠的坐标。
    ///   - allows: 主体能否看到给定等级的内容（nil 表示未分类）。
    public static func decide(
        blocks: [Block], baseLevel: PrivacyLevel?, layoutComplete: Bool, allows: (PrivacyLevel?) -> Bool
    ) -> Decision {
        guard allows(baseLevel) else { return .denied(.imageLevel) }
        let hidden = blocks.filter { !allows($0.level) }
        guard !hidden.isEmpty else { return .full }
        guard layoutComplete else { return .denied(.incompleteLayout) }
        var boxes: [OCRBox] = []
        for block in hidden {
            guard let box = block.box else { return .denied(.unlocatedContent) }
            boxes.append(box)
        }
        return .masked(boxes)
    }
}
