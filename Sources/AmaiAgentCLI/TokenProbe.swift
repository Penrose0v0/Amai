import AmaiAgent
import AmaiAgentMCP
import AmaiCore
import AmaiMemoryAgent
import AmaiStore
import Foundation

/// 量固定开销：每一轮都要重发的系统提示与工具定义各占多少输入 token。
///
/// 每次探测是一次只回复"OK"、不调用任何工具的 `claude -p` 运行，读第一步的输入 token：
/// 1. 只有工具结果规则（`AgentPrompts.toolResultRules`），不给工具；
/// 2. 规则 + 记忆生成的系统提示，不给工具；
/// 3. 在 2 的基础上逐个加入一个工具。
/// 差值就是各部分的 token 数（Claude 的分词）。不读任何数据：工具不会被调用。
enum TokenProbe {
    static let task = "只回复 OK 两个字母，不要调用任何工具。"

    @MainActor
    static func run(store: URL, claude: URL, model: String, relay: [String]) async {
        let database: AmaiDatabase
        do { database = try AmaiDatabase(directory: store) } catch { fail("打不开数据库") }
        let runID = UUID().uuidString
        try? await database.beginRun(AgentRunStart(id: runID, mode: "probe", rangeStart: Date(), rangeEnd: Date(), executor: "probe"))
        let writer = MemoryWriter(
            database: database, run: RunScope(id: runID, mode: .incremental, start: Date(), end: Date(), model: "probe"),
            evidence: RunEvidenceIndex(), language: .zhHans, timeZone: .current, policy: MemoryPolicy()
        )
        let environment = GenerationToolEnvironment(
            database: database, ledger: RunReadLedger(), evidence: RunEvidenceIndex(), writer: writer, timeZone: .current, language: .zhHans
        )
        guard let full = try? GenerationTools.catalog(environment) else { fail("工具目录装配失败") }
        let executor = ClaudeCodeExecutor(executable: claude, model: model, relay: relay, principalName: "probe")
        let system = GenerationPrompts.system(language: .zhHans)

        func probe(system: String, tools: [AgentTool]) async -> Int {
            let request = AgentRunRequest(
                systemPrompt: system, task: task, tools: (try? ToolCatalog(tools)) ?? full,
                budgets: AgentBudgets(maxSteps: 1, maxTokens: 200_000, maxWallClock: .seconds(120))
            )
            let result = await executor.run(request)
            return result.record.stepTrace.first?.inputTokens ?? -1
        }

        let rules = await probe(system: "", tools: [])
        let withSystem = await probe(system: system, tools: [])
        print("probe model \(model)（Claude 的分词；本机 Gemma 的分词不同）")
        print("rules only            \(rules) tokens（含 Claude Code 自身的开销与任务那一句）· rules \(AgentPrompts.toolResultRules.count) chars")
        print("+ generation system   \(withSystem - rules) tokens · \(system.count) chars")
        var total = 0
        for tool in full.tools {
            let tokens = await probe(system: system, tools: [tool]) - withSystem
            total += tokens
            let chars = tool.description.count + tool.parametersJSON.count
            print("+ \(tool.name.padding(toLength: 24, withPad: " ", startingAt: 0)) \(tokens) tokens · description \(tool.description.count) + schema \(tool.parametersJSON.count) chars = \(chars)")
        }
        let all = await probe(system: system, tools: full.tools) - withSystem
        print("sum of single tools   \(total) tokens; all \(full.tools.count) tools together \(all) tokens")
        print("full fixed overhead   \(withSystem + all) tokens")
    }
}
