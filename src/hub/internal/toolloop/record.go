package toolloop

import "time"

// 一次运行结束时的可持久化摘要，对应 agent_run 与 agent_run_write。对应 Sources/AmaiAgent/AgentRunRecord.swift。
// 只有标识、摘要哈希、状态、计数与耗时；不含提示词、工具参数、工具结果或模型输出。持久化由上层完成。
//
// JSON 的键名与 Swift 的 Codable 相同（agent_run.diagnostics 里嵌有 ToolCallStats、StepTrace、TraceEvent）。
// 时间与时长的编码是 Go 的默认形式（RFC 3339、纳秒数），与 Swift 的默认编码不同；这两类字段不在 diagnostics 里。

// ToolCallStats 是某个工具在一次运行里的调用统计。
type ToolCallStats struct {
	// 模型发起、且目录里有这个工具的调用次数（含无效与失败的）。
	Calls int `json:"calls"`
	// 已执行但没有成功：工具返回失败说明、返回错误或超时。
	Failures int `json:"failures"`
	// 参数无法解析或不符合 schema，工具没有执行。
	Invalid int `json:"invalid"`
}

// WriteAudit 是一次写入类工具调用的审计条目。每一次都记录，无论是否被接受。对应 AgentWriteAudit。
type WriteAudit struct {
	// 这次调用在本次运行里的序号（从 1 起，与工具调用计数一致）。
	Sequence int    `json:"sequence"`
	Tool     string `json:"tool"`
	Accepted bool   `json:"accepted"`
	// 没有被接受时的原因类别。宿主给出的有：`invalid_arguments`、`refused`、`timeout`（结果未知）、
	// `tool_failure`、`cancelled`；工具自己拒绝时是它给出的代码，没有给则为 `rejected`。被接受时为空。
	RejectReason string       `json:"rejectReason,omitempty"`
	Target       *WriteTarget `json:"target,omitempty"`
}

// ReadSummary 是一次运行读到过什么等级的内容：只用于运行记录（agent_run.read_max_level）与事后审计，
// 不决定派生数据的等级。由上层的读取账本给出（见 ReadLedger）。
//
// 等级用整数表示（0–4 对应 L0–L4）。以后对接 domain 包的隐私等级类型。
type ReadSummary struct {
	// 读到的最高等级；什么都没读到（或读到的都未分类）时为 nil。
	MaxLevel *int `json:"maxLevel,omitempty"`
	// 是否读到过尚未分类的内容。
	IncludesUnclassified bool `json:"includesUnclassified"`
	// 读取类工具被调用的次数。
	Reads int `json:"reads"`
}

// Record 对应 AgentRunRecord。
type Record struct {
	RunID string `json:"runID"`
	// 执行器的种类（Executor.Identifier）。
	Executor string `json:"executor"`
	Model    string `json:"model"`
	// 访问主体在授权表里的主键（Principal.Identifier）。
	Principal string `json:"principal"`
	// 实际系统提示（固定规则 + 任务提示词）的 SHA-256。
	PromptDigest string `json:"promptDigest"`
	// 任务说明（第一条 user 消息）的 SHA-256。与 PromptDigest 分开，是因为任务说明通常带有每次不同的时间范围。
	TaskDigest string `json:"taskDigest"`
	// 工具目录的摘要（Catalog.Digest）。
	ToolsDigest string `json:"toolsDigest"`

	Status RunStatus `json:"status"`
	// 仅 failed：原因类别。其余为空。
	Failure Failure `json:"failure,omitempty"`
	// 导致失败的错误的类型名（例如 `CallError`）。只有类型名：错误描述可能带有内容，不进入记录。
	ErrorType string `json:"errorType,omitempty"`

	// 模型轮数。
	Steps      int       `json:"steps"`
	Usage      Usage     `json:"usage"`
	StartedAt  time.Time `json:"startedAt"`
	FinishedAt time.Time `json:"finishedAt"`
	// 单调时钟量得的耗时（秒）。
	DurationSeconds float64 `json:"durationSeconds"`

	// 提交给宿主的工具调用总数（含无效的与被拒绝的）。
	ToolCalls int                      `json:"toolCalls"`
	ToolStats map[string]ToolCallStats `json:"toolStats"`
	// 模型调用了目录里不存在的工具的次数。不按名称统计：名称由模型编造，可能带有内容。
	UnknownToolCalls int `json:"unknownToolCalls"`
	// 运行停止之后（超限或取消）仍被提交、因而没有执行的调用次数。
	RefusedToolCalls int `json:"refusedToolCalls"`
	// 因超长而被截断的工具结果条数。
	TruncatedToolResults int `json:"truncatedToolResults"`
	// 模型调用的重试次数。
	ModelRetries int `json:"modelRetries"`
	// 模型既没有调用工具、也没有正常结束的轮数。
	StalledRounds int `json:"stalledRounds"`

	WritesAccepted int          `json:"writesAccepted"`
	WritesRejected int          `json:"writesRejected"`
	Writes         []WriteAudit `json:"writes"`
	// 这次运行读到的最高等级。没有注入读取账本时为 nil（Swift 的运行记录里没有这一项，它由上层另行写入 agent_run）。
	Read *ReadSummary `json:"read,omitempty"`
	// 逐步的结构记录：每一轮的 token 用量与这一轮里每次工具调用的结局与结果大小。只有数量，不含内容。
	StepTrace []StepTrace `json:"stepTrace"`
	// 执行器与宿主按时间顺序记下的诊断事件（流、工具的开始与结束、长时间无进展）。只有结构信息，不含内容。
	ExecutorTrace []TraceEvent `json:"executorTrace"`
}

// InvalidToolCalls 是无效工具调用的总数：不存在的工具 + 各工具参数不合格的次数。
func (r Record) InvalidToolCalls() int {
	total := r.UnknownToolCalls
	for _, stats := range r.ToolStats {
		total += stats.Invalid
	}
	return total
}

// StepToolCall 是一轮里的一次工具调用的结构记录。对应 AgentStepTrace.ToolCall。
type StepToolCall struct {
	// 目录里的工具名；模型编造的名称记为 UnknownToolName。
	Tool    string          `json:"tool"`
	Outcome ToolCallOutcome `json:"outcome"`
	// 交给模型的工具结果的字符数（截断之后）。
	ResultCharacters int `json:"resultCharacters"`
	// 写入类工具被拒绝时的原因代码。
	RejectReason string `json:"rejectReason,omitempty"`
}

// StepTrace 是一轮（一次模型调用）的结构记录。对应 AgentStepTrace。
type StepTrace struct {
	Step int `json:"step"`
	// 这一轮模型调用的用量（不是累计）。包含这一轮里被重试的调用的消耗。
	InputTokens  int `json:"inputTokens"`
	OutputTokens int `json:"outputTokens"`
	// 命中缓存的输入 token。云端是 prompt cache 命中的 token 数；本机实现目前只报告"是否复用了 KV cache"（1 或 0）。
	CachedInputTokens int            `json:"cachedInputTokens"`
	ToolCalls         []StepToolCall `json:"toolCalls"`
}

// TraceEvent 是一条诊断事件。Kind 是固定的事件名（如 `tool.end`），Detail 只放工具名、状态、次数、
// HTTP 状态码这类结构信息——**不得**放提示词、工具参数、工具结果或模型输出的内容。对应 AgentTraceEvent。
type TraceEvent struct {
	// 距运行开始的毫秒数（单调时钟）。
	MS     int    `json:"ms"`
	Kind   string `json:"kind"`
	Detail string `json:"detail,omitempty"`
}
