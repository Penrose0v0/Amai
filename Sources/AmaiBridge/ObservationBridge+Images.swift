import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation

extension ObservationBridge {
    public enum ImageStorageOutcome: Sendable, Equatable {
        case stored
        /// 同屏去重：复用了已存的图像。
        case reused
        /// 永久脱敏没有做成（要遮的行没有坐标、涂黑失败）或画面解不开：不保存，记下原因。
        case withheld(ImageWithheldReason)
        /// 没有写：这条感知数据已不存在、在删除过的时间段里、已经有图像，或数据库没有图像目录。
        case skipped
    }

    /// 给一条刚写入的感知数据附上它的画面（方案 §4.10）：落盘之前先永久脱敏。
    ///
    /// - 脱敏依据是这张画面自己的文字识别结果（与写入文字时用的是同一份）：凭据行整行涂黑；还有密码框位置时一并涂黑。
    /// - 未脱敏的画面只在这次调用的内存里；任何一步失败都不保存，并记下原因（`image_state = withheld`）。
    /// - 失败不影响已经写入的文字。
    @discardableResult
    public func storeImage(
        jpeg: Data, text: OCRResult, secureFields: [OCRBox] = [], observationId: String
    ) async throws -> ImageStorageOutcome {
        guard let image = ImageCodec.decode(jpeg) else {
            _ = try await store.markImageWithheld(observationId: observationId, reason: .encodingFailed)
            return .withheld(.encodingFailed)
        }
        return try await Self.storeRedacted(image, text: text, secureFields: secureFields, observationId: observationId, store: store)
    }

    /// 永久脱敏 → 入库的共用一段（旧缓冲供数、窗口级画面、事后识别都走这里）。不在 Bridge 的 actor 上执行：
    /// 涂黑与 HEIC 编码每张几十到上百毫秒，不该挡住下一批的入库。
    static func storeRedacted(
        _ image: CGImage, text: OCRResult, secureFields: [OCRBox], observationId: String, store: AmaiDatabase
    ) async throws -> ImageStorageOutcome {
        switch PermanentRedaction.prepareForStorage(image, text: text, secureFields: secureFields) {
        case .withhold(let reason):
            _ = try await store.markImageWithheld(observationId: observationId, reason: reason)
            return .withheld(reason)
        case .store(let redacted):
            switch try await store.attachImage(redacted, to: observationId) {
            case .stored: return .stored
            case .reused: return .reused
            case .tombstoned, .observationMissing, .alreadyResolved, .noBlobStore: return .skipped
            }
        }
    }
}
