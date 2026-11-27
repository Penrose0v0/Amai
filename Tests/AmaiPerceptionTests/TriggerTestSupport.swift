import AmaiCore
import CoreGraphics
import Foundation
@testable import AmaiPerception

/// 毫秒 → 单调时钟纳秒。测试里的时间轴都用毫秒写。
func ms(_ value: Int) -> UInt64 { UInt64(value) * 1_000_000 }

/// 可以任意拨动的虚拟时钟。`Fakes.swift` 里的 `FakeClock` 每读一次单调时钟就加 1，不适合按时间轴驱动。
final class TriggerClock: AmaiClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 0

    func now() -> Date { Date(timeIntervalSince1970: 1_760_000_000 + Double(monotonicNanoseconds()) / 1e9) }

    func monotonicNanoseconds() -> UInt64 { lock.withLock { nanos } }

    func set(ms value: Int) { lock.withLock { nanos = ms(value) } }

    func advance(ms value: Int) { lock.withLock { nanos += ms(value) } }

    var milliseconds: Int { Int(monotonicNanoseconds() / 1_000_000) }
}

/// 按 E1 的实测行为模拟系统计数器：输入随时发生，但计数只在 500 ms 的整数倍时刻更新。
/// 读数时看到的是"上一个节拍为止"的累计值。
final class BeatCounterSource: EventCounterSource, @unchecked Sendable {
    enum Input { case key, leftClick, rightClick, otherClick, scroll }

    private let lock = NSLock()
    private let clock: TriggerClock
    private let beat: Int
    private var events: [(at: Int, input: Input)] = []
    private var location: CGPoint? = CGPoint(x: 10, y: 20)
    private(set) var reads = 0

    init(clock: TriggerClock, beatMs: Int = 500) {
        self.clock = clock
        self.beat = beatMs
    }

    /// 在时间轴的 `at` 毫秒处发生一次输入（可以早于或晚于当前时钟）。
    func add(_ input: Input, at: Int) {
        lock.withLock { events.append((at, input)) }
    }

    /// 从 `from` 到 `to`（含）每隔 `every` 毫秒一次输入。
    func add(_ input: Input, from: Int, to: Int, every: Int) {
        for at in stride(from: from, through: to, by: every) { add(input, at: at) }
    }

    func moveMouse(to point: CGPoint?) {
        lock.withLock { location = point }
    }

    func sample() -> EventCounterSample {
        let visibleUntil = (clock.milliseconds / beat) * beat
        return lock.withLock {
            reads += 1
            var sample = EventCounterSample(mouseLocation: location)
            for event in events where event.at <= visibleUntil {
                switch event.input {
                case .key: sample.keyDown += 1
                case .leftClick: sample.leftMouseDown += 1
                case .rightClick: sample.rightMouseDown += 1
                case .otherClick: sample.otherMouseDown += 1
                case .scroll: sample.scrollWheel += 1
                }
            }
            return sample
        }
    }

    var readCount: Int { lock.withLock { reads } }
}

final class TriggerFakePower: PowerProfileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var value: PowerProfile

    init(_ profile: PowerProfile = .performance) { value = profile }

    var currentProfile: PowerProfile { lock.withLock { value } }

    func set(_ profile: PowerProfile) { lock.withLock { value = profile } }
}

final class TriggerFakeBlocker: CaptureBlocker, @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCaptureBlocked: Bool { lock.withLock { value } }

    func set(_ blocked: Bool) { lock.withLock { value = blocked } }
}

/// 收集交给采集器的请求；可以让"采集"卡住，用来验证进行中不发下一个请求。
actor RequestCollector {
    private(set) var requests: [CaptureRequest] = []
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func hold() { held = true }

    func release() {
        held = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func handle(_ request: CaptureRequest) async {
        requests.append(request)
        if held {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    var kinds: [CaptureTrigger.Kind] { requests.map(\.trigger.kind) }

    /// 等到收到第 `count` 个请求。请求经一个独立的 Task 送达，发出与送达之间没有先后保证；最多等 5 秒。
    func waitForRequests(_ count: Int) async {
        for _ in 0..<5_000 where requests.count < count {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}
