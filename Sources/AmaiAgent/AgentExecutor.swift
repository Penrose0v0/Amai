import AmaiCore
import Foundation

// Agent Runtime 的统一抽象（ADR-0013 第 7 条，refactor-plan §5.5）。
//
// Amai 掌握数据、存储、调度、权限与工具的定义和执行；执行器只负责模型推理与工具调用循环。
// 一个执行器不管用什么方式驱动模型（进程内的 `ChatModel`、子进程里的 CLI），都必须：
//   - 为每次运行创建一个 `AgentRunHost`，所有工具调用都经过它；
//   - 结束时调用 `AgentRunHost.finish`，把它给出的结果原样返回。
// 预算、访问主体、参数校验、结果封装、审计与运行记录因此只有宿主这一份实现，不随执行器变化。

/// 执行器的能力。调度方据此决定给它什么工具、能不能在当前条件下运行。
public struct AgentCapabilities: Sendable, Equatable, Codable {
    /// 工具结果里的图像能否交给模型。为 false 时宿主省略图像并告知模型。
    public var supportsImageToolResults: Bool
    /// 推理是否在本机进行（占用本机的 GPU 与内存，需要让位于交互式推理）。
    public var runsOnDevice: Bool
    /// 提示词与工具结果是否离开本机。决定访问主体的类别，见 `AgentExecutor.principal`。
    public var sendsDataOffDevice: Bool

    public init(supportsImageToolResults: Bool, runsOnDevice: Bool, sendsDataOffDevice: Bool) {
        self.supportsImageToolResults = supportsImageToolResults
        self.runsOnDevice = runsOnDevice
        self.sendsDataOffDevice = sendsDataOffDevice
    }
}

/// 宿主强制的上限。任何一项超限，宿主都不再执行工具、不再允许开始新的一轮，并以对应状态结束运行。
/// Runtime 自带的上限（例如 CLI 的 `--max-turns`）只是补充。
public struct AgentBudgets: Sendable, Equatable, Codable {
    /// 模型轮数上限（一轮 = 一次模型调用及它发出的工具调用）。超限 → `maxSteps`。
    public var maxSteps: Int
    /// 累计 token 上限：各次模型调用的输入 + 输出，按模型返回的用量累加。超限 → `budget`。
    public var maxTokens: Int
    /// 整次运行的墙钟时间上限。超限 → `timeout`。
    public var maxWallClock: Duration
    /// 工具调用总次数上限。这是唯一一项不依赖执行器上报、宿主自己就能数准的量，
    /// 同时限制了"一轮里发出大量工具调用"能造成的上下文增长。超限 → `maxSteps`。
    public var maxToolCalls: Int
    /// 单次模型调用的超时。超时按可重试的模型错误处理。
    public var modelCallTimeout: Duration
    /// 单次工具调用的超时。超时后模型得到"超时"结果，运行继续。
    public var toolCallTimeout: Duration
    /// 单条工具结果交给模型的文本上限（字符）。超出部分截断并明确告知模型。
    public var maxToolResultCharacters: Int
    /// 连续多少次无效的工具调用（不存在的工具、无法解析或不合 schema 的参数）之后以 `failed` 结束。
    public var maxConsecutiveInvalidToolCalls: Int

    public init(
        maxSteps: Int, maxTokens: Int, maxWallClock: Duration,
        maxToolCalls: Int? = nil,
        modelCallTimeout: Duration = .seconds(120),
        toolCallTimeout: Duration = .seconds(30),
        maxToolResultCharacters: Int = 12_000,
        maxConsecutiveInvalidToolCalls: Int = 3
    ) {
        self.maxSteps = maxSteps
        self.maxTokens = maxTokens
        self.maxWallClock = maxWallClock
        // 默认每轮平均 4 个调用。溢出时取最大值，而不是让一个很大的 maxSteps 触发算术溢出。
        let scaled = maxSteps.multipliedReportingOverflow(by: 4)
        self.maxToolCalls = maxToolCalls ?? (scaled.overflow ? Int.max : scaled.partialValue)
        self.modelCallTimeout = modelCallTimeout
        self.toolCallTimeout = toolCallTimeout
        self.maxToolResultCharacters = maxToolResultCharacters
        self.maxConsecutiveInvalidToolCalls = maxConsecutiveInvalidToolCalls
    }
}

public struct AgentRunRequest: Sendable {
    /// 任务的系统提示词。宿主会把 `AgentPrompts.toolResultRules` 放在它前面。
    public var systemPrompt: String
    /// 这次运行要做的事（第一条 user 消息）。
    public var task: String
    public var tools: ToolCatalog
    public var budgets: AgentBudgets
    /// 这次运行的标识。调用方需要在运行之前就登记运行记录时由它给出，宿主与运行记录用同一个；为 nil 时宿主生成。
    public var runID: UUID?

    public init(systemPrompt: String, task: String, tools: ToolCatalog, budgets: AgentBudgets, runID: UUID? = nil) {
        self.systemPrompt = systemPrompt
        self.task = task
        self.tools = tools
        self.budgets = budgets
        self.runID = runID
    }

    /// 实际交给模型的系统提示：固定的工具结果规则 + 任务提示词。各执行器必须使用它，摘要也按它计算。
    public var effectiveSystemPrompt: String {
        systemPrompt.isEmpty ? AgentPrompts.toolResultRules : AgentPrompts.toolResultRules + "\n\n" + systemPrompt
    }
}

/// 运行的结束状态。与 `agent_run.status` 一一对应。
public enum AgentRunStatus: String, Sendable, Codable, CaseIterable {
    /// Agent 自己结束了任务。
    case completed
    /// 轮数或工具调用次数达到上限。
    case maxSteps = "max_steps"
    /// token 预算用尽。
    case budget
    /// 墙钟时间用尽。
    case timeout
    case cancelled
    case failed
}

/// `failed` 的原因类别。只是类别，不含任何内容。
public enum AgentFailure: String, Sendable, Codable {
    /// 模型调用出错（不可重试，或重试用尽）。
    case modelError = "model_error"
    /// 单次模型调用反复超时。
    case modelTimeout = "model_timeout"
    /// 目录里有工具，但模型不支持工具调用。
    case toolsUnsupported = "tools_unsupported"
    /// 连续多次无效的工具调用。
    case invalidToolCalls = "invalid_tool_calls"
    /// 模型连续多轮既不调用工具，也没有给出正常结束的回复（空响应，或输出被长度上限截断）。
    case noProgress = "no_progress"
    /// 执行器自身的故障（子进程启动失败、协议错误等）。
    case executorError = "executor_error"
}

/// 宿主或执行器给出的"必须停止"。
public struct AgentStop: Sendable, Equatable {
    public var status: AgentRunStatus
    public var failure: AgentFailure?

    public init(_ status: AgentRunStatus, failure: AgentFailure? = nil) {
        self.status = status
        self.failure = failure
    }
}

/// 累计用量。
public struct AgentUsage: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }

    /// 计入预算的 token：输入 + 输出。
    public var totalTokens: Int { inputTokens + outputTokens }
}

/// 一次工具调用的结局。
public enum ToolCallOutcome: String, Sendable, Codable {
    case ok
    /// 工具执行了，但返回的是失败说明（`ToolOutput.isError`）。
    case toolError = "tool_error"
    /// 工具抛出了错误。
    case toolFailure = "tool_failure"
    case timedOut = "timed_out"
    /// 参数无法解析或不符合 schema；工具没有执行。
    case invalidArguments = "invalid_arguments"
    /// 目录里没有这个工具。
    case unknownTool = "unknown_tool"
    /// 运行已经停止（超限或已取消），宿主拒绝执行。
    case refused
    /// 执行中被取消。
    case cancelled

    public var isOK: Bool { self == .ok }
}

public struct AgentRunStart: Sendable, Equatable {
    public let runID: UUID
    public let executor: String
    public let model: String
    public let principal: AccessPrincipal
}

/// 运行过程中的事件，用于进度显示与测试。不含工具参数与结果的内容。
public enum AgentEvent: Sendable, Equatable {
    case started(AgentRunStart)
    /// `name` 是目录里的工具名；模型编造的名称统一报告为 `AgentEvent.unknownToolName`。
    case toolCall(name: String, argumentsDigest: String)
    case toolResult(name: String, outcome: ToolCallOutcome)
    /// 每次模型调用之后的累计用量。
    case usage(AgentUsage)
    /// 最后一个事件，与 `run` 的返回值相同。
    case finished(AgentResult)

    public static let unknownToolName = "<unknown>"
}

/// 事件回调。在宿主的隔离域内同步调用，按发生顺序；必须很快返回，不得阻塞。
public typealias AgentEventHandler = @Sendable (AgentEvent) -> Void

/// 一次运行的结果。
public struct AgentResult: Sendable, Equatable {
    /// 模型最后给出的说明文字。是内容，不进入运行记录。
    public let summary: String
    /// 可持久化的运行记录（不含内容）。
    public let record: AgentRunRecord

    public var status: AgentRunStatus { record.status }
    public var steps: Int { record.steps }
    public var usage: AgentUsage { record.usage }
}

public protocol AgentExecutor: Sendable {
    /// 执行器的种类，例如 `native-loop`、`scripted`、`claude-code`。
    var identifier: String { get }
    /// 实际使用的模型，例如 `mlx:gemma-4-26b-it-4bit`、`anthropic:claude-opus-5-5`。
    var modelIdentifier: String { get }
    /// 访问主体的名称（授权表里的名字）。类别不由它决定，见 `principal`。
    var principalName: String { get }
    var capabilities: AgentCapabilities { get }

    /// 运行一次任务，直到结束、超限或被取消。**不抛错**：所有结局都体现在 `AgentResult.status` 里。
    /// 取消 = 取消调用它的 Task；此时仍然返回结果，状态为 `cancelled`。
    func run(_ request: AgentRunRequest, onEvent: AgentEventHandler?) async -> AgentResult
}

extension AgentExecutor {
    /// 这次运行的访问主体。类别只由 `capabilities.sendsDataOffDevice` 决定：内容会离开本机的执行器一定是外部主体。
    /// 这是扩展方法而不是协议要求，执行器的实现无法改写它；也不存在得到 `.owner` 的途径。
    public var principal: AccessPrincipal {
        capabilities.sendsDataOffDevice ? .cloudEngine(principalName) : .onDevice(principalName)
    }

    public func run(_ request: AgentRunRequest) async -> AgentResult {
        await run(request, onEvent: nil)
    }
}
