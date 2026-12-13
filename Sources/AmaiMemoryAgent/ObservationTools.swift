import AmaiAgent
import AmaiCore
import AmaiStore
import Foundation

/// 记忆生成 Agent 读取感知数据的工具（方案 §5.5 的工具目录）。
///
/// 工具只做三件事：把参数变成查询、带着这次运行的访问主体去查、把结果排成紧凑的文本。
/// 权限不在这里判断——存储层按访问主体逐块过滤，工具拿到的已经是这个主体有权看到的内容；
/// 工具负责把"披露了什么等级的内容"记到 `RunReadLedger`。
public enum ObservationTools {
    /// 给模型看的时间格式：本地时间，到秒。解析时同时接受带时区的 ISO 8601。
    static func format(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// - Parameter endOfDay: 只给了日期时取这一天的结束（次日 00:00）而不是开始：用于时间范围的上界，
    ///   否则 `from = to = 某一天` 会变成一个空的范围。
    static func parse(_ text: String, timeZone: TimeZone, endOfDay: Bool = false) -> Date? {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let formatter = DateFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: text) { return date }
        }
        formatter.dateFormat = "yyyy-MM-dd"
        guard let day = formatter.date(from: text) else { return nil }
        return endOfDay ? calendar.date(byAdding: .day, value: 1, to: day) : day
    }

    /// 时间格式的完整说明在系统提示里（只写一次）；参数说明里只放最短的提示。
    static let timeDescription = "本地时间。"

    /// - Parameter evidence: 这次运行确认过位置的内容块。`get_observation` 返回的每个内容块记进去，之后可以直接引用（`b:…`）。
    public static func make(
        database: AmaiDatabase, ledger: RunReadLedger, evidence: RunEvidenceIndex? = nil, readClassifier: RunReadClassifier? = nil,
        timeZone: TimeZone = .current
    ) throws(ToolDefinitionError) -> [AgentTool] {
        [
            try AgentTool(
                name: "search_observations",
                description: """
                    检索屏幕感知数据（屏幕上出现过的文字、当时的应用与窗口）。可以按关键词、时间范围、应用、窗口标题任意组合。\
                    同一份内容连续出现多次时合并成一条，给出首次与末次时间和出现次数（这段时间画面一直是它）；隔了几分钟以上再出现是另一条。\
                    没有给时间范围时检索全部历史，结果从新到旧。\
                    每条结果以 [o:标识] 开头，用 get_observation 可以读到全文。结果只包含你有权读取的内容。
                    """,
                parametersJSON: """
                    {"type":"object","properties":{
                      "keywords":{"type":"string","maxLength":200,"description":"要找的词，空格分隔。中文、日文按原文里连续出现的片段匹配；英文按整词匹配。"},
                      "match":{"type":"string","enum":["all","any"],"description":"多个词之间取交集（all，默认）还是并集（any）。"},
                      "from":{"type":"string","maxLength":40,"description":"开始时间。\(timeDescription)"},
                      "to":{"type":"string","maxLength":40,"description":"结束时间。\(timeDescription)"},
                      "app":{"type":"string","maxLength":100,"description":"应用名的一部分。"},
                      "window_title":{"type":"string","maxLength":200,"description":"窗口标题的一部分。"},
                      "limit":{"type":"integer","minimum":1,"maximum":50,"description":"最多返回多少条，默认 20。"},
                      "offset":{"type":"integer","minimum":0,"maximum":10000,"description":"跳过前多少条（翻页）。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                var query = ObservationQuery()
                query.keywords = arguments.string("keywords")
                query.match = arguments.string("match") == "any" ? .any : .all
                query.appName = arguments.string("app")
                query.windowTitle = arguments.string("window_title")
                query.limit = arguments.int("limit") ?? 20
                query.offset = arguments.int("offset") ?? 0
                for (key, keyPath) in [("from", \ObservationQuery.from), ("to", \ObservationQuery.to)] {
                    guard let text = arguments.string(key) else { continue }
                    guard let date = parse(text, timeZone: timeZone, endOfDay: key == "to") else {
                        return .failure("\(key) 不是可识别的时间。\(timeDescription)", code: "invalid_time")
                    }
                    query[keyPath: keyPath] = date
                }
                let hits: [ObservationHit]
                do {
                    hits = try await database.searchObservations(query, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取感知数据的授权。", code: "access_denied")
                }
                guard !hits.isEmpty else { return .text("没有符合条件的感知数据。") }
                // 与概览相同的短标识（读取时与完整标识等价）。取不到时写完整标识。
                let labels = (try? await database.shortObservationIds(hits.map(\.id))) ?? [:]
                var disclosure = Disclosure.nothing
                var lines: [String] = []
                var used = 0
                var shown = 0
                var listed: [String] = []
                for hit in hits {
                    let span = hit.count > 1
                        ? "\(format(hit.firstSeen, timeZone: timeZone)) – \(format(hit.lastSeen, timeZone: timeZone))（\(hit.count) 次）"
                        : format(hit.lastSeen, timeZone: timeZone)
                    var entry = "[o:\(labels[hit.id] ?? hit.id)] \(span)"
                    if let app = hit.appName { entry += " · \(app)" }
                    if let title = hit.windowTitle { entry += " · \(title)" }
                    if hit.isPartial { entry += " · 部分内容无权读取" }
                    if !hit.excerpt.isEmpty { entry += "\n  \(hit.excerpt)" }
                    // 结果太长时在条目的边界上停，并告诉模型怎么继续；不把一条截成两半。
                    if used + entry.count > context.resultCharacterBudget - 120, shown > 0 { break }
                    lines.append(entry)
                    used += entry.count + 1
                    shown += 1
                    listed.append(hit.id)
                    disclosure.merge(hit.disclosure)
                }
                await ledger.record(disclosure)
                await readClassifier?.noteRead(observations: listed)
                if shown < hits.count {
                    lines.append("（还有结果没有列出：用 offset=\(query.offset + shown) 继续。）")
                } else if hits.count == query.limit {
                    lines.append("（可能还有更多：用 offset=\(query.offset + shown) 继续。）")
                }
                return .text(lines.joined(separator: "\n"))
            },
            try AgentTool(
                name: "get_observation",
                description: """
                    读取一条感知数据的全部内容：时间、应用、窗口标题，以及屏幕上的文字（一行一个内容块，每行以 [b:标识] 开头）。\
                    引用证据时使用这些标识。内容很长时用 offset 分段读取。只返回你有权读取的内容块。\
                    "最近输入"是这次采集时距上次键盘、键鼠输入的时间：比与上一次采集的间隔还长，说明期间新出现的文字不是在这台 Mac 上键入的\
                    （别人发来、程序或 AI 输出、另一台设备同步）。
                    """,
                parametersJSON: """
                    {"type":"object","required":["id"],"properties":{
                      "id":{"type":"string","minLength":1,"maxLength":64,"description":"感知数据的标识（概览、search_observations 结果里 o:… 中的部分）。"},
                      "offset":{"type":"integer","minimum":0,"maximum":100000,"description":"从第几个内容块开始，默认 0。"}
                    }}
                    """,
                access: .read
            ) { arguments, context in
                guard var id = arguments.string("id") else { return .failure("缺少 id。", code: "invalid_arguments") }
                // 模型常把方括号里的前缀一起抄过来。
                if id.hasPrefix("o:") { id.removeFirst(2) }
                let detail: ObservationDetail?
                do {
                    detail = try await database.observation(id: id, as: context.principal)
                } catch StoreError.accessDenied {
                    return .failure("当前没有读取感知数据的授权。", code: "access_denied")
                }
                guard let detail else {
                    // 不存在与无权读取对模型不可区分：两者给同一句话。
                    return .failure("没有这条感知数据，或者你无权读取它。", code: "not_found")
                }
                var header = "时间：\(format(detail.wallTime, timeZone: timeZone))"
                if let app = detail.appName { header += "\n应用：\(app)" }
                if let title = detail.windowTitle { header += "\n窗口：\(title)" }
                if detail.scope == "window" { header += detail.isFocused ? "（前台窗口）" : "（后台窗口）" }
                header += "\n触发：\(detail.triggerKind)"
                if let input = AttributionMarks.input(key: detail.keyIdleSeconds, any: detail.idleSeconds) { header += "\n最近输入：\(input)" }
                if detail.isFocused, let focus = detail.axFocus { header += "\n焦点：\(AttributionMarks.focus(focus, blocks: detail.axBlocks))" }
                if detail.isPartial { header += "\n注意：这条数据里有你无权读取的内容，下面不是全部。" }
                // 文字识别的行在前，辅助功能读到的节点在后，统一编号分页。辅助功能的内容比屏幕上看得到的多（含折叠、滚出视野的部分）。
                var marks = AttributionMarks(detail)
                let all = detail.blocks.map { (marks.ocr($0), $0) } + detail.axBlocks.map { (marks.ax($0), $0) }
                let offset = min(arguments.int("offset") ?? 0, all.count)
                var lines: [String] = []
                var used = header.count
                for (mark, block) in all.dropFirst(offset) {
                    let line = "[b:\(block.id)] \(mark)\(block.text)"
                    if used + line.count > context.resultCharacterBudget - 120, !lines.isEmpty { break }
                    lines.append(line)
                    used += line.count + 1
                }
                // 按整条数据对这个主体可见的全部内容计（应用、标题、所有可见的内容块），即使这一页只返回了其中一段：
                // 分页读取不应让水位比一次读完更低。
                await ledger.record(detail.disclosure)
                await evidence?.note(detail)
                await readClassifier?.noteRead(observations: [detail.id])
                var body = header
                if all.isEmpty {
                    body += "\n（没有可读的文字：\(detail.ocrState)）"
                } else {
                    var note = detail.axBlocks.isEmpty ? "" : "；标 〔AX〕 的是辅助功能读到的界面文字，可能包括屏幕上看不到的部分"
                    if marks.used { note += "；" + AttributionMarks.legend }
                    body += "\n文字（第 \(offset + 1)–\(offset + lines.count) 块，共 \(all.count) 块\(note)）：\n" + lines.joined(separator: "\n")
                    if offset + lines.count < all.count {
                        body += "\n（后面还有：用 offset=\(offset + lines.count) 继续。）"
                    }
                }
                return .text(body)
            },
        ]
    }
}

/// `get_observation` 里与"谁写的、是否已提交"有关的标记：输入框、焦点、输入时序。只用通用的结构信息（标准角色、几何、时间），
/// 不针对任何应用。标记要短：每条感知数据只在出现可编辑元素时多出几十个字符。
struct AttributionMarks {
    /// 规则在存储层（`DraftGeometry`），概览与这里共用。
    static var editingAreaHeight: Double { DraftGeometry.editingAreaHeight }

    static let legend = "〔输入框〕里的文字是尚未发送 / 提交的草稿，不是已发出的消息或用户的最终意见；〔编辑区〕是文档、终端等大块可编辑区域，"
        + "其中的文字不一定是用户键入的；·焦点 是键盘输入进入的位置"

    private let editableBoxes: [OCRBox]
    private let focusedBlock: Int64?
    private(set) var used = false

    init(_ detail: ObservationDetail) {
        editableBoxes = Self.inputBoxes(in: detail)
        focusedBlock = detail.isFocused ? detail.axFocus?.blockId : nil
        used = detail.axBlocks.contains { $0.isEditable }
    }

    /// 这条感知数据里（可见的）输入框的范围：可编辑、且不是大块编辑区。
    static func inputBoxes(in detail: ObservationDetail) -> [OCRBox] { DraftGeometry.inputBoxes(in: detail.axBlocks) }

    static func contains(_ boxes: [OCRBox], centerOf box: OCRBox) -> Bool { DraftGeometry.contains(boxes, centerOf: box) }

    /// 这个内容块在这条感知数据里是输入框里的草稿：辅助功能的输入框本身，或者识别出的、落在输入框里的一行。
    static func isDraft(_ block: ObservationBlock, in detail: ObservationDetail) -> Bool {
        DraftGeometry.isDraft(block, inputBoxes: inputBoxes(in: detail))
    }

    static func kind(role: String, box: OCRBox?) -> String { DraftGeometry.kind(role: role, box: box) }

    func ax(_ block: ObservationBlock) -> String {
        guard block.isEditable, let role = block.role else { return "〔AX〕" }
        return "〔AX·\(Self.kind(role: role, box: block.box))\(block.id == focusedBlock ? "·焦点" : "")〕"
    }

    /// 识别出的一行落在某个输入框里（行的中心在输入框范围内；两者的坐标都相对窗口的完整范围）。
    mutating func ocr(_ block: ObservationBlock) -> String {
        guard let box = block.box, Self.contains(editableBoxes, centerOf: box) else { return "" }
        used = true
        return "〔输入框〕"
    }

    static func focus(_ focus: ObservationFocus, blocks: [ObservationBlock]) -> String {
        let box = focus.blockId.flatMap { id in blocks.first { $0.id == id } }?.box
        let kind = kind(role: focus.role, box: box)
        if let id = focus.blockId { return "\(kind) [b:\(id)]" }
        return focus.isEmpty ? "\(kind)（空）" : kind
    }

    static func input(key: Double?, any: Double?) -> String? {
        func span(_ seconds: Double) -> String {
            seconds < 60 ? "\(Int(seconds)) 秒前" : seconds < 3600 ? "\(Int(seconds / 60)) 分钟前" : "1 小时以上"
        }
        switch (key, any) {
        case (let key?, let any?): return "键盘 \(span(key))，键鼠 \(span(any))"
        case (let key?, nil): return "键盘 \(span(key))"
        case (nil, let any?): return "键鼠 \(span(any))"
        case (nil, nil): return nil
        }
    }
}

