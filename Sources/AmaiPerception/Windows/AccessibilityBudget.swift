import AmaiCore
import Foundation

/// 按应用自适应的辅助功能读取预算：一个应用的树读起来越慢，读它的间隔就越长。
///
/// 辅助功能的调用在目标应用的主线程上执行，树大的应用（浏览器、Electron）每读一次都会让它顿一下。
/// 做法参照 Screenpipe：看这个应用最近几次读取的耗时，分档决定下一次最早什么时候再读；最慢的一档很久才读一次。
/// 同一个应用的几个窗口共用一份预算：慢的应用在一个间隔内只读一个窗口（调用方从前到后询问，焦点窗口先得到）。
///
/// 值类型，由采集器（actor）持有；不做任何 I/O。时间用单调时钟的纳秒（与 `CaptureBatch.monoTime` 相同）。
public struct AccessibilityBudget: Sendable {
    public struct Tier: Sendable, Equatable {
        /// 最近耗时的中位数不超过此值（毫秒）属于这一档。
        public var upToMs: Int
        /// 这一档两次读取之间的最短间隔（秒）。
        public var minimumInterval: TimeInterval

        public init(upToMs: Int, minimumInterval: TimeInterval) {
            self.upToMs = upToMs
            self.minimumInterval = minimumInterval
        }
    }

    public struct Configuration: Sendable, Equatable {
        /// 从快到慢。耗时超过最后一档的 `upToMs` 仍算最后一档。
        public var tiers: [Tier]
        /// 参与分档的最近读取次数。
        public var sampleCount: Int
        /// 最多记住多少个应用，超出时丢掉最久没读的。
        public var maxApps: Int
        /// **焦点窗口**两次读取之间的最长间隔（秒）：所在应用的档位间隔更长时，焦点窗口按这个值。
        ///
        /// 依据：辅助功能读不到的那一刻无法事后补回（与文字识别不同，没有可以重读的画面），而焦点窗口是用户正在用的、
        /// 内容与密码框位置最要紧的那个。P2c 在本机实测焦点窗口读一次 176–241 ms，按分档落在 15 秒一档，
        /// 有操作时过半批次 `skipped:budget`，这些批次的密码框位置也就"不知道"。
        /// 代价：读取在目标应用的主线程上执行。按 3 秒、每次约 200 ms 算，最坏约占这个应用主线程 7% 的时间
        ///（只在需要重读时才读：画面没变、没有事件、状态没变的批次沿用上一次的结果，不读）。
        public var focusedMaximumInterval: TimeInterval
        /// 应用读取耗时的中位数超过这个值（毫秒）时，焦点窗口不享受上面的上限，回到所在档位的间隔。
        ///
        /// 默认 250 ms 与整树读取的总时限（`AccessibilitySnapshotLimits.totalBudget`）相同：中位数超过它，说明多数读取
        /// 撞到了时限或应用没有回应（这些读取按最慢计），频繁去读会让应用明显卡顿，而读到的也多半不完整。
        public var focusedSlowAboveMs: Int

        /// 初始分档（待 E3 标定）：很快的每次触发都读，最慢的一分钟读一次。焦点窗口最长 3 秒读一次（应用明显卡顿时除外）。
        public init(
            tiers: [Tier] = [
                Tier(upToMs: 40, minimumInterval: 0),
                Tier(upToMs: 120, minimumInterval: 3),
                Tier(upToMs: 240, minimumInterval: 15),
                Tier(upToMs: .max, minimumInterval: 60),
            ],
            sampleCount: Int = 8, maxApps: Int = 64,
            focusedMaximumInterval: TimeInterval = 3, focusedSlowAboveMs: Int = 250
        ) {
            self.tiers = tiers
            self.sampleCount = max(1, sampleCount)
            self.maxApps = max(1, maxApps)
            self.focusedMaximumInterval = max(0, focusedMaximumInterval)
            self.focusedSlowAboveMs = focusedSlowAboveMs
        }
    }

    private struct AppState {
        var samplesMs: [Int] = []
        var lastReadAt: UInt64 = 0
    }

    public let configuration: Configuration
    private var apps: [String: AppState] = [:]

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// 应用的标识：有 bundle id 用它，没有就按进程。
    public static func key(bundleId: String?, pid: pid_t) -> String {
        bundleId ?? "pid:\(pid)"
    }

    /// 这个应用现在所在的档位（`configuration.tiers` 的下标）。没读过的应用在最快的一档：先读一次才知道它有多慢。
    public func tierIndex(for app: String) -> Int {
        guard let median = medianMs(for: app) else { return 0 }
        return configuration.tiers.firstIndex { median <= $0.upToMs } ?? max(0, configuration.tiers.count - 1)
    }

    /// 这个应用最近几次读取耗时的中位数（毫秒）；没读过时为 nil。
    public func medianMs(for app: String) -> Int? {
        guard let samples = apps[app]?.samplesMs, !samples.isEmpty else { return nil }
        return samples.sorted()[samples.count / 2]
    }

    /// 两次读取之间的最短间隔（秒）。非焦点窗口按档位；焦点窗口另有上限（`focusedMaximumInterval`），应用明显卡顿时除外。
    public func minimumInterval(for app: String, focused: Bool = false) -> TimeInterval {
        guard !configuration.tiers.isEmpty else { return 0 }
        let interval = configuration.tiers[tierIndex(for: app)].minimumInterval
        guard focused, (medianMs(for: app) ?? 0) <= configuration.focusedSlowAboveMs else { return interval }
        return min(interval, configuration.focusedMaximumInterval)
    }

    /// 现在能不能读这个应用。`focused`：要读的是焦点窗口（间隔上限见 `minimumInterval(for:focused:)`）。
    public func allows(app: String, at monoTime: UInt64, focused: Bool = false) -> Bool {
        guard let state = apps[app] else { return true }
        let interval = minimumInterval(for: app, focused: focused)
        guard interval > 0 else { return true }
        return monoTime >= state.lastReadAt &+ UInt64(interval * 1_000_000_000)
    }

    /// 记下一次读取。
    /// - Parameter hitLimit: 这次读取撞到了时限或应用没有回应。实际耗时被时限截断了，按最慢的一档计。
    public mutating func record(app: String, elapsedMs: Int, hitLimit: Bool, at monoTime: UInt64) {
        var state = apps[app] ?? AppState()
        state.samplesMs.append(hitLimit ? .max : max(0, elapsedMs))
        if state.samplesMs.count > configuration.sampleCount {
            state.samplesMs.removeFirst(state.samplesMs.count - configuration.sampleCount)
        }
        state.lastReadAt = monoTime
        apps[app] = state
        if apps.count > configuration.maxApps, let oldest = apps.min(by: { $0.value.lastReadAt < $1.value.lastReadAt }) {
            apps.removeValue(forKey: oldest.key)
        }
    }

    /// 记下一次读取的结果。读不到（应用没有回应、超时）也要记：否则会每一批都去敲一个不回应的应用。
    public mutating func record(app: String, capture: AXCapture, at monoTime: UInt64) {
        switch capture {
        case .snapshot(let snapshot):
            let hitLimit = snapshot.truncations.contains(.timeLimit) || snapshot.truncations.contains(.unresponsive)
            record(app: app, elapsedMs: snapshot.elapsedMs, hitLimit: hitLimit, at: monoTime)
        case .unavailable(.unresponsive), .unavailable(.timedOut):
            record(app: app, elapsedMs: 0, hitLimit: true, at: monoTime)
        case .unavailable(.windowNotFound), .unavailable(.notTrusted):
            // 没有读到树，谈不上快慢。
            break
        }
    }

    public var trackedAppCount: Int { apps.count }
}
