import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

@Suite("WindowChangeDetector")
struct WindowChangeDetectorTests {
    // MARK: - 夹具

    /// 两张"同一屏"的画面只差一位，"不同"的画面差很多位。
    static let imageA = ScreenFingerprint(layoutHash: 0)
    static let imageANoise = ScreenFingerprint(layoutHash: 0b1)
    static let imageB = ScreenFingerprint(layoutHash: 0xFFFF_FFFF)
    static let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    static let second: UInt64 = 1_000_000_000

    static func ocr(_ text: String) -> OCRResult {
        OCRResult(lines: [OCRLine(text: text, confidence: 1, box: OCRBox(x: 0, y: 0, width: 1, height: 0.1))])
    }

    static func ax(_ text: String) -> AXCapture {
        .snapshot(AXSnapshot(nodes: [AXNode(role: "AXStaticText", value: text, depth: 0)]))
    }

    static func observe(
        _ id: UInt32 = 1, image: ScreenFingerprint = imageA, title: String? = "Doc", frame: CGRect = frame,
        focused: Bool = false, event: Bool = false
    ) -> WindowObservation {
        WindowObservation(
            windowId: id, fingerprint: image, title: title, frame: frame, isFocused: focused, eventInWindow: event
        )
    }

    /// 已经看过一次窗口 1（画面 A），文字与辅助功能都交回了结果。
    static func primed(
        focused: Bool = false, limits: WindowChangeDetector.Limits = .init()
    ) -> WindowChangeDetector {
        var detector = WindowChangeDetector(limits: limits)
        let plan = detector.plan(for: observe(focused: focused), axBudget: .allowed, at: 0)
        precondition(plan.ocr == .redo(.noPrevious) && plan.ax == .redo(.noPrevious))
        detector.recordOCR(ocr("first"), windowId: 1, fingerprint: imageA, at: 0)
        detector.recordAX(ax("first"), windowId: 1, fingerprint: imageA, at: 0)
        return detector
    }

    // MARK: - 规则表：纯函数，逐格

    @Test("OCR column: redo when the image changed, reuse otherwise")
    func ocrRules() {
        #expect(WindowChangeRules.ocr(imageChanged: true, hasPrevious: true, refreshDue: false) == .imageChanged)
        #expect(WindowChangeRules.ocr(imageChanged: false, hasPrevious: true, refreshDue: false) == nil)
        #expect(WindowChangeRules.ocr(imageChanged: false, hasPrevious: true, refreshDue: true) == .forcedRefresh)
        #expect(WindowChangeRules.ocr(imageChanged: false, hasPrevious: false, refreshDue: false) == .noPrevious)
        #expect(WindowChangeRules.ocr(imageChanged: true, hasPrevious: false, refreshDue: false) == .noPrevious)
    }

    @Test("AX column, every cell of the table under every budget")
    func axRules() {
        typealias V = WindowChangeRules.AXVerdict
        func verdict(
            image: Bool, event: Bool = false, state: Bool = false, focused: Bool = false, _ budget: AXReadBudget
        ) -> V {
            WindowChangeRules.ax(
                imageChanged: image, eventInWindow: event, stateChanged: state, isFocused: focused,
                hasPrevious: true, refreshDue: false, budget: budget
            )
        }
        // 第 1 行：图像变。焦点窗口或有事件 → 重做；否则按预算。
        #expect(verdict(image: true, focused: true, .allowed) == .redo(.imageChanged))
        #expect(verdict(image: true, focused: true, .priorityOnly) == .redo(.imageChanged))
        #expect(verdict(image: true, event: true, .priorityOnly) == .redo(.imageChanged))
        #expect(verdict(image: true, .allowed) == .redo(.imageChanged))
        #expect(verdict(image: true, .priorityOnly) == .skippedForBudget)
        // 第 2 行：图像未变、有事件 → 重做（不论是否焦点窗口）。
        #expect(verdict(image: false, event: true, .allowed) == .redo(.event))
        #expect(verdict(image: false, event: true, .priorityOnly) == .redo(.event))
        #expect(verdict(image: false, event: true, focused: true, .priorityOnly) == .redo(.event))
        // 第 3 行：图像未变、无事件、状态变化 → 重做。
        #expect(verdict(image: false, state: true, .allowed) == .redo(.stateChanged))
        #expect(verdict(image: false, state: true, .priorityOnly) == .redo(.stateChanged))
        // 第 4 行：什么都没变 → 复用，与预算无关。
        for budget in [AXReadBudget.allowed, .priorityOnly, .exhausted] {
            #expect(verdict(image: false, budget) == .reuse)
            #expect(verdict(image: false, focused: true, budget) == .reuse)
        }
        // 应用的预算用尽：谁都不读。画面没变就沿用，画面变了不拿旧的树充数。
        #expect(verdict(image: true, focused: true, .exhausted) == .skippedForBudget)
        #expect(verdict(image: true, event: true, .exhausted) == .skippedForBudget)
        #expect(verdict(image: false, event: true, .exhausted) == .reuse)
        #expect(verdict(image: false, state: true, .exhausted) == .reuse)
    }

    @Test("AX: no previous result and forced refresh follow the same budget rules")
    func axRulesBeyondTheTable() {
        func verdict(previous: Bool, refresh: Bool, focused: Bool, _ budget: AXReadBudget) -> WindowChangeRules.AXVerdict {
            WindowChangeRules.ax(
                imageChanged: !previous, eventInWindow: false, stateChanged: false, isFocused: focused,
                hasPrevious: previous, refreshDue: refresh, budget: budget
            )
        }
        #expect(verdict(previous: false, refresh: false, focused: true, .priorityOnly) == .redo(.noPrevious))
        #expect(verdict(previous: false, refresh: false, focused: false, .allowed) == .redo(.noPrevious))
        #expect(verdict(previous: false, refresh: false, focused: false, .priorityOnly) == .skippedForBudget)
        #expect(verdict(previous: false, refresh: false, focused: true, .exhausted) == .skippedForBudget)
        #expect(verdict(previous: true, refresh: true, focused: true, .priorityOnly) == .redo(.forcedRefresh))
        #expect(verdict(previous: true, refresh: true, focused: false, .allowed) == .redo(.forcedRefresh))
        #expect(verdict(previous: true, refresh: true, focused: false, .priorityOnly) == .reuse)
        #expect(verdict(previous: true, refresh: true, focused: true, .exhausted) == .reuse)
    }

    // MARK: - 规则表：带状态，逐行

    @Test("a window seen for the first time is extracted; a background one only reads AX within budget")
    func firstSight() {
        var detector = WindowChangeDetector()
        let focused = detector.plan(for: Self.observe(1, focused: true), axBudget: .priorityOnly, at: 0)
        #expect(focused == WindowCapturePlan(ocr: .redo(.noPrevious), ax: .redo(.noPrevious)))
        let background = detector.plan(for: Self.observe(2), axBudget: .priorityOnly, at: 0)
        #expect(background == WindowCapturePlan(ocr: .redo(.noPrevious), ax: .skippedForBudget))
        let allowed = detector.plan(for: Self.observe(3), axBudget: .allowed, at: 0)
        #expect(allowed.ax == .redo(.noPrevious))
    }

    @Test("row 1: image changed → OCR redone; AX redone for the focused window or on an event, else by budget")
    func rowImageChanged() {
        var focused = Self.primed(focused: true)
        #expect(focused.plan(for: Self.observe(image: Self.imageB, focused: true), axBudget: .priorityOnly, at: 1)
            == WindowCapturePlan(ocr: .redo(.imageChanged), ax: .redo(.imageChanged)))

        var withEvent = Self.primed()
        #expect(withEvent.plan(for: Self.observe(image: Self.imageB, event: true), axBudget: .priorityOnly, at: 1)
            == WindowCapturePlan(ocr: .redo(.imageChanged), ax: .redo(.imageChanged)))

        var background = Self.primed()
        #expect(background.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 1)
            == WindowCapturePlan(ocr: .redo(.imageChanged), ax: .redo(.imageChanged)))
        var overBudget = Self.primed()
        #expect(overBudget.plan(for: Self.observe(image: Self.imageB), axBudget: .priorityOnly, at: 1)
            == WindowCapturePlan(ocr: .redo(.imageChanged), ax: .skippedForBudget))
    }

    @Test("row 2: image unchanged but an event landed in the window → OCR reused, AX redone")
    func rowEvent() {
        var detector = Self.primed()
        let plan = detector.plan(for: Self.observe(image: Self.imageANoise, event: true), axBudget: .priorityOnly, at: 1)
        #expect(plan == WindowCapturePlan(ocr: .reuse(Self.ocr("first")), ax: .redo(.event)))
    }

    @Test(
        "row 3: image unchanged, no event, but title, frame or focus changed → OCR reused, AX redone",
        arguments: [
            WindowChangeDetectorTests.observe(title: "Doc — edited"),
            WindowChangeDetectorTests.observe(frame: CGRect(x: 50, y: 0, width: 400, height: 300)),
            WindowChangeDetectorTests.observe(focused: true),
        ]
    )
    func rowStateChanged(changed: WindowObservation) {
        var detector = Self.primed()
        let plan = detector.plan(for: changed, axBudget: .priorityOnly, at: 1)
        #expect(plan == WindowCapturePlan(ocr: .reuse(Self.ocr("first")), ax: .redo(.stateChanged)))
    }

    @Test("row 4: nothing changed → both reused, carrying the previous values")
    func rowUnchanged() {
        var detector = Self.primed()
        let plan = detector.plan(for: Self.observe(image: Self.imageANoise), axBudget: .allowed, at: 1)
        #expect(plan == WindowCapturePlan(ocr: .reuse(Self.ocr("first")), ax: .reuse(Self.ax("first"))))
    }

    // MARK: - 复用带的是值

    @Test("a reused result is a value: later extractions do not change what an earlier plan handed out")
    func reuseCarriesValues() {
        var detector = Self.primed()
        let earlier = detector.plan(for: Self.observe(), axBudget: .allowed, at: 1)
        _ = detector.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 2)
        detector.recordOCR(Self.ocr("second"), windowId: 1, fingerprint: Self.imageB, at: 2)
        detector.recordAX(Self.ax("second"), windowId: 1, fingerprint: Self.imageB, at: 2)
        #expect(earlier == WindowCapturePlan(ocr: .reuse(Self.ocr("first")), ax: .reuse(Self.ax("first"))))
        let later = detector.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 3)
        #expect(later == WindowCapturePlan(ocr: .reuse(Self.ocr("second")), ax: .reuse(Self.ax("second"))))
        // 窗口的状态清掉之后，之前带出来的值仍然完整。
        detector.reset()
        #expect(earlier.ocr == .reuse(Self.ocr("first")))
    }

    @Test("an unavailable AX read is a result too: it is reused instead of retried on every batch")
    func unavailableIsReused() {
        var detector = WindowChangeDetector()
        _ = detector.plan(for: Self.observe(focused: true), axBudget: .allowed, at: 0)
        detector.recordOCR(Self.ocr("first"), windowId: 1, fingerprint: Self.imageA, at: 0)
        detector.recordAX(.unavailable(.windowNotFound), windowId: 1, fingerprint: Self.imageA, at: 0)
        #expect(detector.plan(for: Self.observe(focused: true), axBudget: .allowed, at: 1).ax
            == .reuse(.unavailable(.windowNotFound)))
        // 画面变了再试一次。
        #expect(detector.plan(for: Self.observe(image: Self.imageB, focused: true), axBudget: .allowed, at: 2).ax
            == .redo(.imageChanged))
    }

    // MARK: - 没做成、欠着的

    @Test("an extraction that was planned but never recorded is asked for again")
    func unrecordedIsRetried() {
        var detector = WindowChangeDetector()
        _ = detector.plan(for: Self.observe(), axBudget: .allowed, at: 0)
        let again = detector.plan(for: Self.observe(), axBudget: .allowed, at: 1)
        #expect(again == WindowCapturePlan(ocr: .redo(.noPrevious), ax: .redo(.noPrevious)))

        // 画面变了但识别没做成：参照仍是旧画面，不会把旧文字当成新画面的。
        var failed = Self.primed()
        _ = failed.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 1)
        #expect(failed.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 2).ocr == .redo(.imageChanged))
    }

    @Test("an AX read owed because of an event survives a batch without budget")
    func owedReadSurvivesBudget() {
        var detector = Self.primed()
        // 有事件，但应用的预算用尽：先沿用。
        let denied = detector.plan(for: Self.observe(event: true), axBudget: .exhausted, at: 1)
        #expect(denied.ax == .reuse(Self.ax("first")))
        // 下一批没有新事件，预算回来了：补上欠着的这一次，而且算优先。
        let owed = detector.plan(for: Self.observe(), axBudget: .priorityOnly, at: 2)
        #expect(owed.ax == .redo(.event))
        detector.recordAX(Self.ax("second"), windowId: 1, fingerprint: Self.imageA, at: 2)
        #expect(detector.plan(for: Self.observe(), axBudget: .allowed, at: 3).ax == .reuse(Self.ax("second")))
    }

    @Test("AX compares against the image it was read on, not the previous batch")
    func axOwedAfterImageChange() {
        var detector = Self.primed()
        // 画面变了，后台窗口没有预算：文字重做，辅助功能跳过。
        let changed = detector.plan(for: Self.observe(image: Self.imageB), axBudget: .priorityOnly, at: 1)
        #expect(changed.ax == .skippedForBudget)
        detector.recordOCR(Self.ocr("second"), windowId: 1, fingerprint: Self.imageB, at: 1)
        // 下一批画面与上一批相同：文字沿用新的；辅助功能手里的仍是旧画面的树，不能沿用。
        let still = detector.plan(for: Self.observe(image: Self.imageB), axBudget: .priorityOnly, at: 2)
        #expect(still == WindowCapturePlan(ocr: .reuse(Self.ocr("second")), ax: .skippedForBudget))
        let allowed = detector.plan(for: Self.observe(image: Self.imageB), axBudget: .allowed, at: 3)
        #expect(allowed.ax == .redo(.imageChanged))
    }

    @Test("small changes that add up are caught: the reference is the image the result came from")
    func driftIsBounded() {
        var detector = Self.primed()
        var redoneAt: Int?
        // 每一批只比上一批多翻一位：相邻两批永远"相同"，但离最初的画面越来越远。
        for step in 1...12 {
            let image = ScreenFingerprint(layoutHash: (1 << UInt64(step)) - 1)
            if case .redo = detector.plan(for: Self.observe(image: image), axBudget: .allowed, at: UInt64(step)).ocr {
                redoneAt = step
                break
            }
        }
        #expect(redoneAt == ScreenFingerprint.sameLayoutThreshold + 1)
    }

    // MARK: - 强制刷新

    @Test("after too many consecutive reuses the extraction is redone once, then reuse resumes")
    func forcedRefreshByCount() {
        let limits = WindowChangeDetector.Limits(maxConsecutiveReuses: 3, maxReuseDuration: 1000, minimumRefreshInterval: 0)
        var detector = Self.primed(limits: limits)
        for batch in 1...3 {
            let plan = detector.plan(for: Self.observe(), axBudget: .allowed, at: UInt64(batch))
            #expect(plan == WindowCapturePlan(ocr: .reuse(Self.ocr("first")), ax: .reuse(Self.ax("first"))))
        }
        let forced = detector.plan(for: Self.observe(), axBudget: .allowed, at: 4)
        #expect(forced == WindowCapturePlan(ocr: .redo(.forcedRefresh), ax: .redo(.forcedRefresh)))
        detector.recordOCR(Self.ocr("refreshed"), windowId: 1, fingerprint: Self.imageA, at: 4)
        detector.recordAX(Self.ax("refreshed"), windowId: 1, fingerprint: Self.imageA, at: 4)
        let after = detector.plan(for: Self.observe(), axBudget: .allowed, at: 5)
        #expect(after == WindowCapturePlan(ocr: .reuse(Self.ocr("refreshed")), ax: .reuse(Self.ax("refreshed"))))
    }

    @Test("the count limit waits for the minimum interval; the duration limit applies on its own")
    func forcedRefreshByTime() {
        let limits = WindowChangeDetector.Limits(maxConsecutiveReuses: 2, maxReuseDuration: 300, minimumRefreshInterval: 30)
        var detector = Self.primed(limits: limits)
        // 事件触发下短时间里的很多批：次数早就超了，但还不到最短间隔。
        for batch in 1...10 {
            let plan = detector.plan(for: Self.observe(), axBudget: .allowed, at: UInt64(batch) * Self.second)
            #expect(plan.ocr == .reuse(Self.ocr("first")), "batch \(batch)")
        }
        #expect(detector.plan(for: Self.observe(), axBudget: .allowed, at: 30 * Self.second).ocr == .redo(.forcedRefresh))

        // 批次很少时按时长。
        var sparse = Self.primed(limits: limits)
        #expect(sparse.plan(for: Self.observe(), axBudget: .allowed, at: 299 * Self.second).ocr == .reuse(Self.ocr("first")))
        var late = Self.primed(limits: limits)
        #expect(late.plan(for: Self.observe(), axBudget: .allowed, at: 300 * Self.second).ocr == .redo(.forcedRefresh))
    }

    @Test("a forced AX refresh of a background window still needs budget")
    func forcedRefreshNeedsBudget() {
        let limits = WindowChangeDetector.Limits(maxConsecutiveReuses: 1, maxReuseDuration: 1000, minimumRefreshInterval: 0)
        var detector = Self.primed(limits: limits)
        _ = detector.plan(for: Self.observe(), axBudget: .allowed, at: 1)
        let plan = detector.plan(for: Self.observe(), axBudget: .priorityOnly, at: 2)
        #expect(plan == WindowCapturePlan(ocr: .redo(.forcedRefresh), ax: .reuse(Self.ax("first"))))
    }

    // MARK: - 状态表

    @Test("state is dropped when a window disappears, so it starts over when it comes back")
    func prune() {
        var detector = Self.primed()
        _ = detector.plan(for: Self.observe(2), axBudget: .allowed, at: 1)
        #expect(detector.trackedWindowCount == 2)
        detector.prune(keeping: [2])
        #expect(detector.trackedWindowCount == 1)
        let back = detector.plan(for: Self.observe(1), axBudget: .allowed, at: 2)
        #expect(back == WindowCapturePlan(ocr: .redo(.noPrevious), ax: .redo(.noPrevious)))
        // 迟到的结果不会让已清掉的窗口复活。
        detector.prune(keeping: [])
        detector.recordOCR(Self.ocr("late"), windowId: 1, fingerprint: Self.imageA, at: 3)
        detector.recordAX(Self.ax("late"), windowId: 1, fingerprint: Self.imageA, at: 3)
        #expect(detector.trackedWindowCount == 0)
    }

    @Test("the state table is bounded: the window seen longest ago is evicted")
    func bounded() {
        var detector = WindowChangeDetector(limits: .init(maxTrackedWindows: 3))
        for id in 1...3 {
            _ = detector.plan(for: Self.observe(UInt32(id)), axBudget: .allowed, at: UInt64(id))
            detector.recordOCR(Self.ocr("w\(id)"), windowId: UInt32(id), fingerprint: Self.imageA, at: UInt64(id))
        }
        // 窗口 1 又出现了一次，最久没出现的变成窗口 2。
        _ = detector.plan(for: Self.observe(1), axBudget: .allowed, at: 10)
        for id in 4...50 {
            _ = detector.plan(for: Self.observe(UInt32(id)), axBudget: .allowed, at: UInt64(100 + id))
            #expect(detector.trackedWindowCount == 3)
        }
        _ = detector.plan(for: Self.observe(60), axBudget: .allowed, at: 11)
        #expect(detector.trackedWindowCount == 3)
        #expect(detector.plan(for: Self.observe(2), axBudget: .allowed, at: 200).ocr == .redo(.noPrevious))
    }
}
