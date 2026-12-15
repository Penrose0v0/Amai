import AmaiBridge
import AmaiPrivacy
import AmaiPrivacyEval
import AmaiCore
import AmaiPerception
import AmaiMemoryAgent
import AmaiMemoryMigration
import AmaiStore
import Foundation

// amai-store：开发用命令行，查看与检索主数据库里的感知数据。以用户本人的身份读取（AccessPrincipal.owner）。
//
//   amai-store stats
//   amai-store search <关键词> [--app <名称>] [--bundle <id>] [--hours <最近多少小时>] [--limit <n>] [--any]
//   amai-store get <感知数据 id>
//   amai-store overview --from <时间> --to <时间> [--budget N | --tokens N] [--principal …] [--timezone …] [--json]
//   amai-store overview --cases <文件.jsonl>
//                                           一段时间的感知概览（只读）；--json / --cases 打印渲染文本与结构化结果，供跨实现核对
//   amai-store grants                       列出授权
//   amai-store grant --principal mcp:<客户端名> --scope observation --level 1 [--confirm-sensitive] [--images]
//   amai-store revoke --principal … --scope …
//                                           授权 / 撤销某个外部主体（云端模型、MCP 客户端）读取某一层数据的上限
//   amai-store export --store <目录> --to <新的空目录> [--language zh-Hans|en|ja] [--json] [--time-zone <标识>] [--now <Unix 秒>]
//                                           把一个主数据库导出为 Markdown（或 JSON）。只读：在副本上导出，原目录不改动；只输出数量。
//                                           Host（Go）的导出实现用它的输出做逐字节对照（host/internal/export/testdata/regen.sh）
//   amai-store memory-migrate-dry-run --memory <记忆目录> [--extracted <目录>] --out <新的空目录> [--export-to <新的空目录>]
//                                           记忆迁移的演练（refactor-plan §9.1 阶段 C）：只读源目录，在 --out 里导入、再导入（幂等）、
//                                           往返校验；只输出数量、种类、文件与行号，不打印记忆内容
//   amai-store memory-switch plan --memory <记忆目录> [--extracted <目录>] [--store <目录>] --work <新的空目录>
//   amai-store memory-switch execute --memory <记忆目录> [--extracted <目录>] [--store <目录>] --confirm
//   amai-store memory-switch rollback --memory <记忆目录> [--store <目录>] [--restore-archive <归档>] [--accept-conflicts]
//   amai-store memory-switch restore-shadow --file <shadow-activities-removed.json> [--store <目录>]
//                                           记忆从 Markdown 切换到主数据库（refactor-plan §9.1 阶段 D）：plan 在副本上演练切换与回滚，
//                                           execute 在真实目录上执行（Amai 须已退出、用户确认后），rollback 退回 Markdown 为真相
//   amai-store privacy-class-stats [--hours <n>]
//                                           按需隐私分类的概况（触发次数、延迟、token、失败率），按触发来源分组；只有数量
//   amai-store runs [--limit <n>] [--events]
//                                           最近的记忆生成运行：状态、步数、token、耗时；--events 另外列出诊断时间线
//                                           （执行器、内部 MCP、工具的事件，只有结构信息）
//   amai-store assistant-data-check --memory <记忆目录> [--day YYYY-MM-DD]
//                                           切换之后助手读到的时间线与长期记忆是否跟得上主数据库（只输出数量与时间）
//   amai-store mcp-coverage-eval --store <副本目录> --terms <词表文件> [--cap <n>|none] [--matched] [--level 1|2]
//                                           MCP 屏幕检索的覆盖率：用本机规则分类器（不外发）走"候选 → 按需分类 → 按下游权限检索"，
//                                           与用户本人能看到的结果比较。只能用在副本上；只输出汇总数字，不输出词与内容
//   amai-store fts-eval [--docs <n>]        全文检索的对照验证（E10），只用合成语料，不读取任何真实数据
//   amai-store privacy-eval                 本地 L4 检测的评测（E9），只用合成样本
//   amai-store privacy-class-eval --classifier rules|claude|apple|apple-status [--model haiku|sonnet|opus]
//                   [--windows-per-batch n] [--blocks-per-batch n] [--context-blocks n] [--max-chars n] [--no-reasons]
//                   [--max-attempts n] [--windows n] [--json <输出>] [--list-errors] [--dump <jsonl>] [--items <jsonl>] [--no-schema]
//                                           [--format refs|ordered|hier] [--prompt p3|p4] [--split dev|test|all|p6probe] [--test-gold <csv>]
//                                           异步 L0–L3 分类器的评测（E11），只用合成数据集；claude 会把合成数据发给 Anthropic，
//                                           apple 占用本机神经引擎（先征得同意）。本机 MLX 模型见 amai-agent privacy-class-eval
//   amai-store soak --root <隔离目录> [--minutes <n>] [--trigger events|timer] [--source spool|windows]
//                   [--recognition-height <像素>] [--defer-recognition]
//                                           真实环境验证：在隔离目录里用真实屏幕跑一遍新的采集与入库路径，只输出统计。
//                                           --source windows 走窗口级的路径（逐窗口识别与辅助功能，批次直接入库）
//                                           --defer-recognition（只用于 windows）：采集期间不做文字识别（模拟省电 / 助手占用），
//                                           停止后由事后识别从旧原始缓冲补上
//   amai-store ingest --store <目录> [--raw <目录>] [--hours <n>]
//                                           真实环境验证：把原始缓冲里最近 n 小时的画面写入指定目录的数据库。
//                                           原始缓冲只读；只输出数量与耗时，不输出任何内容
//
// 通用参数：--store <目录>。要打开缺省位置的正式主数据库（~/Library/Application Support/Amai/store），必须显式加
// --default-store：不带 --store 时一律拒绝，不再默默打开正式库（2026-12-16 演练里 `stats --help` 打开了正式库）。
// --help 与不认识的子命令、参数在打开任何数据库之前就打印用法并退出。

var arguments = Array(CommandLine.arguments.dropFirst())

/// 每个子命令认得的参数（不含通用的 --store / --default-store）。不在表里的子命令、不在这里的 `--参数` 都按用法错误处理。
let knownOptions: [String: Set<String>] = [
    "stats": [], "get": [], "grants": [], "privacy-eval": [],
    "search": ["--app", "--bundle", "--hours", "--limit", "--any"],
    "overview": ["--from", "--to", "--budget", "--chars", "--tokens", "--principal", "--timezone", "--json", "--cases"],
    "grant": ["--principal", "--scope", "--level", "--confirm-sensitive", "--images"],
    "revoke": ["--principal", "--scope"],
    "export": ["--to", "--language", "--json", "--time-zone", "--now"],
    "memory-migrate-dry-run": ["--memory", "--extracted", "--out", "--export-to"],
    "memory-switch": ["--memory", "--extracted", "--work", "--confirm", "--restore-archive", "--accept-conflicts", "--file"],
    "schema-rollback": ["--confirm"],
    "privacy-class-stats": ["--hours"],
    "runs": ["--limit", "--events"],
    "assistant-data-check": ["--memory", "--day"],
    "mcp-coverage-eval": ["--terms", "--cap", "--matched", "--level"],
    "fts-eval": ["--docs"],
    "privacy-class-eval": [
        "--classifier", "--model", "--json", "--windows-per-batch", "--blocks-per-batch", "--context-blocks", "--max-attempts",
        "--windows", "--max-chars", "--no-reasons", "--list-errors", "--dump", "--items", "--no-schema", "--format", "--prompt",
        "--split", "--test-gold",
    ],
    "soak": ["--root", "--minutes", "--trigger", "--source", "--recognition-height", "--defer-recognition"],
    "ingest": ["--raw", "--hours"],
]

let usageText = """
用法：amai-store <子命令> [--store <目录> | --default-store] [选项]

子命令：\(knownOptions.keys.sorted().joined(separator: "、"))
每个子命令的选项见 Sources/AmaiStoreCLI/main.swift 开头的说明。

读写主数据库的子命令要用 --store <目录> 指定数据库目录（开发时用副本）；要打开缺省位置的正式主数据库
（~/Library/Application Support/Amai/store），显式加 --default-store。
"""

func usageError(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("amai-store: \(message)\n\n" + usageText).utf8))
    exit(2)
}

// 在打开任何数据库之前检查参数。
if arguments.isEmpty || arguments.contains("--help") || arguments.contains("-h") || arguments.first == "help" {
    print(usageText)
    exit(arguments.isEmpty ? 2 : 0)
}

@MainActor func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}

@MainActor func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// 没有 --store、也没有 --default-store 时拒绝：不默默打开正式库。
func requireStore(_ path: String?) -> String {
    guard let path else {
        usageError("没有给出 --store <目录>。要打开缺省位置的正式主数据库，显式加 --default-store。")
    }
    return path
}

func openStore(_ path: String?) throws -> AmaiDatabase {
    let directory = URL(fileURLWithPath: (requireStore(path) as NSString).expandingTildeInPath, isDirectory: true)
    // 只读工具：数据库不存在时不替用户创建一个空的。
    guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(AmaiDatabase.databaseFileName).path) else {
        fail("没有找到主数据库：\(directory.path)")
    }
    return try AmaiDatabase(directory: directory)
}

let explicitStore = option("--store")
let defaultStore = flag("--default-store")
if explicitStore != nil && defaultStore { usageError("--store 与 --default-store 只能给一个") }
let storePath = try explicitStore ?? (defaultStore ? AmaiPaths.standard().store.path : nil)
let command = arguments.first
arguments = Array(arguments.dropFirst())
guard let command, let allowed = knownOptions[command] else { usageError("不认识的子命令 \(command ?? "")") }
if let unknown = arguments.first(where: { $0.hasPrefix("--") && !allowed.contains($0) }) {
    usageError("\(command) 不认识参数 \(unknown)")
}
let timeFormat = Date.FormatStyle(date: .numeric, time: .standard)

do {
    switch command {
    case "export":
        try await ExportCommand.run(
            store: storePath, to: option("--to"), language: option("--language"), json: flag("--json"),
            timeZone: option("--time-zone"), now: option("--now")
        )
    case "memory-migrate-dry-run":
        func path(_ flag: String) -> URL? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        }
        guard let memory = path("--memory"), let out = path("--out") else { fail("需要 --memory <记忆目录> 与 --out <新的空目录>") }
        try await MemoryMigrateCommand.run(memory: memory, extracted: path("--extracted"), out: out, exportTo: path("--export-to"))
    case "memory-switch":
        func path(_ flag: String) -> URL? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
                .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        }
        // `--store` 已经在上面作为通用参数取走了（`storePath`），这里再从 `arguments` 里找是找不到的。
        // 正式库要显式 --default-store（与其他子命令相同）。
        let store = URL(fileURLWithPath: (requireStore(storePath) as NSString).expandingTildeInPath, isDirectory: true)
        let mode = arguments.first ?? ""
        switch mode {
        case "plan":
            guard let memory = path("--memory"), let work = path("--work") else { fail("需要 --memory <记忆目录> 与 --work <新的空目录>") }
            try await MemorySwitchCommand.plan(.init(memory: memory, extracted: path("--extracted"), store: store), work: work)
        case "execute":
            guard let memory = path("--memory") else { fail("需要 --memory <记忆目录>") }
            guard arguments.contains("--confirm") else { fail("正式切换需要 --confirm（先用 plan 在副本上演练，并经用户确认）") }
            guard !MemorySwitchCommand.appIsRunning() else { fail("请先退出 Amai") }
            // 备份与迁移日志放在数据库目录的上一级（默认就是应用的数据目录），与 rollback 的约定相同。
            try await MemorySwitchCommand.execute(
                .init(memory: memory, extracted: path("--extracted"), store: store), support: store.deletingLastPathComponent()
            )
        case "rollback":
            guard !MemorySwitchCommand.appIsRunning() else { fail("请先退出 Amai") }
            guard let memory = path("--memory") else { fail("需要 --memory <记忆目录>（回滚前要做最后一次导出）") }
            try await MemorySwitchCommand.rollback(
                store: store, memory: memory, restoreArchive: path("--restore-archive"), acceptConflicts: arguments.contains("--accept-conflicts")
            )
        case "restore-shadow":
            guard let file = arguments.firstIndex(of: "--file").flatMap({ arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }) else {
                fail("需要 --file <shadow-activities-removed.json>")
            }
            let count = try await ShadowReconciliation.restore(archive: URL(fileURLWithPath: (file as NSString).expandingTildeInPath), database: AmaiDatabase(directory: store))
            print("恢复了 \(count) 条活动。")
        default:
            fail("用法：amai-store memory-switch plan|execute|rollback|restore-shadow …")
        }
    case "schema-rollback":
        // 回退人物功能的迁移（ADR-0016）：换回上一版 App 之前执行，之后上一版的 App 与 amai-mcp 可以照常打开数据库。
        // 先把数据库整份备份、把人物导出成 JSON，再删掉人物的表。其余数据不动。
        guard arguments.first == "people" else { fail("用法：amai-store schema-rollback people [--store <目录>] --confirm") }
        guard arguments.contains("--confirm") else { fail("会删除全部人物档案与关联（先备份并导出）。确认后加 --confirm") }
        let database = try openStore(storePath)
        guard let directory = database.directory else { fail("没有数据库目录") }
        // 正式的数据库：Amai 必须已经退出（它正开着这个文件）。副本上的演练不受限。
        if directory.standardizedFileURL == (try? AmaiPaths.standard().store.standardizedFileURL), MemorySwitchCommand.appIsRunning() {
            fail("请先退出 Amai")
        }
        guard try await database.appliedMigrations().contains("v6-people") else {
            print("这个数据库没有人物的表，不需要回退。")
            break
        }
        let archive = directory.deletingLastPathComponent()
            .appendingPathComponent("people-rollback-\(MemorySwitchCommand.stamp())", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try await database.backup(to: archive.appendingPathComponent("amai-before-people-rollback.sqlite"))
        let export = try await MemoryJSONExporter(database: database).write(to: archive)
        print("1. 数据库备份与 JSON 导出（含人物）：\(archive.path)（\(export.memories) 条记忆、\(export.activities) 条活动）")
        let removed = try await database.removePeopleSchema()
        print("2. 已删除人物的表：\(removed) 份档案。迁移记录：\(try await database.appliedMigrations().joined(separator: ", "))")
        print("3. 完整性：\(try await database.integrityProblems().isEmpty ? "正常" : "有问题")")
        print("现在可以换回上一版 App。再次用新版打开时，人物的表会重新建立（空的）；要恢复人物，用第 1 步的备份替换数据库。")
    case "privacy-class-stats":
        let hours = arguments.firstIndex(of: "--hours").flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 24
        let stats = try await openStore(storePath).privacyClassificationStats(since: Date().addingTimeInterval(-hours * 3600))
        print("最近 \(Int(hours)) 小时的按需隐私分类：")
        if stats.groups.isEmpty { print("  （没有记录）") }
        for g in stats.groups {
            let failureRate = g.events - g.skipped > 0 ? 100 * Double(g.failed + g.partial) / Double(g.events - g.skipped) : 0
            print("  \(g.trigger)：\(g.events) 次（失败 \(g.failed)、部分 \(g.partial)、未调用 \(g.skipped)，失败率 \(String(format: "%.1f%%", failureRate))）")
            print("    条目：请求 \(g.requested)，分好 \(g.classified)；等待已有分类的上下文 \(g.joined)")
            print("    延迟：p50 \(g.latencyP50) ms，p95 \(g.latencyP95) ms；token：输入 \(g.inputTokens)（缓存命中 \(g.cachedInputTokens)），输出 \(g.outputTokens)")
        }
    case "runs":
        let limit = arguments.firstIndex(of: "--limit").flatMap { arguments.indices.contains($0 + 1) ? Int(arguments[$0 + 1]) : nil } ?? 10
        let runs = try await openStore(storePath).recentAgentRuns(limit: limit, as: .owner)
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        for run in runs {
            let range = [run.rangeStart, run.rangeEnd].map { $0.map(formatter.string(from:)) ?? "?" }.joined(separator: " – ")
            let seconds = run.finishedAt.map { Int($0.timeIntervalSince(run.startedAt)) }.map { "\($0) s" } ?? "进行中"
            print("\(formatter.string(from: run.startedAt))  \(run.mode)  [\(range)]  \(run.status.rawValue)  步数 \(run.steps)  token \(run.inputTokens)/\(run.outputTokens)  \(seconds)\(run.error.map { "  \($0)" } ?? "")")
            guard arguments.contains("--events"), let text = run.diagnostics,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { continue }
            for event in object["events"] as? [[String: Any]] ?? [] {
                print("    +\(event["ms"] as? Int ?? 0)ms \(event["kind"] as? String ?? "?") \(event["detail"] as? String ?? "")")
            }
        }
    case "assistant-data-check":
        try await AssistantDataCheck.run(store: storePath, memory: option("--memory"), day: option("--day"))
    case "mcp-coverage-eval":
        try await MCPCoverageEval.run(
            store: storePath, terms: option("--terms"), cap: option("--cap"), matched: flag("--matched"),
            level: option("--level").flatMap(Int.init).flatMap(PrivacyLevel.init(rawValue:)) ?? .sensitive
        )
    case "stats":
        let s = try await openStore(storePath).statistics()
        print("采集批次        \(s.captures)（其中被隐私策略跳过 \(s.skippedCaptures)）")
        print("感知数据        \(s.observations)（有文字 \(s.observationsWithText)；等待事后识别 \(s.deferredObservations)，需识别 \(s.deferredRecognitions) 次）")
        print("上下文          \(s.contexts)（应用 + 窗口标题的组合）")
        print("提取结果        \(s.contents) 份（去重后）")
        print("内容块          \(s.blocks) 个，\(s.blockBytes) 字节；引用 \(s.blockReferences) 次")
        print("内容块等级      L0 \(s.blocksByLevel[0]) · L1 \(s.blocksByLevel[1]) · L2 \(s.blocksByLevel[2]) · L3 \(s.blocksByLevel[3]) · L4 \(s.blocksByLevel[4]) · 未分类 \(s.unclassifiedBlocks)")
        print("全文索引        \(s.indexBytes.map { "\($0) 字节" } ?? "未知")")
        print("数据库文件      \(s.fileBytes.map { "\($0) 字节" } ?? "未知")")
        if let first = s.earliest, let last = s.latest {
            print("时间范围        \(first.formatted(timeFormat)) – \(last.formatted(timeFormat))")
            if s.observationsWithText > 0, s.blockReferences > 0 {
                print("提取结果去重率  \(String(format: "%.1f%%", 100 * (1 - Double(s.contents) / Double(s.observationsWithText))))")
                print("内容块去重率    \(String(format: "%.1f%%", 100 * (1 - Double(s.blocks) / Double(s.blockReferences))))")
            }
        }

    case "search":
        var query = ObservationQuery()
        query.appName = option("--app")
        if let bundle = option("--bundle") { query.bundleIds = [bundle] }
        if let hours = option("--hours").flatMap(Double.init) { query.from = Date().addingTimeInterval(-hours * 3600) }
        if let limit = option("--limit").flatMap(Int.init) { query.limit = limit }
        if flag("--any") { query.match = .any }
        let keywords = arguments.joined(separator: " ")
        query.keywords = keywords.isEmpty ? nil : keywords
        let hits = try await openStore(storePath).searchObservations(query, as: .owner)
        if hits.isEmpty { print("没有结果") }
        for hit in hits {
            let span = hit.count > 1
                ? "\(hit.firstSeen.formatted(timeFormat)) – \(hit.lastSeen.formatted(timeFormat))（\(hit.count) 次）"
                : hit.lastSeen.formatted(timeFormat)
            print("\(span)  \(hit.appName ?? "-")\(hit.windowTitle.map { " · \($0)" } ?? "")  [\(hit.id)]")
            if !hit.excerpt.isEmpty { print("    \(hit.excerpt)") }
        }

    case "overview":
        // 只读。缺省是记忆生成 Agent 拿到的同一份概览（本机引擎的视角：L4 之外的全部），用于调查概览选了什么、漏了什么；
        // --json / --cases 另外打印结构化结果，供跨实现核对（见 OverviewCommand）。
        try await OverviewCommand.run(store: try openStore(storePath), option: option, flag: flag)

    case "get":
        guard let id = arguments.first else { fail("用法：amai-store get <id>") }
        guard let detail = try await openStore(storePath).observation(id: id, as: .owner) else { fail("没有这条感知数据") }
        print("时间      \(detail.wallTime.formatted(timeFormat))")
        print("触发      \(detail.triggerKind)")
        print("范围      \(detail.scope)\(detail.displayId.map { "（显示器 \($0)）" } ?? "")")
        print("应用      \(detail.appName ?? "-")  \(detail.bundleId ?? "")")
        if let title = detail.windowTitle { print("窗口      \(title)") }
        print("文字状态  \(detail.ocrState)，脱敏 \(detail.redactionCount) 处，规则版本 \(detail.redactionVersion)")
        if detail.scope == "window" {
            print("辅助功能  \(detail.axState)，\(detail.axBlocks.count) 个内容块\(detail.axTruncated ? "（已截短）" : "")")
            if let frame = detail.frame {
                print("位置      \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height))；次序 \(detail.zOrder ?? 0)；可见 \(String(format: "%.0f%%", 100 * (detail.visibleFraction ?? 0)))")
            }
        }
        print("")
        for block in detail.blocks {
            print("[\(block.privacyLevel.map { "L\($0.rawValue)" } ?? "--")] \(block.text)")
        }
        if !detail.axBlocks.isEmpty {
            print("\n—— 辅助功能 ——")
            for block in detail.axBlocks {
                print("[\(block.privacyLevel.map { "L\($0.rawValue)" } ?? "--")] \(block.text)")
            }
        }

    case "ingest":
        // 真实环境验证：从原始缓冲（只读）读取最近一段时间的画面，走与应用相同的供数流程，写入指定的数据库目录。
        guard let target = storePath else { fail("ingest 需要用 --store 指定目标目录（不会写入默认的主数据库）") }
        try await IngestVerification.run(
            rawPath: option("--raw"), storeDirectory: URL(fileURLWithPath: (target as NSString).expandingTildeInPath, isDirectory: true),
            hours: option("--hours").flatMap(Double.init) ?? 2
        )

    case "grants":
        let grants = try await openStore(storePath).grants()
        if grants.isEmpty { print("没有任何授权：外部主体（云端模型、MCP 客户端）读不到任何数据。") }
        for grant in grants {
            print("\(grant.principal)  \(grant.scope)  上限 L\(grant.maxLevel.rawValue)\(grant.sensitiveConfirmed ? "（已额外授权 L2）" : "")\(grant.allowsImages ? "  含图像" : "")")
        }

    case "grant", "revoke":
        // 主体写法：mcp:<客户端名>（下游 Agent），或 engine:<名称>（Amai 自己的云端引擎）。
        let usage = "用法：amai-store grant --principal mcp:<客户端名> --scope <observation|activity|memory:分区> --level <0|1|2> [--confirm-sensitive] [--images]\n      amai-store grant --principal engine:<名称> [--images]"
        guard let name = option("--principal") else { fail(usage) }
        let store = try openStore(storePath)
        // engine:<名称> 是 Amai 自己的云端引擎（记忆生成或助手用的云端模型）：整体授权，不分范围与等级。
        if name.hasPrefix("engine:") {
            let engine = String(name.dropFirst(7))
            if command == "revoke" {
                try await store.revokeCloudEngine(engine)
                print("已撤销云端引擎 \(engine) 的授权")
            } else {
                let images = flag("--images")
                try await store.authorizeCloudEngine(engine, allowsImages: images)
                print("已授权云端引擎 \(engine) 处理 L4 之外的全部内容\(images ? "（含图像）" : "（不含图像）")")
            }
            break
        }
        guard let scopeName = option("--scope") else { fail(usage) }
        let principal = AccessPrincipal.external(name)
        let scope: AccessScope = scopeName == "observation" ? .observation
            : scopeName == "activity" ? .activity
            : scopeName.hasPrefix("memory:") ? .memory(String(scopeName.dropFirst(7)))
            : { fail("--scope 必须是 observation、activity 或 memory:<分区>") }()
        if command == "revoke" {
            try await store.removeGrant(principal: principal, scope: scope)
            print("已撤销 \(principal.identifier) 在 \(scope.storageValue) 的授权")
        } else {
            guard let level = option("--level").flatMap(Int.init).flatMap(PrivacyLevel.init(rawValue:)) else { fail("--level 必须是 0、1 或 2") }
            do {
                try await store.setGrant(
                    principal: principal, scope: scope, maxLevel: level,
                    sensitiveConfirmed: flag("--confirm-sensitive"), allowsImages: flag("--images")
                )
                print("已授权 \(principal.identifier) 读取 \(scope.storageValue) 中已分类的内容，上限 L\(level.rawValue)")
            } catch StoreError.invalidGrant {
                fail("这个授权不被允许：L3 与 L4 不对任何下游 Agent 开放；授予 L2 需要加 --confirm-sensitive")
            }
        }

    case "soak":
        guard let root = option("--root") else { fail("soak 需要用 --root 指定一个隔离的数据目录（不要指向正在使用的应用数据目录）") }
        try await SoakVerification.run(
            root: URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true),
            minutes: option("--minutes").flatMap(Double.init) ?? 3,
            trigger: option("--trigger").flatMap(ScreenCaptureConfiguration.Trigger.init(rawValue:)) ?? .events,
            source: option("--source").flatMap(ObservationConfiguration.Source.init(rawValue:)) ?? .spool,
            recognitionHeight: option("--recognition-height").flatMap(Int.init),
            deferRecognition: flag("--defer-recognition")
        )

    case "privacy-eval":
        PrivacyEvaluation.run()

    case "privacy-class-eval":
        var parsed = PrivacyClassEvalCommand.Arguments()
        parsed.classifier = option("--classifier") ?? "rules"
        parsed.model = option("--model")
        parsed.jsonPath = option("--json")
        if let n = option("--windows-per-batch").flatMap(Int.init) { parsed.configuration.worker.windowsPerBatch = n }
        if let n = option("--blocks-per-batch").flatMap(Int.init) { parsed.configuration.worker.blocksPerBatch = n }
        if let n = option("--context-blocks").flatMap(Int.init) { parsed.configuration.worker.contextBlocksPerWindow = n }
        if let n = option("--max-attempts").flatMap(Int.init) { parsed.configuration.worker.maxAttempts = n }
        if let n = option("--windows").flatMap(Int.init) { parsed.configuration.windowLimit = n }
        if let n = option("--max-chars").flatMap(Int.init) { parsed.classifierOptions.maxCharactersPerBlock = n }
        if flag("--no-reasons") { parsed.classifierOptions.includeReasons = false }
        parsed.listErrors = flag("--list-errors")
        parsed.dumpPath = option("--dump")
        parsed.itemsPath = option("--items")
        parsed.noSchema = flag("--no-schema")
        if let f = option("--format").flatMap(PrivacyClassifierEvaluation.Format.init(rawValue:)) { parsed.format = f }
        if let p = option("--prompt") { parsed.prompt = p }
        parsed.split = option("--split")
        parsed.testGoldPath = option("--test-gold")
        try await PrivacyClassEvalCommand.run(parsed)

    case "fts-eval":
        try await FullTextEvaluation.run(documents: option("--docs").flatMap(Int.init) ?? 3000)

    default:
        usageError("不认识的子命令 \(command)")
    }
} catch {
    fail("失败：\(error)")
}

func parseLocalTime(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
        formatter.dateFormat = pattern
        if let date = formatter.date(from: text) { return date }
    }
    return nil
}

