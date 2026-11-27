import AmaiCore
import AmaiStore
import Foundation
@testable import AmaiBridge

/// 2026-10-19T03:00:00Z
let base = Date(timeIntervalSince1970: 1_792_378_800)
func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

func frame(
    _ t: TimeInterval, app: String = "Xcode", bundle: String = "com.apple.dt.Xcode",
    duplicateOf: UUID? = nil, index: Int = 0, segment: String = "2026-10-19/seg_d1.mp4",
    display: UInt32 = 1, focus: UInt32? = nil
) -> PerceptionEvent {
    PerceptionEvent(
        wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, source: .screen, kind: .screenFrame, payloadRef: segment,
        metadata: PerceptionMetadata(
            app: app, bundleId: bundle, displayId: display, focusDisplayId: focus, idleSeconds: 2,
            duplicateOf: duplicateOf, frameIndex: index
        )
    )
}

func skipped(_ t: TimeInterval, reason: String = "secureInput") -> PerceptionEvent {
    PerceptionEvent(
        wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, source: .screen, kind: .screenFrame, payloadRef: nil,
        metadata: PerceptionMetadata(idleSeconds: 1, skipReason: reason), sensitivity: .skipped
    )
}

func focusChange(_ t: TimeInterval, app: String?, bundle: String?) -> PerceptionEvent {
    PerceptionEvent(
        wallTime: at(t), monoTime: UInt64(t * 1e9) + 5, source: .interaction, kind: .focusChange, payloadRef: nil,
        metadata: PerceptionMetadata(app: app, bundleId: bundle),
        sensitivity: app == nil && bundle == nil ? .skipped : .normal
    )
}

final class TestClock: AmaiClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { lock.withLock { date } }
    func monotonicNanoseconds() -> UInt64 { 1 }
    func set(_ d: Date) { lock.withLock { date = d } }
}

final class FakeReader: PerceptionReading, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PerceptionEvent]
    /// 按分段名给出可用性；没有列出的分段可读。
    private var availability: [String: FrameAvailability] = [:]
    private var requests = 0

    init(events: [PerceptionEvent]) { stored = events }

    var frameRequests: Int { lock.withLock { requests } }
    func setAvailability(_ value: FrameAvailability, segment: String) { lock.withLock { availability[segment] = value } }
    func append(_ events: [PerceptionEvent]) { lock.withLock { stored += events } }
    func remove(from start: Date, to end: Date) { lock.withLock { stored.removeAll { $0.wallTime >= start && $0.wallTime <= end } } }

    func events(after: Date, until: Date) async throws -> [PerceptionEvent] {
        lock.withLock { stored.filter { $0.wallTime > after && $0.wallTime <= until }.sorted { $0.wallTime < $1.wallTime } }
    }

    func frame(payloadRef: String, frameIndex: Int, maxHeight: Int) async -> FrameAvailability {
        lock.withLock {
            requests += 1
            // 用帧号当图像内容，识别器据此返回不同的文字。
            return availability[payloadRef] ?? .available(Data("\(payloadRef)#\(frameIndex)".utf8))
        }
    }
}

/// 识别结果由"图像内容"（测试里是 `分段#帧号`）决定；可以指定某些帧的文字，或让识别失败。
final class FakeOCR: TextRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String: String] = [:]
    private var failing = false
    private var count = 0
    var defaultText = "ScreenFrameSource.swift\nfunc captureFrame"
    /// 为 false 时识别结果不带坐标。
    var boxes = true

    var calls: Int { lock.withLock { count } }
    func setText(_ text: String, segment: String = "2026-10-19/seg_d1.mp4", index: Int) { lock.withLock { texts["\(segment)#\(index)"] = text } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }

    func recognize(jpeg: Data) async throws -> OCRResult {
        let (text, fail) = lock.withLock { () -> (String, Bool) in
            count += 1
            return (texts[String(decoding: jpeg, as: UTF8.self)] ?? defaultText, failing)
        }
        if fail { throw CocoaError(.featureUnsupported) }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return OCRResult(lines: lines.enumerated().map { i, line in
            OCRLine(text: String(line), confidence: 0.9, box: boxes ? OCRBox(x: 0.1, y: 0.05 * Double(i), width: 0.5, height: 0.03) : nil)
        })
    }
}

/// 遇到指定内容时抛错的脱敏器：模拟脱敏失败。
struct FailingRedactor: TextRedacting {
    let version = 7
    var failOn: String

    func redact(_ text: String) throws -> (text: String, count: Int) {
        if text.contains(failOn) { throw CocoaError(.coderInvalidValue) }
        return SecretRedactor.redact(text)
    }
}

func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("amai-bridge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func allHits(_ store: AmaiDatabase, keywords: String? = nil) async throws -> [ObservationHit] {
    var query = ObservationQuery()
    query.keywords = keywords
    query.limit = 500
    return try await store.searchObservations(query, as: .owner)
}

struct Harness {
    let store: AmaiDatabase
    let reader: FakeReader
    let ocr = FakeOCR()
    let clock: TestClock
    let bridge: ObservationBridge
    let feeder: LegacySpoolFeeder
    let gate = Gate()

    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = true
        var isOpen: Bool { lock.withLock { allowed } }
        func set(_ value: Bool) { lock.withLock { allowed = value } }
    }

    init(events: [PerceptionEvent], now: TimeInterval = 3600, store: AmaiDatabase? = nil, configure: (inout LegacySpoolFeeder.Options) -> Void = { _ in }) throws {
        self.store = try store ?? AmaiDatabase.inMemory()
        reader = FakeReader(events: events)
        clock = TestClock(at(now))
        bridge = ObservationBridge(store: self.store, origin: LegacySpoolFeeder.origin)
        var options = LegacySpoolFeeder.Options()
        options.dutyCycle = 1
        configure(&options)
        let gate = gate
        feeder = LegacySpoolFeeder(
            dependencies: .init(reader: reader, ocr: ocr, bridge: bridge, store: self.store, clock: clock, shouldRun: { gate.isOpen }),
            options: options
        )
    }
}
