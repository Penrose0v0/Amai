import AmaiCore
import AmaiSealing
import Foundation

/// 采集管线经 Host 时的接收方（替代进程内的 `WindowBatchIngest` + `ObservationBridge`）：批次在这里**先封装**（`Sealer`），
/// 再写进发件箱。未脱敏的内容到这里为止，只在内存里。
///
/// 文字在收到时立即封装；带画面的窗口进有界的内存队列，由后台任务逐张永久脱敏、编码（`ImageSealing`，每张几十到上百毫秒，
/// 不挡采集），连同这一批的文字一起写进发件箱——经 Host 时图像要先于引用它的批次上传，所以一批的文字与图像作为一条记录。
/// 队列按批次的先后处理（没有画面的批次排在有画面的后面时也等它），所以发件箱里的序号与采集的先后一致。
///
/// 队列有界（张数与字节数，与 `WindowBatchIngest` 相同的默认值）：满了新来的画面就不保存（计入 `droppedImages`，与进程内
/// 一样），文字照常。删除时间段、停止时丢掉队列里还没脱敏的画面，已经封装好的文字照常写进发件箱（发件箱按删除过的时间段挡住）。
public actor OutboxBatchIngest: CaptureBatchSink {
    public struct Options: Sendable, Equatable {
        public var storesImages = true
        public var maxQueuedImages = 8
        public var maxQueuedBytes = 48 * 1024 * 1024
        public var maxDisplayHeight = ImageSealing.defaultMaxDisplayHeight

        public init() {}
    }

    public struct Statistics: Sendable, Equatable {
        /// 写进发件箱的批次。
        public var batches = 0
        /// 落在删除过的时间段里、没有写的批次。
        public var erased = 0
        public var redactions = 0
        public var withheldTexts = 0
        public var truncatedAXContents = 0
        public var deferredSurfaces = 0
        /// 封装成功（含同屏的重复画面）、没能保存（withheld）的画面。
        public var imagesSealed = 0
        public var imagesWithheld = 0
        /// 队列满了、没有保存的画面。
        public var droppedImages = 0
        /// 封装出错的画面（算不出摘要、编码失败）与写发件箱出错的批次。
        public var imageFailures = 0
        public var failures = 0

        public init() {}
    }

    struct Job {
        var sealed: Sealer.Sealed
        /// 未脱敏的画面，只在内存里。
        var images: [ImageSealing.Source]
        var bytes: Int { images.reduce(0) { $0 + $1.image.jpeg.count } }
    }

    public let outbox: Outbox
    public nonisolated let sealer: Sealer
    private let options: Options
    private let appended: @Sendable () -> Void
    /// 这一批要不要保存画面：每批现问（经 Host 时以 Host 的 `stores_images` 为准，可能随时改）。
    private let storesImages: @Sendable () -> Bool
    private var queue: [Job] = []
    private var queuedImages = 0
    private var queuedBytes = 0
    private var worker: Task<Void, Never>?
    private var stopped = false
    public private(set) var statistics = Statistics()
    private let log = AmaiLog.logger("host-ingest.batches")

    /// - Parameter appended: 每写进发件箱一条之后调用（唤醒上传器）。
    /// - Parameter storesImages: 每批现问的"保存画面"开关；为 nil 时用 `options.storesImages`。
    public init(
        outbox: Outbox, sealer: Sealer = Sealer(), options: Options = Options(), storesImages: (@Sendable () -> Bool)? = nil,
        appended: @escaping @Sendable () -> Void = {}
    ) {
        self.outbox = outbox
        self.sealer = sealer
        self.options = options
        let fixed = options.storesImages
        self.storesImages = storesImages ?? { fixed }
        self.appended = appended
    }

    public func receive(_ batch: CaptureBatch) async throws {
        let sealed = sealer.seal(batch)
        var images: [ImageSealing.Source] = []
        if !stopped, storesImages() {
            images = batch.surfaces.compactMap(ImageSealing.source(for:))
        }
        var job = Job(sealed: sealed, images: [])
        for source in images {
            let bytes = source.image.jpeg.count
            guard queuedImages + job.images.count < options.maxQueuedImages, queuedBytes + job.bytes + bytes <= options.maxQueuedBytes else {
                statistics.droppedImages += 1
                log.error("image queue is full; not storing this window's image, \(self.statistics.droppedImages) since start")
                continue
            }
            job.images.append(source)
        }
        if queue.isEmpty, worker == nil, job.images.isEmpty {
            try write(job.sealed)
            return
        }
        queue.append(job)
        queuedImages += job.images.count
        queuedBytes += job.bytes
        if worker == nil { worker = Task { await self.drainQueue() } }
    }

    private func write(_ sealed: Sealer.Sealed) throws {
        do {
            switch try outbox.append(sealed.batch) {
            case .appended:
                statistics.batches += 1
                statistics.redactions += sealed.report.redactions
                statistics.withheldTexts += sealed.report.withheldTexts
                statistics.truncatedAXContents += sealed.report.truncatedAXContents
                statistics.deferredSurfaces += sealed.report.deferredSurfaces
                appended()
            case .erased:
                statistics.erased += 1
            }
        } catch {
            statistics.failures += 1
            log.error("could not write a sealed batch to the outbox: \(String(describing: type(of: error)), privacy: .public)")
            throw error
        }
    }

    private func drainQueue() async {
        while !queue.isEmpty {
            var job = queue.removeFirst()
            queuedImages -= job.images.count
            queuedBytes -= job.bytes
            let maxHeight = options.maxDisplayHeight
            for source in job.images {
                // 涂黑与编码不在这个 actor 上做。
                let sealed = await Task.detached(priority: .utility) { () -> Result<SealedImage, any Error> in
                    Result { try ImageSealing.seal(source, maxDisplayHeight: maxHeight) }
                }.value
                guard let index = job.sealed.batch.surfaces.firstIndex(where: { $0.id == source.surfaceId }) else { continue }
                switch sealed {
                case .success(let image):
                    job.sealed.batch.surfaces[index].image = image
                    if case .withheld = image { statistics.imagesWithheld += 1 } else { statistics.imagesSealed += 1 }
                case .failure(let error):
                    statistics.imageFailures += 1
                    log.error("window image not sealed: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
            job.images = []
            try? write(job.sealed)
        }
        worker = nil
    }

    /// 删除时间段：丢掉队列里还没脱敏的画面（文字照常写进发件箱，删除过的时间段由发件箱挡住）。
    public func forget() {
        for index in queue.indices {
            queue[index].images = []
        }
        queuedImages = 0
        queuedBytes = 0
    }

    /// 停止：丢掉还没脱敏的画面，把排着的文字写完；之后收到的批次只写文字。
    public func stop() async {
        stopped = true
        forget()
        await waitUntilIdle()
    }

    /// 等队列处理完（测试用）。
    public func waitUntilIdle() async {
        while let worker { await worker.value }
    }
}
