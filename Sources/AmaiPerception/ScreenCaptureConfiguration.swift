import Foundation

/// 定时截图参数（ADR-0002：Dayflow 风格）。实际采集器在 M1 实现。
public struct ScreenCaptureConfiguration: Codable, Sendable, Equatable {
    /// 截图间隔（秒）。
    public var interval: TimeInterval
    /// 缩放后的目标高度（像素），按显示器宽高比等比缩放。
    public var targetHeight: Int
    /// 视频分段的编码质量 0...1（Dayflow 默认 0.55）。改动后对下一个分段生效。
    public var encodeQuality: Double
    /// 什么时候截图（ADR-0013）。`events`：点击、输入停顿、滚动停止、应用切换时截图，`interval` 作为没有任何事件时的定时兜底；
    /// `timer`：只按固定间隔（重构之前的行为）。
    public var trigger: Trigger
    /// 窗口级采集里识别文字所用截图的高度上限（像素）。截图按这个高度取，写进旧原始缓冲的画面再缩到 `targetHeight`。
    ///
    /// 默认 2160：在 2 倍缩放的屏幕上，缩到 1080 高会让同一画面两次识别的结果明显更不一致
    /// （E2：行集合的重合 0.50 对原始分辨率的 0.84，耗时相近），而按内容去重靠的正是识别结果的稳定。
    /// 不大于 `targetHeight` 时不单独取高分辨率的截图。只在窗口级采集开启时有效。
    public var recognitionHeight: Int

    public enum Trigger: String, Codable, Sendable {
        case events, timer
    }

    public static let allowedIntervals: [TimeInterval] = [1, 5, 10, 20, 30, 60]
    public static let allowedHeights: [Int] = [720, 1080]
    public static let allowedRecognitionHeights: ClosedRange<Int> = 720...4320
    public static let defaultRecognitionHeight = 2160

    public static let `default` = ScreenCaptureConfiguration(
        interval: 10,
        targetHeight: 1080,
        encodeQuality: 0.55
    )

    public init(
        interval: TimeInterval, targetHeight: Int, encodeQuality: Double, trigger: Trigger = .events,
        recognitionHeight: Int = ScreenCaptureConfiguration.defaultRecognitionHeight
    ) {
        self.interval = interval
        self.targetHeight = targetHeight
        self.encodeQuality = encodeQuality
        self.trigger = trigger
        self.recognitionHeight = recognitionHeight
    }

    private enum CodingKeys: String, CodingKey {
        case interval, targetHeight, encodeQuality, trigger, recognitionHeight
    }

    /// 缺失字段用默认值补齐、未知字段忽略，让旧版配置文件可以平滑升级；
    /// 值是否合法由 `validate()` 单独判断。
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        interval = try c.decodeIfPresent(TimeInterval.self, forKey: .interval) ?? d.interval
        targetHeight = try c.decodeIfPresent(Int.self, forKey: .targetHeight) ?? d.targetHeight
        encodeQuality = try c.decodeIfPresent(Double.self, forKey: .encodeQuality) ?? d.encodeQuality
        // 认不出的取值按默认处理，不因为一个新字段让整份配置失效。
        trigger = (try? c.decodeIfPresent(Trigger.self, forKey: .trigger)) ?? d.trigger
        recognitionHeight = try c.decodeIfPresent(Int.self, forKey: .recognitionHeight) ?? d.recognitionHeight
    }

    public enum ValidationError: Error, Equatable {
        case intervalNotAllowed(TimeInterval)
        case heightNotAllowed(Int)
        case qualityOutOfRange(Double)
        case recognitionHeightOutOfRange(Int)
    }

    /// 配置来自用户可手改的 JSON，加载后必须校验，不能静默接受非法值。
    public func validate() throws {
        guard Self.allowedIntervals.contains(interval) else {
            throw ValidationError.intervalNotAllowed(interval)
        }
        guard Self.allowedHeights.contains(targetHeight) else {
            throw ValidationError.heightNotAllowed(targetHeight)
        }
        guard (0...1).contains(encodeQuality) else {
            throw ValidationError.qualityOutOfRange(encodeQuality)
        }
        guard Self.allowedRecognitionHeights.contains(recognitionHeight) else {
            throw ValidationError.recognitionHeightOutOfRange(recognitionHeight)
        }
    }
}
