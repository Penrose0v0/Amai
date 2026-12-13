import AmaiAgent
import AmaiCore
import Foundation

/// 一次工具调用的记录：工具名、参数、返回的正文。只在 Benchmark 的隔离数据上使用。
public struct ToolCallRecord: Codable, Sendable {
    public var run: Int
    public var tool: String
    public var arguments: [String: String]
    public var text: String
    public var isError: Bool
}

/// 记下一次运行里所有工具调用的正文。
actor ToolCallLog {
    private(set) var calls: [ToolCallRecord] = []
    private var run = 0

    func nextRun() { run += 1 }

    func add(tool: String, arguments: ToolArguments, output: ToolOutput) {
        let text = output.parts.compactMap { part -> String? in
            if case .text(let t) = part { return t }
            return nil
        }.joined(separator: "\n")
        var args: [String: String] = [:]
        for (key, value) in arguments.values { args[key] = value.stringValue ?? String(describing: value) }
        calls.append(ToolCallRecord(run: run, tool: tool, arguments: args, text: text, isError: output.isError))
    }
}

/// 包在正式执行器外面：工具目录原样交给它，只是每个工具多一个旁听（`AgentTool.observed`）。
/// 模型看到的定义、宿主的校验与预算、工具的处理函数都不变。
struct TracingExecutor: AgentExecutor {
    let inner: any AgentExecutor
    let log: ToolCallLog

    var identifier: String { inner.identifier }
    var modelIdentifier: String { inner.modelIdentifier }
    var principalName: String { inner.principalName }
    var capabilities: AgentCapabilities { inner.capabilities }

    func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult {
        await log.nextRun()
        var traced = request
        let log = log
        if let catalog = try? ToolCatalog(request.tools.tools.map { tool in
            tool.observed { arguments, output in await log.add(tool: tool.name, arguments: arguments, output: output) }
        }) {
            traced.tools = catalog
        }
        return await inner.run(traced, onEvent: onEvent)
    }
}
