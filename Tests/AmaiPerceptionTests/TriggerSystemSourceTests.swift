import AmaiCore
import Foundation
import Testing
@testable import AmaiPerception

/// 系统实现的冒烟测试：不依赖用户输入，不注入事件，只确认能读、不崩溃、足够便宜。
@Suite("SystemEventCounterSource")
struct TriggerSystemSourceTests {
    @Test("reading the counters works without any permission and is cheap")
    func smoke() {
        let source = SystemEventCounterSource()
        let first = source.sample()
        let second = source.sample()
        // 两次读数之间用户可能正好有输入，所以只能断言"不倒退"（计数回绕的概率可以忽略）。
        #expect(second.keyDown >= first.keyDown)
        #expect(second.scrollWheel >= first.scrollWheel)
        #expect(second.leftMouseDown >= first.leftMouseDown)

        let rounds = 2_000
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<rounds { _ = source.sample() }
        let perRead = (DispatchTime.now().uptimeNanoseconds - start) / UInt64(rounds)
        // 每秒读 5 次，单次 1 ms 以内就远低于可测的开销；实测值见输出。
        #expect(perRead < 1_000_000)
        print("TRIGGER|sample ns/read=\(perRead) location=\(first.mouseLocation != nil ? "available" : "unavailable")")
    }

    @Test("the system source feeds the detector without producing signals on its first sample")
    func baselineFromSystem() {
        var detector = TriggerDetector()
        #expect(detector.ingest(SystemEventCounterSource().sample(), at: 0).isEmpty)
    }
}

/// 被动实测：系统计数源 + 检测器 + 调度器在这台机器上跑一段时间，只统计数量与开销。
/// 不注入任何事件，不读、不输出任何内容（没有键值、窗口标题、应用名、鼠标坐标）。默认不运行：
///
///     AMAI_TRIGGER_LIVE_SECONDS=150 swift test --build-system native --filter TriggerLive
///
/// 输出若干行 `TRIGGER|…`。电源档位固定为 performance、系统状态固定为"允许采集"，只测触发与调度本身。
@Suite(
    "Live trigger measurement", .serialized,
    .enabled(if: (ProcessInfo.processInfo.environment["AMAI_TRIGGER_LIVE_SECONDS"].flatMap(Double.init) ?? 0) > 0)
)
struct TriggerLiveMeasurement {
    private actor Tally {
        private(set) var requestTimes: [UInt64] = []
        private(set) var kinds: [CaptureTrigger.Kind: Int] = [:]
        private(set) var pointerEvents = 0
        private(set) var activations = 0

        func record(_ request: CaptureRequest) {
            requestTimes.append(request.monoTime)
            kinds[request.trigger.kind, default: 0] += 1
            pointerEvents += request.pointerEvents.count
        }

        func activation() { activations += 1 }
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return user + system
    }

    private static func describe(_ counts: [CaptureTrigger.Kind: Int]) -> String {
        CaptureTrigger.Kind.allCases.compactMap { kind in counts[kind].map { "\(kind.rawValue)=\($0)" } }
            .joined(separator: " ")
    }

    @Test("passive run")
    func passiveRun() async throws {
        let seconds = ProcessInfo.processInfo.environment["AMAI_TRIGGER_LIVE_SECONDS"].flatMap(Double.init) ?? 150
        let baselineSeconds = min(20, seconds / 4)

        // 先量测试进程自己空转的 CPU，作为对照。
        var cpu = Self.cpuSeconds()
        try await Task.sleep(for: .seconds(baselineSeconds))
        let idleCPU = Self.cpuSeconds() - cpu

        let tally = Tally()
        let clock = SystemClock()
        let loop = try CaptureTriggerLoop(
            configuration: .default,
            dependencies: .init(power: TriggerFakePower(.performance), blocker: TriggerFakeBlocker(), clock: clock),
            onRequest: { await tally.record($0) }
        )
        let observer = AppActivationObserver()
        await observer.start { pid in
            Task {
                await tally.activation()
                await loop.appActivated(pid: pid)
            }
        }

        let startedAt = clock.monotonicNanoseconds()
        cpu = Self.cpuSeconds()
        await loop.start()
        try await Task.sleep(for: .seconds(seconds))
        await loop.stop()
        let runCPU = Self.cpuSeconds() - cpu
        let elapsed = Double(clock.monotonicNanoseconds() - startedAt) / 1e9
        await observer.stop()

        let stats = await loop.stats
        let times = await tally.requestTimes
        var perMinute: [Int: Int] = [:]
        for time in times { perMinute[Int((time - startedAt) / 60_000_000_000), default: 0] += 1 }
        let minutes = (0...Int(elapsed / 60)).map { perMinute[$0, default: 0] }

        print("TRIGGER|elapsed=\(String(format: "%.1f", elapsed))s counterReads=\(stats.counterReads)")
        print("TRIGGER|signals \(Self.describe(stats.signals)) total=\(stats.signals.values.reduce(0, +))")
        print("TRIGGER|appActivations(notifications)=\(await tally.activations)")
        print("TRIGGER|requests \(Self.describe(await tally.kinds)) total=\(times.count) pointerEvents=\(await tally.pointerEvents)")
        print("TRIGGER|requestsPerMinute(by minute)=\(minutes) average=\(String(format: "%.1f", Double(times.count) / elapsed * 60))")
        print("TRIGGER|scheduler received=\(stats.scheduler.received) merged=\(stats.scheduler.merged) rateLimited=\(stats.scheduler.rateLimited) droppedInactive=\(stats.scheduler.droppedInactive)")
        print("TRIGGER|cpu run=\(String(format: "%.4f", runCPU))s over \(String(format: "%.1f", elapsed))s = \(String(format: "%.4f", runCPU / elapsed * 100))% of one core")
        print("TRIGGER|cpu idle-baseline=\(String(format: "%.4f", idleCPU))s over \(baselineSeconds)s = \(String(format: "%.4f", idleCPU / baselineSeconds * 100))% of one core")

        #expect(stats.counterReads > 0)
        #expect(stats.stalledCaptures == 0)
    }
}
