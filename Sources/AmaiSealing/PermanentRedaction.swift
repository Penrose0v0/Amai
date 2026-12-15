import AmaiCore
import CoreGraphics
import Foundation

/// 图像的永久脱敏（方案 §4.10）：密码、密钥、令牌等不应保留的内容，在图像落盘之前涂黑。
///
/// 依据有两个：这张图自己的文字识别结果（`SecretRedactor.linesToMask`，整行遮挡），
/// 以及 AX 报告的密码框位置（不依赖文字识别，强制遮挡）。
/// 可检测的失败一律不保存：有该遮的行却没有坐标、涂黑失败，都返回 `.withheld`。
/// 检测不到的失败（OCR 把密钥读错到规则与启发式都认不出）无法在这里发现——这是规则路线的固有上限（E5）。
public enum PermanentRedaction {
    /// 图像永久脱敏规则的版本，随图像一起入库（`blob.redaction_version`）。
    /// 遮哪些行的判定（`SecretRedactor.linesToMask`、密码框的来源）或遮挡的几何（外扩比例）变化时加一：
    /// 存储据此找出由旧规则处理的图像，回扫补遮挡。
    public static let version = 1

    public enum Outcome: Sendable {
        /// 没有需要遮挡的内容，原图可以保存。
        case clean
        /// 已遮挡，保存这张新图。
        case masked(CGImage, regions: Int)
        /// 不能保存这张图。
        case withheld(Reason)
    }

    public enum Reason: String, Sendable, Equatable {
        /// 需要遮挡的行没有坐标。
        case unlocatedSecret
        case maskingFailed
    }

    /// 需要涂黑的区域；有该遮的行没有坐标时返回 nil。
    static func regions(for result: OCRResult, secureFields: [OCRBox], includingRandomLooking: Bool) -> [OCRBox]? {
        var boxes = secureFields
        for index in SecretRedactor.linesToMask(result.lines.map(\.text), includingRandomLooking: includingRandomLooking).sorted() {
            guard let box = result.lines[index].box else { return nil }
            boxes.append(box)
        }
        return boxes
    }

    /// - Parameters:
    ///   - result: 这张图的文字识别结果（未脱敏的原文，带坐标）。
    ///   - secureFields: 密码框的位置（归一化，原点左上），来自 AX。
    ///   - includingRandomLooking: 是否连"像随机串"的行一起遮（OCR 读错前缀的密钥）。会多遮哈希、UUID 等。
    public static func apply(
        to image: CGImage, text result: OCRResult, secureFields: [OCRBox] = [], includingRandomLooking: Bool = true
    ) -> Outcome {
        guard let boxes = regions(for: result, secureFields: secureFields, includingRandomLooking: includingRandomLooking) else {
            return .withheld(.unlocatedSecret)
        }
        guard !boxes.isEmpty else { return .clean }
        guard let masked = ImageMasking.mask(image, boxes: boxes) else { return .withheld(.maskingFailed) }
        return .masked(masked, regions: boxes.count)
    }
}

extension PermanentRedaction.Reason {
    /// 存进 `observation.image_withheld_reason` 的取值。
    public var storageReason: ImageWithheldReason {
        switch self {
        case .unlocatedSecret: .unlocatedSecret
        case .maskingFailed: .maskingFailed
        }
    }
}
