import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

/// 运行循环的测试：虚拟时钟 + 节拍模型的计数源，直接驱动 `step()`。
@Suite("CaptureTriggerLoop")
struct TriggerLoopTests {
    private struct Rig {
        let clock = TriggerClock()
        let counters: BeatCounterSource
        let power = TriggerFakePower()
        let blocker = TriggerFakeBlocker()
        let collector = RequestCollector()
        let loop: CaptureTriggerLoop

        init(_ config: CaptureTriggerConfiguration = .default) throws {
            counters = BeatCounterSource(clock: clock)
            let collector = self.collector
            loop = try CaptureTriggerLoop(
                configuration: config,
                dependencies: .init(counters: counters, power: power, blocker: blocker, clock: clock),
                onRequest: { await collector.handle($0) }
            )
        }

        /// 从 `from` 到 `to`（含）每 `every` 毫秒迭代一次，每个请求都等采集器处理完。返回 (时刻毫秒, 请求)。
        @discardableResult
        func run(from: Int, to: Int, every: Int = 100) async -> [(at: Int, request: CaptureRequest)] {
            var found: [(Int, CaptureRequest)] = []
            for at in stride(from: from, through: to, by: every) {
                clock.set(ms: at)
                if let request = await loop.step() {
                    found.append((at, request))
                    await loop.waitForCapture()
                }
            }
            return found
        }
    }

    // MARK: - 端到端

    @Test("typing then a pause: one typingPause capture, with the delay the counter beat implies")
    func typingPause() async throws {
        let rig = try Rig()
        rig.counters.add(.key, from: 2_000, to: 5_020, every: 120)
        let found = await rig.run(from: 0, to: 18_000)

        // 启动后的定时采集；输入期间没有采集；最后一次按键（4_880）在 5000 的节拍上可见，1500 ms 后触发。
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer), CaptureTrigger(.typingPause), CaptureTrigger(.timer)])
        #expect(found.map(\.at) == [800, 6_500, 16_500])
        #expect(await rig.collector.kinds == [.timer, .typingPause, .timer])
        let stats = await rig.loop.stats
        #expect(stats.signals == [.typingPause: 1])
        #expect(stats.counterReads == 181)
        #expect(stats.scheduler.totalRequests == 3)
    }

    @Test("a click becomes a capture request carrying the mouse location at discovery")
    func click() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 1_000)
        rig.counters.moveMouse(to: CGPoint(x: 700, y: 300))
        rig.counters.add(.rightClick, at: 3_200)
        let found = await rig.run(from: 1_100, to: 5_000)
        // 3200 的点击在 3500 的节拍上可见，再等 300 ms。
        #expect(found.map(\.at) == [3_800])
        #expect(found.first?.request.trigger == CaptureTrigger(.click))
        #expect(found.first?.request.pointerEvents == [.init(kind: .click, location: CGPoint(x: 700, y: 300), monoTime: ms(3_500))])
    }

    @Test("app activation and focused-window changes are scheduled with the settle delay and merged")
    func switches() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000, every: 50)
        await rig.loop.focusedWindowChanged(windowId: 1, pid: 100)

        rig.clock.set(ms: 3_000)
        await rig.loop.appActivated(pid: 200)
        rig.clock.set(ms: 3_100)
        await rig.loop.focusedWindowChanged(windowId: 7, pid: 200)
        var found = await rig.run(from: 3_100, to: 5_000, every: 50)
        #expect(found.map(\.at) == [3_750])
        #expect(found.first?.request.trigger == CaptureTrigger(.appSwitch))

        rig.clock.set(ms: 6_000)
        await rig.loop.focusedWindowChanged(windowId: 8, pid: 200)
        rig.counters.add(.leftClick, at: 5_900)
        found = await rig.run(from: 6_000, to: 8_000, every: 50)
        #expect(found.map(\.at) == [6_750])
        #expect(found.first?.request.trigger == CaptureTrigger(.windowFocus, detail: "+click"))
        #expect(await rig.loop.stats.signals == [.appSwitch: 1, .windowFocus: 1, .click: 1])
    }

    // MARK: - 用户暂停

    @Test("user pause: no polling, no captures; nothing from the paused period is replayed after resume")
    func userPause() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000)
        #expect(await rig.loop.mode == .events)

        rig.clock.set(ms: 2_050)
        await rig.loop.setUserPaused(true)
        #expect(await rig.loop.mode == .inactive)
        let readsAtPause = rig.counters.readCount

        // 暂停期间：点击、输入、滚动、应用与窗口切换都发生了。
        rig.counters.add(.leftClick, from: 3_000, to: 15_000, every: 1_000)
        rig.counters.add(.key, from: 3_000, to: 15_000, every: 100)
        rig.counters.add(.scroll, from: 16_000, to: 18_000, every: 20)
        rig.clock.set(ms: 5_000)
        await rig.loop.appActivated(pid: 300)
        await rig.loop.focusedWindowChanged(windowId: 3, pid: 300)
        let whilePaused = await rig.run(from: 2_100, to: 20_000)
        #expect(whilePaused.isEmpty)
        #expect(rig.counters.readCount == readsAtPause)

        rig.clock.set(ms: 20_050)
        await rig.loop.setUserPaused(false)
        let afterResume = await rig.run(from: 20_100, to: 32_000)
        // 恢复后只有定时采集：稳定后一次，再过一个间隔一次。暂停期间的信号没有出现在任何请求里。
        #expect(afterResume.map(\.request.trigger) == [CaptureTrigger(.timer), CaptureTrigger(.timer)])
        #expect(afterResume.map(\.at) == [20_900, 30_900])
        #expect(afterResume.allSatisfy { $0.request.pointerEvents.isEmpty })
        #expect(await rig.loop.stats.signals.isEmpty)

        // 恢复之后的新输入照常触发。
        rig.counters.add(.leftClick, at: 33_000)
        let later = await rig.run(from: 32_100, to: 35_000)
        #expect(later.map(\.request.trigger.kind) == [.click])
    }

    // MARK: - 系统状态与电源档位

    @Test("while the system blocks capture (lock, sleep) counters are not read and nothing is replayed afterwards")
    func systemBlocked() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000)
        rig.blocker.set(true)
        let reads = rig.counters.readCount
        rig.counters.add(.key, from: 3_000, to: 6_000, every: 100)
        rig.counters.add(.leftClick, at: 7_000)
        #expect(await rig.run(from: 2_100, to: 40_000).isEmpty)
        #expect(await rig.loop.mode == .suspended)
        #expect(rig.counters.readCount == reads)

        rig.blocker.set(false)
        let found = await rig.run(from: 40_100, to: 45_000)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer)])
        #expect(found.first?.at == 40_900)
        #expect(await rig.loop.mode == .events)
        #expect(await rig.loop.stats.signals.isEmpty)
    }

    @Test("saver profile: counters are not read; only the stretched timer fallback remains")
    func saver() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000)
        rig.power.set(.saver)
        let reads = rig.counters.readCount
        rig.counters.add(.leftClick, from: 3_000, to: 60_000, every: 500)
        rig.clock.set(ms: 3_000)
        await rig.loop.appActivated(pid: 300)
        let found = await rig.run(from: 2_100, to: 65_000)
        #expect(await rig.loop.mode == .timerOnly)
        #expect(rig.counters.readCount == reads)
        // 上一次采集在 800；省电档间隔 ×3。
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer), CaptureTrigger(.timer)])
        #expect(found.map(\.at) == [30_800, 60_800])

        // 回到正常档位：省电期间的点击不补发，新的点击照常触发。
        rig.power.set(.performance)
        rig.counters.add(.leftClick, at: 67_200)
        let back = await rig.run(from: 65_100, to: 69_000)
        #expect(back.map(\.request.trigger) == [CaptureTrigger(.click)])
        #expect(back.first?.at == 67_800)
        #expect(await rig.loop.stats.signals == [.click: 1])
    }

    @Test("paused profile: nothing is captured; leaving it starts from a fresh timer capture")
    func pausedProfile() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000)
        rig.power.set(.paused)
        rig.counters.add(.leftClick, from: 3_000, to: 60_000, every: 500)
        #expect(await rig.run(from: 2_100, to: 90_000).isEmpty)
        #expect(await rig.loop.mode == .suspended)

        rig.power.set(.balanced)
        let found = await rig.run(from: 90_100, to: 95_000)
        #expect(found.map(\.request.trigger) == [CaptureTrigger(.timer)])
    }

    @Test("mode changes are reported in order, so the capturer can wrap up when capture is suspended")
    func modeChanges() async throws {
        actor Modes {
            var seen: [CaptureTriggerMode] = []
            func add(_ mode: CaptureTriggerMode) { seen.append(mode) }
        }
        let modes = Modes()
        let clock = TriggerClock()
        let power = TriggerFakePower()
        let blocker = TriggerFakeBlocker()
        let loop = try CaptureTriggerLoop(
            configuration: .default,
            dependencies: .init(counters: BeatCounterSource(clock: clock), power: power, blocker: blocker, clock: clock),
            onRequest: { _ in },
            onModeChange: { await modes.add($0) }
        )
        await loop.step()
        blocker.set(true)
        await loop.step()
        await loop.step()
        blocker.set(false)
        power.set(.saver)
        await loop.step()
        power.set(.paused)
        await loop.step()
        power.set(.balanced)
        await loop.step()
        await loop.setUserPaused(true)
        await loop.setUserPaused(false)
        await loop.step()
        await loop.stop()
        await loop.waitForCapture()
        #expect(await modes.seen == [.events, .suspended, .timerOnly, .suspended, .events, .inactive, .events, .inactive])
    }

    // MARK: - 采集进行中

    @Test("while a capture is in flight no further request is sent; signals merge into the next one")
    func captureInFlight() async throws {
        let rig = try Rig()
        await rig.run(from: 0, to: 2_000)
        await rig.collector.hold()

        rig.counters.add(.leftClick, at: 2_900)
        rig.clock.set(ms: 3_000)
        #expect(await rig.loop.step() == nil)
        rig.clock.set(ms: 3_300)
        #expect(await rig.loop.step()?.trigger == CaptureTrigger(.click))
        #expect(await rig.loop.isCaptureInFlight)

        // 采集器卡住期间：又有应用切换、滚动，兜底间隔也过了。
        rig.clock.set(ms: 4_000)
        await rig.loop.appActivated(pid: 500)
        rig.counters.add(.scroll, from: 4_000, to: 4_400, every: 20)
        for at in stride(from: 4_100, through: 20_000, by: 100) {
            rig.clock.set(ms: at)
            #expect(await rig.loop.step() == nil)
        }
        await rig.collector.waitForRequests(2)
        #expect(await rig.collector.requests.count == 2)

        await rig.collector.release()
        await rig.loop.waitForCapture()
        #expect(await !rig.loop.isCaptureInFlight)
        rig.clock.set(ms: 20_100)
        let merged = await rig.loop.step()
        #expect(merged?.trigger == CaptureTrigger(.appSwitch, detail: "+scrollStop"))
        #expect(merged?.pointerEvents.map(\.kind) == [.scrollStop])
        await rig.loop.waitForCapture()
        #expect(await rig.collector.requests.count == 3)
    }

    @Test("a capture that never returns is reported once and keeps the loop quiet")
    func stalledCapture() async throws {
        let rig = try Rig()
        await rig.collector.hold()
        rig.clock.set(ms: 0)
        await rig.loop.step()
        rig.clock.set(ms: 800)
        #expect(await rig.loop.step() != nil)
        for at in stride(from: 1_000, through: 120_000, by: 1_000) {
            rig.clock.set(ms: at)
            #expect(await rig.loop.step() == nil)
        }
        #expect(await rig.loop.stats.stalledCaptures == 1)
        await rig.collector.release()
        await rig.loop.waitForCapture()
    }

    // MARK: - 配置

    @Test("invalid configuration is rejected at construction and on update")
    func configuration() async throws {
        var bad = CaptureTriggerConfiguration.default
        bad.detector.scrollStop = 0.2
        #expect(throws: CaptureTriggerConfiguration.ValidationError.quietThresholdTooShort(0.2)) {
            _ = try CaptureTriggerLoop(
                configuration: bad,
                dependencies: .init(
                    counters: BeatCounterSource(clock: TriggerClock()), power: TriggerFakePower(), blocker: TriggerFakeBlocker()
                ),
                onRequest: { _ in }
            )
        }
        let rig = try Rig()
        await #expect(throws: CaptureTriggerConfiguration.ValidationError.quietThresholdTooShort(0.2)) {
            try await rig.loop.updateConfiguration(bad)
        }

        // 更新后的参数立即生效：兜底间隔改成 5 秒。
        var faster = CaptureTriggerConfiguration.default
        faster.scheduler.fallbackInterval = 5
        try await rig.loop.updateConfiguration(faster)
        let found = await rig.run(from: 0, to: 11_000)
        #expect(found.map(\.at) == [800, 5_800, 10_800])
    }

    // MARK: - 真实循环

    @Test("start / pause / resume / stop drive the real loop: polling stops while paused or stopped")
    func realLoop() async throws {
        // 真实时钟、真实睡眠，只验证循环在转与不转；数值留足余量。
        let counters = BeatCounterSource(clock: TriggerClock())
        let collector = RequestCollector()
        var config = CaptureTriggerConfiguration.default
        config.pollInterval = 0.05
        config.scheduler.switchSettleDelay = 0.1
        let loop = try CaptureTriggerLoop(
            configuration: config,
            dependencies: .init(counters: counters, power: TriggerFakePower(), blocker: TriggerFakeBlocker()),
            onRequest: { await collector.handle($0) }
        )

        // "最终会发生"的事按条件等待，不按固定的睡眠时长断言：整套测试并行运行、机器很忙时，
        // 600 毫秒内循环可能还没被调度到，那不是产品的问题。"不应发生"的事（暂停后不再读计数）仍然用固定时长观察。
        func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
            for _ in 0..<200 {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        await loop.start()
        #expect(await loop.isRunning)
        // 启动后的第一次定时采集发出。
        #expect(await eventually { counters.readCount >= 3 })
        #expect(await eventually { await collector.kinds == [.timer] })

        await loop.setUserPaused(true)
        #expect(await !loop.isRunning)
        try await Task.sleep(for: .milliseconds(150))
        let paused = counters.readCount
        try await Task.sleep(for: .milliseconds(400))
        #expect(counters.readCount == paused)
        #expect(await loop.mode == .inactive)

        await loop.setUserPaused(false)
        #expect(await loop.isRunning)
        #expect(await eventually { counters.readCount > paused })
        #expect(await eventually { await collector.kinds == [.timer, .timer] })

        await loop.stop()
        #expect(await !loop.isRunning)
        try await Task.sleep(for: .milliseconds(150))
        let stopped = counters.readCount
        try await Task.sleep(for: .milliseconds(400))
        #expect(counters.readCount == stopped)
        #expect(await loop.mode == .inactive)
    }
}
