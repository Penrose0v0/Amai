import AmaiCore
import CoreGraphics
import Foundation

// 窗口级变化检测：决定每个窗口这一批要不要重做文字识别、要不要重读辅助功能树。
// 规则表见 docs/refactor-plan.md §5.1；纯逻辑，不做任何 I/O。

/// 这一批里辅助功能读取的预算，由调用方按 `AccessibilityBudget`（应用的档位）与本批的配额给出。
public enum AXReadBudget: Sendable, Equatable {
    /// 可以读。
    case allowed
    /// 只够给必须读的窗口（焦点窗口、有事件落在上面的、状态变了的）；其余"按预算"的不读。
    case priorityOnly
    /// 这个应用现在不能读（还在它那一档的间隔里）。
    case exhausted
}

/// 重做的原因。只用于统计与日志。
public enum WindowRedoReason: String, Sendable, Equatable {
    /// 没有可以沿用的上一次结果（窗口第一次出现，或上一次没有做成）。
    case noPrevious
    case imageChanged
    case event
    case stateChanged
    /// 连续沿用到了上限。
    case forcedRefresh
}

public enum WindowOCRPlan: Sendable, Equatable {
    case redo(WindowRedoReason)
    /// 沿用上一次的结果。带着**值**：上一次的结果是否已经写入存储，不影响这一次的完整性。
    case reuse(OCRResult)
}

public enum WindowAXPlan: Sendable, Equatable {
    case redo(WindowRedoReason)
    /// 沿用上一次的结果（值）。上一次读不到（`.unavailable`）也是一种结果，同样沿用，不每一批都去重试。
    case reuse(AXCapture)
    /// 应当重读，但预算不允许，手里也没有与当前画面对应的结果。
    case skippedForBudget
}

public struct WindowCapturePlan: Sendable, Equatable {
    public let ocr: WindowOCRPlan
    public let ax: WindowAXPlan
}

/// 规则表本身。
///
/// | 图像 | 本批事件落在该窗口 | 窗口状态变化 | OCR | AX |
/// |---|---|---|---|---|
/// | 变 | — | — | 重做 | 焦点窗口或有事件时重做，否则按预算 |
/// | 未变 | 是 | — | 复用 | 重做（图像没变不代表 AX 没变） |
/// | 未变 | 否 | 是 | 复用 | 重做 |
/// | 未变 | 否 | 否 | 复用 | 复用 |
///
/// 表外的三条：
/// - 没有上一次结果时无从复用，按"重做"处理；
/// - 连续沿用到上限后强制重做一次：画面指纹有容忍范围，只改了一个数字这样的变化会被判成"未变"；
/// - 应用的预算用尽（`.exhausted`）时任何窗口都不读。此时画面未变且有上一次结果就沿用它，否则跳过并说明是预算的原因
///   ——画面变了还沿用旧的树，等于把旧内容配给了新画面。
enum WindowChangeRules {
    enum AXVerdict: Equatable {
        case redo(WindowRedoReason)
        case reuse
        case skippedForBudget
    }

    static func ocr(imageChanged: Bool, hasPrevious: Bool, refreshDue: Bool) -> WindowRedoReason? {
        if !hasPrevious { return .noPrevious }
        if imageChanged { return .imageChanged }
        if refreshDue { return .forcedRefresh }
        return nil
    }

    static func ax(
        imageChanged: Bool, eventInWindow: Bool, stateChanged: Bool, isFocused: Bool,
        hasPrevious: Bool, refreshDue: Bool, budget: AXReadBudget
    ) -> AXVerdict {
        let reason: WindowRedoReason
        if !hasPrevious {
            reason = .noPrevious
        } else if imageChanged {
            reason = .imageChanged
        } else if eventInWindow {
            reason = .event
        } else if stateChanged {
            reason = .stateChanged
        } else if refreshDue {
            reason = .forcedRefresh
        } else {
            return .reuse
        }

        let isPriority = isFocused || eventInWindow || stateChanged
        switch budget {
        case .allowed: return .redo(reason)
        case .priorityOnly where isPriority: return .redo(reason)
        case .priorityOnly, .exhausted: break
        }
        return hasPrevious && !imageChanged ? .reuse : .skippedForBudget
    }
}

/// 变化检测要看的窗口状态。
public struct WindowObservation: Sendable, Equatable {
    public var windowId: UInt32
    /// 窗口图像（裁剪后的可见部分）的指纹。
    public var fingerprint: ScreenFingerprint
    public var title: String?
    public var frame: CGRect
    public var isFocused: Bool
    /// 触发这一批的事件（点击、输入、滚动）是否落在这个窗口上。
    public var eventInWindow: Bool

    public init(
        windowId: UInt32, fingerprint: ScreenFingerprint, title: String?, frame: CGRect,
        isFocused: Bool, eventInWindow: Bool
    ) {
        self.windowId = windowId
        self.fingerprint = fingerprint
        self.title = title
        self.frame = frame
        self.isFocused = isFocused
        self.eventInWindow = eventInWindow
    }

    public init(_ window: WindowInfo, fingerprint: ScreenFingerprint, eventInWindow: Bool) {
        self.init(
            windowId: window.windowId, fingerprint: fingerprint, title: window.title, frame: window.frame,
            isFocused: window.isFocused, eventInWindow: eventInWindow
        )
    }
}

/// 记住每个窗口上一次的指纹与提取结果，按规则表给出这一批的做法。
///
/// 用法（同一个窗口的调用须按批次顺序串行）：
/// 1. `plan(for:axBudget:at:)` 得到这一批的做法；
/// 2. 计划是"重做"的，做完后用 `recordOCR` / `recordAX` 把结果交回来；没做成（识别失败、排队溢出、这一批被丢弃）就不交，
///    下一批仍会要求重做；
/// 3. 每一批结束时用 `prune(keeping:)` 清掉已经不在屏幕上的窗口。
///
/// 两点与"和上一帧比"不同的地方：
/// - 画面是否变化，比的是**得出现有结果时的那张画面**，不是上一批的画面。否则连续的小变化每一步都在容忍范围内，
///   累积起来已经面目全非，结果却一直被沿用；文字识别与辅助功能各有各的参照。
/// - 事件与状态变化记为"欠一次辅助功能读取"，直到真的读了才清掉：预算不够的那一批不会把它弄丢。
///
/// 值类型，由采集器（actor）持有。时间用单调时钟的纳秒（与 `CaptureBatch.monoTime` 相同）。
public struct WindowChangeDetector: Sendable {
    public struct Limits: Sendable, Equatable {
        /// 连续沿用同一份结果的次数上限。与 P1 `LegacySpoolFeeder.maxReuseChain` 相同。
        public var maxConsecutiveReuses: Int
        /// 沿用同一份结果的时长上限（秒）。
        public var maxReuseDuration: TimeInterval
        /// 次数上限生效所需的最短时长（秒）。事件触发下一分钟可以有几十批：没有这个下限，
        /// 屏幕上每个静止的窗口每隔几秒就要重新识别一次。设为 0 即"次数或时长任一到达就重做"。
        public var minimumRefreshInterval: TimeInterval
        /// 状态表的容量。超出时丢掉最久没出现的窗口。
        public var maxTrackedWindows: Int

        public init(
            maxConsecutiveReuses: Int = 30, maxReuseDuration: TimeInterval = 300,
            minimumRefreshInterval: TimeInterval = 30, maxTrackedWindows: Int = 128
        ) {
            self.maxConsecutiveReuses = maxConsecutiveReuses
            self.maxReuseDuration = maxReuseDuration
            self.minimumRefreshInterval = minimumRefreshInterval
            self.maxTrackedWindows = max(1, maxTrackedWindows)
        }

        func refreshDue(reuses: Int, elapsedNanoseconds: UInt64) -> Bool {
            let elapsed = TimeInterval(elapsedNanoseconds) / 1_000_000_000
            if elapsed >= maxReuseDuration { return true }
            return reuses >= maxConsecutiveReuses && elapsed >= minimumRefreshInterval
        }
    }

    private struct Extraction<Value: Sendable>: Sendable {
        var value: Value
        /// 得出这份结果时的画面。
        var fingerprint: ScreenFingerprint
        var recordedAt: UInt64
        var reuses = 0
    }

    private struct State: Sendable {
        /// 上一次看到的窗口状态。只做过文字识别规划的窗口没有（nil）。
        var window: WindowState?
        var lastSeen: UInt64
        var ocr: Extraction<OCRResult>?
        var ax: Extraction<AXCapture>?
        /// 欠着的辅助功能读取：事件、状态变化发生之后还没有重读过。
        var pendingEvent = false
        var pendingStateChange = false
    }

    private struct WindowState: Sendable, Equatable {
        var title: String?
        var frame: CGRect
        var isFocused: Bool
    }

    public let limits: Limits
    private var states: [UInt32: State] = [:]

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    public var trackedWindowCount: Int { states.count }

    /// 文字识别与辅助功能一起规划。两者在同一个时刻决定时用它；
    /// 采集里两者不在同一个时刻（辅助功能紧跟截图读取，文字识别排队稍后做），分别用 `planAX` 与 `planOCR`。
    public mutating func plan(
        for observation: WindowObservation, axBudget: AXReadBudget, at monoTime: UInt64
    ) -> WindowCapturePlan {
        let ocr = planOCR(windowId: observation.windowId, fingerprint: observation.fingerprint, at: monoTime)
        let ax = planAX(for: observation, axBudget: axBudget, at: monoTime)
        return WindowCapturePlan(ocr: ocr, ax: ax)
    }

    /// 只规划文字识别：画面与得出现有结果时的那张相同就沿用，否则重做。
    public mutating func planOCR(windowId: UInt32, fingerprint: ScreenFingerprint, at monoTime: UInt64) -> WindowOCRPlan {
        var state = takeState(windowId, at: monoTime)
        defer { states[windowId] = state }
        let reason = WindowChangeRules.ocr(
            imageChanged: state.ocr.map { !$0.fingerprint.isSameScreen(as: fingerprint) } ?? true,
            hasPrevious: state.ocr != nil,
            refreshDue: state.ocr.map {
                limits.refreshDue(reuses: $0.reuses, elapsedNanoseconds: monoTime &- $0.recordedAt)
            } ?? false
        )
        if let reason { return .redo(reason) }
        guard let previous = state.ocr else { return .redo(.noPrevious) }
        state.ocr?.reuses += 1
        return .reuse(previous.value)
    }

    /// 只规划辅助功能读取。
    public mutating func planAX(
        for observation: WindowObservation, axBudget: AXReadBudget, at monoTime: UInt64
    ) -> WindowAXPlan {
        var state = takeState(observation.windowId, at: monoTime)
        defer { states[observation.windowId] = state }
        let current = WindowState(title: observation.title, frame: observation.frame, isFocused: observation.isFocused)
        // 第一次看到这个窗口不算"状态变化"（那时本来就没有可沿用的结果）。
        let stateChanged = state.window.map { $0 != current } ?? false
        state.window = current
        state.pendingEvent = state.pendingEvent || observation.eventInWindow
        state.pendingStateChange = state.pendingStateChange || stateChanged

        let verdict = WindowChangeRules.ax(
            imageChanged: state.ax.map { !$0.fingerprint.isSameScreen(as: observation.fingerprint) } ?? true,
            eventInWindow: state.pendingEvent, stateChanged: state.pendingStateChange,
            isFocused: observation.isFocused, hasPrevious: state.ax != nil,
            refreshDue: state.ax.map {
                limits.refreshDue(reuses: $0.reuses, elapsedNanoseconds: monoTime &- $0.recordedAt)
            } ?? false,
            budget: axBudget
        )
        switch (verdict, state.ax) {
        case (.redo(let reason), _):
            return .redo(reason)
        case (.reuse, let previous?):
            state.ax?.reuses += 1
            return .reuse(previous.value)
        case (.reuse, nil), (.skippedForBudget, _):
            return .skippedForBudget
        }
    }

    /// 取出（或新建）一个窗口的状态。状态表满了时丢掉最久没出现的窗口。
    private mutating func takeState(_ windowId: UInt32, at monoTime: UInt64) -> State {
        if var existing = states[windowId] {
            existing.lastSeen = monoTime
            return existing
        }
        if states.count >= limits.maxTrackedWindows, let oldest = states.min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
            states.removeValue(forKey: oldest.key)
        }
        return State(lastSeen: monoTime)
    }

    /// 交回这一批重新识别的文字。`fingerprint` 是识别所用的那张画面的指纹。
    public mutating func recordOCR(
        _ result: OCRResult, windowId: UInt32, fingerprint: ScreenFingerprint, at monoTime: UInt64
    ) {
        states[windowId]?.ocr = Extraction(value: result, fingerprint: fingerprint, recordedAt: monoTime)
    }

    /// 交回这一批重新读取的辅助功能结果（读不到也交回来）。`fingerprint` 是同一批里这个窗口的画面指纹。
    public mutating func recordAX(
        _ capture: AXCapture, windowId: UInt32, fingerprint: ScreenFingerprint, at monoTime: UInt64
    ) {
        guard states[windowId] != nil else { return }
        states[windowId]?.ax = Extraction(value: capture, fingerprint: fingerprint, recordedAt: monoTime)
        states[windowId]?.pendingEvent = false
        states[windowId]?.pendingStateChange = false
    }

    /// 清掉不在屏幕上的窗口的状态（连同缓存的文字与树）。
    public mutating func prune(keeping visibleWindowIds: Set<UInt32>) {
        states = states.filter { visibleWindowIds.contains($0.key) }
    }

    /// 暂停、停止或隐私规则改变时清空：不把之前的内容带进之后的批次。
    public mutating func reset() {
        states.removeAll()
    }
}
