import Foundation

/// 由场景驱动的采集。`ScenarioDriver` 按同样的规则推进每一种实现，它们因此在同样的时刻得到同样的通知。
protocol ScenarioDriven: Sendable {
    func setUserPaused(_ paused: Bool) async throws
    func appActivated(pid: Int32) async throws
    func focusedWindowChanged(windowId: UInt32, pid: Int32) async throws
    /// 触发循环在这一刻的一次迭代。引起了采集时，等它连同识别、入库全部结束才返回。
    func step() async throws
    /// 用户暂停期间的一次定时采集：产品按采集间隔写"已暂停"的占位（`PerceptionCoordinator.startPausedPlaceholders`）。
    func capturePausedPlaceholder() async throws
}

/// 推进场景：时钟、世界的变化，以及什么时候告诉采集一侧发生了什么。
final class ScenarioDriver: @unchecked Sendable {
    /// 轮询周期（与 `CaptureTriggerConfiguration.default.pollInterval` 相同）。
    static let pollMs = 200

    let world: ScenarioWorld
    private let range: (start: Date, end: Date)
    private let interval: TimeInterval
    private var pending: [(ms: Int, event: Scenario.Event)]
    private var ms = 0
    private var paused = false
    private var lastPausedTick: Int?
    private var focusedKey: String?

    /// - Parameter interval: 采集间隔，决定暂停期间多久写一次占位。
    init(_ scenario: Scenario, interval: TimeInterval) {
        range = ScenarioTimeline.range(scenario)
        self.interval = interval
        let world = ScenarioWorld(scenario: scenario, start: range.start)
        self.world = world

        // 展开事件：持续输入（`until`）变成每 150 ms 一次。
        let start = range.start
        func offset(_ date: Date) -> Int { Int((date.timeIntervalSince(start) * 1000).rounded()) }
        var pending: [(ms: Int, event: Scenario.Event)] = []
        for (time, event) in ScenarioTimeline.ordered(scenario) {
            if ["key", "click", "scroll"].contains(event.type) {
                let from = offset(time), to = event.until.map { offset(scenario.time($0, day: event.day)) } ?? from
                for at in stride(from: from, through: to, by: 150) { world.addInput(event.type, atMs: at) }
            } else {
                pending.append((offset(time), event))
            }
        }
        self.pending = pending
    }

    /// 推进到 `time` 为止（不含）。
    func advance(to time: Date, _ perception: some ScenarioDriven) async throws {
        let endMs = Int((min(time, range.end.addingTimeInterval(0.001)).timeIntervalSince(range.start) * 1000).rounded())
        while ms < endMs {
            world.advance(toMs: ms)
            while let next = pending.first, next.ms <= ms {
                pending.removeFirst()
                world.apply(next.event, atMs: ms)
            }
            let state = world.state
            if state.locked {
                // 锁屏期间没有采集请求（触发循环处于 suspended）：直接跳到下一个事件，不必逐拍空转。
                try await perception.step()
                ms = max(ms + Self.pollMs, min(endMs, pending.first?.ms ?? endMs))
                continue
            }
            if state.paused != paused {
                paused = state.paused
                try await perception.setUserPaused(paused)
            }
            // 焦点变化通知触发循环（产品里由 `AppActivationObserver` 与窗口清单给出）。
            let focus = state.focused
            let key = focus.map { "\($0.pid)|\($0.numericId)" }
            if key != focusedKey, let focus {
                let previousPid = focusedKey.flatMap { Int32($0.split(separator: "|")[0]) }
                if previousPid != focus.pid { try await perception.appActivated(pid: focus.pid) }
                try await perception.focusedWindowChanged(windowId: focus.numericId, pid: focus.pid)
            }
            focusedKey = key
            if paused {
                if lastPausedTick.map({ ms - $0 >= Int(interval * 1000) }) ?? true {
                    lastPausedTick = ms
                    try await perception.capturePausedPlaceholder()
                }
            } else {
                try await perception.step()
            }
            ms += Self.pollMs
        }
    }
}
