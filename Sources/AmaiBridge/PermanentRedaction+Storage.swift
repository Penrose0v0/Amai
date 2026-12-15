import AmaiCore
import AmaiSealing
import AmaiStore
import CoreGraphics
import Foundation

// 永久脱敏的结果以 `RedactedImage`（AmaiStore 的未编码图像）交给存储的旧入口。采集路径已经改走 `ImageSealing`
//（封装成已编码的 `SealedImage`，经 `AmaiDatabase.ingestImage` 入库）；这里留给图像规则升级后的回扫（`replaceImage`）与测试。
// 除本文件与 `ImageSealing` 之外出现 `alreadyRedacted(` 的地方，都是绕过了脱敏。

extension PermanentRedaction {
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
