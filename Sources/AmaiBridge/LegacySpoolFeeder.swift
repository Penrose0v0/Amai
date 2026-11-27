import AmaiCore
import AmaiStore
import CryptoKit
import Foundation

/// P1 的供数方式：从旧原始缓冲（`RawSpool`）按水位读取已采集的画面，逐帧识别文字，组成批次交给 Bridge。
///
/// 这样新存储不碰采集路径就能拿到数据，而且水位存在主数据库里：崩溃、重启、长时间没运行之后都能从上次的位置续读，
/// 只要原始画面还没过期。P2 起感知层直接向 Bridge 推送批次，这个类型随旧原始缓冲一起退役。
///
/// 与旧抽取管线的区别：每个画面有变化的帧都识别并保存全文，不抽样、不截断，也不需要任何模型。
public actor LegacySpoolFeeder {
    public struct Dependencies: Sendable {
        public var reader: any PerceptionReading
        public var ocr: any TextRecognizer
        public var bridge: ObservationBridge
        public var store: AmaiDatabase
        public var clock: any AmaiClock
        /// 返回 false 时这一轮不做识别（省电档、用户正在用助手）。画面留在原始缓冲里，之后续读。
        public var shouldRun: @Sendable () -> Bool

        public init(
            reader: any PerceptionReading, ocr: any TextRecognizer, bridge: ObservationBridge, store: AmaiDatabase,
            clock: any AmaiClock = SystemClock(), shouldRun: @escaping @Sendable () -> Bool = { true }
        ) {
            self.reader = reader
            self.ocr = ocr
            self.bridge = bridge
            self.store = store
            self.clock = clock
            self.shouldRun = shouldRun
        }
    }

    public struct Options: Sendable, Equatable {
        public var interval: TimeInterval = 30
        /// 没有水位时（首次运行）往回读多久。
        public var backfill: TimeInterval = 24 * 3600
        /// 一轮最多识别多少帧；达到后立刻开始下一轮，让暂停、停止与省电检查有机会生效。
        public var maxRecognitionsPerRun = 40
        /// 连续沿用上一帧结果的次数上限。画面指纹有容忍度，会把很小的真实变化判成"未变"；到上限后重新识别一次。
        public var maxReuseChain = 30
        public var dutyCycle = 0.3
        /// 取帧时的高度上限。原始缓冲里的帧已按采集高度缩放过，这里只是不再缩小。
        public var frameMaxHeight = 4320
        /// 只读取早于"现在减去这么多秒"的事件。原始缓冲的时间戳只到秒，而且取自采集开始的时刻：
        /// 一帧要等截图、编码都完成才写进索引，时间戳却是几百毫秒乃至一两秒之前的。水位一旦越过某一秒，
        /// 之后才落盘的同一秒的事件就再也读不到了，所以只消费已经不会再有新事件写入的时间。
        public var stabilityMargin: TimeInterval = 5
        /// 同一帧识别失败后重试的轮数。Vision 偶发失败时原始画面还在，过一会儿再试；一直失败才记为失败并继续。
        public var recognitionRetries = 3
        /// 是否把画面（永久脱敏之后）存进主数据库。只存重新识别过的帧：沿用上一帧结果的画面与上一帧相同。
        public var storesImages = false

        public init() {}
    }

    public struct RunReport: Sendable, Equatable {
        public var batches = 0
        public var recognized = 0
        public var reused = 0
        public var expired = 0
        public var failed = 0
        /// 停在一帧还在写入中的画面前（所在视频分段尚未收尾），下一轮再读。
        public var stoppedAtPending = false
        public var deferred = false
        public var hitBudget = false
        /// 停在一帧识别失败、等待重试的画面前。
        public var waitingToRetry = false
        public var imagesStored = 0
        public var imagesWithheld = 0

        public init() {}
    }

    public static let cursorName = "legacy-spool"
    public static let origin = "legacy-spool"

    private let deps: Dependencies
    private var pendingImages: [UUID: (jpeg: Data, text: OCRResult)] = [:]
    private var options: Options
    private let log = AmaiLog.logger("bridge.feeder")
    private var loop: Task<Void, Never>?
    /// 每块显示器上一帧的识别结果，画面未变时沿用。只在内存里（未脱敏）。
    private var last: [UInt32: (eventId: UUID, result: OCRResult, chain: Int)] = [:]
    /// 识别失败过的帧已经试了几轮。有界：成功、放弃或被删除后移除，且只可能包含水位处的那几帧。
    private var failedAttempts: [UUID: Int] = [:]
    public private(set) var lastReport = RunReport()
    /// 启动以来的累计，供运行状态显示：识别了多少帧、放弃了多少帧。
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
                // 还有积压时不等一个完整的间隔。
                let pause = report.hitBudget ? 1 : await self.options.interval
                try? await Task.sleep(for: .seconds(pause))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        last.removeAll()
    }

    public func update(_ options: Options) {
        self.options = options
    }

    /// 删除数据之后调用：丢掉内存里沿用的识别结果，它可能属于被删除的时间段。
    public func forget() {
        last.removeAll()
        failedAttempts.removeAll()
    }

    @discardableResult
    public func runOnce() async -> RunReport {
        var report = RunReport()
        defer {
            lastReport = report
            totals.batches += report.batches
            totals.recognized += report.recognized
            totals.reused += report.reused
            totals.expired += report.expired
            totals.failed += report.failed
            if report.failed > 0 {
                log.error("text recognition gave up on \(report.failed) frame(s) this run; \(self.totals.failed) since start")
            }
        }
        do {
            let now = deps.clock.now()
            let start: Date
            if let cursor = try await deps.store.cursor(Self.cursorName) {
                start = cursor
            } else {
                // 首次运行：把起点写成水位。否则起点每一轮都跟着"现在"往后滑——回填范围设为 0 时永远读不到任何事件，
                // 首次运行被省电推迟很久时也会把这期间的画面跳过去。
                start = now.addingTimeInterval(-options.backfill)
                try await deps.store.setCursor(Self.cursorName, to: start, now: now)
            }
            let until = Date(timeIntervalSince1970: (now.timeIntervalSince1970 - options.stabilityMargin).rounded(.down))
            guard until > start else { return report }
            let events = try await deps.reader.events(after: start, until: until)
            // 原始缓冲的时间戳只到秒：同一秒内的事件必须一起处理完才能前移水位，否则续读时会漏掉后半。
            var index = events.startIndex
            while index < events.endIndex {
                let time = events[index].wallTime
                var end = index
                while end < events.endIndex, events[end].wallTime == time { end += 1 }
                let group = Array(events[index..<end])
                guard try await process(group, report: &report) else { return report }
                try await deps.store.setCursor(Self.cursorName, to: time, now: now)
                index = end
                if report.recognized >= options.maxRecognitionsPerRun, index < events.endIndex {
                    report.hitBudget = true
                    return report
                }
            }
        } catch is CancellationError {
            return report
        } catch {
            log.error("feeder run failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        return report
    }

    /// 处理同一时刻的一组事件。返回 false 表示这一组现在处理不了（画面还在写入、或被要求推迟），水位不前移。
    private func process(_ group: [PerceptionEvent], report: inout RunReport) async throws -> Bool {
        var batches: [CaptureBatch] = []
        // 这一组里重新识别过的帧的画面（未脱敏，只在内存里，写完这一组就丢掉）。
        pendingImages.removeAll()
        defer { pendingImages.removeAll() }
        // 同一次截图的各块显示器共用单调时钟值，归为一个批次。
        var ticks: [UInt64: [PerceptionEvent]] = [:]
        var tickOrder: [UInt64] = []
        for event in group {
            switch event.kind {
            case .screenFrame:
                if ticks[event.monoTime] == nil { tickOrder.append(event.monoTime) }
                ticks[event.monoTime, default: []].append(event)
            case .focusChange:
                // 被排除应用的切换只有占位，没有应用信息：不产生感知数据。
                guard event.sensitivity == .normal, event.metadata.bundleId != nil || event.metadata.app != nil else { continue }
                batches.append(CaptureBatch(
                    id: Self.batchId(for: [event.id]), wallTime: event.wallTime, monoTime: event.monoTime,
                    trigger: CaptureTrigger(.appSwitch),
                    surfaces: [CapturedSurface(
                        id: event.id, scope: .app, appName: event.metadata.app, bundleId: event.metadata.bundleId,
                        windowTitle: event.metadata.windowTitle, isFocused: true
                    )]
                ))
            case .audioChunk, .interaction, .permissionChange:
                continue
            }
        }
        for mono in tickOrder {
            let frames = (ticks[mono] ?? []).sorted { ($0.metadata.displayId ?? 0) < ($1.metadata.displayId ?? 0) }
            guard let first = frames.first else { continue }
            if frames.allSatisfy({ $0.sensitivity == .skipped }) {
                batches.append(CaptureBatch(
                    id: Self.batchId(for: frames.map(\.id)), wallTime: first.wallTime, monoTime: mono,
                    trigger: CaptureTrigger(.timer), idleSeconds: first.metadata.idleSeconds,
                    skipReason: first.metadata.skipReason ?? "skipped"
                ))
                last.removeAll()
                continue
            }
            var surfaces: [CapturedSurface] = []
            for frame in frames where frame.sensitivity == .normal {
                guard let text = try await extract(frame, report: &report) else { return false }
                surfaces.append(CapturedSurface(
                    id: frame.id, scope: .display, displayId: frame.metadata.displayId,
                    appName: frame.metadata.app, bundleId: frame.metadata.bundleId, windowTitle: frame.metadata.windowTitle,
                    isFocused: frame.metadata.isOnFocusDisplay, text: text,
                    rawRef: frame.payloadRef.map { ref in frame.metadata.frameIndex.map { "\(ref)#\($0)" } ?? ref }
                ))
            }
            batches.append(CaptureBatch(
                id: Self.batchId(for: frames.map(\.id)), wallTime: first.wallTime, monoTime: mono,
                trigger: CaptureTrigger(first.metadata.trigger.flatMap(CaptureTrigger.Kind.init(rawValue:)) ?? .timer),
                idleSeconds: first.metadata.idleSeconds, surfaces: surfaces
            ))
        }
        for batch in batches.sorted(by: { $0.monoTime < $1.monoTime }) {
            try await deps.bridge.ingest(batch)
            report.batches += 1
            guard options.storesImages else { continue }
            for surface in batch.surfaces {
                guard let pending = pendingImages.removeValue(forKey: surface.id) else { continue }
                do {
                    switch try await deps.bridge.storeImage(jpeg: pending.jpeg, text: pending.text, observationId: surface.id.uuidString) {
                    case .stored, .reused: report.imagesStored += 1
                    case .withheld: report.imagesWithheld += 1
                    case .skipped: break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // 图像是附加的：文字已经写好，图像存不进去只记日志，不让这一组重来。
                    log.error("image not stored: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
        return true
    }

    /// 取得一帧的文字。返回 nil 表示现在取不到（画面还在写入，或被要求推迟）。
    private func extract(_ frame: PerceptionEvent, report: inout RunReport) async throws -> TextExtraction? {
        let display = frame.metadata.displayId ?? 0
        // 这一帧上一轮已经识别过，只是同一时刻的另一块显示器当时还读不到：直接用上一轮的结果，不重复识别。
        if let previous = last[display], previous.eventId == frame.id {
            return .fresh(previous.result)
        }
        if let previous = last[display], frame.metadata.duplicateOf == previous.eventId, previous.chain < options.maxReuseChain {
            last[display] = (frame.id, previous.result, previous.chain + 1)
            report.reused += 1
            return .reused(previous.result)
        }
        guard deps.shouldRun() else {
            report.deferred = true
            return nil
        }
        try Task.checkCancellation()
        switch await deps.reader.frame(for: frame, maxHeight: options.frameMaxHeight) {
        case .pending:
            report.stoppedAtPending = true
            return nil
        case .expired:
            last[display] = nil
            report.expired += 1
            return .skipped("expired")
        case .available(let jpeg):
            let started = deps.clock.monotonicNanoseconds()
            do {
                let result = try await deps.ocr.recognize(jpeg: jpeg)
                failedAttempts[frame.id] = nil
                last[display] = (frame.id, result, 0)
                if options.storesImages { pendingImages[frame.id] = (jpeg, result) }
                report.recognized += 1
                await throttle(since: started)
                return .fresh(result)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last[display] = nil
                let attempts = failedAttempts[frame.id, default: 0] + 1
                if attempts < options.recognitionRetries {
                    // 画面还在原始缓冲里：这一轮先停在这里，水位不动，下一轮重试。
                    failedAttempts[frame.id] = attempts
                    report.waitingToRetry = true
                    return nil
                }
                failedAttempts[frame.id] = nil
                report.failed += 1
                return .failed
            }
        }
    }

    /// 识别占用的时间不超过 `dutyCycle`：识别用了 t 秒，就再歇 t × (1 / dutyCycle − 1) 秒。
    private func throttle(since started: UInt64) async {
        guard options.dutyCycle < 1, options.dutyCycle > 0 else { return }
        let elapsed = Double(deps.clock.monotonicNanoseconds() &- started) / 1_000_000_000
        let rest = min(elapsed * (1 / options.dutyCycle - 1), 30)
        if rest > 0.001 { try? await Task.sleep(for: .seconds(rest)) }
    }

    /// 旧数据没有批次标识：由同一次截图的事件 id 推出一个确定的值，重复处理同一批事件时得到同一个标识（写入因此幂等）。
    static func batchId(for eventIds: [UUID]) -> UUID {
        let joined = eventIds.map(\.uuidString).sorted().joined(separator: ",")
        var bytes = Array(SHA256.hash(data: Data(("amai.capture:" + joined).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
