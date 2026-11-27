import AmaiCore
@testable import AmaiStore
import Foundation
import GRDB

// E7 的候选算法。A、B、C 只存在于这个实验目录里；D 是产品代码（`AmaiDatabase.perceptionOverview`）。
// 四者拿到同样的预算（估算 token），都以用户本人的身份读取，输出里都带可以继续检索的感知数据标识。
// A、B、C 没有做访问控制，也没有为大数据量优化：它们只用来对照覆盖率。

struct CandidateOutput: Sendable {
    var text: String
    /// 输出里的正文行（不含段头与标识），用来算重复内容的占比。
    var lines: [String] = []
    /// 输出里给出的感知数据标识。
    var observationIds: [String] = []
    var queries = 0
}

struct Candidate: Sendable {
    let name: String
    let run: @Sendable (AmaiDatabase, Date, Date, OverviewBudget) async throws -> CandidateOutput
}

// MARK: - 公用的读取

struct Frame {
    var time: Double
    var observationId: String
    var app: String
    var title: String
    var contextId: Int64
    var contentId: Int64?
}

func loadFrames(_ db: Database, from: Date, to: Date) throws -> [Frame] {
    try Row.fetchAll(
        db,
        sql: """
            SELECT o.wall_time, o.id, x.app_name, x.window_title, o.context_id, o.text_content_id
            FROM observation o JOIN context x ON x.id = o.context_id
            WHERE o.wall_time >= ? AND o.wall_time < ? ORDER BY o.wall_time, o.id
            """,
        arguments: [from.timeIntervalSince1970, to.timeIntervalSince1970]
    ).map {
        Frame(time: $0[0], observationId: $0[1], app: $0[2] ?? "未知应用", title: $0[3] ?? "", contextId: $0[4], contentId: $0[5])
    }
}

func loadLines(_ db: Database, content: Int64) throws -> [(id: Int64, text: String)] {
    try Row.fetchAll(
        db, sql: "SELECT b.id, b.text FROM content_block cb JOIN block b ON b.id = cb.block_id WHERE cb.content_id = ? ORDER BY cb.ordinal",
        arguments: [content]
    ).map { ($0[0], $0[1]) }
}

/// 从一帧的开头按阅读顺序取文字，直到用完给它的份额。
func snippet(_ lines: [String], allowance: Int, budget: OverviewBudget, maxScalars: Int) -> (text: String, lines: [String]) {
    var used = 0
    var scalars = 0
    var taken: [String] = []
    for line in lines {
        let cost = budget.units(of: line) + budget.units(of: " / ")
        if used + cost > allowance || scalars + line.unicodeScalars.count > maxScalars { break }
        used += cost
        scalars += line.unicodeScalars.count
        taken.append(line)
    }
    return (taken.joined(separator: " / "), taken)
}

func clock(_ time: Double) -> String {
    OverviewText.time(Date(timeIntervalSince1970: time), OverviewText.Style(from: .distantPast, to: .distantPast))
}

// MARK: - A：按应用 / 窗口统计时长 + 每个窗口最近的文字（Screenpipe `activity-summary` 的做法）

/// 与 Screenpipe 一致的部分：时长把每一帧到下一帧的间隔（小于 300 秒才算）记给这一帧的应用与窗口；
/// 应用取前 20、窗口取前 30；文字按（应用，窗口标题）分组，每组只看最近 3 帧，取其中一条，全局最多 20 条，每条不超过 300 字符。
/// 为了适应预算做的改动：窗口与文字的条数、每条的长度在上限之内按预算缩减。
let candidateA = Candidate(name: "A 按窗口统计") { store, from, to, budget in
    try await store.writer.read { db in
        var output = CandidateOutput(text: "", queries: 1)
        let frames = try loadFrames(db, from: from, to: to)
        struct Window {
            var app: String
            var title: String
            var seconds = 0.0
            var frames: [Int] = []
        }
        var windows: [Int64: Window] = [:]
        var apps: [String: Double] = [:]
        for (index, frame) in frames.enumerated() {
            let gap = index + 1 < frames.count ? frames[index + 1].time - frame.time : 0
            let credit = gap < 300 ? gap : 0
            windows[frame.contextId, default: Window(app: frame.app, title: frame.title)].seconds += credit
            windows[frame.contextId]?.frames.append(index)
            apps[frame.app, default: 0] += credit
        }
        var text = "活动摘要 \(clock(from.timeIntervalSince1970))–\(clock(to.timeIntervalSince1970))\n"
        text += "应用：" + apps.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(20)
            .map { "\($0.key) \(OverviewText.duration($0.value))" }.joined(separator: "；") + "\n窗口（按时长）：\n"
        let ranked = windows.sorted { ($0.value.seconds, $1.key) > ($1.value.seconds, $0.key) }.prefix(30)
        var rows = ranked.enumerated().map { index, entry -> String in
            let w = entry.value
            return "\(index + 1). \(w.app)「\(OverviewText.clipped(w.title, 40))」\(OverviewText.duration(w.seconds))，采集 \(w.frames.count)，"
                + "\(clock(frames[w.frames[0]].time))–\(clock(frames[w.frames[w.frames.count - 1]].time))\n"
        }
        // 窗口行最多占预算的六成，余下的给文字。
        while rows.count > 1, budget.units(of: text) + rows.reduce(0, { $0 + budget.units(of: $1) }) > budget.unitLimit * 6 / 10 {
            rows.removeLast()
        }
        text += rows.joined()
        let heading = "最近的文字（每个窗口最近 3 帧取一条）：\n"
        var remaining = budget.unitLimit - budget.units(of: text) - budget.units(of: heading)
        var count = min(20, rows.count)
        // 每条至少要放得下标识与四十来个汉字，否则减少条数。
        while count > 1, remaining / count < 420 { count -= 1 }
        var samples = ""
        for (index, entry) in ranked.prefix(count).enumerated() {
            // 最近 3 帧里从新到旧，取第一条有 30 个字符以上文字的。
            for frameIndex in entry.value.frames.suffix(3).reversed() {
                guard let content = frames[frameIndex].contentId else { continue }
                output.queries += 1
                let lines = try loadLines(db, content: content).map(\.text)
                guard lines.reduce(0, { $0 + $1.count }) >= 30 else { continue }
                let prefix = "[\(index + 1)] \(clock(frames[frameIndex].time)) 观测 \(frames[frameIndex].observationId)："
                let piece = snippet(lines, allowance: remaining / (count - index) - budget.units(of: prefix) - 4, budget: budget, maxScalars: 300)
                guard !piece.lines.isEmpty else { break }
                samples += prefix + piece.text + "\n"
                remaining -= budget.units(of: prefix + piece.text + "\n")
                output.lines += piece.lines
                output.observationIds.append(frames[frameIndex].observationId)
                break
            }
        }
        output.text = text + (samples.isEmpty ? "" : heading + samples)
        return output
    }
}

// MARK: - B：均匀时间采样

/// 把时间范围等分成若干格，每格取格内的第一帧，给出它开头的一段文字。格数由预算决定（每格约 160 个字符）。
let candidateB = Candidate(name: "B 均匀采样") { store, from, to, budget in
    try await store.writer.read { db in
        var output = CandidateOutput(text: "", queries: 1)
        let frames = try loadFrames(db, from: from, to: to).filter { $0.contentId != nil }
        var text = "屏幕采样 \(clock(from.timeIntervalSince1970))–\(clock(to.timeIntervalSince1970))\n"
        guard !frames.isEmpty else {
            output.text = text
            return output
        }
        func head(_ frame: Frame) -> String {
            "\(clock(frame.time)) \(frame.app)「\(OverviewText.clipped(frame.title, 40))」观测 \(frame.observationId)："
        }
        let typical = budget.units(of: head(frames[0])) + (budget.unit == .characters ? 160 : 480)
        let cells = max(1, min(frames.count, (budget.unitLimit - budget.units(of: text)) / typical))
        let width = to.timeIntervalSince(from) / Double(cells)
        var picked: [Frame] = []
        var cursor = 0
        for cell in 0..<cells {
            let lower = from.timeIntervalSince1970 + Double(cell) * width
            while cursor < frames.count, frames[cursor].time < lower { cursor += 1 }
            if cursor < frames.count, frames[cursor].time < lower + width {
                picked.append(frames[cursor])
            }
        }
        var remaining = budget.unitLimit - budget.units(of: text)
        for (index, frame) in picked.enumerated() {
            output.queries += 1
            let lines = try loadLines(db, content: frame.contentId!).map(\.text)
            let prefix = head(frame)
            let piece = snippet(lines, allowance: remaining / (picked.count - index) - budget.units(of: prefix) - 4, budget: budget, maxScalars: 2000)
            let row = prefix + piece.text + "\n"
            guard budget.units(of: row) <= remaining else { break }
            text += row
            remaining -= budget.units(of: row)
            output.lines += piece.lines
            output.observationIds.append(frame.observationId)
        }
        output.text = text
        return output
    }
}

// MARK: - C：窗口会话 + 内容变化点（方案 §11 里的原始写法）

/// 先按上下文（应用 + 窗口标题）把连续的帧切成会话，再在会话内按相邻两次提取的块集合相似度切成内容段；
/// 每段给出相对上一段新增的块。预算按权重（时长 × 新增块数的平方根）分给各段，段头放不下的段不列出。
///
/// `byText` 为假时"同一个块"按内容块 id 判断（C），为真时按文字判断（C+）。
/// 两者的差别来自主数据库的去重方式：位置进入内容块的哈希，同一行文字滚动到别处就是另一个块。
func candidateC(byText: Bool) -> Candidate {
    Candidate(name: byText ? "C+ 会话 + 内容段（按文字）" : "C 会话 + 内容段（按块 id）") { store, from, to, budget in
        try await store.writer.read { db in
            var output = CandidateOutput(text: "", queries: 2)
            let frames = try loadFrames(db, from: from, to: to)
            // 每份内容的块（保持顺序）。
            var contents: [Int64: [(id: Int64, key: Int64, text: String)]] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT cb.content_id, b.id, b.text FROM content_block cb JOIN block b ON b.id = cb.block_id
                    WHERE cb.content_id IN (SELECT DISTINCT text_content_id FROM observation WHERE wall_time >= ? AND wall_time < ?)
                    ORDER BY cb.content_id, cb.ordinal
                    """,
                arguments: [from.timeIntervalSince1970, to.timeIntervalSince1970]
            )
            while let row = try rows.next() {
                let id: Int64 = row[1]
                let text: String = row[2]
                let key = byText ? Int64(bitPattern: AmaiDatabase.fingerprint(text)) : id
                contents[row[0], default: []].append((id, key, text))
            }
            struct Segment {
                var first: Int
                var last: Int
                var keys = Set<Int64>()
                var fresh: [(id: Int64, text: String)] = []
                var lineCount = 0
                var end = 0.0
            }
            func keys(_ frame: Frame) -> Set<Int64> {
                Set((frame.contentId.flatMap { contents[$0] } ?? []).map(\.key))
            }
            var segments: [Segment] = []
            var previousKeys = Set<Int64>()
            for (index, frame) in frames.enumerated() {
                let current = keys(frame)
                var cut = index == 0
                if !cut {
                    let before = frames[index - 1]
                    cut = before.contextId != frame.contextId || frame.time - before.time > 120
                    if !cut, !current.isEmpty, !previousKeys.isEmpty {
                        let shared = current.intersection(previousKeys).count
                        cut = Double(shared) / Double(current.count + previousKeys.count - shared) < 0.25
                    }
                }
                if cut {
                    if !segments.isEmpty { segments[segments.count - 1].end = frame.time - frames[index - 1].time > 120 ? frames[index - 1].time : frame.time }
                    segments.append(Segment(first: index, last: index))
                }
                segments[segments.count - 1].last = index
                // 相对上一段新增的块：不在上一段里、这一段里也还没有出现过。
                let earlier = segments.count > 1 ? segments[segments.count - 2].keys : []
                for block in frame.contentId.flatMap({ contents[$0] }) ?? []
                where !earlier.contains(block.key) && segments[segments.count - 1].keys.insert(block.key).inserted {
                    segments[segments.count - 1].fresh.append((block.id, block.text))
                }
                segments[segments.count - 1].keys.formUnion(current)
                if !current.isEmpty { previousKeys = current }
            }
            if !segments.isEmpty { segments[segments.count - 1].end = frames[frames.count - 1].time }

            func header(_ number: Int, _ s: Segment) -> String {
                let f = frames[s.first]
                return "#\(number) \(clock(f.time))–\(clock(s.end)) \(OverviewText.duration(s.end - f.time)) \(f.app)「\(OverviewText.clipped(f.title, 40))」"
                    + "｜采集 \(s.last - s.first + 1)｜新增 \(s.fresh.count)｜观测 \(f.observationId)\n"
            }
            func weight(_ s: Segment) -> Double {
                (max(s.end - frames[s.first].time, 10) * Double(max(s.fresh.count, 1))).squareRoot()
            }
            let preface = "屏幕活动 \(clock(from.timeIntervalSince1970))–\(clock(to.timeIntervalSince1970))，共 \(segments.count) 个内容段\n"
            let tail = "（另有 9999 段未列出）\n"
            var used = budget.units(of: preface) + budget.units(of: tail)
            // 权重高的段先入选，段头最多占预算的一半。
            var included = Set<Int>()
            for index in segments.indices.sorted(by: { (weight(segments[$0]), $1) > (weight(segments[$1]), $0) }) {
                let cost = budget.units(of: header(index + 1, segments[index]))
                if used + cost > budget.unitLimit / 2 { break }
                used += cost
                included.insert(index)
            }
            // 余下的预算按 权重 / (已得行数 + 1) 逐行分配。段内取哪几行与 D 相同（分层后每层取最长的一行），
            // 这样 C 与 D 的差别只来自切分、"新增"的定义与预算不够时的处理。
            func line(_ block: (id: Int64, text: String)) -> String {
                "  b\(block.id) \(OverviewText.clipped(block.text, 64))\n"
            }
            func picked(_ s: Segment, _ count: Int) -> [(id: Int64, text: String)] {
                guard count < s.fresh.count else { return s.fresh }
                return (0..<count).map { layer in
                    var best = layer * s.fresh.count / count
                    for index in best..<(layer + 1) * s.fresh.count / count {
                        func score(_ i: Int) -> Int { let n = s.fresh[i].text.unicodeScalars.count; return n < 4 ? 0 : min(n, 48) }
                        if score(index) > score(best) { best = index }
                    }
                    return s.fresh[best]
                }
            }
            var full = Set<Int>()
            var lineUnits: [Int: Int] = [:]
            while true {
                var best = -1
                var bestPriority = 0.0
                for index in included.sorted() where !full.contains(index) && segments[index].lineCount < segments[index].fresh.count {
                    let priority = weight(segments[index]) / Double(segments[index].lineCount + 1)
                    if priority > bestPriority {
                        best = index
                        bestPriority = priority
                    }
                }
                guard best >= 0 else { break }
                let cost = picked(segments[best], segments[best].lineCount + 1).reduce(0) { $0 + budget.units(of: line($1)) }
                if used - (lineUnits[best] ?? 0) + cost > budget.unitLimit {
                    full.insert(best)
                } else {
                    used += cost - (lineUnits[best] ?? 0)
                    lineUnits[best] = cost
                    segments[best].lineCount += 1
                }
            }
            var text = preface
            for index in included.sorted() {
                text += header(index + 1, segments[index])
                output.observationIds.append(frames[segments[index].first].observationId)
                for block in picked(segments[index], segments[index].lineCount) {
                    text += line(block)
                    output.lines.append(block.text)
                }
            }
            if included.count < segments.count { text += "（另有 \(segments.count - included.count) 段未列出）\n" }
            output.text = text
            return output
        }
    }
}

// MARK: - D：产品实现

func candidateD(_ name: String = "D 内容段合并（产品）", _ parameters: OverviewParameters = OverviewParameters()) -> Candidate {
    Candidate(name: name) { store, from, to, budget in
        let result = try await store.perceptionOverview(from: from, to: to, budget: budget, as: .owner, parameters: parameters)
        return CandidateOutput(
            text: result.overview.rendered(timeZone: TimeZone(secondsFromGMT: 0)!),
            lines: result.overview.segments.flatMap { $0.excerpts.map(\.text) },
            observationIds: result.overview.segments.flatMap(\.observationIds),
            queries: result.diagnostics.queries
        )
    }
}
