import AmaiCore
import CoreGraphics
import Foundation

/// 事后识别：窗口级采集在省电、助手占用或识别积压时没有做的文字识别，等允许做重活时补上。
///
/// 在采集设备上运行（host-client-architecture §8.3 的 1.6）：它要读设备的原始缓冲（未脱敏），所以属于封装这一侧。
/// 那些窗口的感知数据已经入库（应用、标题、窗口几何、辅助功能内容都在），`ocr_state = deferred`。这里按时间顺序取出
/// 等待中的记录，从**旧原始缓冲里同一时刻的那一帧整屏画面**（采集时本来就写进去的，不是新存的图像）读出、裁出窗口的范围、
/// 识别文字，经 `Sealer.sealRecognition` 走与正常批次完全相同的脱敏 → L4 检测，再以已封装的补写（`RecognitionCompletion`）
/// 交给 `RecognitionCompletionSink`（进程内是 Bridge，它入库），把文字挂到那条感知数据上。
/// 画面指纹没变的连续批次共用一次识别（`DeferredRecognitionTask.targets`）。
///
/// 代价与边界（如实）：
/// - **分辨率**：旧原始缓冲的帧按 `targetHeight`（默认 1080）保存，低于实时识别用的 `recognitionHeight`。
///   同一个窗口事后识别的结果会比实时识别差一些，小字更容易漏、错。E2 测过缩到 1080 高时两次识别的行重合只有 0.50。
/// - **时限**：旧原始缓冲按保留期（默认 72 小时）清理。超过保留期仍没有补做的，那一帧已经不在，记为 `failed:frame-expired`，
///   这段时间的屏幕文字就没有了（辅助功能内容不受影响）。
/// - 未脱敏的画面只在这里的一次处理里、在内存中，日志里只有数量。`storesImages` 打开时，补做识别之后用**同一张裁出的画面与它自己的识别结果**
///   永久脱敏、按窗口完整范围对齐后入库（与实时的窗口画面同一条路径，`ImageSealing`）；做不成记 withheld。
///   这张画面来自旧原始缓冲（清晰度较低），而且那一批的辅助功能结果没有保存，所以只按识别出的凭据行遮挡（密码框的位置不知道，
///   与旧缓冲供数的画面同一个保证）。
///
/// 有界、可取消：每轮最多识别 `maxRecognitionsPerRun` 次；单次识别有超时，超时的那次还没结束时不开始新的识别；
/// 失败按次数重试，到上限后如实记为失败。用户删除时间段后，等待中的记录随感知数据一起删除，之后完成的识别不会写回。
public actor DeferredRecognizer {
    public struct Dependencies: Sendable {
        public var reader: any PerceptionReading
        public var ocr: any TextRecognizer
        /// 补写交到哪里（取出等待中的任务、推迟、补写、附图）。这是它与存储之间唯一的接口。
        public var sink: any RecognitionCompletionSink
        /// 补写的封装规则：必须与这些感知数据入库时用的相同（进程内取 `ObservationBridge.sealer`）。
        public var sealer: Sealer
        public var clock: any AmaiClock
        /// 返回 false 时这一轮不做（省电档、用户正在用助手）。与 `LegacySpoolFeeder` 共用同一个判断。
        public var shouldRun: @Sendable () -> Bool
        /// 按**现在**的窗口级排除规则，这条感知数据所属的窗口是否已被排除。被排除的不再补识别，记为 `skipped:excluded`。
        /// 规则改了（改后重启生效）之后，旧规则下截到、还在等待的窗口不会因为补做而多出文字。
        public var isExcluded: @Sendable (PrivacyContext) -> Bool
        /// 补做识别之后是否保存画面（`ObservationConfiguration.storesImages`）。默认关闭。
        public var storesImages: Bool

        public init(
            reader: any PerceptionReading, ocr: any TextRecognizer, sink: any RecognitionCompletionSink, sealer: Sealer,
            clock: any AmaiClock = SystemClock(), shouldRun: @escaping @Sendable () -> Bool = { true },
            isExcluded: @escaping @Sendable (PrivacyContext) -> Bool = { _ in false }, storesImages: Bool = false
        ) {
            self.reader = reader
            self.ocr = ocr
            self.sink = sink
            self.sealer = sealer
            self.clock = clock
            self.shouldRun = shouldRun
            self.isExcluded = isExcluded
            self.storesImages = storesImages
        }
    }

    public struct Options: Sendable, Equatable {
        public var interval: TimeInterval = 30
        /// 一轮最多识别几次；达到后很快开始下一轮，让暂停、停止与省电检查有机会生效。
        public var maxRecognitionsPerRun = 20
        /// 一次从数据库取多少个任务。
        public var batchSize = 20
        /// 识别占用的时间不超过这个比例（同 `LegacySpoolFeeder.Options.dutyCycle`）。
        public var dutyCycle = 0.3
        /// 取帧时的高度上限。旧原始缓冲里的帧已按 `targetHeight` 缩放过，这里只是不再缩小。
        public var frameMaxHeight = 4320
        /// 单次识别的超时（秒）。超时按一次失败计。
        public var recognitionTimeout: TimeInterval = 30
        /// 识别失败（出错、超时）几次后放弃，记为 `failed:recognition`。
        public var maxAttempts = 3
        /// 识别失败后多久再试（秒）。
        public var retryDelay: TimeInterval = 60
        /// 那一帧所在的视频分段还在写入（几分钟内会收尾）时多久再看（秒）。不计入失败次数。
        public var pendingFrameDelay: TimeInterval = 20
        /// 裁出的窗口图像送去识别时的 JPEG 质量（与实时识别相同）。
        public var jpegQuality = 0.9

        public init() {}
    }

    public struct RunReport: Sendable, Equatable {
        /// 识别成功的次数（一次可能填给多条感知数据）。
        public var recognized = 0
        /// 填上结果（文字或失败原因）的感知数据条数。
        public var completed = 0
        /// 旧原始缓冲里那一帧已经过期或被删除的任务数（记为 `failed:frame-expired`）。
        public var expired = 0
        /// 放弃的任务数：识别一直失败、那一帧读不出来、窗口范围太小。
        public var failed = 0
        /// 按现在的规则已被排除、不再补识别的感知数据条数。
        public var excluded = 0
        /// 这次失败、之后重试的任务数。
        public var retrying = 0
        /// 那一帧还在写入、之后再看的任务数。
        public var pendingFrames = 0
        /// 完成时已经不在等待中（用户删除、墓碑）而没有写入的条数。
        public var gone = 0
        /// 补做识别后保存（含同屏去重复用）与没有保存（永久脱敏做不成）的画面数。
        public var imagesStored = 0
        public var imagesWithheld = 0
        /// 被要求推迟（不允许做重活），或上一次超时的识别还没结束。
        public var deferred = false
        public var hitBudget = false

        public init() {}

        mutating func add(_ other: RunReport) {
            recognized += other.recognized
            completed += other.completed
            expired += other.expired
            failed += other.failed
            excluded += other.excluded
            retrying += other.retrying
            pendingFrames += other.pendingFrames
            gone += other.gone
            imagesStored += other.imagesStored
            imagesWithheld += other.imagesWithheld
        }
    }

    public enum Failure: Error, Equatable {
        case timedOut
    }

    private let deps: Dependencies
    private var options: Options
    /// 日志的类别沿用搬家之前的名字：同一类日志不因模块调整而换地方。
    private let log = AmaiLog.logger("bridge.deferred")
    private var loop: Task<Void, Never>?
    /// 超时之后仍在执行的那次识别（识别器不一定响应取消）。它结束之前不开始新的识别：任何时刻最多一次在跑。
    private var abandoned: Completion?
    public private(set) var lastReport = RunReport()
    /// 启动以来的累计，供运行状态显示。
    public private(set) var totals = RunReport()

    public init(dependencies: Dependencies, options: Options = Options()) {
        self.deps = dependencies
        self.options = options
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let report = await self.runOnce()
                let pause = report.hitBudget ? 1 : await self.options.interval
                try? await Task.sleep(for: .seconds(pause))
            }
        }
    }

    /// 停止。进行中的识别被取消，它的结果不写入（那条记录仍在等待，之后再做）。
    public func stop() {
        loop?.cancel()
        loop = nil
    }

    public func update(_ options: Options) {
        self.options = options
    }

    @discardableResult
    public func runOnce() async -> RunReport {
        var report = RunReport()
        defer {
            lastReport = report
            totals.add(report)
            if report.expired + report.failed > 0 {
                log.error("deferred recognition gave up on \(report.expired) expired and \(report.failed) failed frame(s) this run; \(self.totals.expired) expired, \(self.totals.failed) failed since start")
            }
        }
        if let abandoned, !abandoned.isDone {
            report.deferred = true
            return report
        }
        abandoned = nil
        do {
            guard deps.shouldRun() else {
                report.deferred = true
                return report
            }
            let tasks = try await deps.sink.pendingRecognitions(now: deps.clock.now(), limit: options.batchSize)
            for task in tasks {
                try Task.checkCancellation()
                guard deps.shouldRun() else {
                    report.deferred = true
                    return report
                }
                guard try await process(task, report: &report) else { return report }
                if report.recognized >= options.maxRecognitionsPerRun {
                    report.hitBudget = true
                    return report
                }
            }
            if tasks.count >= options.batchSize { report.hitBudget = true }
        } catch is CancellationError {
            return report
        } catch {
            log.error("deferred recognition run failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        return report
    }

    /// 处理一个任务。返回 false 表示这一轮应当停下（上一次超时的识别还在跑）。
    private func process(_ task: DeferredRecognitionTask, report: inout RunReport) async throws -> Bool {
        // 按现在的规则已被排除的，不补识别。
        let excluded = Set(task.targets.filter { deps.isExcluded($0.context) }.map(\.observationId))
        if !excluded.isEmpty {
            let outcome = try await deps.sink.complete(gaveUp(task, .skipped, "excluded", only: excluded))
            report.excluded += outcome.completed
            report.completed += outcome.completed
            report.gone += outcome.gone
        }
        let targets = task.targets.filter { !excluded.contains($0.observationId) }
        guard !targets.isEmpty else { return true }
        let task = DeferredRecognitionTask(
            observationId: task.observationId, wallTime: task.wallTime, reason: task.reason, rawRef: task.rawRef,
            region: task.region, visibleParts: task.visibleParts, coverage: task.coverage, frame: task.frame,
            attempts: task.attempts, targets: targets
        )

        guard let (segment, frameIndex) = Self.parse(rawRef: task.rawRef) else {
            try await giveUp(task, .failed, "frame-expired", report: &report)
            report.expired += 1
            return true
        }
        switch await deps.reader.frame(payloadRef: segment, frameIndex: frameIndex, maxHeight: options.frameMaxHeight) {
        case .pending:
            // 所在分段还没收尾：不算失败，过一会儿再看。
            try await deps.sink.postponeRecognition(
                observationId: task.observationId, attempts: task.attempts,
                retryAfter: deps.clock.now().addingTimeInterval(options.pendingFrameDelay)
            )
            report.pendingFrames += 1
            return true
        case .expired:
            // 那一帧已经过了旧原始缓冲的保留期，或被删除：如实记下，不伪造。
            try await giveUp(task, .failed, "frame-expired", report: &report)
            report.expired += 1
            return true
        case .available(let jpeg):
            guard let image = ImageCodec.decode(jpeg) else {
                try await giveUp(task, .failed, "unreadable-frame", report: &report)
                report.failed += 1
                return true
            }
            guard let crop = Self.crop(image, region: task.region, visibleParts: task.visibleParts, quality: options.jpegQuality) else {
                try await giveUp(task, .failed, "region-too-small", report: &report)
                report.failed += 1
                return true
            }
            let started = deps.clock.monotonicNanoseconds()
            let recognized: OCRResult
            do {
                recognized = try await recognize(crop.jpeg)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let attempts = task.attempts + 1
                if attempts >= options.maxAttempts {
                    try await giveUp(task, .failed, "recognition", report: &report)
                    report.failed += 1
                } else {
                    try await deps.sink.postponeRecognition(
                        observationId: task.observationId, attempts: attempts,
                        retryAfter: deps.clock.now().addingTimeInterval(options.retryDelay)
                    )
                    report.retrying += 1
                }
                // 超时的那次还在跑：这一轮到此为止。
                if let abandoned, !abandoned.isDone { return false }
                return true
            }
            try Task.checkCancellation()
            let result = OCRResult(lines: recognized.lines.map { line in
                OCRLine(
                    text: line.text, confidence: line.confidence,
                    box: line.box.map { Self.windowBox($0, crop: crop.region, task: task) }
                )
            })
            // 先封装（脱敏、L4 判定，按各条感知数据自己的上下文），再交出去。
            let completions = deps.sealer.sealRecognition(result, for: task.targets.map { ($0.observationId, $0.context) })
            let outcome = try await deps.sink.complete(completions)
            report.recognized += 1
            report.completed += outcome.completed
            report.gone += outcome.gone
            if deps.storesImages, outcome.completed > 0 {
                await storeImages(crop: crop, task: task, result: result, report: &report)
            }
            await throttle(since: started)
            return true
        }
    }

    /// 给补上了文字的感知数据附上画面。按时间先后：画面相同（同一批指纹没变的窗口）时存储层复用同一张，不重复写文件。
    /// 已不在等待中的（用户删除）由存储层跳过。图像是附加的：出错只记日志，不影响已写入的文字。
    private func storeImages(crop: Crop, task: DeferredRecognitionTask, result: OCRResult, report: inout RunReport) async {
        // 同一张裁出的画面、同一份识别结果：封装一次，交给每一条（存储层的同屏去重让后面几条复用同一个文件）。
        let sealed = await Self.seal(crop: crop, task: task, result: result)
        for target in task.targets {
            do {
                switch try await deps.sink.attachImage(try sealed.get(), to: target.observationId) {
                case .stored, .reused: report.imagesStored += 1
                case .withheld: report.imagesWithheld += 1
                case .skipped: break
                }
            } catch {
                log.error("deferred image not stored: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
    }

    /// 封装补做识别的那张画面：按窗口完整范围对齐、只按识别出的凭据行遮挡（密码框的位置不知道）、编码。
    /// 不在这个 actor 上执行（涂黑与编码每张几十到上百毫秒）。
    static func seal(crop: Crop, task: DeferredRecognitionTask, result: OCRResult) async -> Result<SealedImage, any Error> {
        Result {
            try ImageSealing.sealWindow(
                jpeg: crop.jpeg, coverage: globalRect(of: crop.region, task: task), frame: task.frame, text: result,
                secureFields: .unknown, scale: 1
            )
        }
    }

    /// 裁出范围（整屏图像上的归一化坐标）→ 全局坐标，经 `region ↔ coverage` 的对应换算（同 `windowBox`）。
    static func globalRect(of crop: OCRBox, task: DeferredRecognitionTask) -> CGRect {
        let region = task.region, coverage = task.coverage
        guard region.width > 0, region.height > 0 else { return coverage }
        return CGRect(
            x: coverage.minX + CGFloat((crop.x - region.x) / region.width) * coverage.width,
            y: coverage.minY + CGFloat((crop.y - region.y) / region.height) * coverage.height,
            width: CGFloat(crop.width / region.width) * coverage.width,
            height: CGFloat(crop.height / region.height) * coverage.height
        )
    }

    private func giveUp(_ task: DeferredRecognitionTask, _ state: SealedText.State, _ reason: String, report: inout RunReport) async throws {
        let outcome = try await deps.sink.complete(gaveUp(task, state, reason))
        report.completed += outcome.completed
        report.gone += outcome.gone
    }

    /// 事后识别做不成（那一帧已过期、识别一直失败、按现在的规则已被排除）：如实记下原因，结束等待。没有文字。
    /// 存进 `ocr_state` 的是 `failed:<原因>` / `skipped:<原因>`。
    func gaveUp(_ task: DeferredRecognitionTask, _ state: SealedText.State, _ reason: String, only targets: Set<String>? = nil) -> [RecognitionCompletion] {
        task.targets.filter { targets?.contains($0.observationId) ?? true }.map {
            RecognitionCompletion(
                surfaceId: $0.observationId, text: SealedText(state: state, reason: reason), l4RulesVersion: deps.sealer.detector?.version,
                redactionVersion: deps.sealer.redactor.version
            )
        }
    }

    // MARK: - 识别（带超时）

    /// 一次识别的结果与是否已经结束。识别器不一定响应取消：超时之后它可能还在跑。
    final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<OCRResult, any Error>, Never>?
        private var early: Result<OCRResult, any Error>?
        private var delivered = false
        private var finished = false

        /// 识别本身是否已经结束（成功或失败）。
        var isDone: Bool { lock.withLock { finished } }

        func markFinished() { lock.withLock { finished = true } }

        func wait() async -> Result<OCRResult, any Error> {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { () -> Result<OCRResult, any Error>? in
                    if let early {
                        delivered = true
                        return early
                    }
                    self.continuation = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }

        /// 交出结果；只有第一次有效（识别结果、超时、取消三者谁先到算谁的）。
        func deliver(_ result: Result<OCRResult, any Error>) {
            let waiting = lock.withLock { () -> CheckedContinuation<Result<OCRResult, any Error>, Never>? in
                guard !delivered else { return nil }
                guard let continuation else {
                    if early == nil { early = result }
                    return nil
                }
                delivered = true
                self.continuation = nil
                return continuation
            }
            waiting?.resume(returning: result)
        }
    }

    private func recognize(_ jpeg: Data) async throws -> OCRResult {
        let ocr = deps.ocr
        let timeout = options.recognitionTimeout
        let completion = Completion()
        let work = Task {
            let result: Result<OCRResult, any Error>
            do { result = .success(try await ocr.recognize(jpeg: jpeg)) } catch { result = .failure(error) }
            completion.markFinished()
            completion.deliver(result)
        }
        let timer = Task {
            try? await Deadline.sleep(for: .seconds(timeout))
            completion.deliver(.failure(Failure.timedOut))
        }
        let result = await withTaskCancellationHandler {
            await completion.wait()
        } onCancel: {
            completion.deliver(.failure(CancellationError()))
        }
        timer.cancel()
        if !completion.isDone {
            // 超时或被取消：请识别器停下；它若不响应，结束之前不开始新的识别。
            work.cancel()
            abandoned = completion
        }
        return try result.get()
    }

    /// 识别占用的时间不超过 `dutyCycle`（同 `LegacySpoolFeeder`）。
    private func throttle(since started: UInt64) async {
        guard options.dutyCycle < 1, options.dutyCycle > 0 else { return }
        let elapsed = Double(deps.clock.monotonicNanoseconds() &- started) / 1_000_000_000
        let rest = min(elapsed * (1 / options.dutyCycle - 1), 30)
        if rest > 0.001 { try? await Task.sleep(for: .seconds(rest)) }
    }

    // MARK: - 几何

    /// `分段#帧号` → (分段, 帧号)。
    static func parse(rawRef: String) -> (String, Int)? {
        guard let hash = rawRef.lastIndex(of: "#"), let index = Int(rawRef[rawRef.index(after: hash)...]), index >= 0 else { return nil }
        let segment = String(rawRef[..<hash])
        return segment.isEmpty ? nil : (segment, index)
    }

    struct Crop {
        let jpeg: Data
        /// 实际裁出的范围（整屏图像上的归一化坐标）。按像素取整后与 `region` 略有出入，坐标换算按它算。
        let region: OCRBox
    }

    /// 窗口范围太小（不到这么多像素）时不识别：旧原始缓冲的分辨率低，再小就没有可识别的内容。
    static let minimumPixelSide: CGFloat = 4

    /// 从整屏画面裁出窗口的范围；`visibleParts` 之外的部分（上层窗口盖住的地方）涂黑，与实时识别的裁剪一致。
    static func crop(_ image: CGImage, region: OCRBox, visibleParts: [OCRBox], quality: Double) -> Crop? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let rect = CGRect(
            x: CGFloat(region.x) * width, y: CGFloat(region.y) * height,
            width: CGFloat(region.width) * width, height: CGFloat(region.height) * height
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isNull, rect.width >= minimumPixelSide, rect.height >= minimumPixelSide,
              let cropped = image.cropping(to: rect) else { return nil }
        var output = cropped
        if !visibleParts.isEmpty {
            // 各部分相对 region 归一化；换成裁出图像的像素坐标（原点左上）。
            let regionPixels = CGRect(
                x: CGFloat(region.x) * width, y: CGFloat(region.y) * height,
                width: CGFloat(region.width) * width, height: CGFloat(region.height) * height
            )
            let pieces = visibleParts.map { part in
                CGRect(
                    x: regionPixels.minX + CGFloat(part.x) * regionPixels.width - rect.minX,
                    y: regionPixels.minY + CGFloat(part.y) * regionPixels.height - rect.minY,
                    width: CGFloat(part.width) * regionPixels.width, height: CGFloat(part.height) * regionPixels.height
                ).integral
            }
            guard let context = CGContext(
                data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            context.interpolationQuality = .none
            let h = CGFloat(cropped.height)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            // CGContext 的原点在左下角。
            context.clip(to: pieces.map { CGRect(x: $0.minX, y: h - $0.maxY, width: $0.width, height: $0.height) })
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
            guard let masked = context.makeImage() else { return nil }
            output = masked
        }
        guard let jpeg = ImageCodec.jpeg(output, quality: quality) else { return nil }
        return Crop(
            jpeg: jpeg,
            region: OCRBox(x: Double(rect.minX / width), y: Double(rect.minY / height), width: Double(rect.width / width), height: Double(rect.height / height))
        )
    }

    /// 裁出图像里的归一化坐标 → 相对窗口完整范围的归一化坐标（与实时识别入库的坐标相同）。
    /// 整屏图像的归一化坐标经 `region ↔ coverage` 的对应换成全局坐标，再相对窗口的 `frame` 归一化。
    static func windowBox(_ box: OCRBox, crop: OCRBox, task: DeferredRecognitionTask) -> OCRBox {
        let region = task.region, coverage = task.coverage
        guard region.width > 0, region.height > 0, task.frame.width > 0, task.frame.height > 0 else { return box }
        // 裁出图像内 → 整屏图像的归一化坐标。
        let screenX = crop.x + box.x * crop.width, screenY = crop.y + box.y * crop.height
        // 整屏图像 → 全局坐标。
        let global = CGRect(
            x: coverage.minX + CGFloat((screenX - region.x) / region.width) * coverage.width,
            y: coverage.minY + CGFloat((screenY - region.y) / region.height) * coverage.height,
            width: CGFloat(box.width * crop.width / region.width) * coverage.width,
            height: CGFloat(box.height * crop.height / region.height) * coverage.height
        )
        return OCRBox(global, in: task.frame).clampedToUnit
    }
}
