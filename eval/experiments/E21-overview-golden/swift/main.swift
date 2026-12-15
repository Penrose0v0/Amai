// E21 参照输出生成器：把现有 Swift 实现（概览算法的纯逻辑部分）的输出写成 JSON Lines，供 Go 实现逐字节对照。
// 用 swiftc 直接编译正式源码的副本，不改动也不链接正式包。见 ../build-swift.sh 与 ../README.md。
//
// 用法（输入都从标准输入逐行读，输出逐行写到标准输出）：
//   e21ref primitives            每行一个 JSON 字符串 → 指纹、线索、估算 token、截断、开销、标签用的规范化
//   e21ref duration              每行一个 JSON 字符串（Double 的位模式，十六进制）→ `OverviewText.duration`
//   e21ref time                  每行 {"from","to"（位模式）,"tz"} → 概览开头几行与两个时间的写法
//   e21ref annotate              每行 {"ax","text","unit",…} → 草稿与标签
//   e21ref build <sources.jsonl> 每行一个用例 → 时间线的摘要、结构化的概览、各时区的渲染文本
//
// 这里自己写的只有三样，其余全部是正式源码：
//   1. JSON 的读写；
//   2. `assemble`：`AmaiDatabase.overviewTimeline` 第 2–5 步与 `overviewAnnotations` 里 SQL 之外的逻辑的转写
//      （那个文件依赖 GRDB，不能直接编译；指纹、开销、线索、草稿、标签仍然调用正式函数）；
//   3. `canonical`：时间线的规范文本，用来比较两边组装出的时间线。
import CryptoKit
import Foundation

// MARK: 通用

func hex(_ value: UInt64) -> String {
    let text = String(value, radix: 16)
    return String(repeating: "0", count: 16 - text.count) + text
}

func bits(_ value: Double) -> String { hex(value.bitPattern) }

func double(fromBits text: String) -> Double { Double(bitPattern: UInt64(text, radix: 16)!) }

let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    return encoder
}()

func emit<T: Encodable>(_ value: T) {
    FileHandle.standardOutput.write(try! encoder.encode(value) + Data([0x0A]))
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

func budget(unit: String, limit: Int) -> OverviewBudget {
    // 不经过下限：用例里写的就是实际使用的预算。
    OverviewBudget(limit: limit, unit: unit == "estimatedTokens" ? .estimatedTokens : .characters)
}

// MARK: 输入（与 Go 的 overview.Source 同一份 JSON）

struct InBox: Decodable {
    var x: Double, y: Double, width: Double, height: Double
}

struct InElement: Decodable {
    var id: Int64
    var text: String
    var role: String?
    var box: InBox?

    var block: ObservationBlock {
        ObservationBlock(
            id: id, kind: role == nil ? "ocr_line" : "ax_node", text: text,
            box: box.map { OCRBox(x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
            confidence: nil, privacyLevel: nil, privacyBasis: nil, role: role
        )
    }
}

struct InSurface: Decodable {
    var observation: String
    var context: Int64?
    var content: Int64?
}

struct InCapture: Decodable {
    var time: Double
    var idleSeconds: Double?
    var skipReason: String?
    var primary: InSurface?
    var background: [InSurface]?
}

struct InContext: Decodable {
    var id: Int64
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var appVisible: Bool
    var titleVisible: Bool
}

struct InBlock: Decodable {
    var id: Int64
    var text: String
}

struct InContent: Decodable {
    var id: Int64
    var blocks: [Int64]?
}

struct InAnnotation: Decodable {
    var observations: [String]
    var ax: [InElement]
    var text: [InElement]?
}

struct InSource: Decodable {
    /// Go 把空的列表写成 null。
    var captures: [InCapture]?
    var contexts: [InContext]?
    var blocks: [InBlock]?
    var contents: [InContent]?
    var annotations: [InAnnotation]?
    var unclassifiedVisible: Bool
}

struct InParameters: Decodable {
    var idleSeconds: Double?
    var maxCaptureGap: Double?
    var similarityCut: Double?
    var mergeFloor: Double?
    var headerShare: Double?
    var maxContextsShown: Int?
    var maxAppsShown: Int?
    var maxLineScalars: Int?
    var scoreCap: Int?
    var weightExponent: Double?
    var referenceEvery: Int?
    var minReferenceGain: Int?
    var maxObservationRefs: Int?
    var excerptPerContext: Bool?
    var minWindowSeconds: Double?
    var cueBonus: Int?
    var referencePerContext: Bool?
    var backgroundShare: Double?
    var labelExtraScalars: Int?
    var labelHeightMultiple: Double?

    var parameters: OverviewParameters {
        var p = OverviewParameters()
        if let v = idleSeconds { p.idleSeconds = v }
        if let v = maxCaptureGap { p.maxCaptureGap = v }
        if let v = similarityCut { p.similarityCut = v }
        if let v = mergeFloor { p.mergeFloor = v }
        if let v = headerShare { p.headerShare = v }
        if let v = maxContextsShown { p.maxContextsShown = v }
        if let v = maxAppsShown { p.maxAppsShown = v }
        if let v = maxLineScalars { p.maxLineScalars = v }
        if let v = scoreCap { p.scoreCap = v }
        if let v = weightExponent { p.weightExponent = v }
        if let v = referenceEvery { p.referenceEvery = v }
        if let v = minReferenceGain { p.minReferenceGain = v }
        if let v = maxObservationRefs { p.maxObservationRefs = v }
        if let v = excerptPerContext { p.excerptPerContext = v }
        if let v = minWindowSeconds { p.minWindowSeconds = v }
        if let v = cueBonus { p.cueBonus = v }
        if let v = referencePerContext { p.referencePerContext = v }
        if let v = backgroundShare { p.backgroundShare = v }
        if let v = labelExtraScalars { p.labelExtraScalars = v }
        if let v = labelHeightMultiple { p.labelHeightMultiple = v }
        return p
    }
}

// MARK: 组装时间线（转写自 AmaiDatabase+Overview.swift，去掉了 SQL 与访问主体）

/// `overviewAnnotations` 里对一对（辅助功能内容，文字内容）的计算（AmaiDatabase+Overview.swift:327-350）。
/// `ax` 与 `text` 是已经按访问主体过滤过的块。
func annotate(
    ax: [ObservationBlock], text: [ObservationBlock], budget: OverviewBudget, parameters: OverviewParameters
) -> (drafts: Set<Int64>, labels: [Int64: OverviewTimeline.Label]) {
    var drafts: Set<Int64> = []
    var labels: [Int64: OverviewTimeline.Label] = [:]
    let wantsLabels = parameters.labelExtraScalars > 0 && !ax.isEmpty
    let hasInput = ax.contains(where: \.isEditable)
    if hasInput || wantsLabels {
        if hasInput {
            let boxes = DraftGeometry.inputBoxes(in: ax)
            drafts = Set((ax + text).filter { DraftGeometry.isDraft($0, inputBoxes: boxes) }.map(\.id))
        }
        if wantsLabels {
            let found = ElementLabels.labels(
                for: text, among: ax,
                maxExtraScalars: parameters.labelExtraScalars, maxHeightMultiple: parameters.labelHeightMultiple
            )
            for (line, element) in found {
                let measure = OverviewText.measure(element.text, limit: parameters.maxLineScalars, budget: budget)
                labels[line] = OverviewTimeline.Label(id: element.id, units: Int32(clamping: measure.units))
            }
        }
    }
    return (drafts, labels)
}

/// `overviewTimeline` 的第 2–5 步（AmaiDatabase+Overview.swift:141-295）。四条查询的结果由 `source` 给出。
func assemble(_ source: InSource, budget: OverviewBudget, parameters: OverviewParameters) -> OverviewTimeline {
    var timeline = OverviewTimeline()
    struct RawStep {
        var time: Double
        var idleSeconds: Double?
        var skipReason: String?
        var observationId: String?
        var contextId: Int64?
        var contentId: Int64?
    }
    var raw: [RawStep] = []
    var rawBackground: [(step: Int, observationId: String, contextId: Int64, contentId: Int64)] = []
    for capture in source.captures ?? [] {
        raw.append(RawStep(
            time: capture.time, idleSeconds: capture.idleSeconds, skipReason: capture.skipReason,
            observationId: capture.primary?.observation, contextId: capture.primary?.context, contentId: capture.primary?.content
        ))
        if parameters.backgroundShare > 0 {
            for side in capture.background ?? [] {
                if let context = side.context, let content = side.content {
                    rawBackground.append((raw.count - 1, side.observation, context, content))
                }
            }
        }
    }

    // 2. 窗口元数据。
    struct ContextInfo {
        var index: Int32
        var appVisible: Bool
        var titleVisible: Bool
    }
    var contextInfo: [Int64: ContextInfo] = [:]
    let contextIds = Set(raw.compactMap(\.contextId)).union(rawBackground.map(\.contextId))
    if !contextIds.isEmpty {
        var indexes: [OverviewTimeline.Context: Int32] = [:]
        for row in (source.contexts ?? []).sorted(by: { $0.id < $1.id }) where contextIds.contains(row.id) {
            let appVisible = row.appVisible
            let title = row.windowTitle
            let titleVisible = title != nil && row.titleVisible
            let visible = OverviewTimeline.Context(
                appName: appVisible ? row.appName : nil, bundleId: appVisible ? row.bundleId : nil, windowTitle: titleVisible ? title : nil
            )
            let index = indexes[visible] ?? {
                timeline.contexts.append(visible)
                indexes[visible] = Int32(timeline.contexts.count - 1)
                return Int32(timeline.contexts.count - 1)
            }()
            contextInfo[row.id] = ContextInfo(index: index, appVisible: appVisible, titleVisible: titleVisible)
        }
    }

    // 3. 可见的内容块。
    let contentIds = Set(raw.compactMap(\.contentId)).union(rawBackground.map(\.contentId))
    var blockIndex: [Int64: Int32] = [:]
    var contentIndex: [Int64: Int32] = [:]
    if !contentIds.isEmpty {
        let contents = (source.contents ?? []).sorted(by: { $0.id < $1.id }).filter { contentIds.contains($0.id) }
        let referenced = Set(contents.flatMap { $0.blocks ?? [] })
        var cues: [UInt64: Int8] = [:]
        for row in (source.blocks ?? []).sorted(by: { $0.id < $1.id }) where referenced.contains(row.id) {
            let text = row.text
            let measure = OverviewText.measure(text, limit: parameters.maxLineScalars, budget: budget)
            let key = AmaiDatabase.fingerprint(text)
            var cue: Int8 = 0
            if parameters.cueBonus > 0 {
                cue = cues[key] ?? Int8(OverviewCues.count(in: text))
                cues[key] = cue
            }
            blockIndex[row.id] = Int32(timeline.blocks.count)
            timeline.blocks.append(OverviewTimeline.Block(
                id: row.id, key: key, scalars: Int32(clamping: measure.scalars), units: Int32(clamping: measure.units), cues: cue
            ))
        }

        // 4. 每份内容由哪些块组成。
        var currentId: Int64 = -1
        var current: [Int32] = []
        var keys = Set<UInt64>()
        func close() {
            guard currentId >= 0, !current.isEmpty else { return }
            contentIndex[currentId] = Int32(timeline.contents.count)
            timeline.contents.append(current)
        }
        for content in contents {
            for blockId in content.blocks ?? [] {
                let contentId = content.id
                if contentId != currentId {
                    close()
                    currentId = contentId
                    current = []
                    keys.removeAll(keepingCapacity: true)
                }
                if let index = blockIndex[blockId], keys.insert(timeline.blocks[Int(index)].key).inserted {
                    current.append(index)
                }
            }
        }
        close()
    }

    // 5. 逐次采集判断可见性。
    var reasonIndex: [String: Int32] = [:]
    func visibleStep(_ item: RawStep) -> OverviewTimeline.Step? {
        var step = OverviewTimeline.Step(time: item.time)
        if let reason = item.skipReason {
            guard source.unclassifiedVisible else { return nil }
            step.skipReason = reasonIndex[reason] ?? {
                timeline.skipReasons.append(reason)
                reasonIndex[reason] = Int32(timeline.skipReasons.count - 1)
                return Int32(timeline.skipReasons.count - 1)
            }()
        } else if let observationId = item.observationId, let context = item.contextId.flatMap({ contextInfo[$0] }) {
            let content = item.contentId.flatMap { contentIndex[$0] }
            guard content != nil || context.appVisible || context.titleVisible else { return nil }
            step.observationId = observationId
            step.context = context.index
            step.content = content ?? -1
            step.isIdle = (item.idleSeconds ?? 0) >= parameters.idleSeconds
        } else {
            guard source.unclassifiedVisible else { return nil }
            step.isIdle = (item.idleSeconds ?? 0) >= parameters.idleSeconds
        }
        return step
    }
    var nextBackground = 0
    for (rawIndex, item) in raw.enumerated() {
        let step = visibleStep(item)
        if let step { timeline.steps.append(step) }
        while nextBackground < rawBackground.count, rawBackground[nextBackground].step == rawIndex {
            let side = rawBackground[nextBackground]
            nextBackground += 1
            guard step != nil, let context = contextInfo[side.contextId], let content = contentIndex[side.contentId] else { continue }
            timeline.background.append(OverviewTimeline.Background(
                step: Int32(timeline.steps.count - 1), context: context.index, content: content, observationId: side.observationId
            ))
        }
    }

    // 标注（overviewAnnotations）：只有出现在时间线上的感知数据需要。
    let shown = Set(timeline.steps.compactMap(\.observationId) + timeline.background.map(\.observationId))
    for entry in source.annotations ?? [] {
        var computed: (drafts: Set<Int64>, labels: [Int64: OverviewTimeline.Label])?
        for observation in entry.observations where shown.contains(observation) {
            if computed == nil {
                computed = annotate(ax: entry.ax.map(\.block), text: (entry.text ?? []).map(\.block), budget: budget, parameters: parameters)
            }
            guard let found = computed else { continue }
            if !found.drafts.isEmpty { timeline.drafts[observation, default: []].formUnion(found.drafts) }
            if !found.labels.isEmpty { timeline.labels[observation] = found.labels }
        }
    }
    return timeline
}

// MARK: 时间线的规范文本

func str(_ text: String) -> String { "\(text.utf8.count):\(text)" }
func opt(_ text: String?) -> String { text.map(str) ?? "-" }

func byUTF8(_ a: String, _ b: String) -> Bool { Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8)) }

func canonical(_ t: OverviewTimeline) -> String {
    var lines: [String] = []
    lines.append("steps \(t.steps.count)")
    for s in t.steps {
        lines.append("\(bits(s.time)) \(s.skipReason) \(s.isIdle ? 1 : 0) \(s.context) \(s.content) \(opt(s.observationId))")
    }
    lines.append("contexts \(t.contexts.count)")
    for c in t.contexts { lines.append("\(opt(c.appName)) \(opt(c.bundleId)) \(opt(c.windowTitle))") }
    lines.append("skipReasons \(t.skipReasons.count)")
    for r in t.skipReasons { lines.append(str(r)) }
    lines.append("blocks \(t.blocks.count)")
    for b in t.blocks { lines.append("\(b.id) \(hex(b.key)) \(b.scalars) \(b.units) \(b.cues)") }
    lines.append("contents \(t.contents.count)")
    for c in t.contents { lines.append(c.map { String($0) }.joined(separator: ",")) }
    lines.append("background \(t.background.count)")
    for b in t.background { lines.append("\(b.step) \(b.context) \(b.content) \(str(b.observationId))") }
    lines.append("drafts \(t.drafts.count)")
    for key in t.drafts.keys.sorted(by: byUTF8) {
        lines.append("\(str(key)) \(t.drafts[key]!.sorted().map { String($0) }.joined(separator: ","))")
    }
    lines.append("labels \(t.labels.count)")
    for key in t.labels.keys.sorted(by: byUTF8) {
        let found = t.labels[key]!
        lines.append("\(str(key)) \(found.keys.sorted().map { "\($0):\(found[$0]!.id):\(found[$0]!.units)" }.joined(separator: ","))")
    }
    return lines.joined(separator: "\n") + "\n"
}

func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { byte in
        let digits = String(byte, radix: 16)
        return digits.count == 1 ? "0" + digits : digits
    }.joined()
}

// MARK: 输出

struct OutExcerpt: Encodable {
    var blockId: Int64
    var observationId: String
    var time: String
    var text: String
    var isDraft: Bool

    init(_ e: PerceptionOverview.Excerpt) {
        blockId = e.blockId
        observationId = e.observationId
        time = bits(e.time.timeIntervalSince1970)
        text = e.text
        isDraft = e.isDraft
    }
}

struct OutContext: Encodable {
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var seconds: String
    var captureCount: Int
}

struct OutWindow: Encodable {
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var seconds: String
    var observationIds: [String]
    var excerpts: [OutExcerpt]
}

struct OutBackground: Encodable {
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var observationId: String
    var newBlockCount: Int
    var excerpt: OutExcerpt?
}

struct OutSegment: Encodable {
    var id: Int
    var kind: String
    var start: String
    var end: String
    var duration: String
    var captureCount: Int
    var contexts: [OutContext]
    var contextCount: Int
    var switchCount: Int
    var activeSeconds: String
    var idleSeconds: String
    var skippedSeconds: String
    var gapSeconds: String
    var skipReasons: [String]
    var newBlockCount: Int
    var excerpts: [OutExcerpt]
    var observationIds: [String]
    var groupedByWindow: Bool
    var windows: [OutWindow]
    var backgroundWindows: [OutBackground]

    init(_ s: PerceptionOverview.Segment) {
        id = s.id
        kind = s.kind.rawValue
        start = bits(s.start.timeIntervalSince1970)
        end = bits(s.end.timeIntervalSince1970)
        duration = bits(s.duration)
        captureCount = s.captureCount
        contexts = s.contexts.map {
            OutContext(appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, seconds: bits($0.seconds), captureCount: $0.captureCount)
        }
        contextCount = s.contextCount
        switchCount = s.switchCount
        activeSeconds = bits(s.activeSeconds)
        idleSeconds = bits(s.idleSeconds)
        skippedSeconds = bits(s.skippedSeconds)
        gapSeconds = bits(s.gapSeconds)
        skipReasons = s.skipReasons
        newBlockCount = s.newBlockCount
        excerpts = s.excerpts.map(OutExcerpt.init)
        observationIds = s.observationIds
        groupedByWindow = s.groupedByWindow
        windows = s.windows.map {
            OutWindow(
                appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, seconds: bits($0.seconds),
                observationIds: $0.observationIds, excerpts: $0.excerpts.map(OutExcerpt.init)
            )
        }
        backgroundWindows = s.backgroundWindows.map {
            OutBackground(
                appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, observationId: $0.observationId,
                newBlockCount: $0.newBlockCount, excerpt: $0.excerpt.map(OutExcerpt.init)
            )
        }
    }
}

struct OutApp: Encodable {
    var appName: String?
    var bundleId: String?
    var seconds: String
    var captureCount: Int
}

struct OutStatistics: Encodable {
    var captureCount: Int
    var activeSeconds: String
    var idleSeconds: String
    var skippedSeconds: String
    var gapSeconds: String
    var apps: [OutApp]
    var appCount: Int
    var contentSegmentCount: Int
    var newBlockCount: Int
    var excerptCount: Int
}

struct OutOverview: Encodable {
    var from: String
    var to: String
    var budgetLimit: Int
    var budgetUnit: String
    var isFiltered: Bool
    var segments: [OutSegment]
    var statistics: OutStatistics
    var observationLabels: [String: String]

    init(_ o: PerceptionOverview) {
        from = bits(o.from.timeIntervalSince1970)
        to = bits(o.to.timeIntervalSince1970)
        budgetLimit = o.budget.limit
        budgetUnit = o.budget.unit == .characters ? "characters" : "estimatedTokens"
        isFiltered = o.isFiltered
        segments = o.segments.map(OutSegment.init)
        let s = o.statistics
        statistics = OutStatistics(
            captureCount: s.captureCount, activeSeconds: bits(s.activeSeconds), idleSeconds: bits(s.idleSeconds),
            skippedSeconds: bits(s.skippedSeconds), gapSeconds: bits(s.gapSeconds),
            apps: s.apps.map { OutApp(appName: $0.appName, bundleId: $0.bundleId, seconds: bits($0.seconds), captureCount: $0.captureCount) },
            appCount: s.appCount, contentSegmentCount: s.contentSegmentCount, newBlockCount: s.newBlockCount, excerptCount: s.excerptCount
        )
        observationLabels = o.observationLabels
    }
}

// MARK: 各模式

func eachLine(_ body: (Data) -> Void) {
    while let line = readLine(strippingNewline: true) {
        if line.isEmpty { continue }
        body(Data(line.utf8))
    }
}

let decoder = JSONDecoder()
let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first ?? "" {
case "primitives":
    struct Out: Encodable {
        var fp: String, cues: Int, tokens: Int, scalars: Int
        var unitsC: Int, unitsT: Int
        var clip64: String, clip40: String, clip24: String
        var norm: String
    }
    let characters = OverviewBudget.characters(1000), tokens = OverviewBudget.tokens(1000)
    eachLine { data in
        let text = try! decoder.decode(String.self, from: data)
        let c = OverviewText.measure(text, limit: 64, budget: characters)
        let t = OverviewText.measure(text, limit: 64, budget: tokens)
        emit(Out(
            fp: hex(AmaiDatabase.fingerprint(text)), cues: OverviewCues.count(in: text), tokens: OverviewBudget.estimatedTokens(in: text),
            scalars: c.scalars, unitsC: c.units, unitsT: t.units,
            clip64: OverviewText.clipped(text, 64), clip40: OverviewText.clipped(text, 40), clip24: OverviewText.clipped(text, 24),
            norm: ElementLabels.normalize(text)
        ))
    }

case "nfkc":
    // 只用来弄清 Foundation 的 `precomposedStringWithCompatibilityMapping` 与标准 NFKC 的差别（见 README）；不属于向量。
    eachLine { data in
        emit(try! decoder.decode(String.self, from: data).precomposedStringWithCompatibilityMapping)
    }

case "duration":
    eachLine { data in
        emit(OverviewText.duration(double(fromBits: try! decoder.decode(String.self, from: data))))
    }

case "time":
    struct In: Decodable { var from: String, to: String, tz: String }
    struct Out: Encodable { var preamble: String, from: String, to: String }
    eachLine { data in
        let input = try! decoder.decode(In.self, from: data)
        guard let zone = TimeZone(identifier: input.tz) else { fail("unknown time zone \(input.tz)") }
        let from = Date(timeIntervalSince1970: double(fromBits: input.from)), to = Date(timeIntervalSince1970: double(fromBits: input.to))
        let style = OverviewText.Style(from: from, to: to, timeZone: zone)
        let empty = PerceptionOverview(
            from: from, to: to, budget: .characters(1000), isFiltered: false, segments: [], statistics: PerceptionOverview.Statistics()
        )
        emit(Out(preamble: OverviewText.preamble(empty, style: style), from: OverviewText.time(from, style), to: OverviewText.time(to, style)))
    }

case "annotate":
    struct In: Decodable {
        var ax: [InElement]
        var text: [InElement]?
        var unit: String
        var parameters: InParameters?
    }
    struct OutLabel: Encodable { var line: Int64, id: Int64, units: Int32 }
    struct Out: Encodable { var drafts: [Int64], labels: [OutLabel] }
    eachLine { data in
        let input = try! decoder.decode(In.self, from: data)
        let found = annotate(
            ax: input.ax.map(\.block), text: (input.text ?? []).map(\.block), budget: budget(unit: input.unit, limit: 1000),
            parameters: input.parameters?.parameters ?? OverviewParameters()
        )
        emit(Out(
            drafts: found.drafts.sorted(),
            labels: found.labels.keys.sorted().map { OutLabel(line: $0, id: found.labels[$0]!.id, units: found.labels[$0]!.units) }
        ))
    }

case "build":
    guard arguments.count == 2 else { fail("usage: e21ref build <sources.jsonl> < cases.jsonl") }
    struct NamedSource: Decodable { var name: String, source: InSource }
    struct InBudget: Decodable { var unit: String, limit: Int }
    struct In: Decodable {
        var name: String
        var source: String
        var from: Double
        var to: Double
        var budget: InBudget
        var filtered: Bool
        var parameters: InParameters?
        var timeZones: [String]
        /// 取不回文字的内容块（模拟摘录选定之后块被删除或变得不可见）。
        var dropTexts: [Int64]?
        /// 感知数据的短标识：取完整标识的前这么多个标量；没有或为 0 时写完整标识。
        var labelScalars: Int?
    }
    struct Out: Encodable {
        var name: String
        var timeline: String
        var overview: OutOverview
        var rendered: [String: String]
    }
    var sources: [String: InSource] = [:]
    guard let file = FileManager.default.contents(atPath: arguments[1]) else { fail("cannot read \(arguments[1])") }
    for line in file.split(separator: 0x0A) where !line.isEmpty {
        let named = try! decoder.decode(NamedSource.self, from: Data(line))
        sources[named.name] = named.source
    }
    let dumpDirectory = ProcessInfo.processInfo.environment["E21_DUMP_DIR"]
    eachLine { data in
        let input = try! decoder.decode(In.self, from: data)
        guard let source = sources[input.source] else { fail("unknown source \(input.source)") }
        let budget = budget(unit: input.budget.unit, limit: input.budget.limit)
        let parameters = input.parameters?.parameters ?? OverviewParameters()
        let timeline = assemble(source, budget: budget, parameters: parameters)
        var texts: [Int64: String] = [:]
        for block in source.blocks ?? [] { texts[block.id] = block.text }
        for annotation in source.annotations ?? [] {
            for block in annotation.ax + (annotation.text ?? []) { texts[block.id] = block.text }
        }
        for id in input.dropTexts ?? [] { texts[id] = nil }
        let labelScalars = input.labelScalars ?? 0
        let overview = OverviewBuilder.build(
            timeline, from: Date(timeIntervalSince1970: input.from), to: Date(timeIntervalSince1970: input.to), budget: budget,
            isFiltered: input.filtered, parameters: parameters,
            observationLabel: { id in labelScalars > 0 ? String(String.UnicodeScalarView(id.unicodeScalars.prefix(labelScalars))) : id }
        ) { ids in texts.filter { ids.contains($0.key) } }
        var rendered: [String: String] = [:]
        for name in input.timeZones {
            guard let zone = TimeZone(identifier: name) else { fail("unknown time zone \(name)") }
            rendered[name] = overview.rendered(timeZone: zone)
        }
        let text = canonical(timeline)
        if let dumpDirectory {
            try! text.write(toFile: "\(dumpDirectory)/\(input.name).timeline.txt", atomically: true, encoding: .utf8)
        }
        emit(Out(name: input.name, timeline: sha256(text), overview: OutOverview(overview), rendered: rendered))
    }

default:
    fail("usage: e21ref primitives|duration|time|annotate|nfkc|build <sources.jsonl>")
}
