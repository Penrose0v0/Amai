import AmaiCore
import CoreGraphics
import Foundation
import Testing
@testable import AmaiPerception

@Suite("TriggerDetector")
struct TriggerDetectorTests {
    /// 用节拍模型的计数源按固定周期轮询检测器，返回 (发现时刻毫秒, 信号)。
    private func run(
        _ detector: inout TriggerDetector, source: BeatCounterSource, clock: TriggerClock,
        from: Int, to: Int, every: Int = 200
    ) -> [(at: Int, signal: TriggerSignal)] {
        var found: [(Int, TriggerSignal)] = []
        for at in stride(from: from, through: to, by: every) {
            clock.set(ms: at)
            for signal in detector.ingest(source.sample(), at: ms(at)) { found.append((at, signal)) }
        }
        return found
    }

    // MARK: - 基线与点击

    @Test("the first sample only sets the baseline, whatever the counts are")
    func baseline() {
        var detector = TriggerDetector()
        let first = EventCounterSample(keyDown: 900, leftMouseDown: 40, scrollWheel: 7_000)
        #expect(detector.ingest(first, at: ms(0)).isEmpty)
        #expect(detector.ingest(first, at: ms(5_000)).isEmpty)
        #expect(detector.nextDeadline == nil)
    }

    @Test("any mouse button going down is a click carrying the mouse location", arguments: [0, 1, 2])
    func click(button: Int) {
        var detector = TriggerDetector()
        var sample = EventCounterSample(mouseLocation: CGPoint(x: 1, y: 1))
        _ = detector.ingest(sample, at: ms(0))
        switch button {
        case 0: sample.leftMouseDown += 1
        case 1: sample.rightMouseDown += 1
        default: sample.otherMouseDown += 1
        }
        sample.mouseLocation = CGPoint(x: 640, y: 360)
        let signals = detector.ingest(sample, at: ms(200))
        #expect(signals == [TriggerSignal(.click, at: ms(200), location: CGPoint(x: 640, y: 360))])
        // 计数没有再变就没有新的点击。
        #expect(detector.ingest(sample, at: ms(400)).isEmpty)
    }

    @Test("several clicks inside one counter beat are one signal, and no count is exposed")
    func clicksInOneBeat() {
        var detector = TriggerDetector()
        var sample = EventCounterSample()
        _ = detector.ingest(sample, at: ms(0))
        sample.leftMouseDown += 3
        let signals = detector.ingest(sample, at: ms(200))
        #expect(signals.count == 1)
        #expect(signals[0].trigger.detail == nil)
    }

    @Test("a counter that wraps or resets counts as a change and does not trap")
    func counterWrap() {
        var detector = TriggerDetector()
        _ = detector.ingest(EventCounterSample(keyDown: .max, leftMouseDown: .max), at: ms(0))
        let signals = detector.ingest(EventCounterSample(keyDown: 2, leftMouseDown: 0), at: ms(200))
        #expect(signals.map(\.kind) == [.click])
        #expect(detector.ingest(EventCounterSample(keyDown: 2, leftMouseDown: 0), at: ms(1_700)).map(\.kind) == [.typingPause])
    }

    // MARK: - 输入停顿

    @Test("typing pause fires once, 1500 ms after the last observed key count change")
    func typingPause() {
        var detector = TriggerDetector()
        var sample = EventCounterSample()
        _ = detector.ingest(sample, at: ms(0))
        for at in stride(from: 200, through: 1_000, by: 200) {
            sample.keyDown += 2
            #expect(detector.ingest(sample, at: ms(at)).isEmpty)
        }
        #expect(detector.nextDeadline == ms(2_500))
        #expect(detector.ingest(sample, at: ms(2_400)).isEmpty)
        let signals = detector.ingest(sample, at: ms(2_600))
        #expect(signals == [TriggerSignal(.typingPause, at: ms(2_600))])
        #expect(signals[0].location == nil)
        #expect(detector.ingest(sample, at: ms(4_800)).isEmpty)
        #expect(detector.nextDeadline == nil)
    }

    @Test("with the 500 ms counter beat, continuous typing never looks like a pause")
    func typingUnderBeat() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        // 3.05 秒里每 100 ms 一次按键；计数只在 500 ms 的节拍上可见。
        source.add(.key, from: 50, to: 3_050, every: 100)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 8_000)

        #expect(found.count == 1)
        #expect(found.first?.signal.kind == .typingPause)
        #expect(found.first?.signal.trigger.detail == nil)
        // 最后一次按键在 3050 ms：计数在 3500 的节拍上可见，轮询在 3600 发现，静默 1500 ms 后的第一次轮询是 5200。
        // 一般的界限：最后一次按键之后 [N, N + 节拍 + 轮询周期 × 2)。
        let delay = (found.first?.at ?? 0) - 3_050
        #expect(found.first?.at == 5_200)
        #expect(delay >= 1_500 && delay < 1_500 + 500 + 400)
    }

    @Test("an input rhythm with gaps shorter than the threshold is one burst; longer gaps split it")
    func typingGaps() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.key, from: 100, to: 1_000, every: 100)
        // 停 900 ms（不到阈值）后继续。
        source.add(.key, from: 1_900, to: 2_500, every: 100)
        // 停 3 秒（超过阈值）后再输入一段。
        source.add(.key, from: 5_500, to: 6_000, every: 100)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 10_000)
        #expect(found.map(\.signal.kind) == [.typingPause, .typingPause])
        #expect(found.map(\.at) == [4_200, 7_600])
    }

    @Test("sustained typing without a pause fires the fallback every M seconds, then the real pause")
    func typingSustained() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.key, from: 100, to: 25_000, every: 150)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 30_000)

        #expect(found.map(\.signal.kind) == [.typingPause, .typingPause, .typingPause])
        #expect(found.map(\.signal.trigger.detail) == ["sustained", "sustained", nil])
        // 第一次计数变化在 600 ms 被发现；兜底在其后 10 秒、再 10 秒。
        #expect(found.map(\.at) == [10_600, 20_600, 26_600])
    }

    @Test("the sustained fallback is configurable")
    func typingSustainedConfigurable() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.key, from: 100, to: 9_000, every: 150)
        var config = TriggerDetector.Configuration.default
        config.typingSustained = 4
        var detector = TriggerDetector(configuration: config)
        let found = run(&detector, source: source, clock: clock, from: 0, to: 9_000)
        #expect(found.map(\.at) == [4_600, 8_600])
        #expect(found.allSatisfy { $0.signal.trigger.detail == TriggerDetector.sustainedDetail })
    }

    @Test("a delayed poll does not lose a pause: it is reported late, once")
    func stalledPolling() {
        var detector = TriggerDetector()
        var sample = EventCounterSample()
        _ = detector.ingest(sample, at: ms(0))
        sample.keyDown += 5
        #expect(detector.ingest(sample, at: ms(200)).isEmpty)
        // 轮询停了 20 秒（进程被挂起）：计数没变，说明这期间没有输入。
        let signals = detector.ingest(sample, at: ms(20_200))
        #expect(signals.map(\.kind) == [.typingPause])
        #expect(signals[0].trigger.detail == nil)
        #expect(detector.ingest(sample, at: ms(20_400)).isEmpty)
    }

    // MARK: - 滚动停止

    @Test("scroll stop fires 700 ms after the last scroll count change, with the location of the last scroll")
    func scrollStop() {
        var detector = TriggerDetector()
        var sample = EventCounterSample(mouseLocation: CGPoint(x: 100, y: 100))
        _ = detector.ingest(sample, at: ms(0))
        sample.scrollWheel += 12
        sample.mouseLocation = CGPoint(x: 300, y: 400)
        #expect(detector.ingest(sample, at: ms(200)).isEmpty)
        sample.scrollWheel += 8
        sample.mouseLocation = CGPoint(x: 310, y: 420)
        #expect(detector.ingest(sample, at: ms(600)).isEmpty)
        #expect(detector.nextDeadline == ms(1_300))

        // 停止之后鼠标移到了别处：信号带的仍是最后一次滚动时的位置。
        sample.mouseLocation = CGPoint(x: 900, y: 50)
        #expect(detector.ingest(sample, at: ms(1_200)).isEmpty)
        let signals = detector.ingest(sample, at: ms(1_400))
        #expect(signals == [TriggerSignal(.scrollStop, at: ms(1_400), location: CGPoint(x: 310, y: 420))])
        #expect(detector.ingest(sample, at: ms(3_000)).isEmpty)
    }

    @Test("with the 500 ms counter beat, continuous scrolling yields exactly one stop")
    func scrollUnderBeat() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.scroll, from: 20, to: 2_420, every: 16)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 6_000)
        #expect(found.map(\.signal.kind) == [.scrollStop])
        // 最后一次滚动在 2420 ms：计数在 2500 的节拍上可见，轮询在 2600 发现，静默 700 ms 后的第一次轮询是 3400。
        #expect(found.first?.at == 3_400)
    }

    @Test("a 200 ms scroll-stop threshold is overturned by the counter beat (why E1 rejected it)")
    func scrollThresholdBelowBeat() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.scroll, from: 20, to: 2_420, every: 16)
        var config = TriggerDetector.Configuration.default
        config.scrollStop = 0.2
        var detector = TriggerDetector(configuration: config)
        let found = run(&detector, source: source, clock: clock, from: 0, to: 6_000, every: 100)
        // 一次连续滚动被判成多次"停止"：计数在两个节拍之间不变。
        #expect(found.count > 1)

        // 这样的配置在装配时就被拒绝；阈值必须大于节拍。
        var whole = CaptureTriggerConfiguration.default
        for tooShort in [0.2, 0.5] {
            whole.detector.scrollStop = tooShort
            #expect(throws: CaptureTriggerConfiguration.ValidationError.quietThresholdTooShort(tooShort)) { try whole.validate() }
        }
        whole.detector.scrollStop = 0.7
        #expect(throws: Never.self) { try whole.validate() }
    }

    @Test("sustained scrolling fires the fallback, then the real stop")
    func scrollSustained() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.scroll, from: 20, to: 12_000, every: 50)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 15_000)
        #expect(found.map(\.signal.trigger.detail) == ["sustained", "sustained", nil])
        #expect(found.map(\.at) == [5_600, 10_600, 12_800])
        #expect(found.allSatisfy { $0.signal.kind == .scrollStop && $0.signal.location != nil })
    }

    @Test("typing, scrolling and clicking are tracked independently")
    func independentChannels() {
        let clock = TriggerClock()
        let source = BeatCounterSource(clock: clock)
        source.add(.key, from: 100, to: 900, every: 100)
        source.add(.scroll, from: 1_100, to: 1_400, every: 20)
        source.add(.leftClick, at: 2_700)
        var detector = TriggerDetector()
        let found = run(&detector, source: source, clock: clock, from: 0, to: 5_000)
        #expect(found.map(\.signal.kind) == [.scrollStop, .typingPause, .click])
        // 滚动：1500 的节拍 → 1600 发现 → 2300 到期 → 2400 报出。输入：1000 发现 → 2500 到期 → 2600。点击：3000 的节拍。
        #expect(found.map(\.at) == [2_400, 2_600, 3_000])
    }

    // MARK: - 应用与窗口

    @Test("app activation is an appSwitch; the same pid again is not")
    func appSwitch() {
        var detector = TriggerDetector()
        #expect(detector.appActivated(pid: 100, at: ms(10)) == TriggerSignal(.appSwitch, at: ms(10)))
        #expect(detector.appActivated(pid: 100, at: ms(20)) == nil)
        #expect(detector.appActivated(pid: 200, at: ms(30))?.kind == .appSwitch)
        #expect(detector.appActivated(pid: 100, at: ms(40))?.kind == .appSwitch)
    }

    @Test("focused window: first call is the baseline; a different window of the same process is windowFocus")
    func windowFocus() {
        var detector = TriggerDetector()
        #expect(detector.focusedWindowChanged(windowId: 1, pid: 100, at: ms(0)) == nil)
        #expect(detector.focusedWindowChanged(windowId: 2, pid: 100, at: ms(100)) == TriggerSignal(.windowFocus, at: ms(100)))
        #expect(detector.focusedWindowChanged(windowId: 2, pid: 100, at: ms(200)) == nil)
        // 没有可识别的焦点窗口也是一种状态。
        #expect(detector.focusedWindowChanged(windowId: nil, pid: 100, at: ms(300))?.kind == .windowFocus)
        #expect(detector.focusedWindowChanged(windowId: 1, pid: 100, at: ms(400))?.kind == .windowFocus)
    }

    @Test("a focus change across processes is one appSwitch, whichever source reports it first")
    func crossProcessFocus() {
        // 激活通知先到。
        var first = TriggerDetector()
        _ = first.focusedWindowChanged(windowId: 1, pid: 100, at: ms(0))
        #expect(first.appActivated(pid: 200, at: ms(100))?.kind == .appSwitch)
        #expect(first.focusedWindowChanged(windowId: 9, pid: 200, at: ms(150)) == nil)
        #expect(first.focusedWindowChanged(windowId: 10, pid: 200, at: ms(900))?.kind == .windowFocus)

        // 窗口清单先发现。
        var second = TriggerDetector()
        _ = second.focusedWindowChanged(windowId: 1, pid: 100, at: ms(0))
        #expect(second.focusedWindowChanged(windowId: 9, pid: 200, at: ms(100))?.kind == .appSwitch)
        #expect(second.appActivated(pid: 200, at: ms(150)) == nil)

        // 没有激活通知的情况（不激活应用的浮动面板拿到焦点，再还回去）。
        var third = TriggerDetector()
        _ = third.focusedWindowChanged(windowId: 1, pid: 100, at: ms(0))
        #expect(third.focusedWindowChanged(windowId: 50, pid: 300, at: ms(100))?.kind == .appSwitch)
        #expect(third.focusedWindowChanged(windowId: 1, pid: 100, at: ms(900))?.kind == .appSwitch)
    }

    // MARK: - 重置

    @Test("reset drops everything: input and switches while not observing are not replayed")
    func reset() {
        var detector = TriggerDetector()
        var sample = EventCounterSample()
        _ = detector.ingest(sample, at: ms(0))
        _ = detector.focusedWindowChanged(windowId: 1, pid: 100, at: ms(0))
        sample.keyDown += 3
        sample.scrollWheel += 3
        #expect(detector.ingest(sample, at: ms(200)).isEmpty)
        #expect(detector.nextDeadline != nil)

        detector.reset()
        #expect(detector.nextDeadline == nil)
        // 暂停期间又有点击、输入，焦点也换了窗口。
        sample.keyDown += 40
        sample.leftMouseDown += 6
        #expect(detector.ingest(sample, at: ms(60_000)).isEmpty)
        #expect(detector.ingest(sample, at: ms(62_000)).isEmpty)
        #expect(detector.focusedWindowChanged(windowId: 7, pid: 100, at: ms(62_000)) == nil)

        // 恢复之后的新输入照常产生信号。
        sample.leftMouseDown += 1
        #expect(detector.ingest(sample, at: ms(62_200)).map(\.kind) == [.click])
    }
}
