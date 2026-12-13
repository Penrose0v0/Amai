import Foundation

/// 概览算法的参数。取值来自 E7（`eval/experiments/E7-perception-overview`）的合成数据，没有在真实数据上调过；
/// 不对外公开，调用方只给预算。
struct OverviewParameters: Sendable, Equatable {
    /// `idle_seconds` 不小于它的采集算空闲。与抽取层判断"无输入"的阈值一致。
    var idleSeconds = 60.0
    /// 相邻两次采集相隔超过它，中间算没有采集；前一次采集不向后延伸时长。
    var maxCaptureGap = 120.0
    /// 同一个窗口里，相邻两次提取的文字集合的相似度（Jaccard）低于它时切开。
    var similarityCut = 0.25
    /// 合并代价低于它的边界总是合并，与预算无关：只停留一小会儿的窗口、读长文时的每一屏不单独成段。
    /// 按合并代价的算法，相当于：同一个应用里停留不到 40 秒的窗口、不同应用之间不到 20 秒的切换、30 秒以内的跳过。
    var mergeFloor = 60.0
    /// 段头（时间、窗口、标识）最多占预算的比例；超过时继续合并，其余留给摘录。
    var headerShare = 0.4
    var maxContextsShown = 3
    var maxAppsShown = 5
    /// 一行摘录的最大长度（标量数）。
    var maxLineScalars = 64
    /// 选摘录时，长度超过它的行不再因为更长而优先。
    var scoreCap = 48
    /// 段在摘录分配中的权重：(活动秒数 × 新增块数) 的这个次幂。越小，长的段占的份额越少。
    var weightExponent = 0.5
    /// 一个段每得到这么多次分配，其中一次用来多给一个感知数据标识（如果它能多覆盖至少 `minReferenceGain` 个新增块）。
    var referenceEvery = 2
    var minReferenceGain = 4
    var maxObservationRefs = 12
    // 以下几项针对"短暂出现的窗口在段内被长时间的工作淹没"（E13，`eval/experiments/E13-transient-information`）。
    /// 段内的摘录按窗口分配（2026-12-13）：每个有新增内容的窗口先各得一行，窗口之间按权重排先后——权重综合窗口在段里的停留时长
    /// 与新增内容的量（√(停留秒数 × 新增内容的得分之和 / scoreCap)），所以行数不够分给所有窗口时，停留久、新内容多的窗口优先；
    /// 之后的行按 权重 / (2 × 已得行数 + 1) 轮流加深。窗口内的行按新增内容的先后分层、每层取得分最高的一行。
    /// false 时整段的新增内容一起分层，不分窗口。
    var excerptPerContext = true
    /// 计算窗口权重时停留时长的下限（秒）：没有停留时长的窗口（段里最后一次采集）也有一点权重。
    var minWindowSeconds = 2.0
    /// 摘录得分里，每一类线索（时间、请求与约定，见 `OverviewCues`）加的分。0 表示只看长度。
    var cueBonus = 24
    /// 段内的感知数据标识先覆盖还没有标识的窗口，再按"多覆盖新增内容"加深。
    var referencePerContext = true
    /// 窗口级采集里没有焦点的可见窗口：它们新出现的文字按窗口列在段下（"后台"），至多占预算的这个比例。0 表示不列。
    var backgroundShare = 0.15
    /// 摘录用这一行所在界面元素的辅助功能文字（"标签"，见 `ElementLabels`）代替识别出的那一行：聊天消息因此带上发言人。
    /// 只换已经选中的行的文字，不参与切分、新增内容的计数与选行。标签比这一行最多多出这么多字符；0 表示不换。
    var labelExtraScalars = ElementLabels.maxExtraScalars
    var labelHeightMultiple = ElementLabels.maxHeightMultiple
}

/// 一段时间的采集，**已经按访问主体过滤**：只含该主体看得到的采集、窗口字段与内容块。
/// 概览只由它算出来，所以看不到的东西不可能通过切分方式影响输出。
struct OverviewTimeline: Sendable {
    struct Step: Sendable {
        var time: Double
        /// 不小于 0 时是被隐私策略跳过的采集，值为 `skipReasons` 的下标。
        var skipReason: Int32 = -1
        var isIdle = false
        /// `contexts` 的下标；没有窗口信息时为 -1。
        var context: Int32 = -1
        /// `contents` 的下标；没有可见的文字时为 -1。
        var content: Int32 = -1
        var observationId: String?
    }

    /// 窗口元数据里可见的部分。看不到的字段为 nil：只有不可见字段不同的两个窗口在这里是同一个。
    struct Context: Sendable, Hashable {
        var appName: String?
        var bundleId: String?
        var windowTitle: String?
    }

    struct Block: Sendable {
        var id: Int64
        /// 文字的指纹。跨窗口、跨位置相同：同一行文字滚动到别处、或窗口标题变了之后再出现，不算新内容。
        var key: UInt64
        var scalars: Int32
        /// 这一行按摘录写出来（截断之后）的开销。
        var units: Int32
        /// `OverviewCues.count(in:)`；没有计算时为 0。
        var cues: Int8 = 0
    }

    /// 一次采集里没有焦点、但有可见文字的窗口（窗口级采集）。按 `step` 排序。
    struct Background: Sendable {
        var step: Int32
        var context: Int32
        var content: Int32
        var observationId: String
    }

    var steps: [Step] = []
    var contexts: [Context] = []
    var skipReasons: [String] = []
    var blocks: [Block] = []
    /// 每份内容里可见的块（`blocks` 的下标），按阅读顺序；同一行文字只留第一次出现。
    var contents: [[Int32]] = []
    var background: [Background] = []
    /// 落在输入框里的行（尚未发送的草稿）：感知数据标识 → 内容块标识。按感知数据记，因为同一行文字在别处可能是已发出的消息。
    var drafts: [String: Set<Int64>] = [:]

    /// 识别出的一行所在界面元素的辅助功能文字：它的内容块标识，与按摘录写出来（截断之后）的开销。
    struct Label: Sendable, Equatable {
        var id: Int64
        var units: Int32
    }

    /// 摘录时代替识别行的标签：感知数据标识 → 识别行的块标识 → 标签。按感知数据记：同一行文字换一个画面就可能在另一个元素里。
    var labels: [String: [Int64: Label]] = [:]

    func isDraft(_ block: Int32, in observation: String?) -> Bool {
        guard let observation, let ids = drafts[observation] else { return false }
        return ids.contains(blocks[Int(block)].id)
    }

    func label(_ block: Int32, in observation: String?) -> Label? {
        guard let observation, let found = labels[observation] else { return nil }
        return found[blocks[Int(block)].id]
    }
}

/// 由过滤后的时间线算出概览。纯函数：没有数据库访问（摘录的文字由调用方按块标识取回），没有随机性，
/// 所有"取最大 / 最小"在并列时取最靠前的一个。
///
/// 步骤：
/// 1. 把采集切成原子段：空档、跳过与空闲的起止、窗口变化、同一窗口里内容集合的相似度骤降。
/// 2. 自底向上合并相邻的段：每次合并代价最小的边界（代价 = 边界强度 × 较短一侧的时长），
///    直到没有低于下限的边界、且段头的总开销不超过预算的一部分。预算越小段越粗，但时间不会被丢掉。
/// 3. 把余下的预算分给各段：先保证每个有新内容的段一行摘录，再按权重加深；
///    段内的行再按窗口分配（`OverviewParameters.excerptPerContext`），窗口内在新增内容的先后顺序上分层，每层取得分最高的一行。
///    一个段得到的分配里，隔一次用来多给一个感知数据标识（选还能多覆盖最多新增内容的那次采集）；
///    分到摘录的窗口至少有一个自己的标识。段里有几个窗口时，摘录与标识按窗口分组写出。
enum OverviewBuilder {
    static func build(
        _ timeline: OverviewTimeline, from: Date, to: Date, budget: OverviewBudget, isFiltered: Bool,
        parameters: OverviewParameters = OverviewParameters(),
        observationLabel: @escaping (String) -> String = { $0 },
        texts: (_ blockIds: [Int64]) throws -> [Int64: String]
    ) rethrows -> PerceptionOverview {
        var work = Work(
            timeline: timeline, from: from, to: to, budget: budget, isFiltered: isFiltered, parameters: parameters, label: observationLabel
        )
        work.findNovelBlocks()
        work.cutIntoAtoms()
        work.merge()
        let plan = work.allocate()
        let wanted = plan.flatMap { piece in
            piece.lines.map { work.shown(line: $0).id } + piece.background.map { work.shown(background: $0.line).id }
        }
        let found = try texts(wanted)
        var overview = work.assemble(plan, texts: found)
        // 开销是逐行累加的，正常情况下这里不会超；仍然以渲染结果为准再核一遍，保证"不超过预算"是无条件成立的。
        if budget.units(of: overview.rendered(timeZone: TimeZone(secondsFromGMT: 0)!)) > budget.unitLimit {
            overview = work.assemble(plan.map { Plan(piece: $0.piece, lines: [], references: Array($0.references.prefix(1))) }, texts: [:])
            if budget.units(of: overview.rendered(timeZone: TimeZone(secondsFromGMT: 0)!)) > budget.unitLimit {
                overview = work.assemble([], texts: [:])
            }
        }
        return overview
    }

    struct Plan {
        var piece: Int
        /// `novel` 的下标。
        var lines: [Int]
        /// 步的下标：它们的主感知数据作为这一段的检索入口。
        var references: [Int]
        /// 列出的后台窗口：`backgroundNovel` 的下标（这个窗口在段内得分最高的一行）与它在段内新增的行数。
        var background: [(line: Int, count: Int)] = []
    }

    private enum Kind: Int {
        case activity, idle, skipped, gap
    }

    private struct ContextTally {
        var seconds = 0.0
        var captures = 0
        var first: Int
    }

    /// 一个段：时间线上连续的一段采集（空档没有采集）。原子段与合并后的段是同一个结构。
    private struct Piece {
        var lo: Int
        var hi: Int
        var start: Double
        var end: Double
        /// 下标即 `Kind`。
        var seconds = [0.0, 0.0, 0.0, 0.0]
        var captures = [0, 0, 0, 0]
        var contexts: [Int32: ContextTally] = [:]
        var reasons: [Int32: ContextTally] = [:]
        var switches = 0
        var firstObserved = -1
        var lastObserved = -1
        var firstContent: Int32 = -1
        var lastContent: Int32 = -1
        var previous = -1
        var next = -1
        var headerUnits = 0
        /// 与下一个段合并的代价。
        var cost = Double.infinity

        var duration: Double { end - start }

        /// 有采集内容的时长（活动与空闲）。
        var observedSeconds: Double { seconds[Kind.activity.rawValue] + seconds[Kind.idle.rawValue] }

        /// 段的类别按"里面有什么"定，而不是按哪一类占的时间最长：只要有采到内容的采集，它就是活动段或空闲段
        ///（两者之间取时间长的），并入的跳过与空档只作为附注。这样一个被合并的段永远不会把采到的活动显示成"无采集"。
        var kind: Kind {
            let activity = Kind.activity.rawValue, idle = Kind.idle.rawValue
            if captures[activity] + captures[idle] > 0 {
                return (seconds[idle], captures[idle]) > (seconds[activity], captures[activity]) ? .idle : .activity
            }
            return captures[Kind.skipped.rawValue] > 0 ? .skipped : .gap
        }
    }

    private struct Work {
        let timeline: OverviewTimeline
        let from: Date
        let to: Date
        let budget: OverviewBudget
        let isFiltered: Bool
        let parameters: OverviewParameters
        let style: OverviewText.Style
        /// 感知数据标识的写法（短标识）。
        let label: (String) -> String

        /// 每一步到下一步的时长；后面是空档或范围结束时为 0。
        var dwell: [Double] = []
        /// 在这个时间范围内第一次出现的文字，按出现的先后。
        var novel: [(block: Int32, step: Int32)] = []
        /// `novel[novelStart[i]..<novelStart[i + 1]]` 是第 i 步带来的新文字。
        var novelStart: [Int] = []
        /// 后台窗口里新出现的文字：主感知数据里（到这一步为止）没出现过、后台窗口里也是第一次出现。
        /// 与 `novel` 分开计：主时间线的切分、合并与"新增"的数目不受后台窗口影响。
        var backgroundNovel: [(block: Int32, surface: Int32)] = []
        /// `backgroundNovel[backgroundStart[i]..<backgroundStart[i + 1]]` 是第 i 步的后台窗口带来的。
        var backgroundStart: [Int] = []
        var sortedKeys: [[UInt64]] = []
        var pieces: [Piece] = []
        var head = -1
        var atomCount = 0

        init(
            timeline: OverviewTimeline, from: Date, to: Date, budget: OverviewBudget, isFiltered: Bool, parameters: OverviewParameters,
            label: @escaping (String) -> String
        ) {
            self.label = label
            self.timeline = timeline
            self.from = from
            self.to = to
            self.budget = budget
            self.isFiltered = isFiltered
            self.parameters = parameters
            style = OverviewText.Style(from: from, to: to)
            let steps = timeline.steps
            dwell = steps.indices.map { index in
                guard index + 1 < steps.count else { return 0 }
                let gap = steps[index + 1].time - steps[index].time
                return gap > parameters.maxCaptureGap ? 0 : gap
            }
            sortedKeys = timeline.contents.map { content in content.map { timeline.blocks[Int($0)].key }.sorted() }
        }

        // MARK: 1. 新内容与原子段

        mutating func findNovelBlocks() {
            var seen = Set<UInt64>()
            var processed = [Bool](repeating: false, count: timeline.contents.count)
            novelStart.reserveCapacity(timeline.steps.count + 1)
            var backgroundSeen = Set<UInt64>()
            var backgroundProcessed = Set<Int32>()
            var surface = 0
            for (index, step) in timeline.steps.enumerated() {
                novelStart.append(novel.count)
                backgroundStart.append(backgroundNovel.count)
                // 一份内容处理过一次之后，里面的文字都已经见过：画面不变的那些采集在这里直接跳过。
                if step.content >= 0, !processed[Int(step.content)] {
                    processed[Int(step.content)] = true
                    for block in timeline.contents[Int(step.content)] where seen.insert(timeline.blocks[Int(block)].key).inserted {
                        novel.append((block, Int32(index)))
                    }
                }
                while surface < timeline.background.count, timeline.background[surface].step < index { surface += 1 }
                while surface < timeline.background.count, timeline.background[surface].step == index {
                    let content = timeline.background[surface].content
                    if backgroundProcessed.insert(content).inserted {
                        for block in timeline.contents[Int(content)] {
                            let key = timeline.blocks[Int(block)].key
                            if !seen.contains(key), backgroundSeen.insert(key).inserted {
                                backgroundNovel.append((block, Int32(surface)))
                            }
                        }
                    }
                    surface += 1
                }
            }
            novelStart.append(novel.count)
            backgroundStart.append(backgroundNovel.count)
        }

        private func kind(ofStep index: Int) -> Kind {
            let step = timeline.steps[index]
            return step.skipReason >= 0 ? .skipped : step.isIdle ? .idle : .activity
        }

        /// 两份内容的文字集合的 Jaccard 相似度。
        private func similarity(_ a: Int32, _ b: Int32) -> Double {
            if a == b { return 1 }
            let x = sortedKeys[Int(a)], y = sortedKeys[Int(b)]
            var i = 0, j = 0, shared = 0
            while i < x.count, j < y.count {
                if x[i] == y[j] {
                    shared += 1
                    i += 1
                    j += 1
                } else if x[i] < y[j] {
                    i += 1
                } else {
                    j += 1
                }
            }
            let union = x.count + y.count - shared
            return union == 0 ? 1 : Double(shared) / Double(union)
        }

        private func gapPiece(from start: Double, to end: Double, before step: Int) -> Piece {
            var piece = Piece(lo: step, hi: step, start: start, end: end)
            piece.seconds[Kind.gap.rawValue] = end - start
            return piece
        }

        mutating func cutIntoAtoms() {
            let steps = timeline.steps
            let lower = from.timeIntervalSince1970, upper = to.timeIntervalSince1970
            guard !steps.isEmpty else {
                if upper > lower { pieces.append(gapPiece(from: lower, to: upper, before: 0)) }
                atomCount = pieces.count
                link()
                return
            }
            if steps[0].time - lower > parameters.maxCaptureGap {
                pieces.append(gapPiece(from: lower, to: steps[0].time, before: 0))
            }
            var current: Piece?
            for (index, step) in steps.enumerated() {
                let stepKind = kind(ofStep: index)
                if var open = current {
                    let previous = steps[index - 1]
                    let gapBefore = step.time - previous.time > parameters.maxCaptureGap
                    var cut = gapBefore || stepKind != kind(ofStep: index - 1)
                    if !cut {
                        if stepKind == .skipped {
                            cut = step.skipReason != previous.skipReason
                        } else if step.context != previous.context {
                            cut = true
                        } else if step.content >= 0, open.lastContent >= 0 {
                            cut = similarity(open.lastContent, step.content) < parameters.similarityCut
                        }
                    }
                    if cut {
                        open.hi = index
                        open.end = gapBefore ? previous.time : step.time
                        pieces.append(open)
                        if gapBefore { pieces.append(gapPiece(from: previous.time, to: step.time, before: index)) }
                        current = nil
                    } else {
                        if step.context != previous.context { open.switches += 1 }
                        current = open
                    }
                }
                var open = current ?? Piece(lo: index, hi: index + 1, start: step.time, end: step.time)
                open.seconds[stepKind.rawValue] += dwell[index]
                open.captures[stepKind.rawValue] += 1
                if stepKind == .skipped {
                    open.reasons[step.skipReason, default: ContextTally(first: index)].seconds += dwell[index]
                    open.reasons[step.skipReason]?.captures += 1
                } else {
                    open.contexts[step.context, default: ContextTally(first: index)].seconds += dwell[index]
                    open.contexts[step.context]?.captures += 1
                    if open.firstObserved < 0 { open.firstObserved = index }
                    open.lastObserved = index
                    if step.content >= 0 {
                        if open.firstContent < 0 { open.firstContent = step.content }
                        open.lastContent = step.content
                    }
                }
                current = open
            }
            if var open = current {
                open.hi = steps.count
                open.end = steps[steps.count - 1].time
                pieces.append(open)
            }
            if upper - steps[steps.count - 1].time > parameters.maxCaptureGap {
                pieces.append(gapPiece(from: steps[steps.count - 1].time, to: upper, before: steps.count))
            }
            atomCount = pieces.count
            link()
        }

        private mutating func link() {
            head = pieces.isEmpty ? -1 : 0
            for index in pieces.indices {
                pieces[index].previous = index - 1
                pieces[index].next = index + 1 < pieces.count ? index + 1 : -1
                pieces[index].headerUnits = headerUnits(pieces[index])
            }
            for index in pieces.indices {
                pieces[index].cost = mergeCost(index)
            }
        }

        // MARK: 2. 合并

        /// 窗口的不同带来的边界强度：同一个窗口时取内容的不相似度，同一个应用的不同窗口其次，不同应用最强。
        private func contextFactor(_ a: Piece, _ b: Piece) -> Double {
            guard a.lastObserved >= 0, b.firstObserved >= 0 else { return 3 }
            let left = timeline.steps[a.lastObserved].context, right = timeline.steps[b.firstObserved].context
            if left == right {
                // 窗口与内容都没变（中间隔着一次被并掉的跳过或空闲）：没有理由分开。
                guard a.lastContent >= 0, b.firstContent >= 0 else { return 0.25 }
                return 1 - similarity(a.lastContent, b.firstContent)
            }
            guard left >= 0, right >= 0 else { return 3 }
            let x = timeline.contexts[Int(left)], y = timeline.contexts[Int(right)]
            return x.appName == y.appName && x.bundleId == y.bundleId ? 1.5 : 3
        }

        /// 把这个段与下一个段合并的代价。
        /// 两个活动段：边界强度 × 较短一侧有内容的时长——短的段先被并掉，长的段之间的边界留到最后。
        /// 活动段与空闲 / 跳过 / 空档：代价只看后者的时长——十来秒的跳过并入旁边的活动；
        /// 一段 d 分钟的空档，大致与两个各 0.7 d 分钟、不同应用的活动段之间的边界一样"值得保留"。
        private func mergeCost(_ index: Int) -> Double {
            let a = pieces[index]
            guard a.next >= 0 else { return .infinity }
            let b = pieces[a.next]
            switch (a.kind, b.kind) {
            case (.activity, .activity): return contextFactor(a, b) * min(a.observedSeconds, b.observedSeconds)
            case (.activity, _): return 2 * b.duration
            case (_, .activity): return 2 * a.duration
            case (.idle, .idle): return contextFactor(a, b) * min(a.duration, b.duration)
            case let (x, y): return (x == y ? 1 : 2) * min(a.duration, b.duration)
            }
        }

        mutating func merge() {
            var total = pieces.reduce(0) { $0 + $1.headerUnits }
            let allowance = Int(Double(budget.unitLimit) * parameters.headerShare)
            while true {
                var best = -1
                var index = head
                while index >= 0 {
                    if pieces[index].cost < (best < 0 ? .infinity : pieces[best].cost) { best = index }
                    index = pieces[index].next
                }
                guard best >= 0, pieces[best].cost < parameters.mergeFloor || total > allowance else { break }
                let other = pieces[best].next
                total -= pieces[best].headerUnits + pieces[other].headerUnits
                absorb(other, into: best)
                pieces[best].headerUnits = headerUnits(pieces[best])
                total += pieces[best].headerUnits
                pieces[best].cost = mergeCost(best)
                if pieces[best].previous >= 0 {
                    pieces[pieces[best].previous].cost = mergeCost(pieces[best].previous)
                }
            }
        }

        private mutating func absorb(_ other: Int, into index: Int) {
            let b = pieces[other]
            var a = pieces[index]
            if a.lastObserved >= 0, b.firstObserved >= 0,
               timeline.steps[a.lastObserved].context != timeline.steps[b.firstObserved].context {
                a.switches += 1
            }
            a.switches += b.switches
            a.hi = b.hi
            a.end = b.end
            for kind in 0..<4 {
                a.seconds[kind] += b.seconds[kind]
                a.captures[kind] += b.captures[kind]
            }
            a.contexts.merge(b.contexts) { ContextTally(seconds: $0.seconds + $1.seconds, captures: $0.captures + $1.captures, first: min($0.first, $1.first)) }
            a.reasons.merge(b.reasons) { ContextTally(seconds: $0.seconds + $1.seconds, captures: $0.captures + $1.captures, first: min($0.first, $1.first)) }
            if a.firstObserved < 0 { a.firstObserved = b.firstObserved }
            if b.lastObserved >= 0 { a.lastObserved = b.lastObserved }
            if a.firstContent < 0 { a.firstContent = b.firstContent }
            if b.lastContent >= 0 { a.lastContent = b.lastContent }
            a.next = b.next
            if b.next >= 0 { pieces[b.next].previous = index }
            pieces[index] = a
        }

        // MARK: 段的对外形式

        private func ordered(_ tallies: [Int32: ContextTally]) -> [(key: Int32, value: ContextTally)] {
            tallies.sorted { ($0.value.seconds, $0.value.captures, -$0.value.first) > ($1.value.seconds, $1.value.captures, -$1.value.first) }
        }

        private func segment(
            _ piece: Piece, id: Int, excerpts: [PerceptionOverview.Excerpt] = [], observationIds: [String] = []
        ) -> PerceptionOverview.Segment {
            let contexts = ordered(piece.contexts)
            let kind: PerceptionOverview.Segment.Kind = switch piece.kind {
            case .activity: .activity
            case .idle: .idle
            case .skipped: .skipped
            case .gap: .gap
            }
            return PerceptionOverview.Segment(
                id: id, kind: kind,
                start: Date(timeIntervalSince1970: piece.start), end: Date(timeIntervalSince1970: piece.end),
                captureCount: piece.captures.reduce(0, +),
                contexts: contexts.prefix(parameters.maxContextsShown).map { entry in
                    let context = entry.key >= 0 ? timeline.contexts[Int(entry.key)] : OverviewTimeline.Context()
                    return PerceptionOverview.ContextShare(
                        appName: context.appName, bundleId: context.bundleId, windowTitle: context.windowTitle,
                        seconds: entry.value.seconds, captureCount: entry.value.captures
                    )
                },
                contextCount: contexts.count,
                switchCount: piece.switches,
                activeSeconds: piece.seconds[Kind.activity.rawValue], idleSeconds: piece.seconds[Kind.idle.rawValue],
                skippedSeconds: piece.seconds[Kind.skipped.rawValue], gapSeconds: piece.seconds[Kind.gap.rawValue],
                skipReasons: ordered(piece.reasons).map { timeline.skipReasons[Int($0.key)] },
                newBlockCount: novelStart.isEmpty ? 0 : novelStart[piece.hi] - novelStart[piece.lo],
                excerpts: excerpts, observationIds: observationIds, groupedByWindow: grouped(piece)
            )
        }

        /// 段头加上必给的一个感知数据标识（分组的段还有各窗口的一行）的开销。合并过程中段号还不知道，按三位数估；
        /// 分配摘录之前会用实际的值重算。
        private func headerUnits(_ piece: Piece, id: Int = 999) -> Int {
            let reference = piece.firstObserved >= 0 && timeline.steps[piece.firstObserved].observationId != nil ? [piece.firstObserved] : []
            return headerLineUnits(piece, id: id) + bodyUnits(of: piece, Plan(piece: -1, lines: [], references: reference))
        }

        /// 段头这一行的开销。
        private func headerLineUnits(_ piece: Piece, id: Int) -> Int {
            budget.units(of: OverviewText.header(segment(piece, id: id), isFiltered: isFiltered, style: style))
        }

        /// 段里有不止一个窗口：段头只写窗口数，窗口、标识与摘录按窗口分组写出。
        private func grouped(_ piece: Piece) -> Bool { piece.contexts.count > 1 }

        /// 一个段的摘录与标识按窗口分组：窗口按在段里的时长排，组内的标识按给出的先后、摘录按出现的先后。
        /// 时长最长的几个窗口（与不分组时段头列出的一样多）总是列出，其余的有标识或摘录时列出。
        private func groups(of piece: Piece, _ plan: Plan) -> [(context: Int32, seconds: Double, references: [Int], lines: [Int])] {
            ordered(piece.contexts).enumerated().compactMap { rank, entry in
                let references = plan.references.filter { timeline.steps[$0].context == entry.key }
                let lines = plan.lines.filter { timeline.steps[Int(novel[$0].step)].context == entry.key }
                guard rank < parameters.maxContextsShown || !references.isEmpty || !lines.isEmpty else { return nil }
                return (entry.key, entry.value.seconds, references, lines)
            }
        }

        private func windowExcerpts(
            _ group: (context: Int32, seconds: Double, references: [Int], lines: [Int]), excerpts: [PerceptionOverview.Excerpt]
        ) -> PerceptionOverview.WindowExcerpts {
            let window = context(group.context)
            return PerceptionOverview.WindowExcerpts(
                appName: window.appName, bundleId: window.bundleId, windowTitle: window.windowTitle, seconds: group.seconds,
                observationIds: group.references.compactMap { timeline.steps[$0].observationId }, excerpts: excerpts
            )
        }

        private func context(_ index: Int32) -> OverviewTimeline.Context {
            index >= 0 ? timeline.contexts[Int(index)] : OverviewTimeline.Context()
        }

        /// 段头之下的部分（标识与摘录）写出来的开销，与 `PerceptionOverview.rendered` 的写法一致。
        private func bodyUnits(_ plan: Plan) -> Int { bodyUnits(of: pieces[plan.piece], plan) }

        private func bodyUnits(of piece: Piece, _ plan: Plan) -> Int {
            let labels = { (steps: [Int]) in steps.compactMap { self.timeline.steps[$0].observationId }.map(self.label) }
            guard grouped(piece) else {
                let refs = labels(plan.references)
                return (refs.isEmpty ? 0 : budget.units(of: OverviewText.observationLine(refs))) + plan.lines.reduce(0) { $0 + lineUnits($1) }
            }
            return groups(of: piece, plan).reduce(0) { total, group in
                total + budget.units(of: OverviewText.windowLine(windowExcerpts(group, excerpts: []), labels: labels(group.references)))
                    + group.lines.reduce(0) { $0 + lineUnits($1) }
            }
        }

        // MARK: 3. 分配摘录

        /// 逐个给出一个段里"还能多覆盖最多新增内容"的那次采集。
        private struct ReferencePicker {
            var uncovered: Set<UInt64>
            /// 段内出现过的不同内容，与它第一次出现的那一步。
            var contents: [(content: Int32, step: Int)]
            var fallback: Int?
            /// 先覆盖还没有标识的窗口：已经有标识的窗口在这里。
            var perContext = false
            var coveredContexts = Set<Int32>()

            mutating func next(_ timeline: OverviewTimeline) -> (step: Int, gain: Int)? {
                var best: (step: Int, gain: Int, fresh: Bool)?
                for entry in contents {
                    let gain = timeline.contents[Int(entry.content)].count { uncovered.contains(timeline.blocks[Int($0)].key) }
                    guard gain > 0 else { continue }
                    let fresh = perContext && !coveredContexts.contains(timeline.steps[entry.step].context)
                    if best == nil || (fresh ? 1 : 0, gain) > (best!.fresh ? 1 : 0, best!.gain) { best = (entry.step, gain, fresh) }
                }
                if let best { return (best.step, best.gain) }
                defer { fallback = nil }
                return fallback.map { ($0, 0) }
            }

            /// 某个窗口里还能多覆盖最多新增内容的那次采集（并列取先出现的）。都覆盖过了也给一个：分到摘录的窗口要有自己的标识。
            func next(in context: Int32, _ timeline: OverviewTimeline) -> Int? {
                var best: (step: Int, gain: Int)?
                for entry in contents where timeline.steps[entry.step].context == context {
                    let gain = timeline.contents[Int(entry.content)].count { uncovered.contains(timeline.blocks[Int($0)].key) }
                    if best == nil || gain > best!.gain { best = (entry.step, gain) }
                }
                return best?.step
            }

            mutating func take(_ step: Int, _ timeline: OverviewTimeline) {
                coveredContexts.insert(timeline.steps[step].context)
                let content = timeline.steps[step].content
                guard content >= 0 else { return }
                for block in timeline.contents[Int(content)] {
                    uncovered.remove(timeline.blocks[Int(block)].key)
                }
            }
        }

        private func referencePicker(_ piece: Piece) -> ReferencePicker {
            var seen = Set<Int32>()
            var contents: [(Int32, Int)] = []
            for index in piece.lo..<piece.hi {
                let content = timeline.steps[index].content
                if content >= 0, timeline.steps[index].observationId != nil, seen.insert(content).inserted {
                    contents.append((content, index))
                }
            }
            let keys = novel[novelStart[piece.lo]..<novelStart[piece.hi]].map { timeline.blocks[Int($0.block)].key }
            let fallback = (piece.lo..<piece.hi).first { timeline.steps[$0].skipReason < 0 && timeline.steps[$0].observationId != nil }
            return ReferencePicker(uncovered: Set(keys), contents: contents, fallback: fallback, perContext: parameters.referencePerContext)
        }

        /// 一行文字作为摘录的价值：长度（不到 4 个字符的按钮、菜单项为 0，超过 `scoreCap` 的不再增加），
        /// 加上每类线索 `cueBonus`（时间、请求与约定；见 `OverviewCues`）。
        private func score(_ index: Int) -> Int {
            let entry = novel[index]
            return blockScore(timeline.blocks[Int(entry.block)], draft: isDraft(index))
        }

        /// 草稿不加线索分：输入框里的"明天 10 点前发你"还没有发出，不是约定。
        private func blockScore(_ block: OverviewTimeline.Block, draft: Bool = false) -> Int {
            let scalars = Int(block.scalars)
            guard scalars >= 4 else { return 0 }
            return min(scalars, parameters.scoreCap) + (draft ? 0 : Int(block.cues) * parameters.cueBonus)
        }

        private func isDraft(_ index: Int) -> Bool {
            let entry = novel[index]
            return timeline.isDraft(entry.block, in: timeline.steps[Int(entry.step)].observationId)
        }

        private func isBackgroundDraft(_ index: Int) -> Bool {
            let entry = backgroundNovel[index]
            return timeline.isDraft(entry.block, in: timeline.background[Int(entry.surface)].observationId)
        }

        private var draftUnits: Int { budget.units(of: OverviewText.draftMarkText) }

        /// 这一行写出来时用哪个内容块的文字、开销多少：有标签（`ElementLabels`）时是标签，否则是识别出的这一行本身。
        func shown(line index: Int) -> (id: Int64, units: Int) {
            let entry = novel[index]
            let block = timeline.blocks[Int(entry.block)]
            if let label = timeline.label(entry.block, in: timeline.steps[Int(entry.step)].observationId) {
                return (label.id, Int(label.units))
            }
            return (block.id, Int(block.units))
        }

        func shown(background index: Int) -> (id: Int64, units: Int) {
            let entry = backgroundNovel[index]
            let block = timeline.blocks[Int(entry.block)]
            if let label = timeline.label(entry.block, in: timeline.background[Int(entry.surface)].observationId) {
                return (label.id, Int(label.units))
            }
            return (block.id, Int(block.units))
        }

        /// 段内一个窗口的新增内容与它的权重（见 `OverviewParameters.excerptPerContext`）。只算有得分的内容；一行有得分的都没有的窗口不列。
        private struct WindowLines {
            var context: Int32
            /// `novel` 的下标，按出现的先后。
            var lines: [Int]
            var weight: Double
        }

        private func windowLines(_ piece: Piece) -> [WindowLines] {
            var entries: [Int32: (lines: [Int], mass: Int)] = [:]
            var order: [Int32] = []
            for index in novelStart[piece.lo]..<novelStart[piece.hi] {
                let context = timeline.steps[Int(novel[index].step)].context
                if entries[context] == nil { order.append(context) }
                entries[context, default: ([], 0)].lines.append(index)
                entries[context]!.mass += score(index)
            }
            let windows = order.compactMap { context -> WindowLines? in
                let entry = entries[context]!
                guard entry.mass > 0 else { return nil }
                let seconds = max(piece.contexts[context]?.seconds ?? 0, parameters.minWindowSeconds)
                return WindowLines(context: context, lines: entry.lines, weight: (seconds * Double(entry.mass) / Double(parameters.scoreCap)).squareRoot())
            }
            // 权重从大到小；并列时先出现的在前（`order` 本来就按出现的先后）。
            return windows.enumerated().sorted { ($0.element.weight, -$0.offset) > ($1.element.weight, -$1.offset) }.map(\.element)
        }

        /// 段内取 `count` 行（`novel` 的下标，按出现的先后）。有得分的行不够时返回的少于 `count`。
        private func pick(_ count: Int, in piece: Piece) -> [Int] {
            let all = Array(novelStart[piece.lo]..<novelStart[piece.hi])
            guard parameters.excerptPerContext else { return layered(count, in: all) }
            let windows = windowLines(piece)
            var take = [Int](repeating: 0, count: windows.count)
            var remaining = count
            // 每个窗口先一行，按权重的先后；之后按 权重 / (2 × 已得行数 + 1) 轮流加深。
            for index in windows.indices where remaining > 0 {
                take[index] = 1
                remaining -= 1
            }
            while remaining > 0 {
                var best = -1
                var priority = 0.0
                for index in windows.indices where take[index] < windows[index].lines.count {
                    let candidate = windows[index].weight / Double(2 * take[index] + 1)
                    if best < 0 || candidate > priority {
                        best = index
                        priority = candidate
                    }
                }
                guard best >= 0 else { break }
                take[best] += 1
                remaining -= 1
            }
            return windows.indices.flatMap { layered(take[$0], in: windows[$0].lines) }.sorted()
        }

        /// 在 `lines`（按出现的先后）里取 `count` 行：按先后分成 `count` 层，每层取得分最高的一行（并列取最早的）。
        /// 分层让一个合并了几件事的段里每件事都有机会出现。层的边界按得分的累计值均分而不是按行数：
        /// 一排很短的界面文字加起来只相当于一两行正文，不会单独占掉一层。
        private func layered(_ count: Int, in lines: [Int]) -> [Int] {
            guard count > 0 else { return [] }
            guard count < lines.count else { return lines }
            let total = lines.reduce(0) { $0 + score($1) }
            var bounds = [0]
            var position = 0
            var mass = 0
            for layer in 1..<count {
                if total == 0 {
                    position = layer * lines.count / count
                } else {
                    while position < lines.count, mass < total * layer / count {
                        mass += score(lines[position])
                        position += 1
                    }
                }
                // 每层至少一行，并给后面的层各留一行。
                bounds.append(min(max(position, bounds[layer - 1] + 1), lines.count - (count - layer)))
            }
            bounds.append(lines.count)
            return (0..<count).map { layer in
                var best = bounds[layer]
                for candidate in bounds[layer]..<bounds[layer + 1] where score(lines[candidate]) > score(lines[best]) {
                    best = candidate
                }
                return lines[best]
            }
        }

        /// 段内的后台窗口：每个窗口一项，带它在段内得分最高的那一行（`backgroundNovel` 的下标）与新增的行数。
        /// 按窗口第一次有新内容的先后排。这一段里有过焦点的窗口不列：它们的内容在主时间线上。
        private func backgroundWindows(_ piece: Piece) -> [(line: Int, count: Int)] {
            guard parameters.backgroundShare > 0, !backgroundStart.isEmpty else { return [] }
            var entries: [Int32: (line: Int, count: Int)] = [:]
            var order: [Int32] = []
            for index in backgroundStart[piece.lo]..<backgroundStart[piece.hi] {
                let context = timeline.background[Int(backgroundNovel[index].surface)].context
                guard piece.contexts[context] == nil else { continue }
                let score = blockScore(timeline.blocks[Int(backgroundNovel[index].block)], draft: isBackgroundDraft(index))
                guard score > 0 else { continue }
                if var entry = entries[context] {
                    entry.count += 1
                    if score > blockScore(timeline.blocks[Int(backgroundNovel[entry.line].block)], draft: isBackgroundDraft(entry.line)) { entry.line = index }
                    entries[context] = entry
                } else {
                    entries[context] = (index, 1)
                    order.append(context)
                }
            }
            return order.map { entries[$0]! }
        }

        private func backgroundWindow(_ entry: (line: Int, count: Int), texts: [Int64: String]) -> PerceptionOverview.BackgroundWindow? {
            let item = backgroundNovel[entry.line]
            let surface = timeline.background[Int(item.surface)]
            let shownId = shown(background: entry.line).id
            let context = surface.context >= 0 ? timeline.contexts[Int(surface.context)] : OverviewTimeline.Context()
            var excerpt: PerceptionOverview.Excerpt?
            if let text = texts[shownId] {
                excerpt = PerceptionOverview.Excerpt(
                    blockId: shownId, observationId: surface.observationId,
                    time: Date(timeIntervalSince1970: timeline.steps[Int(surface.step)].time),
                    text: OverviewText.clipped(text, parameters.maxLineScalars), isDraft: isBackgroundDraft(entry.line)
                )
            }
            return PerceptionOverview.BackgroundWindow(
                appName: context.appName, bundleId: context.bundleId, windowTitle: context.windowTitle,
                observationId: surface.observationId, newBlockCount: entry.count, excerpt: excerpt
            )
        }

        /// 一项后台窗口写出来的开销（含那一行摘录）。
        private func backgroundUnits(_ entry: (line: Int, count: Int)) -> Int {
            let item = backgroundNovel[entry.line]
            let surface = timeline.background[Int(item.surface)]
            let context = surface.context >= 0 ? timeline.contexts[Int(surface.context)] : OverviewTimeline.Context()
            let window = PerceptionOverview.BackgroundWindow(
                appName: context.appName, bundleId: context.bundleId, windowTitle: context.windowTitle,
                observationId: surface.observationId, newBlockCount: entry.count, excerpt: nil
            )
            let shown = shown(background: entry.line)
            let prefix = OverviewText.excerptPrefix(
                time: Date(timeIntervalSince1970: timeline.steps[Int(surface.step)].time), blockId: shown.id, style: style
            )
            return budget.units(of: OverviewText.backgroundLine(window, label: label(surface.observationId))) + budget.units(of: prefix) + shown.units + budget.units(of: "\n")
                + (isBackgroundDraft(entry.line) ? draftUnits : 0)
        }

        private func lineUnits(_ index: Int) -> Int {
            let entry = novel[index]
            let shown = shown(line: index)
            let prefix = OverviewText.excerptPrefix(
                time: Date(timeIntervalSince1970: timeline.steps[Int(entry.step)].time), blockId: shown.id, style: style
            )
            return budget.units(of: prefix) + shown.units + budget.units(of: "\n") + (isDraft(index) ? draftUnits : 0)
        }

        private var alive: [Int] {
            var result: [Int] = []
            var index = head
            while index >= 0 {
                result.append(index)
                index = pieces[index].next
            }
            return result
        }

        func allocate() -> [Plan] {
            let order = alive
            var plans = order.map { Plan(piece: $0, lines: [], references: []) }
            var pickers = order.map { referencePicker(pieces[$0]) }
            // 开头几行的开销按摘录数的上界算（数字只会更短）。
            var statistics = statistics(order)
            statistics.excerptCount = statistics.newBlockCount
            let preamble = PerceptionOverview(from: from, to: to, budget: budget, isFiltered: isFiltered, segments: [], statistics: statistics)
            var used = budget.units(of: OverviewText.preamble(preamble, style: style)) + budget.units(of: String(order.count))
            for position in order.indices {
                // 段里有几个窗口时，第一个标识给权重最高的窗口（它的摘录最先写出）。
                let piece = pieces[order[position]]
                if grouped(piece), parameters.excerptPerContext, let top = windowLines(piece).first,
                   let step = pickers[position].next(in: top.context, timeline), timeline.steps[step].observationId != nil {
                    plans[position].references = [step]
                    pickers[position].take(step, timeline)
                } else if let first = pickers[position].next(timeline) {
                    plans[position].references = [first.step]
                    pickers[position].take(first.step, timeline)
                }
                used += headerLineUnits(pieces[order[position]], id: position + 1) + bodyUnits(plans[position])
            }
            // 后台窗口在加深摘录之前列出（它们很少，且只有在这里才会出现），总开销不超过预算的 `backgroundShare`。
            // 得分高的先列，并列按时间。
            if parameters.backgroundShare > 0 {
                var candidates: [(position: Int, entry: (line: Int, count: Int), score: Int)] = []
                for position in order.indices {
                    for entry in backgroundWindows(pieces[order[position]]) {
                        candidates.append((position, entry, blockScore(timeline.blocks[Int(backgroundNovel[entry.line].block)], draft: isBackgroundDraft(entry.line))))
                    }
                }
                candidates.sort { ($0.score, -$0.entry.line) > ($1.score, -$1.entry.line) }
                var allowance = Int(Double(budget.unitLimit) * parameters.backgroundShare)
                for candidate in candidates {
                    let cost = backgroundUnits(candidate.entry)
                    guard cost <= allowance, used + cost <= budget.unitLimit else { continue }
                    allowance -= cost
                    used += cost
                    plans[candidate.position].background.append(candidate.entry)
                }
                for position in plans.indices { plans[position].background.sort { $0.line < $1.line } }
            }

            struct State {
                var weight = 0.0
                var grants = 0
                /// 这一段段头之下的部分（标识与摘录）目前的开销。
                var bodyUnits = 0
                var isFull = false
            }
            var states = order.indices.map { position -> State in
                let piece = pieces[order[position]]
                let candidates = novelStart[piece.hi] - novelStart[piece.lo]
                let seconds = max(piece.seconds[Kind.activity.rawValue], 10)
                return State(
                    weight: pow(seconds * Double(candidates), parameters.weightExponent), bodyUnits: bodyUnits(plans[position]),
                    isFull: candidates == 0
                )
            }
            let limit = budget.unitLimit
            while true {
                // 还没有摘录的段优先（按权重），之后按 权重 / (2 × 已得次数 + 1) 轮流加深。
                var chosen = -1
                var chosenPriority = (0, 0.0)
                for position in states.indices where !states[position].isFull {
                    let state = states[position]
                    let priority = state.grants == 0 ? (1, state.weight) : (0, state.weight / Double(2 * state.grants + 1))
                    if chosen < 0 || priority > chosenPriority {
                        chosen = position
                        chosenPriority = priority
                    }
                }
                guard chosen >= 0 else { break }
                let piece = pieces[order[chosen]]
                // 多给的标识：分组写出的段里只给已经有摘录的窗口（只有标识的窗口要多占一行窗口行），其余的段在整段里挑。
                func extraReference(_ position: Int) -> (step: Int, gain: Int)? {
                    let plan = plans[position]
                    guard grouped(pieces[plan.piece]) else { return pickers[position].next(timeline) }
                    var picker = pickers[position]
                    let windows = Set(plan.lines.map { timeline.steps[Int(novel[$0].step)].context })
                    picker.contents = picker.contents.filter { windows.contains(timeline.steps[$0.step].context) }
                    picker.fallback = nil
                    return picker.next(timeline)
                }
                // 试着用新的方案替换这一段的：放得下就采用，开销按整段重新算（分组写出时多一个窗口就多一行窗口）。
                func adopt(_ plan: Plan, _ picker: ReferencePicker) -> Bool {
                    let cost = bodyUnits(plan)
                    guard used - states[chosen].bodyUnits + cost <= limit else { return false }
                    used += cost - states[chosen].bodyUnits
                    states[chosen].bodyUnits = cost
                    states[chosen].grants += 1
                    plans[chosen] = plan
                    pickers[chosen] = picker
                    return true
                }
                if states[chosen].grants % parameters.referenceEvery == parameters.referenceEvery - 1,
                   plans[chosen].references.count < parameters.maxObservationRefs,
                   let extra = extraReference(chosen), extra.gain >= parameters.minReferenceGain,
                   timeline.steps[extra.step].observationId != nil {
                    var plan = plans[chosen]
                    var picker = pickers[chosen]
                    plan.references.append(extra.step)
                    picker.take(extra.step, timeline)
                    if adopt(plan, picker) { continue }
                }
                let lines = pick(plans[chosen].lines.count + 1, in: piece)
                guard lines.count > plans[chosen].lines.count else {
                    states[chosen].isFull = true
                    continue
                }
                var plan = plans[chosen]
                var picker = pickers[chosen]
                plan.lines = lines
                // 分到摘录的窗口要有自己的标识：模型据此去读那个窗口，而不是同一段里别的窗口。
                for window in Set(lines.map { timeline.steps[Int(novel[$0].step)].context })
                    .sorted() where !plan.references.contains(where: { timeline.steps[$0].context == window }) {
                    if let step = picker.next(in: window, timeline), timeline.steps[step].observationId != nil {
                        plan.references.append(step)
                        picker.take(step, timeline)
                    }
                }
                if !adopt(plan, picker) { states[chosen].isFull = true }
            }
            return plans
        }

        // MARK: 结果

        private func statistics(_ order: [Int]) -> PerceptionOverview.Statistics {
            var result = PerceptionOverview.Statistics()
            result.captureCount = timeline.steps.count
            for index in order {
                result.activeSeconds += pieces[index].seconds[Kind.activity.rawValue]
                result.idleSeconds += pieces[index].seconds[Kind.idle.rawValue]
                result.skippedSeconds += pieces[index].seconds[Kind.skipped.rawValue]
                result.gapSeconds += pieces[index].seconds[Kind.gap.rawValue]
            }
            // 应用按活动时长排；应用不可见的窗口都落在同一个"未知应用"里。
            var apps: [OverviewTimeline.Context: ContextTally] = [:]
            for (index, step) in timeline.steps.enumerated() where step.skipReason < 0 {
                let context = step.context >= 0 ? timeline.contexts[Int(step.context)] : OverviewTimeline.Context()
                let key = OverviewTimeline.Context(appName: context.appName, bundleId: context.bundleId)
                apps[key, default: ContextTally(first: index)].captures += 1
                if !step.isIdle { apps[key]?.seconds += dwell[index] }
            }
            let ranked = apps.sorted { ($0.value.seconds, $0.value.captures, -$0.value.first) > ($1.value.seconds, $1.value.captures, -$1.value.first) }
            result.apps = ranked.prefix(parameters.maxAppsShown).map {
                PerceptionOverview.AppShare(appName: $0.key.appName, bundleId: $0.key.bundleId, seconds: $0.value.seconds, captureCount: $0.value.captures)
            }
            result.appCount = ranked.count
            result.contentSegmentCount = atomCount
            result.newBlockCount = novel.count
            return result
        }

        func assemble(_ plans: [Plan], texts: [Int64: String]) -> PerceptionOverview {
            var statistics = statistics(plans.isEmpty ? alive : plans.map(\.piece))
            let segments = plans.enumerated().map { position, plan in
                func excerpt(_ index: Int) -> PerceptionOverview.Excerpt? {
                    let entry = novel[index]
                    let shownId = shown(line: index).id
                    let step = timeline.steps[Int(entry.step)]
                    guard let text = texts[shownId], let observation = step.observationId else { return nil }
                    return PerceptionOverview.Excerpt(
                        blockId: shownId, observationId: observation, time: Date(timeIntervalSince1970: step.time),
                        text: OverviewText.clipped(text, parameters.maxLineScalars), isDraft: isDraft(index)
                    )
                }
                let made = plan.lines.map { index -> (index: Int, excerpt: PerceptionOverview.Excerpt?) in (index, excerpt(index)) }
                let excerpts = made.compactMap(\.excerpt)
                var result = segment(
                    pieces[plan.piece], id: position + 1, excerpts: excerpts,
                    observationIds: plan.references.compactMap { timeline.steps[$0].observationId }
                )
                if grouped(pieces[plan.piece]) {
                    let byIndex = Dictionary(uniqueKeysWithValues: made.compactMap { item in item.excerpt.map { (item.index, $0) } })
                    result.windows = groups(of: pieces[plan.piece], plan).map { group in
                        windowExcerpts(group, excerpts: group.lines.compactMap { byIndex[$0] })
                    }
                }
                result.backgroundWindows = plan.background.compactMap { backgroundWindow($0, texts: texts) }
                return result
            }
            statistics.excerptCount = segments.reduce(0) { $0 + $1.excerpts.count }
            var overview = PerceptionOverview(from: from, to: to, budget: budget, isFiltered: isFiltered, segments: segments, statistics: statistics)
            for segment in segments {
                for id in segment.observationIds + segment.backgroundWindows.map(\.observationId) where overview.observationLabels[id] == nil {
                    overview.observationLabels[id] = label(id)
                }
            }
            return overview
        }
    }
}
