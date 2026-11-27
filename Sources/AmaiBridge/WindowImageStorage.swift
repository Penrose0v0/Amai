import AmaiCore
import AmaiStore
import CoreGraphics
import Foundation
import os

// 窗口级画面的入库（方案 §4.10、P2c 留下的缺口）：采集侧把重新识别过文字的窗口画面随批次交来，
// 这里在有界的内存队列里做永久脱敏，再交给存储；做不成就记为 withheld。未脱敏的画面不落盘、不进日志。

/// 窗口画面入库时的几何与脱敏规则。纯函数，便于测试。
public enum WindowImageStorage {
    /// 存储用画面的清晰度上限：按"整块显示器缩到这个高度"的比例缩小（与旧原始缓冲的 `targetHeight` 默认值相同，
    /// E4 的存储估算就是在这个清晰度上做的）。实时识别用更高的分辨率，存储不需要。
    public static let defaultMaxDisplayHeight = 1080
    /// 画布的边长上限（像素）。窗口大部分在屏幕外时画布按窗口完整范围铺开，不让它失控。
    public static let maxCanvasSide = 8192

    /// 这张画面上密码框的情况（来自辅助功能，全局坐标）。
    public enum SecureFields: Sendable, Equatable {
        /// 读到了完整的辅助功能树：这些位置强制涂黑（可以为空：确认没有密码框）。
        case known([CGRect])
        /// 读到了有密码框、但它没有报告位置：不知道该遮哪里，这张图不保存（`unlocated_secret`）。
        case unlocated
        /// 这一批没有读到（预算、读不到、与截图解除配对、树没读完）。只按文字识别的结果遮挡——与旧缓冲供数的画面同一个保证。
        /// 密码框在画面上本来只显示圆点，这一层是额外的防护；缺了它，靠的是识别出的凭据行整行涂黑。
        case unknown
    }

    /// 由批次里的辅助功能结果得出密码框的情况。
    public static func secureFields(of surface: CapturedSurface) -> SecureFields {
        guard let snapshot = surface.accessibility.snapshot else { return .unknown }
        if snapshot.hasUnlocatedSecureField { return .unlocated }
        if snapshot.truncated { return .unknown }
        return .known(snapshot.secureFieldFrames)
    }

    /// 把窗口的画面（只覆盖 `coverage`）放到与窗口完整范围（`frame`）对齐的画布上：`coverage` 之外涂黑。
    ///
    /// 为什么要这样：这条感知数据的内容块坐标都相对窗口的完整范围（`CapturedSurface.text` 的约定），
    /// 主数据库在读图时按这些坐标做按权限的遮挡（`observationImage`）。图像与坐标必须在同一个坐标系里，否则遮错地方。
    /// 同时按 `scale` 缩小到存储用的清晰度。窗口完全在 `coverage` 里且不缩小时原样返回。
    public static func canvas(_ image: CGImage, coverage: CGRect, frame: CGRect, scale requested: CGFloat) -> CGImage? {
        guard coverage.width > 0, coverage.height > 0, frame.width > 0, frame.height > 0, image.width > 0, image.height > 0 else { return nil }
        let pxX = CGFloat(image.width) / coverage.width, pxY = CGFloat(image.height) / coverage.height
        var scale = min(1, max(0.01, requested))
        let longest = max(frame.width * pxX, frame.height * pxY) * scale
        if longest > CGFloat(maxCanvasSide) { scale *= CGFloat(maxCanvasSide) / longest }
        let aligned = abs(coverage.minX - frame.minX) < 1 && abs(coverage.minY - frame.minY) < 1
            && abs(coverage.width - frame.width) < 1 && abs(coverage.height - frame.height) < 1
        if aligned && scale >= 0.999 { return image }
        let width = max(1, Int((frame.width * pxX * scale).rounded()))
        let height = max(1, Int((frame.height * pxY * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let x = (coverage.minX - frame.minX) * pxX * scale
        let top = (coverage.minY - frame.minY) * pxY * scale
        let w = coverage.width * pxX * scale, h = coverage.height * pxY * scale
        // CGContext 的原点在左下角。
        context.draw(image, in: CGRect(x: x, y: CGFloat(height) - top - h, width: w, height: h))
        return context.makeImage()
    }

    /// 存储用的缩小比例：整块显示器缩到 `maxDisplayHeight` 时的比例（不放大）。
    public static func storageScale(displayPixelHeight: Int, maxDisplayHeight: Int = defaultMaxDisplayHeight) -> CGFloat {
        guard displayPixelHeight > 0, maxDisplayHeight > 0 else { return 1 }
        return min(1, CGFloat(maxDisplayHeight) / CGFloat(displayPixelHeight))
    }

    /// 一个窗口的画面：放上画布 → 永久脱敏（这张画面自己的识别结果 + 密码框）→ 入库；做不成就记 withheld。
    ///
    /// - Parameters:
    ///   - jpeg: 送去识别的那份画面（覆盖 `coverage`）。
    ///   - text: 这张画面的识别结果，坐标相对窗口完整范围（`frame`）。
    static func store(
        jpeg: Data, coverage: CGRect, frame: CGRect, text: OCRResult, secureFields: SecureFields, scale: CGFloat,
        observationId: String, store: AmaiDatabase
    ) async throws -> ObservationBridge.ImageStorageOutcome {
        if case .unlocated = secureFields {
            _ = try await store.markImageWithheld(observationId: observationId, reason: .unlocatedSecret)
            return .withheld(.unlocatedSecret)
        }
        guard let decoded = ImageCodec.decode(jpeg) else {
            _ = try await store.markImageWithheld(observationId: observationId, reason: .encodingFailed)
            return .withheld(.encodingFailed)
        }
        guard let placed = canvas(decoded, coverage: coverage, frame: frame, scale: scale) else {
            _ = try await store.markImageWithheld(observationId: observationId, reason: .maskingFailed)
            return .withheld(.maskingFailed)
        }
        var boxes: [OCRBox] = []
        if case .known(let frames) = secureFields {
            boxes = frames.map { OCRBox($0, in: frame).clampedToUnit }.filter { $0.width > 0 && $0.height > 0 }
        }
        return try await ObservationBridge.storeRedacted(placed, text: text, secureFields: boxes, observationId: observationId, store: store)
    }
}

/// 窗口级批次的接收方：先交给 `ObservationBridge` 入库（文字、辅助功能），再把带画面的窗口放进有界的图像队列，
/// 由一个后台任务逐张永久脱敏后入库（`WindowImageStorage.store`）。
///
/// 画面放进队列而不是在接收时就处理：HEIC 编码与涂黑每张几十到上百毫秒，不该挡在采集侧的提取队列后面。
/// 队列有界（张数与字节数）：满了新来的画面就不保存（`image_state` 保持 `none`，计入 `droppedImages` 并记日志），
/// 文字照常入库。停止、删除时间段时队列清空，未脱敏的画面随之丢弃。
public actor WindowBatchIngest: CaptureBatchSink {
    public struct Options: Sendable, Equatable {
        /// 是否保存画面（`ObservationConfiguration.storesImages`）。关闭时只入库文字。
        public var storesImages = true
        public var maxQueuedImages = 8
        /// 队列里画面（JPEG）的总字节上限。
        public var maxQueuedBytes = 48 * 1024 * 1024
        public var maxDisplayHeight = WindowImageStorage.defaultMaxDisplayHeight

        public init() {}
    }

    public struct Statistics: Sendable, Equatable {
        public var stored = 0
        public var reused = 0
        public var withheld = 0
        /// 没有写（感知数据已被删除、在墓碑里、已有结论、内存数据库）。
        public var skipped = 0
        /// 队列满了、没有保存的画面。
        public var droppedImages = 0
        /// 存储出错（编码、文件、数据库）。
        public var failures = 0

        public init() {}
    }

    struct Job: @unchecked Sendable {
        let observationId: String
        let image: CapturedImage
        let coverage: CGRect
        let frame: CGRect
        let text: OCRResult
        let secureFields: WindowImageStorage.SecureFields
    }

    public let bridge: ObservationBridge
    private let options: Options
    private var queue: [Job] = []
    private var queuedBytes = 0
    private var worker: Task<Void, Never>?
    /// 删除时间段、停止时加一：之前取出、正在处理的那张做完后不计入（存储层的墓碑另外保证它不会写进被删的时间段）。
    private var generation = 0
    private var stopped = false
    public private(set) var statistics = Statistics()
    private let log = AmaiLog.logger("bridge.images")

    public init(bridge: ObservationBridge, options: Options = Options()) {
        self.bridge = bridge
        self.options = options
    }

    public func receive(_ batch: CaptureBatch) async throws {
        let outcome = try await bridge.ingest(batch)
        guard options.storesImages, !stopped, case .written = outcome else { return }
        for surface in batch.surfaces {
            guard let job = Self.job(for: surface) else { continue }
            enqueue(job)
        }
    }

    /// 一个面能不能、以什么依据存图。只有窗口级、这一批重新识别了文字、并且带着画面的面才行。
    static func job(for surface: CapturedSurface) -> Job? {
        guard surface.scope == .window, let image = surface.image, case .fresh(let text) = surface.text,
              let window = surface.window, let coverage = window.imageCoverage else { return nil }
        return Job(
            observationId: surface.id.uuidString, image: image, coverage: coverage, frame: window.frame, text: text,
            secureFields: WindowImageStorage.secureFields(of: surface)
        )
    }

    private func enqueue(_ job: Job) {
        let bytes = job.image.jpeg.count
        guard queue.count < options.maxQueuedImages, queuedBytes + bytes <= options.maxQueuedBytes else {
            statistics.droppedImages += 1
            log.error("image queue is full (\(self.queue.count) images); not storing this window's image, \(self.statistics.droppedImages) since start")
            return
        }
        queue.append(job)
        queuedBytes += bytes
        if worker == nil { worker = Task { await self.drain() } }
    }

    private func drain() async {
        while !queue.isEmpty, !Task.isCancelled {
            let job = queue.removeFirst()
            queuedBytes -= job.image.jpeg.count
            let started = generation
            let outcome: ObservationBridge.ImageStorageOutcome?
            do {
                outcome = try await WindowImageStorage.store(
                    jpeg: job.image.jpeg, coverage: job.coverage, frame: job.frame, text: job.text,
                    secureFields: job.secureFields,
                    scale: WindowImageStorage.storageScale(displayPixelHeight: job.image.displayPixelHeight, maxDisplayHeight: options.maxDisplayHeight),
                    observationId: job.observationId, store: bridge.store
                )
            } catch {
                outcome = nil
                statistics.failures += 1
                // 文字已经入库；图像是附加的，存不进去只记日志（只有错误类型）。
                log.error("window image not stored: \(String(describing: type(of: error)), privacy: .public)")
            }
            guard started == generation, let outcome else { continue }
            switch outcome {
            case .stored: statistics.stored += 1
            case .reused: statistics.reused += 1
            case .withheld: statistics.withheld += 1
            case .skipped: statistics.skipped += 1
            }
        }
        worker = nil
    }

    /// 删除时间段：丢掉队列里还没处理的画面。正在处理的那张由存储层的墓碑挡住，不会写进被删的时间段。
    public func forget() {
        generation += 1
        queue.removeAll()
        queuedBytes = 0
    }

    /// 停止：丢掉队列，结束后台任务，之后收到的批次只入库文字。
    public func stop() {
        stopped = true
        forget()
        worker?.cancel()
        worker = nil
    }

    /// 等队列处理完（测试用）。
    public func waitUntilIdle() async {
        while let worker { await worker.value }
    }

    public var queuedImages: Int { queue.count }
}
