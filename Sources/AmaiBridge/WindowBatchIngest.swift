import AmaiCore
import AmaiSealing
import AmaiStore
import CoreGraphics
import Foundation
import os

// 窗口级画面的入库（方案 §4.10、P2c 留下的缺口）：采集侧把重新识别过文字的窗口画面随批次交来，
// 这里在有界的内存队列里封装（`ImageSealing`：放上画布、永久脱敏、编码），再交给存储；做不成就记为 withheld。
// 未脱敏的画面不落盘、不进日志。

/// 窗口级批次的接收方：先交给 `ObservationBridge` 封装、入库（文字、辅助功能），再把带画面的窗口放进有界的图像队列，
/// 由一个后台任务逐张封装（永久脱敏、编码，`ImageSealing`）后入库（`AmaiDatabase.ingestImage`）。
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
        public var maxDisplayHeight = ImageSealing.defaultMaxDisplayHeight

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

    /// 队列里的一张画面：未脱敏，只在内存里。
    typealias Job = ImageSealing.Source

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

    /// 一个面能不能、以什么依据存图（`ImageSealing.source(for:)`）。
    static func job(for surface: CapturedSurface) -> Job? {
        ImageSealing.source(for: surface)
    }

    /// 封装、入库一张画面。不在这个 actor 上执行：涂黑与 HEIC 编码每张几十到上百毫秒。
    static func sealAndStore(_ job: Job, maxDisplayHeight: Int, store: AmaiDatabase) async throws -> ImageIngestOutcome {
        let sealed = try ImageSealing.seal(job, maxDisplayHeight: maxDisplayHeight)
        return try await store.ingestImage(sealed, for: job.surfaceId.uuidString)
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
                outcome = try await Self.sealAndStore(job, maxDisplayHeight: options.maxDisplayHeight, store: bridge.store)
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
