import AmaiCore
import CoreGraphics
import Foundation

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
