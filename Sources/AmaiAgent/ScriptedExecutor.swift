import AmaiCore
import Foundation

/// 按脚本发出工具调用的假执行器：不需要任何模型，用于管线测试（脚本化的一天 → 存储 → 用它写活动与记忆）。
///
/// 它和真正的执行器走同一个 `AgentRunHost`，所以参数校验、预算、访问主体、结果封装与运行记录都是真的；
/// 假的只有"决定下一步做什么"这一环。
public struct ScriptedExecutor: AgentExecutor {
    public struct Call: Sendable, Equatable {
        public var name: String
        public var argumentsJSON: String

        public init(_ name: String, argumentsJSON: String = "{}") {
            self.name = name
            self.argumentsJSON = argumentsJSON
        }
    }

    public enum Action: Sendable, Equatable {
        /// 这一轮发出这些工具调用（按顺序执行）。
        case calls([Call])
        /// 结束，并给出最后的说明。
        case finish(String)
    }

    /// 决定每一轮做什么。`round` 从 0 起；`previous` 是上一轮各工具调用的结果（模型会看到的样子）。
    public typealias Script = @Sendable (_ round: Int, _ previous: [ToolInvocation]) async -> Action

    public let identifier = "scripted"
    public let modelIdentifier = "scripted"
    public let principalName: String
    public let capabilities: AgentCapabilities
    private let usagePerRound: ChatUsage
    private let script: Script

    /// - Parameters:
    ///   - sendsDataOffDevice: 模拟云端执行器（访问主体变为外部主体），用来测试存储层在各类主体下的可见范围。
    ///   - usagePerRound: 每一轮向宿主上报的用量，用来测试 token 预算。
    public init(
        principalName: String = "scripted",
        sendsDataOffDevice: Bool = false,
        supportsImageToolResults: Bool = true,
        usagePerRound: ChatUsage = ChatUsage(),
        script: @escaping Script
    ) {
        self.principalName = principalName
        self.capabilities = AgentCapabilities(
            supportsImageToolResults: supportsImageToolResults,
            runsOnDevice: !sendsDataOffDevice,
            sendsDataOffDevice: sendsDataOffDevice
        )
        self.usagePerRound = usagePerRound
        self.script = script
    }

    /// 固定的脚本：每一轮取一项，用完之后以空说明结束。
    public init(
        principalName: String = "scripted",
        sendsDataOffDevice: Bool = false,
        supportsImageToolResults: Bool = true,
        usagePerRound: ChatUsage = ChatUsage(),
        actions: [Action]
    ) {
        self.init(
            principalName: principalName, sendsDataOffDevice: sendsDataOffDevice,
            supportsImageToolResults: supportsImageToolResults, usagePerRound: usagePerRound
        ) { round, _ in
            round < actions.count ? actions[round] : .finish("")
        }
    }

    public func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult {
        let host = AgentRunHost(request: request, executor: self, onEvent: onEvent)
        return await withTaskCancellationHandler {
            var previous: [ToolInvocation] = []
            var round = 0
            while true {
                if let stop = await host.beginStep() { return await host.finish(stop) }
                let action = await script(round, previous)
                await host.recordUsage(usagePerRound)
                switch action {
                case .finish(let summary):
                    return await host.finish(.completed, summary: summary)
                case .calls(let calls):
                    previous = []
                    for (index, call) in calls.enumerated() {
                        let invocation = await host.invoke(
                            id: "scripted_\(round)_\(index)", name: call.name, argumentsJSON: call.argumentsJSON
                        )
                        previous.append(invocation)
                        if let stop = invocation.stop { return await host.finish(stop) }
                    }
                }
                round += 1
            }
        } onCancel: {
            host.cancel()
        }
    }
}
