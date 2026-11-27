import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation

// 永久脱敏的结果怎样交给存储。主数据库只接受 `RedactedImage`（AmaiStore）：这里是产出它的正式路径。
// 除本文件之外出现 `RedactedImage.alreadyRedacted(` 的地方，都是绕过了脱敏。

extension PermanentRedaction {
    /// 图像永久脱敏规则的版本，随图像一起入库（`blob.redaction_version`）。
    /// 遮哪些行的判定（`SecretRedactor.linesToMask`、密码框的来源）或遮挡的几何（外扩比例）变化时加一：
    /// 存储据此找出由旧规则处理的图像，回扫补遮挡。
    public static let version = 1

    /// 一张图像能不能保存、保存什么。
    public enum StorageDecision: Sendable {
        /// 保存这张（已脱敏的）图像：`AmaiDatabase.attachImage`。
        case store(RedactedImage)
        /// 不保存：`AmaiDatabase.markImageWithheld`。
        case withhold(ImageWithheldReason)
    }

    /// 落盘前的永久脱敏，一步完成：对 `image` 应用规则，得到可以交给存储的图像，或不保存的原因。
    /// 优先用它而不是 `apply` + `Outcome.redactedImage(original:)`：检查过的图像与保存的图像一定是同一张。
    ///
    /// 这张图没有文字识别结果（识别失败或被跳过）时不要调用——没有依据判断它干净；
    /// 直接 `markImageWithheld(reason: .textUnavailable)`。
    public static func prepareForStorage(
        _ image: CGImage, text result: OCRResult, secureFields: [OCRBox] = [], includingRandomLooking: Bool = true
    ) -> StorageDecision {
        let outcome = apply(to: image, text: result, secureFields: secureFields, includingRandomLooking: includingRandomLooking)
        if let redacted = outcome.redactedImage(original: image) { return .store(redacted) }
        if case .withheld(let reason) = outcome { return .withhold(reason.storageReason) }
        return .withhold(.maskingFailed)
    }
}

extension PermanentRedaction.Outcome {
    /// 可以落盘的图像；`.withheld` 时为 nil（这张图不保存）。
    /// - Parameter original: **产生这个结果的那一张图**。`.clean` 表示它不需要遮挡，保存的就是它；传别的图进来等于绕过脱敏。
    public func redactedImage(original: CGImage, version: Int = PermanentRedaction.version) -> RedactedImage? {
        switch self {
        case .clean:
            .alreadyRedacted(original, state: .noneNeeded, version: version)
        case .masked(let image, let regions):
            .alreadyRedacted(image, state: .masked, version: version, maskedRegions: regions)
        case .withheld:
            nil
        }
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
