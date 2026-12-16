import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation

/// 实时截图交给云端模型之前的检查（ADR-0015、方案 §4.10）：助手的"带上屏幕"走这里。
///
/// 截图不经过主数据库，所以入库时的那两步要在这里补上：先识别文字，再把两类行涂黑——
/// 凭据（`SecretRedactor.linesToMask`，与落盘前的永久脱敏同一套判断）与本地 L4 检测命中的行。
/// 前台是"内容一律不发给云端"的应用（密码管理器等）时整张不发。
///
/// 任何一步失败都返回 nil（这张图不发）：
/// - 识别失败：Vision 报错（截图解不开、Vision 内部错误，例如模型加载失败或内存不足）、被取消，或超过 `recognitionTimeout`。
///   画面上没有文字不算失败，原样发出。
/// - 要遮的行没有坐标、涂黑或重新编码失败。
///
/// 额外延迟（2026-11-27 测量）：识别本身在 1080 高的画面上 p50 约 0.2 秒、p95 约 0.7 秒（真实屏幕，平均 47 行）；
/// 涂黑与重新编码约 6 ms（1080 高）到 18 ms（3024×1964）；不需要遮挡时原样返回，几乎不增加时间。
/// 进程里第一次调用 Vision 要加载模型（实测十几秒），App 里后台采集一直在用，通常已经加载。
/// 与文字一样，这是合理的本地保护，不是零漏检的保证：识别读错的凭据、没有任何字样可依据的敏感内容遮不住（E5）。
public enum EgressImageScreening {
    /// - Parameters:
    ///   - jpeg: 截图。
    ///   - context: 前台应用与窗口，用来判断整张是否不能发。
    /// - Returns: 遮挡后的 JPEG；不能发时为 nil。
    public static func screen(
        jpeg: Data, recognizer: any TextRecognizer, detector: any CloudProhibitionDetecting = RuleCloudProhibitionDetector(),
        context: PrivacyContext, quality: Double = 0.8, recognitionTimeout: Duration = .seconds(10)
    ) async -> Data? {
        // 应用级的依据：密码管理器的窗口整张不发（判定与入库时相同，对空文字也成立）。
        if context.bundleId != nil, detector.isCloudProhibited(text: "", in: context) { return nil }
        guard let image = ImageCodec.decode(jpeg) else { return nil }
        guard let result = await recognize(jpeg, with: recognizer, timeout: recognitionTimeout) else { return nil }
        // 文字级的检测只看文字本身：截图上的文字可能来自别的窗口，不套用前台应用的依据。
        let textContext = PrivacyContext(contentBelongsToApp: false)
        var indices = SecretRedactor.linesToMask(result.lines.map(\.text), includingRandomLooking: true)
        for (index, line) in result.lines.enumerated() where detector.isCloudProhibited(text: line.text, in: textContext) {
            indices.insert(index)
        }
        guard !indices.isEmpty else { return jpeg }
        var boxes: [OCRBox] = []
        for index in indices.sorted() {
            guard let box = result.lines[index].box else { return nil }
            boxes.append(box)
        }
        guard let masked = ImageMasking.mask(image, boxes: boxes) else { return nil }
        return ImageCodec.jpeg(masked, quality: quality)
    }

    /// 带时限的识别：超时或报错都返回 nil。超时的那次识别在后台跑完，结果丢弃。
    static func recognize(_ jpeg: Data, with recognizer: any TextRecognizer, timeout: Duration) async -> OCRResult? {
        await withTaskGroup(of: OCRResult??.self) { group in
            group.addTask { try? await recognizer.recognize(jpeg: jpeg) }
            group.addTask {
                try? await Deadline.sleep(for: timeout)
                return .some(nil)
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? nil
        }
    }
}
