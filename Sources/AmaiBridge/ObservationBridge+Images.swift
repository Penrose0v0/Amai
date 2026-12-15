import AmaiCore
import AmaiSealing
import AmaiStore
import CoreGraphics
import Foundation

extension ObservationBridge {
    /// 一张图像入库的结果（定义在 AmaiCore，这里沿用原来的名字）。
    public typealias ImageStorageOutcome = ImageIngestOutcome

    /// 给一条刚写入的感知数据附上它的画面（方案 §4.10）：先封装（永久脱敏、编码），再入库。
    ///
    /// - 脱敏依据是这张画面自己的文字识别结果（与写入文字时用的是同一份）：凭据行整行涂黑；还有密码框位置时一并涂黑。
    /// - 未脱敏的画面只在这次调用的内存里；任何一步失败都不保存，并记下原因（`image_state = withheld`）。
    /// - 失败不影响已经写入的文字。
    @discardableResult
    public func storeImage(
        jpeg: Data, text: OCRResult, secureFields: [OCRBox] = [], observationId: String
    ) async throws -> ImageStorageOutcome {
        try await Self.sealAndStore(jpeg: jpeg, text: text, secureFields: secureFields, observationId: observationId, store: store)
    }

    /// 不在 Bridge 的 actor 上执行：涂黑与 HEIC 编码每张几十到上百毫秒，不该挡住下一批的入库。
    static func sealAndStore(
        jpeg: Data, text: OCRResult, secureFields: [OCRBox], observationId: String, store: AmaiDatabase
    ) async throws -> ImageStorageOutcome {
        let sealed = try ImageSealing.seal(jpeg: jpeg, text: text, secureFields: secureFields)
        return try await store.ingestImage(sealed, for: observationId)
    }
}
