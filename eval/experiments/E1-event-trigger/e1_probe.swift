// E1 技术验证：事件触发采集的事件机制探针。
//
// 独立脚本，不依赖仓库里的任何模块。编译：
//   swiftc -O e1_probe.swift -o <scratch>/e1_probe
//
// 隐私约束（写死在实现里）：
//   - 只读事件"计数"与"距上次事件的秒数"，不创建 CGEventTap，不调用
//     CGEventSource.keyState / flagsState，不注册任何键盘监听。
//   - 窗口列表只统计字段是否存在与数量，不读出、不输出窗口标题或应用名。
//   - 只做权限"预检"（Preflight / AXIsProcessTrusted），不调用任何会弹出
//     系统授权窗口的 Request / WithOptions(prompt) 接口。
//   - 不合成、不注入任何输入事件。
//
// 输出：每个子命令打印一行 JSON（只含计数、耗时、布尔值）。

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// MARK: - 私有符号（仅用于判断 TCC 归属，不改变任何权限）

/// TCC 按"责任进程"归属权限：从终端启动的命令行程序会继承终端的授权。
/// 这里只用来回答"本进程是否以自己的身份被 TCC 评估"。
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsibility_get_pid_responsible_for_pid(_ pid: pid_t) -> pid_t

@_silgen_name("sandbox_check")
private func sandbox_check(_ pid: pid_t, _ operation: UnsafePointer<CChar>?, _ type: Int32) -> Int32

// MARK: - 公共工具

let eventTypes: [(name: String, type: CGEventType)] = [
    ("keyDown", .keyDown),
    ("leftMouseDown", .leftMouseDown),
    ("rightMouseDown", .rightMouseDown),
    ("scrollWheel", .scrollWheel),
    ("mouseMoved", .mouseMoved),
    ("flagsChanged", .flagsChanged),
]

let sourceStates: [(name: String, id: CGEventSourceStateID)] = [
    ("combinedSessionState", .combinedSessionState),
    ("hidSystemState", .hidSystemState),
]

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func cpuTimes() -> (user: Double, sys: Double) {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
    let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    return (user, sys)
}

struct ProcCounters {
    var idleWakeups: UInt64
    var interruptWakeups: UInt64
    var energyNanojoules: UInt64
}

func procCounters() -> ProcCounters? {
    var info = rusage_info_v6()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
        }
    }
    guard result == 0 else { return nil }
    return ProcCounters(
        idleWakeups: info.ri_pkg_idle_wkups,
        interruptWakeups: info.ri_interrupt_wkups,
        energyNanojoules: info.ri_energy_nj
    )
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return .nan }
    let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * p).rounded(.up)) - 1))
    return sorted[index]
}

func stats(_ values: [Double]) -> [String: Any] {
    guard !values.isEmpty else { return ["n": 0] }
    let sorted = values.sorted()
    return [
        "n": sorted.count,
        "min": round3(sorted.first!),
        "median": round3(percentile(sorted, 0.5)),
        "p95": round3(percentile(sorted, 0.95)),
        "max": round3(sorted.last!),
    ]
}

func round3(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

/// 以固定频率在后台队列上执行 `tick`，同时让主线程跑 RunLoop（NSWorkspace 通知需要）。
func runTimer(hz: Double, seconds: Double, tick: @escaping (_ tickNs: UInt64) -> Void) -> Int {
    let queue = DispatchQueue(label: "e1.poll", qos: .utility)
    let timer = DispatchSource.makeTimerSource(queue: queue)
    let periodNs = Int(1e9 / hz)
    var ticks = 0
    timer.schedule(
        deadline: .now() + .nanoseconds(periodNs),
        repeating: .nanoseconds(periodNs),
        leeway: .nanoseconds(periodNs / 10)
    )
    timer.setEventHandler {
        autoreleasepool {
            ticks += 1
            tick(nowNs())
        }
    }
    timer.resume()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    timer.cancel()
    queue.sync {}
    return ticks
}

// MARK: - status：只读的权限与环境状态

func commandStatus() {
    let me = getpid()
    let responsible = responsibility_get_pid_responsible_for_pid(me)
    emit([
        "cmd": "status",
        // 以下四项都是不弹窗的预检。
        "listenEventAccess_inputMonitoring": CGPreflightListenEventAccess(),
        "postEventAccess": CGPreflightPostEventAccess(),
        "accessibilityTrusted": AXIsProcessTrusted(),
        "screenCaptureAccess": CGPreflightScreenCaptureAccess(),
        "selfIsResponsibleProcess": responsible == me,
        "sandboxed": sandbox_check(me, nil, 0) != 0,
    ])
}

// MARK: - snapshot：各事件类型的计数器与"距上次事件秒数"

func commandSnapshot() {
    var result: [String: Any] = ["cmd": "snapshot"]
    for state in sourceStates {
        var counters: [String: Any] = [:]
        var seconds: [String: Any] = [:]
        for event in eventTypes {
            counters[event.name] = Int(CGEventSource.counterForEventType(state.id, eventType: event.type))
            seconds[event.name] = round3(CGEventSource.secondsSinceLastEventType(state.id, eventType: event.type))
        }
        if let anyInput = CGEventType(rawValue: ~0) {
            seconds["anyInput"] = round3(CGEventSource.secondsSinceLastEventType(state.id, eventType: anyInput))
        }
        result[state.name] = ["counter": counters, "secondsSinceLast": seconds]
    }
    emit(result)
}

// MARK: - percall：单次调用耗时

func commandPerCall() {
    let iterations = 200_000
    var sink: UInt64 = 0
    var start = nowNs()
    for _ in 0..<iterations {
        sink &+= UInt64(CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown))
    }
    let counterNs = Double(nowNs() - start) / Double(iterations)
    var sinkSeconds = 0.0
    start = nowNs()
    for _ in 0..<iterations {
        sinkSeconds += CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }
    let secondsNs = Double(nowNs() - start) / Double(iterations)
    emit([
        "cmd": "percall",
        "iterations": iterations,
        "counterForEventType_ns": round3(counterNs),
        "secondsSinceLastEventType_ns": round3(secondsNs),
        "sinkNonZero": sink != 0 || sinkSeconds != 0,
    ])
}

// MARK: - resolution：计数器与 secondsSinceLastEventType 的时间分辨率

/// 以约 2 kHz 连续读，回答三个问题：
///   1. secondsSince 是连续增长还是按台阶跳变（"现在"这一侧的分辨率）；
///   2. 计数器刚变化的那一刻读到的 secondsSince 是多少——理想值接近 0，
///      如果明显大于 0，说明系统记录的"上次事件时刻"是粗粒度的；
///   3. 计数器相邻两次变化的最小间隔——确认计数器本身是实时更新而非成批更新。
/// 只保留聚合统计，不保留事件序列。
func commandResolution(seconds: Double, state: CGEventSourceStateID, stateName: String, asAppKitApp: Bool) {
    if asAppKitApp {
        // 建立与菜单栏应用同类的 WindowServer 连接（无窗口、无 Dock 图标），
        // 用来确认 500 ms 节拍不是"纯命令行进程"才有的现象。
        NSApplication.shared.setActivationPolicy(.accessory)
    }
    let probes: [(name: String, type: CGEventType)] = [
        ("keyDown", .keyDown), ("scrollWheel", .scrollWheel),
        ("mouseMoved", .mouseMoved), ("leftMouseDown", .leftMouseDown),
    ]
    let count = probes.count
    var previousSince = [Double](repeating: -1, count: count)
    var previousCounter = [UInt32](repeating: 0, count: count)
    var distinctSince = [Set<Double>](repeating: [], count: count)
    var positiveSteps = [[Double]](repeating: [], count: count)
    var sinceResets = [Int](repeating: 0, count: count)
    var sinceAtCounterChange = [[Double]](repeating: [], count: count)
    var sinceAfterReset = [[Double]](repeating: [], count: count)
    var lastChangeNs = [UInt64](repeating: 0, count: count)
    var changeIntervals = [[Double]](repeating: [], count: count)
    var changePhases = [[Double]](repeating: [], count: count)
    var loopIntervals: [Double] = []
    var lastLoopNs: UInt64 = 0
    var readings = 0
    let deadline = nowNs() + UInt64(seconds * 1e9)
    while true {
        let now = nowNs()
        if now >= deadline { break }
        if lastLoopNs != 0 { loopIntervals.append(Double(now - lastLoopNs) / 1e6) }
        lastLoopNs = now
        readings += 1
        for (index, probe) in probes.enumerated() {
            let counter = CGEventSource.counterForEventType(state, eventType: probe.type)
            let since = CGEventSource.secondsSinceLastEventType(state, eventType: probe.type)
            distinctSince[index].insert(since)
            if previousSince[index] >= 0 {
                if since > previousSince[index] {
                    positiveSteps[index].append((since - previousSince[index]) * 1000)
                } else if since < previousSince[index] {
                    sinceResets[index] += 1
                    sinceAfterReset[index].append(since * 1000)
                }
                if counter != previousCounter[index] {
                    sinceAtCounterChange[index].append(since * 1000)
                    if lastChangeNs[index] != 0 {
                        changeIntervals[index].append(Double(now - lastChangeNs[index]) / 1e6)
                    }
                    lastChangeNs[index] = now
                    // 变化时刻相对 500 ms 网格的相位；若集中在同一相位，说明状态按固定节拍发布。
                    changePhases[index].append(Double(now % 500_000_000) / 1e6)
                }
            }
            previousSince[index] = since
            previousCounter[index] = counter
        }
        usleep(500)
    }
    var result: [String: Any] = [
        "cmd": "resolution", "seconds": seconds, "readings": readings,
        "state": stateName, "asAppKitApp": asAppKitApp,
        "loop_interval_ms": stats(loopIntervals),
    ]
    for (index, probe) in probes.enumerated() {
        let intervals = changeIntervals[index].sorted()
        var entry: [String: Any] = [
            "secondsSince_distinct_values": distinctSince[index].count,
            "secondsSince_positive_step_ms": stats(positiveSteps[index]),
            "secondsSince_resets": sinceResets[index],
            "secondsSince_ms_right_after_reset": stats(sinceAfterReset[index]),
            "counter_change_observations": sinceAtCounterChange[index].count,
            "secondsSince_ms_at_counter_change": stats(sinceAtCounterChange[index]),
            "counter_change_min_interval_ms": intervals.first.map(round3) ?? NSNull() as Any,
            "counter_change_phase_ms_mod500": stats(changePhases[index]),
        ]
        // 按键节奏属于个人特征：按键只报最小间隔，不报分布。
        if probe.type != .keyDown { entry["counter_change_interval_ms"] = stats(intervals) }
        result[probe.name] = entry
    }
    emit(result)
}

// MARK: - latency：计数器相对真实输入的可见延迟（用鼠标位置做无权限的真值）

/// 键盘事件没有不需要权限的真值来源（这正是我们想要的）。鼠标移动有：
/// 光标位置可以实时读到。于是在"光标静止 >= 1.2 s 之后第一次移动"的时刻起表，
/// 到移动类计数器第一次变化为止，就是计数器的可见延迟。
/// 光标位置只在内存里比较是否变化，不记录、不输出。
func commandLatency(seconds: Double) {
    let moveTypes: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    func moveCount() -> UInt64 {
        moveTypes.reduce(0) { $0 + UInt64(CGEventSource.counterForEventType(.combinedSessionState, eventType: $1)) }
    }
    var lastPosition = CGEvent(source: nil)?.location
    var lastPositionChangeNs: UInt64 = 0
    var lastCount = moveCount()
    var burstStartNs: UInt64?
    var bursts = 0
    var burstsWithoutCounterChange = 0
    var latencies: [Double] = []
    var sinceWhenVisible: [Double] = []
    var positionChangeTicks = 0
    var counterChangeTicks = 0
    let startNs = nowNs()
    let deadline = startNs + UInt64(seconds * 1e9)
    while true {
        let now = nowNs()
        if now >= deadline { break }
        autoreleasepool {
            let position = CGEvent(source: nil)?.location
            let count = moveCount()
            if position != lastPosition {
                positionChangeTicks += 1
                let quietSince = lastPositionChangeNs == 0 ? startNs : lastPositionChangeNs
                if burstStartNs == nil, now - quietSince >= 1_200_000_000 {
                    burstStartNs = now
                    bursts += 1
                }
                lastPositionChangeNs = now
                lastPosition = position
            }
            if count != lastCount {
                counterChangeTicks += 1
                if let start = burstStartNs {
                    latencies.append(Double(now - start) / 1e6)
                    sinceWhenVisible.append(
                        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) * 1000)
                    burstStartNs = nil
                }
                lastCount = count
            }
            if let start = burstStartNs, now - start > 2_000_000_000 {
                burstsWithoutCounterChange += 1
                burstStartNs = nil
            }
        }
        usleep(1000)
    }
    emit([
        "cmd": "latency",
        "seconds": seconds,
        "position_change_ticks": positionChangeTicks,
        "counter_change_ticks": counterChangeTicks,
        "movement_bursts_after_quiet": bursts,
        "bursts_without_counter_change_within_2s": burstsWithoutCounterChange,
        "counter_visible_latency_ms": stats(latencies),
        "secondsSince_ms_when_first_visible": stats(sinceWhenVisible),
    ])
}

// MARK: - cpu：固定频率轮询的 CPU 占用

enum PollMode: String {
    /// 每个 tick 读 6 种事件的计数器 + 2 个 secondsSince（按键、滚动），接近真实触发源的工作量。
    case counters
    /// 只有定时器唤醒，不做任何调用；用来分离"定时器本身"的开销。
    case timerOnly = "timer-only"
    /// 每个 tick 取一次屏上窗口列表，检测最前普通窗口是否变化。
    case windowList = "windowlist"
}

func frontNormalWindow() -> (number: Int, boundsHash: Int, count: Int)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]]
    else { return nil }
    for window in list {
        guard (window[kCGWindowLayer as String] as? Int) == 0,
              let number = window[kCGWindowNumber as String] as? Int
        else { continue }
        var hasher = Hasher()
        if let bounds = window[kCGWindowBounds as String] as? [String: Any] {
            for key in ["X", "Y", "Width", "Height"] {
                hasher.combine((bounds[key] as? Double) ?? -1)
            }
        }
        return (number, hasher.finalize(), list.count)
    }
    return (0, 0, list.count)
}

func commandCPU(hz: Double, seconds: Double, mode: PollMode) {
    var last = [UInt32](repeating: 0, count: eventTypes.count)
    var first = [UInt32](repeating: 0, count: eventTypes.count)
    var ticksWithChange = [Int](repeating: 0, count: eventTypes.count)
    var primed = false
    var lastWindowNumber = -1
    var lastBoundsHash = 0
    var frontWindowChanges = 0
    var frontWindowBoundsChanges = 0
    var windowListFailures = 0
    var checksum = 0.0

    let cpuBefore = cpuTimes()
    let procBefore = procCounters()
    let wallBefore = nowNs()

    let ticks = runTimer(hz: hz, seconds: seconds) { _ in
        switch mode {
        case .timerOnly:
            break
        case .counters:
            for (index, event) in eventTypes.enumerated() {
                let value = CGEventSource.counterForEventType(.combinedSessionState, eventType: event.type)
                if primed {
                    if value != last[index] { ticksWithChange[index] += 1 }
                } else {
                    first[index] = value
                }
                last[index] = value
            }
            primed = true
            checksum += CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            checksum += CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
        case .windowList:
            guard let front = frontNormalWindow() else {
                windowListFailures += 1
                return
            }
            if lastWindowNumber != -1 {
                if front.number != lastWindowNumber {
                    frontWindowChanges += 1
                } else if front.boundsHash != lastBoundsHash {
                    frontWindowBoundsChanges += 1
                }
            }
            lastWindowNumber = front.number
            lastBoundsHash = front.boundsHash
        }
    }

    let wall = Double(nowNs() - wallBefore) / 1e9
    let cpuAfter = cpuTimes()
    let procAfter = procCounters()
    let user = cpuAfter.user - cpuBefore.user
    let sys = cpuAfter.sys - cpuBefore.sys

    var result: [String: Any] = [
        "cmd": "cpu",
        "mode": mode.rawValue,
        "hz": hz,
        "wall_s": round3(wall),
        "ticks": ticks,
        "user_ms": round3(user * 1000),
        "sys_ms": round3(sys * 1000),
        "cpu_pct_of_one_core": round3((user + sys) / wall * 100),
        "cpu_us_per_tick": ticks > 0 ? round3((user + sys) * 1e6 / Double(ticks)) : 0,
    ]
    if let before = procBefore, let after = procAfter {
        result["idle_wakeups"] = Int(after.idleWakeups - before.idleWakeups)
        result["interrupt_wakeups"] = Int(after.interruptWakeups - before.interruptWakeups)
        result["energy_mJ"] = round3(Double(after.energyNanojoules - before.energyNanojoules) / 1e6)
    }
    switch mode {
    case .counters:
        var deltas: [String: Any] = [:]
        var changed: [String: Any] = [:]
        for (index, event) in eventTypes.enumerated() {
            deltas[event.name] = Int(last[index] &- first[index])
            changed[event.name] = ticksWithChange[index]
        }
        result["counter_delta"] = deltas
        result["ticks_with_change"] = changed
        result["checksumFinite"] = checksum.isFinite
    case .windowList:
        result["front_window_changes"] = frontWindowChanges
        result["front_window_bounds_changes"] = frontWindowBoundsChanges
        result["window_list_failures"] = windowListFailures
    case .timerOnly:
        break
    }
    emit(result)
}

// MARK: - derive：从计数变化推导"输入停顿""滚动停止"等触发信号

/// 参考时钟：一个约 1 kHz 的独立线程，只记录"计数器最近一次变化"的时刻。
/// 它是量延迟用的标尺（误差约 1 ms），不是方案的一部分。
/// 注意：它量到的是"计数变化对本进程可见"的时刻，不是事件真实发生的时刻；
/// 实测两者之间还隔着系统约 500 ms 的发布节拍（见 README 与 latency 子命令）。
final class ReferenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var lastChangeNs: [UInt64]
    private var running = true
    private let types: [CGEventType]

    init(types: [CGEventType]) {
        self.types = types
        lastChangeNs = [UInt64](repeating: 0, count: types.count)
    }

    func start() {
        let thread = Thread { [self] in
            var previous = types.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
            while isRunning {
                let now = nowNs()
                for (index, type) in types.enumerated() {
                    let value = CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
                    if value != previous[index] {
                        previous[index] = value
                        lock.lock()
                        lastChangeNs[index] = now
                        lock.unlock()
                    }
                }
                usleep(1000)
            }
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    func lastChange(_ index: Int) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return lastChangeNs[index]
    }
}

/// "活动后静默 N 毫秒"检测器，两种判定方法并行，延迟都以参考时钟为准：
///   A（只用计数器 + 自己的时钟）：最后一次"看到计数变化"之后经过 N ms 触发。
///   B（计数器 + secondsSince）：计数变化后，第一次读到 secondsSince >= N 触发。
/// 延迟 = 触发时刻 - (参考时钟记录的最后一次事件时刻 + N)。
/// 正值表示晚触发；负值表示"用户其实还没静默满 N ms 就触发了"。
struct QuietDetector {
    let type: CGEventType
    let referenceIndex: Int
    let quietMs: Double
    var lastCount: UInt32 = 0
    var primed = false
    var pendingA = false
    var pendingB = false
    var lastChangeSeenNs: UInt64 = 0
    var lagA: [Double] = []
    var lagB: [Double] = []
    var bursts = 0
    var changeTicks = 0
    var skippedNoReference = 0
    /// 方法 A 触发后 600 ms 内又看到同类事件的次数：说明那次"已停止"判断是错的
    /// （活动其实还在继续，只是计数器还没更新）。
    var refutedFiresA = 0
    var lastFireANs: UInt64 = 0

    mutating func tick(nowNs now: UInt64, reference: ReferenceClock) {
        let count = CGEventSource.counterForEventType(.combinedSessionState, eventType: type)
        let sinceMs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type) * 1000
        defer {
            lastCount = count
            primed = true
        }
        guard primed else { return }
        if count != lastCount {
            changeTicks += 1
            if !pendingA && !pendingB { bursts += 1 }
            if lastFireANs != 0, now - lastFireANs < 600_000_000 { refutedFiresA += 1 }
            lastFireANs = 0
            pendingA = true
            pendingB = true
            lastChangeSeenNs = now
        }
        func lag() -> Double? {
            let truth = reference.lastChange(referenceIndex)
            guard truth != 0 else { return nil }
            return (Double(now) - Double(truth)) / 1e6 - quietMs
        }
        if pendingA, Double(now - lastChangeSeenNs) / 1e6 >= quietMs {
            pendingA = false
            lastFireANs = now
            if let value = lag() { lagA.append(value) } else { skippedNoReference += 1 }
        }
        if pendingB, sinceMs >= quietMs {
            pendingB = false
            if let value = lag() { lagB.append(value) } else { skippedNoReference += 1 }
        }
    }

    func report() -> [String: Any] {
        [
            "quiet_ms": quietMs,
            "change_ticks": changeTicks,
            "bursts": bursts,
            "fires_counter_only": lagA.count,
            "fires_with_secondsSince": lagB.count,
            "lag_ms_counter_only": stats(lagA),
            "lag_ms_with_secondsSince": stats(lagB),
            "early_fires_with_secondsSince": lagB.filter { $0 < -1 }.count,
            "early_fires_counter_only": lagA.filter { $0 < -1 }.count,
            "counter_only_fires_refuted_within_600ms": refutedFiresA,
            "fires_without_reference": skippedNoReference,
        ]
    }
}

func commandDerive(hz: Double, seconds: Double, typingQuietMs: Double, scrollQuietMs: Double) {
    let periodMs = 1000 / hz
    let reference = ReferenceClock(types: [.keyDown, .scrollWheel])
    reference.start()
    var typing = QuietDetector(type: .keyDown, referenceIndex: 0, quietMs: typingQuietMs)
    var scroll = QuietDetector(type: .scrollWheel, referenceIndex: 1, quietMs: scrollQuietMs)
    var lastLeft: UInt32 = 0
    var lastRight: UInt32 = 0
    var primed = false
    var leftClickTicks = 0
    var rightClickTicks = 0
    var leftClicks = 0
    var rightClicks = 0
    var multiClickTicks = 0
    var tickIntervalsMs: [Double] = []
    var lastTickNs: UInt64 = 0

    // 应用切换：无需权限的 NSWorkspace 通知（只计数，不读应用信息）。
    var activations = 0
    let observer = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { _ in activations += 1 }

    let ticks = runTimer(hz: hz, seconds: seconds) { now in
        if lastTickNs != 0 { tickIntervalsMs.append(Double(now - lastTickNs) / 1e6) }
        lastTickNs = now
        typing.tick(nowNs: now, reference: reference)
        scroll.tick(nowNs: now, reference: reference)
        let left = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let right = CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
        if primed {
            if left != lastLeft {
                leftClickTicks += 1
                leftClicks += Int(left &- lastLeft)
                if left &- lastLeft > 1 { multiClickTicks += 1 }
            }
            if right != lastRight {
                rightClickTicks += 1
                rightClicks += Int(right &- lastRight)
            }
        }
        lastLeft = left
        lastRight = right
        primed = true
    }
    reference.stop()
    NSWorkspace.shared.notificationCenter.removeObserver(observer)

    emit([
        "cmd": "derive",
        "hz": hz,
        "period_ms": round3(periodMs),
        "seconds": seconds,
        "ticks": ticks,
        "tick_interval_ms": stats(tickIntervalsMs),
        "typing_pause": typing.report(),
        "scroll_stop": scroll.report(),
        "left_click": ["events": leftClicks, "ticks_with_change": leftClickTicks, "ticks_with_multiple": multiClickTicks],
        "right_click": ["events": rightClicks, "ticks_with_change": rightClickTicks],
        "app_activation_notifications": activations,
    ])
}

// MARK: - windows：鼠标位置与窗口列表（无权限时拿得到什么）

func commandWindows() {
    // 鼠标位置：两种来源。只输出"是否拿到""两者是否一致"，不输出坐标。
    let appKitLocation = NSEvent.mouseLocation
    let cgLocation = CGEvent(source: nil)?.location
    var locationsAgree: Any = NSNull()
    if let cgLocation, let primary = NSScreen.screens.first {
        // AppKit 原点在主屏左下，CG 原点在主屏左上。
        let flippedY = primary.frame.height - appKitLocation.y
        locationsAgree = abs(appKitLocation.x - cgLocation.x) <= 1 && abs(flippedY - cgLocation.y) <= 1
    }

    func time(_ iterations: Int, _ body: () -> Void) -> [Double] {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = nowNs()
            autoreleasepool(invoking: body)
            samples.append(Double(nowNs() - start) / 1e3)
        }
        return samples
    }

    let appKitTiming = time(1000) { _ = NSEvent.mouseLocation }
    let cgTiming = time(1000) { _ = CGEvent(source: nil)?.location }

    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let listTiming = time(200) { _ = CGWindowListCopyWindowInfo(options, kCGNullWindowID) }

    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        emit(["cmd": "windows", "windowListAvailable": false])
        return
    }

    let keys: [String] = [
        kCGWindowNumber, kCGWindowBounds, kCGWindowOwnerPID, kCGWindowLayer, kCGWindowOwnerName,
        kCGWindowName, kCGWindowAlpha, kCGWindowIsOnscreen, kCGWindowSharingState, kCGWindowStoreType,
        kCGWindowMemoryUsage,
    ].map { $0 as String }

    func availability(_ windows: [[String: Any]]) -> [String: Any] {
        var present: [String: Any] = [:]
        for key in keys { present[key] = windows.filter { $0[key] != nil }.count }
        // 标题：只统计"键存在"与"非空"的数量，不读出内容。
        present["kCGWindowName_nonEmpty"] = windows.filter {
            (($0[kCGWindowName as String] as? String) ?? "").isEmpty == false
        }.count
        present["total"] = windows.count
        return present
    }

    let normal = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
    let sharingStates = Dictionary(grouping: list) { ($0[kCGWindowSharingState as String] as? Int) ?? -1 }
        .reduce(into: [String: Int]()) { $0[String($1.key)] = $1.value.count }

    // 事件落点：按前后顺序找第一个包含鼠标位置的窗口。
    var hit: [String: Any] = ["attempted": cgLocation != nil]
    if let cgLocation {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func contains(_ window: [String: Any]) -> Bool {
            guard let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
            else { return false }
            return rect.contains(cgLocation)
        }
        if let any = list.first(where: contains) {
            hit["anyLayer_found"] = true
            hit["anyLayer_isLayer0"] = (any[kCGWindowLayer as String] as? Int) == 0
        } else {
            hit["anyLayer_found"] = false
        }
        if let window = normal.first(where: contains) {
            hit["layer0_found"] = true
            hit["layer0_hasWindowNumber"] = window[kCGWindowNumber as String] != nil
            if let frontmostPID, let owner = window[kCGWindowOwnerPID as String] as? Int {
                hit["layer0_ownerIsFrontmostApp"] = owner == Int(frontmostPID)
            }
        } else {
            hit["layer0_found"] = false
        }
        let hitTiming = time(1000) { _ = normal.first(where: contains) }
        hit["hitTest_us"] = stats(hitTiming)
    }

    emit([
        "cmd": "windows",
        "screenCaptureAccess": CGPreflightScreenCaptureAccess(),
        "nsEventMouseLocation_available": appKitLocation.x.isFinite && appKitLocation.y.isFinite,
        "cgEventLocation_available": cgLocation != nil,
        "mouseLocations_agree": locationsAgree,
        "nsEventMouseLocation_us": stats(appKitTiming),
        "cgEventLocation_us": stats(cgTiming),
        "windowList_us": stats(listTiming),
        "fields_allOnScreen": availability(list),
        "fields_layer0": availability(normal),
        "sharingStateHistogram": sharingStates,
        "screens": NSScreen.screens.count,
        "hitTest": hit,
    ])
}

// MARK: - 入口

let arguments = CommandLine.arguments.dropFirst()
func number(_ index: Int, default fallback: Double) -> Double {
    let position = arguments.startIndex + index
    guard position < arguments.endIndex, let value = Double(arguments[position]) else { return fallback }
    return value
}

switch arguments.first {
case "status":
    commandStatus()
case "snapshot":
    commandSnapshot()
case "percall":
    commandPerCall()
case "resolution":
    let useHID = arguments.contains("hid")
    commandResolution(
        seconds: number(1, default: 3),
        state: useHID ? .hidSystemState : .combinedSessionState,
        stateName: useHID ? "hidSystemState" : "combinedSessionState",
        asAppKitApp: arguments.contains("nsapp")
    )
case "latency":
    commandLatency(seconds: number(1, default: 20))
case "cpu":
    let modeIndex = arguments.startIndex + 3
    let mode = modeIndex < arguments.endIndex ? PollMode(rawValue: arguments[modeIndex]) : .counters
    guard let mode else {
        FileHandle.standardError.write(Data("unknown mode\n".utf8))
        exit(2)
    }
    commandCPU(hz: number(1, default: 10), seconds: number(2, default: 20), mode: mode)
case "derive":
    commandDerive(
        hz: number(1, default: 20),
        seconds: number(2, default: 30),
        typingQuietMs: number(3, default: 1500),
        scrollQuietMs: number(4, default: 200)
    )
case "windows":
    commandWindows()
default:
    FileHandle.standardError.write(Data("""
    usage: e1_probe status | snapshot | percall | windows
           e1_probe resolution <seconds> [hid] [nsapp]
           e1_probe latency <seconds>
           e1_probe cpu <hz> <seconds> [counters|timer-only|windowlist]
           e1_probe derive <hz> <seconds> <typingQuietMs> <scrollQuietMs>

    """.utf8))
    exit(2)
}
