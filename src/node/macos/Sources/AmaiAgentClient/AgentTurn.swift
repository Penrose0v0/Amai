import Foundation

/// 一轮对话到现在为止的样子，由事件依次累加得到。断线重连后 Agent 会把这一轮从头说一遍，重新累加即可。
public struct AgentTurn: Sendable, Equatable {
    public var prompt = ""
    public var text = ""
    public var tools: [AgentTool] = []
    /// 还没有回答的询问。
    public var approvals: [AgentApproval] = []
    /// 没有得到允许的操作。
    public var denied: [String] = []
    public private(set) var isRunning = true
    /// 结束之后：保存下来的回答（没有产生文字时为 nil）与错误。
    public private(set) var message: AgentMessage?
    public private(set) var problem: AgentProblem?

    public init(prompt: String = "") { self.prompt = prompt }

    public init(_ events: [AgentEvent]) {
        for event in events { apply(event.kind) }
    }

    public mutating func apply(_ event: AgentEvent.Kind) {
        switch event {
        case .started(let prompt): self.prompt = prompt
        case .text(let piece): text += piece
        case .tool(let change): apply(change)
        case .approval(let approval):
            approvals.removeAll { $0.id == approval.id }
            if approval.answer.isEmpty { approvals.append(approval) }
        case .denied(let title): denied.append(title)
        case .done(let message, let problem):
            isRunning = false
            approvals = []
            self.message = message
            self.problem = problem
            // 中断时还没有结果的调用不会再有更新。
            for index in tools.indices where tools[index].status == .pending || tools[index].status == .running {
                tools[index].status = .failed
            }
        case .compaction, .notice, .rejected, .other: break
        }
    }

    private mutating func apply(_ change: AgentToolChange) {
        let index = tools.firstIndex { $0.id == change.id } ?? {
            tools.append(AgentTool(id: change.id))
            return tools.count - 1
        }()
        if let name = change.name { tools[index].name = name }
        if let title = change.title { tools[index].title = title }
        if let kind = change.kind { tools[index].kind = kind }
        if let status = change.status.flatMap(AgentTool.Status.init) { tools[index].status = status }
        if let input = change.input { tools[index].input = input }
    }
}
