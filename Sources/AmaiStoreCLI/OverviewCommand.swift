import AmaiCore
import AmaiStore
import Foundation

/// `amai-store overview`：只读。打印一段时间的感知概览。
///
/// 两种用途：
/// - 调查概览选了什么、漏了什么（缺省：本机引擎的视角，打印渲染文本）；
/// - 跨实现核对（`--json` / `--cases`）：把渲染文本与结构化结果一起打印成 JSON，Go 的存储层对同一份数据库、同样的参数
///   生成概览后逐字节、逐字段比较（host/internal/store/testdata/overview）。
///
/// 只读取数据库；不写任何东西（打开数据库本身会执行尚未应用的迁移，所以核对时用副本）。
enum OverviewCommand {
    static let usage = """
        用法：amai-store overview --store <目录> --from <时间> --to <时间> [--budget N | --chars N | --tokens N]
                                  [--principal owner|device:<名>|engine:<名>|external:<名>|mcp:<名>|assistant]
                                  [--timezone <标识，如 Asia/Tokyo>] [--json]
              amai-store overview --store <目录> --cases <文件.jsonl>
        时间：Unix 秒（可以带小数），或本地时间 "YYYY-MM-DD HH:MM[:SS]"。--budget 与 --chars 相同（字符数），--tokens 是估算的 token 数。
        --cases：每行一个 JSON 对象 {"from":秒,"to":秒,"budget":N,"unit":"characters"|"tokens","principal":"…","timeZone":"…"}，
                 每个对象输出一行 JSON（与 --json 相同的结构）。
        """

    struct Case: Codable {
        var from: Double
        var to: Double
        var budget: Int
        var unit: String
        var principal: String
        var timeZone: String
    }

    /// 一次概览的输出：参数原样带回，加上渲染文本与结构化结果；访问被拒时只有 `error`。
    struct Output: Encodable {
        var from: Double
        var to: Double
        var budget: Int
        var unit: String
        var principal: String
        var timeZone: String
        var error: String?
        var rendered: String?
        var overview: OverviewDocument?
    }

    struct OverviewDocument: Encodable {
        var from: Double
        var to: Double
        var budgetLimit: Int
        var budgetUnit: String
        var isFiltered: Bool
        var segments: [SegmentDocument]
        var statistics: StatisticsDocument
        var observationLabels: [String: String]
    }

    struct SegmentDocument: Encodable {
        var id: Int
        var kind: String
        var start: Double
        var end: Double
        var captureCount: Int
        var contexts: [ContextDocument]
        var contextCount: Int
        var switchCount: Int
        var activeSeconds: Double
        var idleSeconds: Double
        var skippedSeconds: Double
        var gapSeconds: Double
        var skipReasons: [String]
        var newBlockCount: Int
        var excerpts: [ExcerptDocument]
        var observationIds: [String]
        var groupedByWindow: Bool
        var windows: [WindowDocument]
        var backgroundWindows: [BackgroundDocument]
    }

    /// 应用、标题为 nil 时不输出这个键（缺失与不可见不可区分，JSON 里也是）。
    struct ContextDocument: Encodable {
        var appName: String?
        var bundleId: String?
        var windowTitle: String?
        var seconds: Double
        var captureCount: Int
    }

    struct WindowDocument: Encodable {
        var appName: String?
        var bundleId: String?
        var windowTitle: String?
        var seconds: Double
        var observationIds: [String]
        var excerpts: [ExcerptDocument]
    }

    struct BackgroundDocument: Encodable {
        var appName: String?
        var bundleId: String?
        var windowTitle: String?
        var observationId: String
        var newBlockCount: Int
        var excerpt: ExcerptDocument?
    }

    struct ExcerptDocument: Encodable {
        var blockId: Int64
        var observationId: String
        var time: Double
        var text: String
        var isDraft: Bool
    }

    struct StatisticsDocument: Encodable {
        var captureCount: Int
        var activeSeconds: Double
        var idleSeconds: Double
        var skippedSeconds: Double
        var gapSeconds: Double
        var apps: [ContextDocument]
        var appCount: Int
        var contentSegmentCount: Int
        var newBlockCount: Int
        var excerptCount: Int
    }

    static func principal(_ text: String) -> AccessPrincipal? {
        if text == "owner" { return .owner }
        if text == "assistant" { return .assistant }
        if text.hasPrefix("device:") { return .onDevice(String(text.dropFirst(7))) }
        if text.hasPrefix("engine:") { return .cloudEngine(String(text.dropFirst(7))) }
        if text.hasPrefix("external:") { return .external(String(text.dropFirst(9))) }
        // 与 `amai-store grant --principal mcp:<客户端名>` 的写法一致：整个字符串是外部主体的名称。
        if text.hasPrefix("mcp:") { return .external(text) }
        return nil
    }

    static func budget(_ limit: Int, unit: String) -> OverviewBudget? {
        switch unit {
        case "characters": .characters(limit)
        case "tokens": .tokens(limit)
        default: nil
        }
    }

    static func document(_ overview: PerceptionOverview) -> OverviewDocument {
        func excerpt(_ e: PerceptionOverview.Excerpt) -> ExcerptDocument {
            ExcerptDocument(
                blockId: e.blockId, observationId: e.observationId, time: e.time.timeIntervalSince1970, text: e.text, isDraft: e.isDraft
            )
        }
        let segments = overview.segments.map { s in
            SegmentDocument(
                id: s.id, kind: s.kind.rawValue, start: s.start.timeIntervalSince1970, end: s.end.timeIntervalSince1970,
                captureCount: s.captureCount,
                contexts: s.contexts.map {
                    ContextDocument(
                        appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, seconds: $0.seconds,
                        captureCount: $0.captureCount
                    )
                },
                contextCount: s.contextCount, switchCount: s.switchCount,
                activeSeconds: s.activeSeconds, idleSeconds: s.idleSeconds, skippedSeconds: s.skippedSeconds, gapSeconds: s.gapSeconds,
                skipReasons: s.skipReasons, newBlockCount: s.newBlockCount, excerpts: s.excerpts.map(excerpt),
                observationIds: s.observationIds, groupedByWindow: s.groupedByWindow,
                windows: s.windows.map {
                    WindowDocument(
                        appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, seconds: $0.seconds,
                        observationIds: $0.observationIds, excerpts: $0.excerpts.map(excerpt)
                    )
                },
                backgroundWindows: s.backgroundWindows.map {
                    BackgroundDocument(
                        appName: $0.appName, bundleId: $0.bundleId, windowTitle: $0.windowTitle, observationId: $0.observationId,
                        newBlockCount: $0.newBlockCount, excerpt: $0.excerpt.map(excerpt)
                    )
                }
            )
        }
        let s = overview.statistics
        return OverviewDocument(
            from: overview.from.timeIntervalSince1970, to: overview.to.timeIntervalSince1970,
            budgetLimit: overview.budget.limit, budgetUnit: overview.budget.unit == .characters ? "characters" : "tokens",
            isFiltered: overview.isFiltered, segments: segments,
            statistics: StatisticsDocument(
                captureCount: s.captureCount, activeSeconds: s.activeSeconds, idleSeconds: s.idleSeconds,
                skippedSeconds: s.skippedSeconds, gapSeconds: s.gapSeconds,
                apps: s.apps.map {
                    ContextDocument(appName: $0.appName, bundleId: $0.bundleId, windowTitle: nil, seconds: $0.seconds, captureCount: $0.captureCount)
                },
                appCount: s.appCount, contentSegmentCount: s.contentSegmentCount, newBlockCount: s.newBlockCount,
                excerptCount: s.excerptCount
            ),
            observationLabels: overview.observationLabels
        )
    }

    static func evaluate(_ item: Case, in database: AmaiDatabase) async throws -> Output {
        guard let principal = principal(item.principal) else { fail("无法识别的访问主体：\(item.principal)\n\(usage)") }
        guard let budget = budget(item.budget, unit: item.unit) else { fail("unit 必须是 characters 或 tokens\n\(usage)") }
        guard let timeZone = TimeZone(identifier: item.timeZone) else { fail("无法识别的时区：\(item.timeZone)") }
        var output = Output(
            from: item.from, to: item.to, budget: item.budget, unit: item.unit, principal: item.principal, timeZone: item.timeZone
        )
        do {
            let overview = try await database.perceptionOverview(
                from: Date(timeIntervalSince1970: item.from), to: Date(timeIntervalSince1970: item.to), budget: budget, as: principal
            )
            output.rendered = overview.rendered(timeZone: timeZone)
            output.overview = document(overview)
        } catch StoreError.accessDenied(let principal, let scope) {
            output.error = "accessDenied \(principal) \(scope)"
        }
        return output
    }

    static func encode(_ output: Output) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(output), as: UTF8.self)
    }

    /// `options` 取走一个带值的选项，`flag` 取走一个开关（与 main.swift 的同名函数相同）。
    @MainActor
    static func run(store: AmaiDatabase, option: (String) -> String?, flag: (String) -> Bool) async throws {
        if let casesPath = option("--cases") {
            let text = try String(contentsOfFile: (casesPath as NSString).expandingTildeInPath, encoding: .utf8)
            for line in text.split(whereSeparator: \.isNewline) {
                let item = try JSONDecoder().decode(Case.self, from: Data(line.utf8))
                print(try encode(try await evaluate(item, in: store)))
            }
            return
        }
        guard let fromText = option("--from"), let toText = option("--to"),
              let from = parseTime(fromText), let to = parseTime(toText)
        else { fail(usage) }
        var unit = "characters"
        var limit = 6000
        if let tokens = option("--tokens").flatMap(Int.init) {
            unit = "tokens"
            limit = tokens
        } else if let chars = (option("--budget") ?? option("--chars")).flatMap(Int.init) {
            limit = chars
        }
        let item = Case(
            from: from, to: to, budget: limit, unit: unit,
            // 缺省与记忆生成 Agent 拿到的同一份概览（本机引擎的视角：L4 之外的全部）。
            principal: option("--principal") ?? "device:overview-cli",
            timeZone: option("--timezone") ?? TimeZone.current.identifier
        )
        let json = flag("--json")
        // 调查用的写法要求范围非空；核对用的写法（--json）允许空范围：那也是要核对的行为。
        guard json || to > from else { fail(usage) }
        let output = try await evaluate(item, in: store)
        if json {
            print(try encode(output))
        } else if let rendered = output.rendered {
            print(rendered)
        } else {
            fail("访问被拒绝：\(output.error ?? "")")
        }
    }

    /// Unix 秒，或本地时间。
    static func parseTime(_ text: String) -> Double? {
        if let seconds = Double(text) { return seconds }
        return parseLocalTime(text)?.timeIntervalSince1970
    }
}
