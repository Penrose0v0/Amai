import Foundation

// 一次运行结束时的可持久化摘要，对应 `agent_run` 与 `agent_run_write`（refactor-plan §4.6）。
// 只有标识、摘要哈希、状态、计数与耗时；不含提示词、工具参数、工具结果或模型输出。持久化由上层完成。

/// 某个工具在一次运行里的调用统计。
public struct ToolCallStats: Sendable, Equatable, Codable {
    /// 模型发起、且目录里有这个工具的调用次数（含无效与失败的）。
    public var calls: Int
    /// 已执行但没有成功：工具返回失败说明、抛错或超时。
    public var failures: Int
    /// 参数无法解析或不符合 schema，工具没有执行。
    public var invalid: Int

    public init(calls: Int = 0, failures: Int = 0, invalid: Int = 0) {
        self.calls = calls
        self.failures = failures
        self.invalid = invalid
    }
}

/// 一次写入类工具调用的审计条目。每一次都记录，无论是否被接受。
public struct AgentWriteAudit: Sendable, Equatable, Codable {
    /// 这次调用在本次运行里的序号（从 1 起，与工具调用计数一致）。
    public let sequence: Int
    public let tool: String
    public let accepted: Bool
    /// 没有被接受时的原因类别。宿主给出的有：`invalid_arguments`、`refused`、`timeout`（结果未知）、
    /// `tool_failure`、`cancelled`；工具自己拒绝时是它给出的代码，没有给则为 `rejected`。
    public let rejectReason: String?
    public let target: WriteTarget?

    public init(sequence: Int, tool: String, accepted: Bool, rejectReason: String?, target: WriteTarget?) {
        self.sequence = sequence
        self.tool = tool
        self.accepted = accepted
        self.rejectReason = rejectReason
        self.target = target
    }
}

public struct AgentRunRecord: Sendable, Equatable, Codable {
    public var runID: String
    /// 执行器的种类（`AgentExecutor.identifier`）。
    public var executor: String
    public var model: String
    /// 访问主体在授权表里的主键（`AccessPrincipal.identifier`）。
    public var principal: String
    /// 实际系统提示（固定规则 + 任务提示词）的 SHA-256。
    public var promptDigest: String
    /// 任务说明（第一条 user 消息）的 SHA-256。与 `promptDigest` 分开，是因为任务说明通常带有每次不同的时间范围。
    public var taskDigest: String
    /// 工具目录的摘要（`ToolCatalog.digest`）。
    public var toolsDigest: String

    public var status: AgentRunStatus
    public var failure: AgentFailure?
    /// 导致失败的错误的类型名（例如 `CloudError`）。只有类型名：错误描述可能带有内容，不进入记录。
    public var errorType: String?

    /// 模型轮数。
    public var steps: Int
    public var usage: AgentUsage
    public var startedAt: Date
    public var finishedAt: Date
    /// 单调时钟量得的耗时（秒）。
    public var durationSeconds: Double

    /// 提交给宿主的工具调用总数（含无效的与被拒绝的）。
    public var toolCalls: Int
    public var toolStats: [String: ToolCallStats]
    /// 模型调用了目录里不存在的工具的次数。不按名称统计：名称由模型编造，可能带有内容。
    public var unknownToolCalls: Int
    /// 运行停止之后（超限或取消）仍被提交、因而没有执行的调用次数。
    public var refusedToolCalls: Int
    /// 因超长而被截断的工具结果条数。
    public var truncatedToolResults: Int
    /// 模型调用的重试次数。
    public var modelRetries: Int
    /// 重试按失败类别的计数（`network`、`rate_limited`、`server_503`、`timeout` 等）。只有类别与数量。
    public var modelRetryCategories: [String: Int] = [:]
    /// 运行因模型调用失败而结束时，那次失败的类别。其他结局为 nil。
    public var modelFailureCategory: String?
    /// 运行因模型调用失败而结束时：true 表示瞬时失败（重试已经用尽，或服务端要求等待的时间超过上限），
    /// false 表示不可重试的失败（鉴权、参数、内容被拒等）。其他结局为 nil。
    public var modelFailureTransient: Bool?
    /// 模型既没有调用工具、也没有正常结束的轮数。
    public var stalledRounds: Int

    public var writesAccepted: Int
    public var writesRejected: Int
    public var writes: [AgentWriteAudit]
    /// 逐步的结构记录：每一轮的 token 用量与这一轮里每次工具调用的结局与结果大小。只有数量，不含内容。
    public var stepTrace: [AgentStepTrace] = []
    /// 执行器与宿主按时间顺序记下的诊断事件（子进程、流、内部 MCP、工具的开始与结束、长时间无进展）。只有结构信息，不含内容。
    public var executorTrace: [AgentTraceEvent] = []

    /// 无效工具调用的总数：不存在的工具 + 各工具参数不合格的次数。
    public var invalidToolCalls: Int {
        unknownToolCalls + toolStats.values.reduce(0) { $0 + $1.invalid }
    }
}

/// 一轮（一次模型调用）的结构记录。
public struct AgentStepTrace: Sendable, Equatable, Codable {
    public struct ToolCall: Sendable, Equatable, Codable {
        /// 目录里的工具名；模型编造的名称记为 `AgentEvent.unknownToolName`。
        public var tool: String
        public var outcome: ToolCallOutcome
        /// 交给模型的工具结果的字符数（截断之后）。
        public var resultCharacters: Int
        /// 写入类工具被拒绝时的原因代码。
        public var rejectReason: String?
    }

    public var step: Int
    /// 这一轮模型调用的用量（不是累计）。
    public var inputTokens = 0
    public var outputTokens = 0
    /// 命中缓存的输入 token。云端是 prompt cache 命中的 token 数；本机实现目前只报告"是否复用了 KV cache"（1 或 0）。
    public var cachedInputTokens = 0
    public var toolCalls: [ToolCall] = []

    public init(step: Int) {
        self.step = step
    }
}


/// 一条诊断事件。`kind` 是固定的事件名（如 `process.launched`、`stream.assistant`、`tool.end`），
/// `detail` 只放工具名、状态、次数、HTTP 状态码这类结构信息——**不得**放提示词、工具参数、工具结果、模型输出或 stderr 的内容。
public struct AgentTraceEvent: Sendable, Equatable, Codable {
    /// 距运行开始的毫秒数（单调时钟）。
    public var ms: Int
    public var kind: String
    public var detail: String?

    public init(ms: Int, kind: String, detail: String? = nil) {
        self.ms = ms
        self.kind = kind
        self.detail = detail
    }
}
