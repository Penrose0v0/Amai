import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

@Suite("CaptureScheduler")
struct CaptureSchedulerTests {
    /// 激活并消耗掉启动后的第一次定时采集，返回一个"上一次采集在 750 ms"的调度器。
    private func started(_ config: CaptureScheduler.Configuration = .default) -> CaptureScheduler {
        var scheduler = CaptureScheduler(configuration: config)
        scheduler.activate(at: 0)
        let first = scheduler.poll(at: ms(750), profile: .performance)
        precondition(first?.trigger.kind == .timer)
        return scheduler
    }

    /// 每 `step` 毫秒轮询一次，返回 (时刻毫秒, 请求)。
    private func drain(
        _ scheduler: inout CaptureScheduler, from: Int, to: Int, step: Int = 50, profile: PowerProfile = .performance
    ) -> [(at: Int, request: CaptureRequest)] {
        var found: [(Int, CaptureRequest)] = []
        for at in stride(from: from, through: to, by: step) {
            if let request = scheduler.poll(at: ms(at), profile: profile) { found.append((at, request)) }
        }
        return found
    }

    // MARK: - 启停与定时兜底

    @Test("nothing happens before activation; signals are dropped")
    func inactive() {
        var scheduler = CaptureScheduler()
        scheduler.submit(TriggerSignal(.click, at: ms(100), location: .zero), profile: .performance)
        #expect(scheduler.poll(at: ms(60_000), profile: .performance) == nil)
        #expect(scheduler.nextDeadline(profile: .performance) == nil)
        #expect(!scheduler.hasPending)
        #expect(scheduler.stats.droppedInactive == 1)
    }

    @Test("after activation the first capture is a timer capture once the screen has settled")
    func initialCapture() {
        var scheduler = CaptureScheduler()
        scheduler.activate(at: ms(5_000))
        #expect(scheduler.nextDeadline(profile: .performance) == ms(5_750))
        #expect(scheduler.poll(at: ms(5_700), profile: .performance) == nil)
        let request = scheduler.poll(at: ms(5_750), profile: .performance)
        #expect(request == CaptureRequest(trigger: CaptureTrigger(.timer), monoTime: ms(5_750)))
    }

    @Test("timer fallback: with no signals, one capture per configured interval")
    func timerFallback() {
        var scheduler = started()
        let found = drain(&scheduler, from: 800, to: 35_000)
        #expect(found.map(\.at) == [10_750, 20_750, 30_750])
        #expect(found.allSatisfy { $0.request.trigger == CaptureTrigger(.timer) })
    }

    @Test("timer fallback follows the configured screenshot interval")
    func timerFallbackConfigured() {
        var config = CaptureScheduler.Configuration.default
        config.fallbackInterval = 30
        var scheduler = started(config)
        #expect(drain(&scheduler, from: 800, to: 65_000).map(\.at) == [30_750, 60_750])
        #expect(CaptureTriggerConfiguration(screen: ScreenCaptureConfiguration(interval: 20, targetHeight: 720, encodeQuality: 0.5))
            .scheduler.fallbackInterval == 20)
    }

    @Test("the timer counts from the last capture of any kind, not from the last timer capture")
    func timerCountsFromLastCapture() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(8_000), location: .zero), profile: .performance)
        let found = drain(&scheduler, from: 8_000, to: 25_000)
        #expect(found.map(\.request.trigger.kind) == [.click, .timer])
        #expect(found.map(\.at) == [8_300, 18_300])
    }

    // MARK: - 稳定等待

    @Test("a click is captured after the click settle delay and carries its location")
    func click() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: CGPoint(x: 5, y: 6)), profile: .performance)
        #expect(scheduler.nextDeadline(profile: .performance) == ms(3_300))
        #expect(scheduler.poll(at: ms(3_250), profile: .performance) == nil)
        let request = scheduler.poll(at: ms(3_300), profile: .performance)
        #expect(request?.trigger == CaptureTrigger(.click))
        #expect(request?.pointerEvents == [.init(kind: .click, location: CGPoint(x: 5, y: 6), monoTime: ms(3_000))])
        #expect(!scheduler.hasPending)
    }

    @Test("app and window switches wait for the switch animation", arguments: [CaptureTrigger.Kind.appSwitch, .windowFocus])
    func switchSettle(kind: CaptureTrigger.Kind) {
        var scheduler = started()
        scheduler.submit(TriggerSignal(kind, at: ms(3_000)), profile: .performance)
        let found = drain(&scheduler, from: 3_000, to: 5_000)
        #expect(found.map(\.at) == [3_750])
        #expect(found.first?.request.trigger == CaptureTrigger(kind))
    }

    @Test("repeated switches restart the settle wait, up to the cap")
    func settleDebounce() {
        var scheduler = started()
        var found: [(at: Int, request: CaptureRequest)] = []
        // 每 400 ms 切一次应用（3000、3400 … 5800）：不加上限就会一直等到最后一次切换之后。
        for at in stride(from: 3_000, through: 8_000, by: 50) {
            if at <= 5_800, (at - 3_000) % 400 == 0 {
                scheduler.submit(TriggerSignal(.appSwitch, at: ms(at)), profile: .performance)
            }
            if let request = scheduler.poll(at: ms(at), profile: .performance) { found.append((at, request)) }
        }
        // 第一个窗口在它的第一个信号之后 2 秒（上限）到期；5400 与 5800 的切换开新窗口，5800 + 750 到期。
        #expect(found.map(\.at) == [5_000, 6_550])
        #expect(found.allSatisfy { $0.request.trigger == CaptureTrigger(.appSwitch) })
    }

    @Test("two switches close together are one capture, settled after the second")
    func settleRestart() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(3_000)), profile: .performance)
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(3_500)), profile: .performance)
        #expect(drain(&scheduler, from: 3_000, to: 6_000).map(\.at) == [4_250])
    }

    @Test("the timer fallback does not cut a settle wait short")
    func fallbackRespectsSettle() {
        var scheduler = started()
        // 兜底在 10750 到期；10700 时发生了应用切换。
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(10_700)), profile: .performance)
        let found = drain(&scheduler, from: 10_700, to: 12_000)
        #expect(found.map(\.at) == [11_450])
        #expect(found.first?.request.trigger == CaptureTrigger(.appSwitch))
    }

    // MARK: - 合并

    @Test("signals inside one waiting window become one capture with the highest-priority reason")
    func merge() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.typingPause, at: ms(3_000)), profile: .performance)
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(3_050)), profile: .performance)
        scheduler.submit(TriggerSignal(.click, at: ms(3_200), location: CGPoint(x: 1, y: 2)), profile: .performance)
        scheduler.submit(TriggerSignal(.scrollStop, at: ms(3_400), location: CGPoint(x: 3, y: 4)), profile: .performance)
        scheduler.submit(TriggerSignal(.windowFocus, at: ms(3_450)), profile: .performance)

        let found = drain(&scheduler, from: 3_000, to: 9_000)
        #expect(found.count == 1)
        // 最后一个切换信号在 3450，稳定等待到 4200。
        #expect(found.first?.at == 4_200)
        #expect(found.first?.request.trigger == CaptureTrigger(.appSwitch, detail: "+windowFocus +click +scrollStop +typingPause"))
        #expect(found.first?.request.pointerEvents.map(\.kind) == [.click, .scrollStop])
        #expect(scheduler.stats.received == 5)
        #expect(scheduler.stats.merged == 4)
        #expect(scheduler.stats.requests[.appSwitch] == 1)
    }

    @Test("priority: appSwitch > windowFocus > click > scrollStop > typingPause > timer")
    func priorityOrder() {
        let order: [CaptureTrigger.Kind] = [.appSwitch, .windowFocus, .click, .scrollStop, .typingPause, .timer]
        for (higher, lower) in zip(order, order.dropFirst()) {
            #expect(CaptureScheduler.priority(higher) > CaptureScheduler.priority(lower))
        }
        // 每一对相邻原因合并后都留下靠前的那个。
        for (higher, lower) in zip(order, order.dropFirst()) where lower != .timer {
            var scheduler = started()
            scheduler.submit(TriggerSignal(lower, at: ms(5_000)), profile: .performance)
            scheduler.submit(TriggerSignal(higher, at: ms(5_000)), profile: .performance)
            let found = drain(&scheduler, from: 5_000, to: 8_000)
            #expect(found.count == 1)
            #expect(found.first?.request.trigger == CaptureTrigger(higher, detail: "+\(lower.rawValue)"))
        }
    }

    @Test("the same reason arriving twice is listed once")
    func duplicateReasons() {
        var scheduler = started()
        for at in [3_000, 3_100, 3_200] {
            scheduler.submit(TriggerSignal(.click, at: ms(at), location: CGPoint(x: at, y: 0)), profile: .performance)
        }
        let found = drain(&scheduler, from: 3_000, to: 5_000)
        #expect(found.count == 1)
        #expect(found.first?.request.trigger == CaptureTrigger(.click))
        #expect(found.first?.request.pointerEvents.count == 3)
    }

    @Test("a sustained fallback signal keeps its detail; a later real pause in the same window replaces it")
    func sustainedDetail() {
        var scheduler = started()
        scheduler.submit(
            TriggerSignal(.typingPause, at: ms(12_000), detail: TriggerDetector.sustainedDetail), profile: .performance
        )
        #expect(scheduler.poll(at: ms(12_000), profile: .performance)?.trigger == CaptureTrigger(.typingPause, detail: "sustained"))

        scheduler.submit(TriggerSignal(.scrollStop, at: ms(12_100), detail: "sustained"), profile: .performance)
        scheduler.submit(TriggerSignal(.typingPause, at: ms(12_200), detail: "sustained"), profile: .performance)
        scheduler.submit(TriggerSignal(.scrollStop, at: ms(12_900)), profile: .performance)
        let found = drain(&scheduler, from: 12_100, to: 15_000)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.scrollStop, detail: "+typingPause")])
    }

    // MARK: - 间隔

    @Test("two captures are never closer than the minimum interval")
    func minInterval() {
        var config = CaptureScheduler.Configuration.default
        config.clickSettleDelay = 0
        var scheduler = started(config)
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: .zero), profile: .performance)
        #expect(scheduler.poll(at: ms(3_000), profile: .performance) != nil)
        scheduler.submit(TriggerSignal(.click, at: ms(3_050), location: .zero), profile: .performance)
        #expect(scheduler.poll(at: ms(3_050), profile: .performance) == nil)
        #expect(scheduler.poll(at: ms(3_199), profile: .performance) == nil)
        #expect(scheduler.nextDeadline(profile: .performance) == ms(3_200))
        #expect(scheduler.poll(at: ms(3_200), profile: .performance)?.trigger.kind == .click)
    }

    @Test("soft triggers alone wait for the soft minimum since the last capture; they are delayed, not dropped",
          arguments: [CaptureTrigger.Kind.typingPause, .scrollStop])
    func softMinInterval(kind: CaptureTrigger.Kind) {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: .zero), profile: .performance)
        #expect(scheduler.poll(at: ms(3_300), profile: .performance) != nil)
        // 采集之后 400 ms 就判定出停顿。
        scheduler.submit(TriggerSignal(kind, at: ms(3_700)), profile: .performance)
        let found = drain(&scheduler, from: 3_700, to: 6_000)
        #expect(found.map(\.at) == [4_800])
        #expect(found.first?.request.trigger.kind == kind)
    }

    @Test("a soft trigger long after the last capture is not delayed")
    func softTriggerWhenIdle() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.typingPause, at: ms(6_000)), profile: .performance)
        #expect(scheduler.poll(at: ms(6_000), profile: .performance)?.trigger == CaptureTrigger(.typingPause))
    }

    @Test("a hard trigger in the window lifts the soft minimum")
    func softMinLiftedByHardTrigger() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: .zero), profile: .performance)
        #expect(scheduler.poll(at: ms(3_300), profile: .performance) != nil)
        scheduler.submit(TriggerSignal(.typingPause, at: ms(3_400)), profile: .performance)
        scheduler.submit(TriggerSignal(.click, at: ms(3_500), location: .zero), profile: .performance)
        let found = drain(&scheduler, from: 3_500, to: 6_000)
        #expect(found.map(\.at) == [3_800])
        #expect(found.first?.request.trigger == CaptureTrigger(.click, detail: "+typingPause"))
    }

    // MARK: - 每分钟上限

    @Test("event captures are capped per sliding minute; the excess is delayed and merged")
    func rateLimit() {
        var config = CaptureScheduler.Configuration.default
        config.maxPerMinute = 5
        // 把兜底拉到 60 秒，单看事件触发的上限。
        config.fallbackInterval = 60
        var scheduler = started(config)

        var found: [(at: Int, request: CaptureRequest)] = []
        // 每秒点击一次，持续两分钟。
        for at in stride(from: 1_000, through: 121_000, by: 50) {
            if at % 1_000 == 0 {
                scheduler.submit(TriggerSignal(.click, at: ms(at), location: .zero), profile: .performance)
            }
            if let request = scheduler.poll(at: ms(at), profile: .performance) { found.append((at, request)) }
        }
        // 任意 60 秒窗口内不超过 5 次（含启动时那一次）。
        let times = [750] + found.map(\.at)
        for start in times {
            #expect(times.filter { $0 >= start && $0 < start + 60_000 }.count <= 5)
        }
        // 开头连续放行 4 次（加上启动那一次共 5 次），随后要等最早的一次滑出窗口。
        #expect(Array(found.map(\.at).prefix(5)) == [1_300, 2_300, 3_300, 4_300, 60_750])
        #expect(found.allSatisfy { $0.request.trigger.kind == .click })
        #expect(scheduler.stats.rateLimited > 0)
        // 被推迟的信号并成一次，不排队。
        #expect(found.count <= 11)
    }

    @Test("the timer fallback still runs when the cap is reached, and carries the waiting reasons")
    func rateLimitDoesNotBlockFallback() {
        var config = CaptureScheduler.Configuration.default
        config.maxPerMinute = 3
        var scheduler = started(config)
        var found: [(at: Int, request: CaptureRequest)] = []
        for at in stride(from: 1_000, through: 40_000, by: 50) {
            if at % 1_000 == 0, at <= 30_000 {
                scheduler.submit(TriggerSignal(.click, at: ms(at), location: .zero), profile: .performance)
            }
            if let request = scheduler.poll(at: ms(at), profile: .performance) { found.append((at, request)) }
        }
        // 启动 1 次 + 点击 2 次用完了上限；之后每满一个兜底间隔采一次，原因仍是等待中的点击。
        #expect(Array(found.map(\.at).prefix(4)) == [1_300, 2_300, 12_300, 22_300])
        #expect(found.prefix(4).allSatisfy { $0.request.trigger.kind == .click })
        // 相邻两次采集的间隔不超过兜底间隔。
        let times = found.map(\.at)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 - $0 <= 10_000 })
    }

    // MARK: - 有界

    @Test("pending signals do not pile up: a flood collapses into one capture with a bounded payload")
    func bounded() {
        var scheduler = started()
        for index in 0..<10_000 {
            let kind: CaptureTrigger.Kind = index % 2 == 0 ? .click : .scrollStop
            scheduler.submit(
                TriggerSignal(kind, at: ms(3_000) + UInt64(index), location: CGPoint(x: index, y: 0)), profile: .performance
            )
        }
        let found = drain(&scheduler, from: 3_000, to: 9_000)
        #expect(found.count == 1)
        #expect(found.first?.request.trigger == CaptureTrigger(.click, detail: "+scrollStop"))
        // 只留最近的 8 个位置。
        #expect(found.first?.request.pointerEvents.count == 8)
        #expect(found.first?.request.pointerEvents.last?.location == CGPoint(x: 9_999, y: 0))
        #expect(scheduler.stats.merged == 9_999)
    }

    // MARK: - 电源档位

    @Test("balanced behaves like performance")
    func balanced() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: .zero), profile: .balanced)
        let found = drain(&scheduler, from: 3_000, to: 14_000, profile: .balanced)
        #expect(found.map(\.request.trigger.kind) == [.click, .timer])
        #expect(found.map(\.at) == [3_300, 13_300])
    }

    @Test("saver keeps only the timer fallback, at three times the interval")
    func saver() {
        var scheduler = started()
        for at in stride(from: 1_000, through: 60_000, by: 1_000) {
            scheduler.submit(TriggerSignal(.click, at: ms(at), location: .zero), profile: .saver)
            scheduler.submit(TriggerSignal(.appSwitch, at: ms(at)), profile: .saver)
        }
        #expect(!scheduler.hasPending)
        #expect(scheduler.nextDeadline(profile: .saver) == ms(30_750))
        let found = drain(&scheduler, from: 800, to: 95_000, profile: .saver)
        #expect(found.map(\.at) == [30_750, 60_750, 90_750])
        #expect(found.allSatisfy { $0.request.trigger == CaptureTrigger(.timer) })
        #expect(scheduler.stats.droppedByProfile == 120)
    }

    @Test("dropping to saver discards a window that was already waiting")
    func saverDropsPending() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(3_000)), profile: .performance)
        #expect(scheduler.hasPending)
        let found = drain(&scheduler, from: 3_050, to: 31_000, profile: .saver)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer)])
        #expect(found.first?.at == 30_750)
    }

    @Test("paused profile: no captures at all, nothing replayed afterwards")
    func pausedProfile() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.click, at: ms(3_000), location: .zero), profile: .performance)
        // 点击还在等待时档位变成 paused。
        #expect(drain(&scheduler, from: 3_000, to: 120_000, step: 500, profile: .paused).isEmpty)
        #expect(scheduler.nextDeadline(profile: .paused) == nil)
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(60_000)), profile: .paused)
        #expect(!scheduler.hasPending)

        // 回到正常档位：按刚恢复处理，稳定后做一次定时采集，不带暂停前后的原因。
        let found = drain(&scheduler, from: 120_050, to: 125_000, profile: .performance)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer)])
        #expect(found.first?.at == 120_750)
    }

    // MARK: - 用户暂停

    @Test("deactivation drops the waiting window; signals while inactive are dropped; nothing is replayed on resume")
    func pauseAndResume() {
        var scheduler = started()
        scheduler.submit(TriggerSignal(.appSwitch, at: ms(3_000)), profile: .performance)
        scheduler.deactivate()
        #expect(!scheduler.hasPending)

        scheduler.submit(TriggerSignal(.click, at: ms(4_000), location: .zero), profile: .performance)
        scheduler.submit(TriggerSignal(.typingPause, at: ms(9_000)), profile: .performance)
        #expect(drain(&scheduler, from: 3_000, to: 300_000, step: 1_000).isEmpty)
        #expect(scheduler.stats.droppedInactive == 2)

        scheduler.activate(at: ms(300_000))
        let found = drain(&scheduler, from: 300_000, to: 312_000)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer), CaptureTrigger(.timer)])
        #expect(found.map(\.at) == [300_750, 310_750])
        #expect(found.allSatisfy { $0.request.pointerEvents.isEmpty })
    }

    // MARK: - nextDeadline 与配置

    @Test("nextDeadline is exactly when poll starts returning a request")
    func deadlineMatchesPoll() {
        let scenarios: [[TriggerSignal]] = [
            [],
            [TriggerSignal(.click, at: ms(1_000), location: .zero)],
            [TriggerSignal(.typingPause, at: ms(900))],
            [TriggerSignal(.appSwitch, at: ms(1_000)), TriggerSignal(.windowFocus, at: ms(1_600))],
            [TriggerSignal(.scrollStop, at: ms(10_700), location: .zero)],
            [TriggerSignal(.appSwitch, at: ms(10_700))],
        ]
        for signals in scenarios {
            var scheduler = started()
            for signal in signals { scheduler.submit(signal, profile: .performance) }
            guard let deadline = scheduler.nextDeadline(profile: .performance) else {
                Issue.record("no deadline")
                continue
            }
            var early = scheduler
            #expect(early.poll(at: deadline - 1, profile: .performance) == nil)
            #expect(scheduler.poll(at: deadline, profile: .performance) != nil)
        }
    }

    @Test("configuration is validated")
    func validation() {
        typealias E = CaptureScheduler.Configuration.ValidationError
        #expect(throws: Never.self) { try CaptureScheduler.Configuration.default.validate() }
        #expect(throws: Never.self) { try CaptureTriggerConfiguration.default.validate() }

        var config = CaptureScheduler.Configuration.default
        config.minInterval = 0
        #expect(throws: E.minIntervalNotPositive(0)) { try config.validate() }

        config = .default
        config.softMinInterval = 0.1
        #expect(throws: E.softMinIntervalBelowMinInterval(0.1)) { try config.validate() }

        config = .default
        config.switchSettleDelay = 5
        #expect(throws: E.settleDelayOutOfRange(5)) { try config.validate() }

        config = .default
        config.maxPerMinute = 0
        #expect(throws: E.maxPerMinuteNotPositive(0)) { try config.validate() }

        config = .default
        config.fallbackInterval = .infinity
        #expect(throws: E.fallbackIntervalOutOfRange(.infinity)) { try config.validate() }

        // 现有配置允许的每一个截图间隔都能用作兜底间隔。
        for interval in ScreenCaptureConfiguration.allowedIntervals {
            config = .default
            config.fallbackInterval = interval
            #expect(throws: Never.self) { try config.validate() }
        }

        var whole = CaptureTriggerConfiguration.default
        whole.pollInterval = 0.001
        #expect(throws: CaptureTriggerConfiguration.ValidationError.pollIntervalOutOfRange(0.001)) { try whole.validate() }
        whole = .default
        whole.detector.typingSustained = 1
        #expect(throws: CaptureTriggerConfiguration.ValidationError.sustainedNotAboveQuiet(1)) { try whole.validate() }
    }
}
