// Package toolloop 是记忆生成专用的 Agent 运行时：工具目录与参数校验、运行宿主（预算、访问主体、结果封装、审计、
// 运行记录）、建在 llm.Model 上的原生工具调用循环，以及按脚本行动的假执行器。
//
// 对应 Swift 的 Sources/AmaiAgent。它不是通用的 Agent 系统：单任务、单轮对话、没有子 Agent、没有计划与记忆压缩、
// 工具全部在进程内、一次运行一个访问主体。Claude Code 执行器与内部 MCP 入口在别的包里。
//
// Amai 掌握数据、存储、调度、权限与工具的定义和执行；执行器只负责模型推理与工具调用循环。
// 一个执行器不管用什么方式驱动模型，都必须：
//   - 为每次运行创建一个 RunHost，所有工具调用都经过它；
//   - 结束时调用 RunHost.Finish，把它给出的结果原样返回。
//
// 预算、访问主体、参数校验、结果封装、审计与运行记录因此只有宿主这一份实现，不随执行器变化。
//
// 日志（log/slog）只有结构信息：工具名、结局、数量、耗时、错误的类型名。提示词、参数、结果与模型输出不进日志。
package toolloop

import (
	"context"
	"math"
	"time"
)

// Capabilities 是执行器的能力。调度方据此决定给它什么工具、能不能在当前条件下运行。对应 AgentCapabilities。
type Capabilities struct {
	// 工具结果里的图像能否交给模型。为 false 时宿主省略图像并告知模型。
	SupportsImageToolResults bool `json:"supportsImageToolResults"`
	// 推理是否在本机进行（占用本机的 GPU 与内存，需要让位于交互式推理）。
	RunsOnDevice bool `json:"runsOnDevice"`
	// 提示词与工具结果是否离开本机。决定访问主体的类别，见 PrincipalOf。
	SendsDataOffDevice bool `json:"sendsDataOffDevice"`
}

// Budgets 是宿主强制的上限。任何一项超限，宿主都不再执行工具、不再允许开始新的一轮，并以对应状态结束运行。
// 对应 AgentBudgets。用 NewBudgets 取得带默认值的一份，再按需改字段。
type Budgets struct {
	// 模型轮数上限（一轮 = 一次模型调用及它发出的工具调用）。超限 → max_steps。
	MaxSteps int `json:"maxSteps"`
	// 累计 token 上限：各次模型调用的输入 + 输出，按模型返回的用量累加。超限 → budget。
	MaxTokens int `json:"maxTokens"`
	// 整次运行的墙钟时间上限。超限 → timeout。
	MaxWallClock time.Duration `json:"maxWallClock"`
	// 工具调用总次数上限。这是唯一一项不依赖执行器上报、宿主自己就能数准的量，
	// 同时限制了"一轮里发出大量工具调用"能造成的上下文增长。超限 → max_steps。
	MaxToolCalls int `json:"maxToolCalls"`
	// 单次模型调用的超时。超时按可重试的模型错误处理。
	ModelCallTimeout time.Duration `json:"modelCallTimeout"`
	// 单次工具调用的超时。超时后模型得到"超时"结果，运行继续。
	ToolCallTimeout time.Duration `json:"toolCallTimeout"`
	// 单条工具结果交给模型的文本上限（字符）。超出部分截断并明确告知模型。
	MaxToolResultCharacters int `json:"maxToolResultCharacters"`
	// 连续多少次无效的工具调用（不存在的工具、无法解析或不合 schema 的参数）之后以 failed 结束。
	MaxConsecutiveInvalidToolCalls int `json:"maxConsecutiveInvalidToolCalls"`
}

// NewBudgets 给出带默认值的预算：工具调用上限是每轮平均 4 个，模型调用超时 120 秒，工具调用超时 30 秒，
// 结果上限 12,000 个字符，连续无效调用上限 3 次。
func NewBudgets(maxSteps, maxTokens int, maxWallClock time.Duration) Budgets {
	// 溢出时取最大值，而不是让一个很大的 maxSteps 触发算术溢出。
	maxToolCalls := math.MaxInt
	if maxSteps <= math.MaxInt/4 && maxSteps >= math.MinInt/4 {
		maxToolCalls = maxSteps * 4
	}
	return Budgets{
		MaxSteps: maxSteps, MaxTokens: maxTokens, MaxWallClock: maxWallClock,
		MaxToolCalls:                   maxToolCalls,
		ModelCallTimeout:               120 * time.Second,
		ToolCallTimeout:                30 * time.Second,
		MaxToolResultCharacters:        12_000,
		MaxConsecutiveInvalidToolCalls: 3,
	}
}

// RunRequest 对应 AgentRunRequest。
type RunRequest struct {
	// 任务的系统提示词。宿主会把 ToolResultRules 放在它前面。
	SystemPrompt string
	// 这次运行要做的事（第一条 user 消息）。
	Task    string
	Tools   Catalog
	Budgets Budgets
	// 这次运行的标识。调用方需要在运行之前就登记运行记录时由它给出，宿主与运行记录用同一个；为空时宿主生成一个 UUID。
	RunID string
	// 上层注入给宿主的接口（审计的持久化、读取账本、日志）。Swift 的 AgentRunRequest 没有这一项。
	Hooks RunHooks
}

// EffectiveSystemPrompt 是实际交给模型的系统提示：固定的工具结果规则 + 任务提示词。
// 各执行器必须使用它，摘要也按它计算。
func (r RunRequest) EffectiveSystemPrompt() string {
	if r.SystemPrompt == "" {
		return ToolResultRules
	}
	return ToolResultRules + "\n\n" + r.SystemPrompt
}

// RunStatus 是运行的结束状态。与 agent_run.status 一一对应。
type RunStatus string

const (
	// Agent 自己结束了任务。
	StatusCompleted RunStatus = "completed"
	// 轮数或工具调用次数达到上限。
	StatusMaxSteps RunStatus = "max_steps"
	// token 预算用尽。
	StatusBudget RunStatus = "budget"
	// 墙钟时间用尽。
	StatusTimeout   RunStatus = "timeout"
	StatusCancelled RunStatus = "cancelled"
	StatusFailed    RunStatus = "failed"
)

// Failure 是 failed 的原因类别。只是类别，不含任何内容。空表示没有。
type Failure string

const (
	// 模型调用出错（不可重试，或重试用尽）。
	FailureModelError Failure = "model_error"
	// 单次模型调用反复超时。
	FailureModelTimeout Failure = "model_timeout"
	// 目录里有工具，但模型不支持工具调用。
	FailureToolsUnsupported Failure = "tools_unsupported"
	// 连续多次无效的工具调用。
	FailureInvalidToolCalls Failure = "invalid_tool_calls"
	// 模型连续多轮既不调用工具，也没有给出正常结束的回复（空响应，或输出被长度上限截断）。
	FailureNoProgress Failure = "no_progress"
	// 执行器自身的故障（子进程启动失败、协议错误等）。
	FailureExecutorError Failure = "executor_error"
)

// Stop 是宿主或执行器给出的"必须停止"。对应 AgentStop。
type Stop struct {
	Status  RunStatus
	Failure Failure
}

// Usage 是累计用量。对应 AgentUsage。
type Usage struct {
	InputTokens       int `json:"inputTokens"`
	OutputTokens      int `json:"outputTokens"`
	CachedInputTokens int `json:"cachedInputTokens"`
}

// TotalTokens 是计入预算的 token：输入 + 输出。
func (u Usage) TotalTokens() int { return u.InputTokens + u.OutputTokens }

// ToolCallOutcome 是一次工具调用的结局。
type ToolCallOutcome string

const (
	OutcomeOK ToolCallOutcome = "ok"
	// 工具执行了，但返回的是失败说明（Output.IsError）。
	OutcomeToolError ToolCallOutcome = "tool_error"
	// 工具返回了错误。
	OutcomeToolFailure ToolCallOutcome = "tool_failure"
	OutcomeTimedOut    ToolCallOutcome = "timed_out"
	// 参数无法解析或不符合 schema；工具没有执行。
	OutcomeInvalidArguments ToolCallOutcome = "invalid_arguments"
	// 目录里没有这个工具。
	OutcomeUnknownTool ToolCallOutcome = "unknown_tool"
	// 运行已经停止（超限或已取消），宿主拒绝执行。
	OutcomeRefused ToolCallOutcome = "refused"
	// 执行中被取消。
	OutcomeCancelled ToolCallOutcome = "cancelled"
)

// IsOK 报告调用是否成功。
func (o ToolCallOutcome) IsOK() bool { return o == OutcomeOK }

// UnknownToolName 是事件与记录里代替模型编造的工具名的占位名（编造的名称可能带有内容）。
const UnknownToolName = "<unknown>"

// RunStart 是运行开始时的信息。
type RunStart struct {
	RunID     string
	Executor  string
	Model     string
	Principal Principal
}

// Event 是运行过程中的事件，用于进度显示与测试。不含工具参数与结果的内容。对应 AgentEvent。
type Event interface{ isAgentEvent() }

// EventStarted 是第一个事件。
type EventStarted struct{ Start RunStart }

// EventToolCall：Name 是目录里的工具名；模型编造的名称统一报告为 UnknownToolName。
type EventToolCall struct {
	Name            string
	ArgumentsDigest string
}

// EventToolResult 是一次工具调用的结局。
type EventToolResult struct {
	Name    string
	Outcome ToolCallOutcome
}

// EventUsage 是每次模型调用之后的累计用量。
type EventUsage struct{ Usage Usage }

// EventFinished 是最后一个事件，与 Run 的返回值相同。
type EventFinished struct{ Result Result }

func (EventStarted) isAgentEvent()    {}
func (EventToolCall) isAgentEvent()   {}
func (EventToolResult) isAgentEvent() {}
func (EventUsage) isAgentEvent()      {}
func (EventFinished) isAgentEvent()   {}

// EventHandler 是事件回调。宿主持有自己的锁同步调用它，按发生顺序；必须很快返回，不得阻塞，也不得回调宿主。
type EventHandler func(Event)

// Result 是一次运行的结果。对应 AgentResult。
type Result struct {
	// 模型最后给出的说明文字。是内容，不进入运行记录。
	Summary string
	// 可持久化的运行记录（不含内容）。
	Record Record
}

func (r Result) Status() RunStatus { return r.Record.Status }
func (r Result) Steps() int        { return r.Record.Steps }
func (r Result) Usage() Usage      { return r.Record.Usage }

// Principal 是一次运行的访问主体：Amai 自己的记忆生成引擎，在本机（device:<名称>）或云端（engine:<名称>）。
//
// 它只能由 PrincipalOf 得到，类别只由执行器是否外发决定：不存在得到"用户本人"或下游 Agent 身份的途径。
// 这是 agent 包里的最小表达；以后对接 domain.Principal（Identifier 的格式与 Swift 的 AccessPrincipal.identifier 相同）。
type Principal struct {
	offDevice bool
	name      string
}

// Identifier 是授权表里的主键：`device:<名称>` 或 `engine:<名称>`。
func (p Principal) Identifier() string {
	if p.offDevice {
		return "engine:" + p.name
	}
	return "device:" + p.name
}

// Name 是主体的名称（不含类别前缀）。
func (p Principal) Name() string { return p.name }

// SendsDataOffDevice 报告内容是否可能离开本机（云端引擎）。
func (p Principal) SendsDataOffDevice() bool { return p.offDevice }

// Executor 对应 AgentExecutor 协议。
type Executor interface {
	// 执行器的种类，例如 `native-loop`、`scripted`、`claude-code`。
	Identifier() string
	// 实际使用的模型，例如 `mlx:gemma-4-26b-it-4bit`、`anthropic:claude-opus-5-5`。
	ModelIdentifier() string
	// 访问主体的名称（授权表里的名字）。类别不由它决定，见 PrincipalOf。
	PrincipalName() string
	Capabilities() Capabilities

	// Run 运行一次任务，直到结束、超限或被取消。**不返回错误**：所有结局都体现在 Result.Status 里。
	// 取消 = 取消 ctx；此时仍然返回结果，状态为 cancelled。onEvent 可以为 nil。
	Run(ctx context.Context, request RunRequest, onEvent EventHandler) Result
}

// PrincipalOf 给出执行器这次运行的访问主体。类别只由 Capabilities.SendsDataOffDevice 决定：
// 内容会离开本机的执行器一定是云端引擎。它是包级函数而不是接口方法，执行器的实现无法改写它。
func PrincipalOf(executor Executor) Principal {
	return Principal{offDevice: executor.Capabilities().SendsDataOffDevice, name: executor.PrincipalName()}
}
