import CoreGraphics
import Foundation

// 事后识别与存储之间的接口（host-client-architecture §8.3 的 1.6）。事后识别在采集设备上运行（AmaiSealing 的
// `DeferredRecognizer`）：它读设备的原始缓冲、识别、封装，再把已封装的补写交给这里——对应契约里的 `RecognitionCompletion`。
//
// 阶段 1 里"哪些面在等事后识别"仍记在主数据库的 `deferred_ocr` 表里（schema 不变），所以接口里还有取出与推迟两项；
// 等待状态搬到设备上之后（阶段 6），它们会变成设备本地的队列，接口只剩补写。

/// 一个事后识别任务：一帧画面里一个窗口的范围，识别一次，结果填给 `targets` 里的每一条感知数据。
public struct DeferredRecognitionTask: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public let observationId: String
        public let wallTime: Date
        /// 这条感知数据的上下文（标题已脱敏）：L4 检测按各自的上下文做，与正常入库相同。
        public let context: PrivacyContext

        public init(observationId: String, wallTime: Date, context: PrivacyContext) {
            self.observationId = observationId
            self.wallTime = wallTime
            self.context = context
        }
    }

    /// 要识别的那一条（`targets` 的第一个）。
    public let observationId: String
    public let wallTime: Date
    public let reason: String
    public let rawRef: String
    public let region: OCRBox
    public let visibleParts: [OCRBox]
    public let coverage: CGRect
    /// 窗口的完整范围（全局坐标）。识别出的坐标相对它归一化保存。
    public let frame: CGRect
    /// 已经失败过的次数（识别出错、超时）。
    public let attempts: Int
    /// 要识别的那一条在前，之后是指向它的各条（按时间）。
    public let targets: [Target]

    public init(
        observationId: String, wallTime: Date, reason: String, rawRef: String, region: OCRBox, visibleParts: [OCRBox],
        coverage: CGRect, frame: CGRect, attempts: Int, targets: [Target]
    ) {
        self.observationId = observationId
        self.wallTime = wallTime
        self.reason = reason
        self.rawRef = rawRef
        self.region = region
        self.visibleParts = visibleParts
        self.coverage = coverage
        self.frame = frame
        self.attempts = attempts
        self.targets = targets
    }
}

public struct DeferredCompletionOutcome: Sendable, Equatable {
    /// 填上了结果的感知数据条数。
    public var completed = 0
    /// 已经不在等待中的条数：用户删除了、落在墓碑里、已经被填过。这些不写，不复活。
    public var gone = 0
    /// 新增的内容块数。
    public var newBlocks = 0

    public init() {}
}

/// 事后识别的结果交到哪里。进程内由 Bridge 实现（入库并记统计），今后是发往 Host 的上报。
public protocol RecognitionCompletionSink: Sendable {
    /// 现在可以做的事后识别任务，按时间从早到晚。还在重试等待期的不返回。
    func pendingRecognitions(now: Date, limit: Int) async throws -> [DeferredRecognitionTask]
    /// 这次没做成、之后再试：记下失败次数与最早的重试时间。已经不在等待中的不做任何事。
    func postponeRecognition(observationId: String, attempts: Int, retryAfter: Date) async throws
    /// 已封装的补写（文字或放弃的原因）。只写还在等待中的。
    func complete(_ completions: [RecognitionCompletion]) async throws -> DeferredCompletionOutcome
    /// 补做识别之后那张画面（已封装）。
    func attachImage(_ image: SealedImage, to observationId: String) async throws -> ImageIngestOutcome
}
