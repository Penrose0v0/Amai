package toolloop

import (
	"context"
	"crypto/rand"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// Invocation 是 RunHost.Invoke 的返回值：交给模型的工具结果，以及这次调用之后运行是否必须停止。
// 对应 ToolInvocation。
type Invocation struct {
	// 目录里的工具名；模型调用了不存在的工具时为空。
	Tool    string
	Outcome ToolCallOutcome
	// 交给模型的文本：工具的输出已放进"不可信数据"标记，宿主的说明在标记之外。
	Text string
	// 随结果交给模型的 JPEG 图像（执行器不支持图像时为空）。
	Images [][]byte
	// 非 nil 时执行器必须立即结束运行（调用 Finish），不得再提交工具调用或开始新的一轮。
	Stop *Stop
}

// LogValue 不输出结果内容。
func (Invocation) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// AuditSink 接收写入类工具调用的审计条目，由上层实现（写进 agent_run_write）。这里只定义接口。
//
// RunHost 在每次写入类调用收尾时同步调用它，此时仍占着工具槽：条目按调用的先后到达，下一个工具在它返回之后才开始。
// 实现自己处理持久化的失败（宿主不知道、也不依赖它的结果）。同样的条目也在 Record.Writes 里。
type AuditSink interface {
	RecordWrite(runID string, audit WriteAudit)
}

// ReadLedger 是读取账本的钩子：上层的读取类工具把读到的等级记进账本，RunHost 只在结束时读一次，
// 填进 Record.Read。它不决定派生数据的等级。对应 Swift 的 RunReadLedger（在 AmaiMemoryAgent 里，由上层自己读取）。
type ReadLedger interface {
	ReadSummary() ReadSummary
}

// RunHooks 是上层注入给宿主的接口。全部可以不给。
type RunHooks struct {
	// 写入审计的持久化。
	AuditSink AuditSink
	// 读取账本。
	ReadLedger ReadLedger
	// 日志；nil 时用 slog.Default()。只会收到结构信息。
	Logger *slog.Logger
}

// 一次运行最多保留的诊断事件数；超出的只计数（`trace.dropped`）。
const maxTraceEvents = 600

// 写入类工具超时之后最多再等多久它自己结束。等的时候仍占着工具槽：下一个写入不会与它交错。
const writeSettleLimit = 2 * time.Second

// 参数文本的大小上限。工具参数是查询条件与要写入的短文本，远小于它；超过的多半是模型失控。
const maxArgumentsBytes = 64 * 1024

// RunHost 是一次 Agent 运行的宿主：所有工具调用的唯一入口，也是预算、访问主体、结果封装、审计与运行记录的唯一实现。
// 对应 Sources/AmaiAgent/AgentRunHost.swift。
//
// 每次运行创建一个，执行器按下面的顺序使用：
//
//	每一轮开始        BeginStep()           → 非 nil 就停止
//	模型调用结束      RecordUsage()
//	每个工具调用      Invoke()              → 把 Text / Images 交回模型；Stop 非 nil 就停止
//	结束              Finish()              → 返回值就是 Executor.Run 的返回值
//
// 宿主一旦判定停止（超限、取消、连续无效调用），这个判定不可撤销：之后的工具调用一律拒绝，
// Finish 给出的状态以宿主的判定为准，执行器无法把它改成 completed。
//
// 取消：传给宿主方法的 ctx 被取消，或调用 Cancel()，两者等价。
//
// 全部方法可以并发调用（Swift 版本是 actor）。工具一个一个执行：写入类工具不能并发，读取类工具并发也没有收益
// （结果反正要按顺序交回模型）。串行在宿主这里保证，并发提交的调用按先后排队。
type RunHost struct {
	runID        string
	principal    Principal
	systemPrompt string
	catalog      Catalog
	budgets      Budgets

	executorIdentifier string
	modelIdentifier    string
	capabilities       Capabilities
	onEvent            EventHandler
	hooks              RunHooks
	logger             *slog.Logger
	promptDigest       string
	taskDigest         string
	startedAt          time.Time // 带单调时钟读数
	deadline           time.Time

	// 取消标志与正在进行的有界调用。可以从任何 goroutine 访问，所以不放在 mu 里。
	cancelMu       sync.Mutex
	cancelled      bool
	cancelInFlight func()
	cancelCh       chan struct{}

	// 诊断事件。执行器的读取 goroutine 与宿主自己都会写。
	traceMu      sync.Mutex
	traceEvents  []TraceEvent
	traceDropped int
	traceLastAt  time.Time
	traceLast    string

	// 以下由 mu 保护（Swift 里的 actor 状态）。工具执行期间不持有 mu。
	mu                   sync.Mutex
	stopped              *Stop
	result               *Result
	steps                int
	usage                Usage
	toolCalls            int
	consecutiveInvalid   int
	toolStats            map[string]ToolCallStats
	unknownToolCalls     int
	refusedToolCalls     int
	truncatedToolResults int
	modelRetries         int
	stalledRounds        int
	writes               []WriteAudit
	stepTrace            []StepTrace
	toolRunning          bool
	toolWaiters          []chan struct{}
}

// NewRunHost 为一次运行创建宿主，并发出 started 事件。onEvent 可以为 nil。
func NewRunHost(request RunRequest, executor Executor, onEvent EventHandler) *RunHost {
	h := &RunHost{
		runID:              request.RunID,
		principal:          PrincipalOf(executor),
		systemPrompt:       request.EffectiveSystemPrompt(),
		catalog:            request.Tools,
		budgets:            request.Budgets,
		executorIdentifier: executor.Identifier(),
		modelIdentifier:    executor.ModelIdentifier(),
		capabilities:       executor.Capabilities(),
		onEvent:            onEvent,
		hooks:              request.Hooks,
		logger:             request.Hooks.Logger,
		promptDigest:       digestSHA256(request.EffectiveSystemPrompt()),
		taskDigest:         digestSHA256(request.Task),
		startedAt:          time.Now(),
		cancelCh:           make(chan struct{}),
		traceLast:          "run.started",
		toolStats:          map[string]ToolCallStats{},
	}
	if h.logger == nil {
		h.logger = slog.Default()
	}
	if h.runID == "" {
		h.runID = newRunID()
	}
	h.deadline = h.startedAt.Add(request.Budgets.MaxWallClock)
	h.traceLastAt = h.startedAt
	for _, name := range request.Tools.Names() {
		h.toolStats[name] = ToolCallStats{}
	}
	h.logger.Info("agent run started",
		"run", h.runID, "executor", h.executorIdentifier, "model", h.modelIdentifier,
		"tools", len(request.Tools.Tools()), "maxSteps", request.Budgets.MaxSteps, "maxTokens", request.Budgets.MaxTokens)
	h.emit(EventStarted{Start: RunStart{
		RunID: h.runID, Executor: h.executorIdentifier, Model: h.modelIdentifier, Principal: h.principal,
	}})
	return h
}

// newRunID 生成一个随机的 UUID（第 4 版），写法与 Swift 的 UUID().uuidString 相同（大写）。
func newRunID() string {
	var b [16]byte
	_, _ = rand.Read(b[:]) // crypto/rand.Read 不会失败（失败时进程终止）
	b[6] = b[6]&0x0F | 0x40
	b[8] = b[8]&0x3F | 0x80
	return fmt.Sprintf("%X-%X-%X-%X-%X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func (h *RunHost) RunID() string        { return h.runID }
func (h *RunHost) Principal() Principal { return h.principal }

// SystemPrompt 是实际交给模型的系统提示（RunRequest.EffectiveSystemPrompt）。
func (h *RunHost) SystemPrompt() string { return h.systemPrompt }
func (h *RunHost) Catalog() Catalog     { return h.catalog }
func (h *RunHost) Budgets() Budgets     { return h.budgets }

func (h *RunHost) emit(event Event) {
	if h.onEvent != nil {
		h.onEvent(event)
	}
}

// MARK: 预算

// BeginStep 在开始新的一轮（一次模型调用）之前调用。返回非 nil 表示不得开始，必须结束运行。
func (h *RunHost) BeginStep(ctx context.Context) *Stop {
	h.mu.Lock()
	defer h.mu.Unlock()
	if stop := h.gate(ctx); stop != nil {
		return stop
	}
	if h.steps >= h.budgets.MaxSteps {
		return h.stop(Stop{Status: StatusMaxSteps})
	}
	h.steps++
	h.stepTrace = append(h.stepTrace, StepTrace{Step: h.steps})
	return nil
}

// Checkpoint 检查是否已经必须停止（取消、墙钟、token）。不计步。
func (h *RunHost) Checkpoint(ctx context.Context) *Stop {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.gate(ctx)
}

// RecordUsage 累加一次模型调用的用量。超出预算的后果在下一次 BeginStep / Invoke 时生效：
// 用量只有在调用结束后才知道，能拦住的是"继续"，不是已经发生的那一次。
func (h *RunHost) RecordUsage(call llm.Usage) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.usage.InputTokens += call.InputTokens
	h.usage.OutputTokens += call.OutputTokens
	h.usage.CachedInputTokens += call.CachedInputTokens
	if n := len(h.stepTrace); n > 0 {
		h.stepTrace[n-1].InputTokens += call.InputTokens
		h.stepTrace[n-1].OutputTokens += call.OutputTokens
		h.stepTrace[n-1].CachedInputTokens += call.CachedInputTokens
	}
	h.emit(EventUsage{Usage: h.usage})
}

// RemainingWallClock 是距离墙钟上限还有多久（不小于零）。执行器用它给模型调用设时限。
func (h *RunHost) RemainingWallClock() time.Duration {
	return max(0, time.Until(h.deadline))
}

// RemainingTokens 是距离 token 预算还有多少（不小于零）。
func (h *RunHost) RemainingTokens() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return max(0, h.budgets.MaxTokens-h.usage.TotalTokens())
}

// NoteModelRetry：执行器重试了一次模型调用。只用于运行记录。
func (h *RunHost) NoteModelRetry() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.modelRetries++
}

// NoteStalledRound：模型这一轮既没有调用工具，也没有正常结束。只用于运行记录。
func (h *RunHost) NoteStalledRound() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.stalledRounds++
}

// MARK: 取消

// Cancel 取消这次运行：正在执行的工具（或模型调用）被取消，之后的调用一律拒绝。可以从任何 goroutine 调用。
func (h *RunHost) Cancel() {
	h.cancelMu.Lock()
	first := !h.cancelled
	h.cancelled = true
	cancelInFlight := h.cancelInFlight
	h.cancelMu.Unlock()
	if first {
		close(h.cancelCh)
	}
	if cancelInFlight != nil {
		cancelInFlight()
	}
}

// Done 在运行被 Cancel() 取消时关闭。执行器在等待（例如重试前的退避）时用它响应取消。
func (h *RunHost) Done() <-chan struct{} { return h.cancelCh }

func (h *RunHost) isCancelled() bool {
	h.cancelMu.Lock()
	defer h.cancelMu.Unlock()
	return h.cancelled
}

// runBounded 在宿主的时限与取消之下运行一次调用。执行器用它包住模型调用，这样 Cancel() 也能打断它。
// settleAfterTimeout 大于零时：超时（不含取消）之后，再等被包住的调用自己结束这么久，按它的真实结果返回。
// 对应 AgentRunHost.runBounded。
func runBounded[V any](
	ctx context.Context, h *RunHost, timeout, settleAfterTimeout time.Duration, operation func(context.Context) (V, error),
) boundedOutcome[V] {
	call := newBoundedCall(min(timeout, h.RemainingWallClock()), operation)
	h.cancelMu.Lock()
	h.cancelInFlight = call.cancel
	alreadyCancelled := h.cancelled
	h.cancelMu.Unlock()
	if alreadyCancelled {
		call.cancel()
	}
	outcome := call.outcome(ctx)
	if outcome.kind == boundedTimedOut && settleAfterTimeout > 0 {
		if settled, ok := call.settled(settleAfterTimeout); ok {
			outcome = settled
		}
	}
	h.cancelMu.Lock()
	h.cancelInFlight = nil
	h.cancelMu.Unlock()
	return outcome
}

// MARK: 诊断

// Trace 记下一条诊断事件（同时写进日志）。可以从任何 goroutine 调用。
// detail 只能放结构信息（工具名、状态、次数、状态码），见 TraceEvent。
func (h *RunHost) Trace(kind, detail string) {
	now := time.Now()
	ms := int(now.Sub(h.startedAt).Seconds() * 1000)
	h.traceMu.Lock()
	h.traceLastAt = now
	h.traceLast = kind
	if len(h.traceEvents) < maxTraceEvents {
		h.traceEvents = append(h.traceEvents, TraceEvent{MS: ms, Kind: kind, Detail: detail})
	} else {
		h.traceDropped++
	}
	h.traceMu.Unlock()
	h.logger.Debug("agent trace", "run", h.runID, "ms", ms, "kind", kind, "detail", detail)
}

// SinceLastTrace 是距上一条诊断事件过了多久，以及那条事件是什么。执行器用它判断"长时间没有进展"时在等什么。
func (h *RunHost) SinceLastTrace() (elapsed time.Duration, kind string) {
	h.traceMu.Lock()
	defer h.traceMu.Unlock()
	return time.Since(h.traceLastAt), h.traceLast
}

// ToolSlotState 是当前是否有工具在执行、几个在排队。只用于诊断。
func (h *RunHost) ToolSlotState() (running bool, waiting int) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.toolRunning, len(h.toolWaiters)
}

// MARK: 工具调用

// Invoke 执行一次工具调用。**从不返回错误**：无效的调用、工具的失败、超时都变成给模型看的结果。
//
//   - id：模型给这次调用的标识，只用于执行器把结果对回去；宿主不解释它。
//   - name：模型给出的工具名（可能不存在）。
//   - argumentsJSON：模型给出的参数文本（可能不是合法的 JSON）。
//
// ctx 传给工具的处理函数（连同它的取消）。
func (h *RunHost) Invoke(ctx context.Context, id, name, argumentsJSON string) Invocation {
	tool, known := h.catalog.Tool(name)
	eventName := UnknownToolName
	if known {
		eventName = tool.name
	}

	// 取得工具槽：先到先得。
	h.mu.Lock()
	if h.toolRunning {
		h.Trace("tool.queued", eventName)
		turn := make(chan struct{})
		h.toolWaiters = append(h.toolWaiters, turn)
		h.mu.Unlock()
		<-turn
		h.mu.Lock()
	} else {
		h.toolRunning = true
	}

	invocation, audit := h.invokeHoldingSlot(ctx, tool, known, eventName, argumentsJSON)
	h.mu.Unlock()

	if audit != nil && h.hooks.AuditSink != nil {
		h.hooks.AuditSink.RecordWrite(h.runID, *audit)
	}

	h.mu.Lock()
	if len(h.toolWaiters) == 0 {
		h.toolRunning = false
	} else {
		// 直接把执行权交给下一个等待者，toolRunning 保持为真。
		next := h.toolWaiters[0]
		h.toolWaiters = h.toolWaiters[1:]
		close(next)
	}
	h.mu.Unlock()
	return invocation
}

// invokeHoldingSlot 在持有工具槽与 mu 的情况下被调用，返回时仍持有 mu；工具执行期间放开 mu。
func (h *RunHost) invokeHoldingSlot(
	ctx context.Context, tool Tool, known bool, eventName, argumentsJSON string,
) (Invocation, *WriteAudit) {
	h.toolCalls++
	sequence := h.toolCalls
	// 模型编造的工具名可能带有内容，事件里统一用占位名。
	h.emit(EventToolCall{Name: eventName, ArgumentsDigest: digestSHA256(argumentsJSON)})

	// 运行已经停止、或这次调用超出了次数上限：不执行。
	refusal := h.gate(ctx)
	if refusal == nil && h.toolCalls > h.budgets.MaxToolCalls {
		refusal = h.stop(Stop{Status: StatusMaxSteps})
	}
	if refusal != nil {
		h.refusedToolCalls++
		rendered := hostMessage(tool.name, "未执行", "这次运行已经停止（"+stopReason(refusal.Status)+"），不再执行任何工具。")
		outcome := OutcomeRefused
		if refusal.Status == StatusCancelled {
			outcome = OutcomeCancelled
		}
		return h.conclude(ctx, tool, known, sequence, outcome, rendered, time.Time{}, nil)
	}

	if !known {
		h.unknownToolCalls++
		available := strings.Join(h.catalog.Names(), "、")
		if available == "" {
			available = "（无）"
		}
		rendered := hostMessage("", "未执行", "没有这个工具。可用的工具："+available+"。")
		return h.conclude(ctx, tool, known, sequence, OutcomeUnknownTool, rendered, time.Time{}, nil)
	}
	stats := h.toolStats[tool.name]
	stats.Calls++
	h.toolStats[tool.name] = stats

	arguments, problem := parseArguments(argumentsJSON, tool)
	if problem != "" {
		rendered := hostMessage(tool.name, "未执行", problem)
		return h.conclude(ctx, tool, known, sequence, OutcomeInvalidArguments, rendered, time.Time{}, nil)
	}

	toolContext := ToolContext{
		Principal: h.principal, RunID: h.runID,
		ResultCharacterBudget: h.budgets.MaxToolResultCharacters,
		SupportsImages:        h.capabilities.SupportsImageToolResults,
	}
	handler := tool.handler
	started := time.Now()
	h.Trace("tool.start", tool.name)
	// 写入类工具：超时时调用被取消，但写入可能已经过了提交点。等它一小会儿，按真实结果记录与回复，
	// 宿主的审计因此与存储层一致；等不到时才记为超时。
	settle := time.Duration(0)
	if tool.access == AccessWrite {
		settle = writeSettleLimit
	}
	h.mu.Unlock()
	outcome := runBounded(ctx, h, h.budgets.ToolCallTimeout, settle, func(ctx context.Context) (Output, error) {
		return handler(ctx, arguments, toolContext)
	})
	h.mu.Lock()

	switch outcome.kind {
	case boundedValue:
		output := outcome.value
		rendered := renderToolResult(tool.name, output, h.budgets.MaxToolResultCharacters, h.capabilities.SupportsImageToolResults)
		result := OutcomeOK
		if output.IsError {
			result = OutcomeToolError
		}
		return h.conclude(ctx, tool, known, sequence, result, rendered, started, &output)
	case boundedThrew:
		// 返回的错误可能带有数据内容（例如存储层的错误描述），不交给模型，也不进日志。
		rendered := hostMessage(tool.name, "失败", "工具内部出错，这次调用没有结果。可以换一种方式再试。")
		return h.conclude(ctx, tool, known, sequence, OutcomeToolFailure, rendered, started, nil)
	case boundedTimedOut:
		detail := "工具没有在时限内返回，这次调用的结果未知。"
		if tool.access == AccessWrite {
			detail += "写入可能已经生效，重试前先查询确认。"
		} else {
			detail += "可以缩小范围后再试。"
		}
		return h.conclude(ctx, tool, known, sequence, OutcomeTimedOut, hostMessage(tool.name, "超时", detail), started, nil)
	default:
		h.Cancel()
		rendered := hostMessage(tool.name, "已取消", "这次运行已被取消。")
		return h.conclude(ctx, tool, known, sequence, OutcomeCancelled, rendered, started, nil)
	}
}

// MARK: 结束

// Finish 结束运行并给出结果。只有第一次调用生效，之后返回同一个结果。
// 宿主已经判定停止时，以宿主的判定为准，忽略传入的状态。
//
// errorType 是导致失败的错误的类型名（只在 failed 时保留）；summary 是模型最后说的话。
//
// 调用之前，执行器必须确保没有仍在执行的工具调用（原生循环是顺序的，天然满足；并发提交调用的执行器要先等它们返回
// 或调用 Cancel()）：结果在这里定格，之后才结束的调用不会进入运行记录。
func (h *RunHost) Finish(stop Stop, errorType, summary string) Result {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.result != nil {
		return *h.result
	}
	final := Stop{Status: stop.Status}
	if stop.Status == StatusFailed {
		final.Failure = stop.Failure
	}
	if h.stopped != nil {
		final = *h.stopped
	} else {
		// 结束之后仍被提交的工具调用一律拒绝。
		h.stopped = &final
	}
	if final.Status != StatusFailed {
		errorType = ""
	}

	accepted := 0
	for _, write := range h.writes {
		if write.Accepted {
			accepted++
		}
	}
	elapsed := time.Since(h.startedAt)
	toolStats := make(map[string]ToolCallStats, len(h.toolStats))
	for name, stats := range h.toolStats {
		toolStats[name] = stats
	}
	stepTrace := make([]StepTrace, len(h.stepTrace))
	for i, step := range h.stepTrace {
		step.ToolCalls = append([]StepToolCall{}, step.ToolCalls...)
		stepTrace[i] = step
	}
	record := Record{
		RunID:                h.runID,
		Executor:             h.executorIdentifier,
		Model:                h.modelIdentifier,
		Principal:            h.principal.Identifier(),
		PromptDigest:         h.promptDigest,
		TaskDigest:           h.taskDigest,
		ToolsDigest:          h.catalog.Digest(),
		Status:               final.Status,
		Failure:              final.Failure,
		ErrorType:            errorType,
		Steps:                h.steps,
		Usage:                h.usage,
		StartedAt:            h.startedAt.Round(0), // 去掉单调时钟读数：记录要能序列化与比较
		FinishedAt:           h.startedAt.Round(0).Add(elapsed),
		DurationSeconds:      elapsed.Seconds(),
		ToolCalls:            h.toolCalls,
		ToolStats:            toolStats,
		UnknownToolCalls:     h.unknownToolCalls,
		RefusedToolCalls:     h.refusedToolCalls,
		TruncatedToolResults: h.truncatedToolResults,
		ModelRetries:         h.modelRetries,
		StalledRounds:        h.stalledRounds,
		WritesAccepted:       accepted,
		WritesRejected:       len(h.writes) - accepted,
		Writes:               append([]WriteAudit{}, h.writes...),
		StepTrace:            stepTrace,
	}
	if h.hooks.ReadLedger != nil {
		read := h.hooks.ReadLedger.ReadSummary()
		record.Read = &read
	}
	h.traceMu.Lock()
	record.ExecutorTrace = append([]TraceEvent{}, h.traceEvents...)
	dropped := h.traceDropped
	h.traceMu.Unlock()
	if dropped > 0 {
		record.ExecutorTrace = append(record.ExecutorTrace, TraceEvent{
			MS: int(elapsed.Seconds() * 1000), Kind: "trace.dropped", Detail: strconv.Itoa(dropped),
		})
	}
	finished := Result{Summary: summary, Record: record}
	h.result = &finished
	failure := "-"
	if final.Failure != "" {
		failure = string(final.Failure)
	}
	h.logger.Info("agent run finished",
		"run", h.runID, "status", string(final.Status), "failure", failure, "steps", h.steps, "toolCalls", h.toolCalls,
		"invalid", record.InvalidToolCalls(), "tokens", h.usage.TotalTokens(), "ms", int(elapsed.Seconds()*1000))
	h.emit(EventFinished{Result: finished})
	return finished
}

// MARK: 内部

// gate：运行是否已经必须停止。判定一旦作出就保持不变。调用时持有 mu。
func (h *RunHost) gate(ctx context.Context) *Stop {
	if h.stopped != nil {
		return h.currentStop()
	}
	if ctx.Err() != nil || h.isCancelled() {
		return h.stop(Stop{Status: StatusCancelled})
	}
	if !time.Now().Before(h.deadline) {
		return h.stop(Stop{Status: StatusTimeout})
	}
	if h.usage.TotalTokens() >= h.budgets.MaxTokens {
		return h.stop(Stop{Status: StatusBudget})
	}
	return nil
}

func (h *RunHost) currentStop() *Stop {
	if h.stopped == nil {
		return nil
	}
	stop := *h.stopped
	return &stop
}

func (h *RunHost) stop(stop Stop) *Stop {
	if h.stopped == nil {
		h.stopped = &stop
	}
	return h.currentStop()
}

// conclude 是一次调用的收尾：统计、审计、事件、日志，以及"连续无效调用"与墙钟的判定。调用时持有 mu。
// started 为零值表示工具没有执行。返回的审计条目非 nil 时要交给 AuditSink。
func (h *RunHost) conclude(
	ctx context.Context, tool Tool, known bool, sequence int, outcome ToolCallOutcome, rendered renderedToolResult,
	started time.Time, output *Output,
) (Invocation, *WriteAudit) {
	bump := func(change func(*ToolCallStats)) {
		if known {
			stats := h.toolStats[tool.name]
			change(&stats)
			h.toolStats[tool.name] = stats
		}
	}
	switch outcome {
	case OutcomeUnknownTool, OutcomeInvalidArguments:
		bump(func(s *ToolCallStats) { s.Invalid++ })
		h.consecutiveInvalid++
		if h.consecutiveInvalid >= h.budgets.MaxConsecutiveInvalidToolCalls {
			h.stop(Stop{Status: StatusFailed, Failure: FailureInvalidToolCalls})
		}
	case OutcomeToolError, OutcomeToolFailure, OutcomeTimedOut:
		bump(func(s *ToolCallStats) { s.Failures++ })
		h.consecutiveInvalid = 0
	case OutcomeOK:
		h.consecutiveInvalid = 0
	case OutcomeRefused, OutcomeCancelled:
	}
	if rendered.truncated {
		h.truncatedToolResults++
	}

	// 工具超时如果是因为整次运行的时间用完了，运行到此为止。
	if outcome == OutcomeTimedOut || outcome == OutcomeCancelled {
		h.gate(ctx)
	}

	rejectCode := ""
	var target *WriteTarget
	if output != nil {
		rejectCode = output.RejectCode
		target = output.WriteTarget
	}
	isWrite := known && tool.access == AccessWrite
	var audit *WriteAudit
	if isWrite {
		entry := WriteAudit{Sequence: sequence, Tool: tool.name, Accepted: outcome == OutcomeOK, Target: target}
		if !entry.Accepted {
			entry.RejectReason = rejectReason(outcome, rejectCode)
		}
		h.writes = append(h.writes, entry)
		audit = &entry
	}

	name := UnknownToolName
	if known {
		name = tool.name
	}
	milliseconds := 0
	if !started.IsZero() {
		milliseconds = int(time.Since(started).Seconds() * 1000)
	}
	characters := characterCount(rendered.text)
	h.Trace("tool.end", name+" "+string(outcome)+" "+strconv.Itoa(milliseconds)+"ms chars="+strconv.Itoa(characters))
	h.logger.Debug("agent tool call",
		"run", h.runID, "tool", name, "outcome", string(outcome), "ms", milliseconds, "truncated", rendered.truncated)
	h.emit(EventToolResult{Name: name, Outcome: outcome})
	if len(h.stepTrace) == 0 {
		h.stepTrace = append(h.stepTrace, StepTrace{Step: 0})
	}
	call := StepToolCall{Tool: name, Outcome: outcome, ResultCharacters: characters}
	if isWrite && outcome != OutcomeOK {
		call.RejectReason = rejectReason(outcome, rejectCode)
	}
	last := &h.stepTrace[len(h.stepTrace)-1]
	last.ToolCalls = append(last.ToolCalls, call)

	invocation := Invocation{Outcome: outcome, Text: rendered.text, Images: rendered.images, Stop: h.currentStop()}
	if known {
		invocation.Tool = tool.name
	}
	return invocation, audit
}

// parseArguments 解析并校验模型给出的参数文本。problem 非空时是给模型看的说明（逐字与 Swift 一致）。
// 对应 AgentRunHost.parseArguments。
func parseArguments(json string, tool Tool) (arguments Arguments, problem string) {
	if len(json) > maxArgumentsBytes {
		return Arguments{}, "参数过大（上限 " + strconv.Itoa(maxArgumentsBytes/1024) + " KB）。请缩短后重试。"
	}
	// 没有参数的工具，模型常常给空字符串而不是 `{}`。
	text := json
	if trimWhitespace(json) == "" {
		text = "{}"
	}
	value, err := ParseJSON(text)
	if err != nil {
		return Arguments{}, "参数不是合法的 JSON。请给出一个 JSON 对象。"
	}
	raw, ok := value.ObjectValue()
	if !ok {
		return Arguments{}, "参数必须是一个 JSON 对象，收到的是 " + typeName(value) + "。"
	}
	members := tool.schema.coerced(raw)
	if problems := tool.schema.validate(members); len(problems) > 0 {
		return Arguments{}, "参数不符合这个工具的定义，没有执行：\n- " + strings.Join(problems, "\n- ")
	}
	return NewArguments(members), ""
}

func stopReason(status RunStatus) string {
	switch status {
	case StatusMaxSteps:
		return "达到步数上限"
	case StatusBudget:
		return "token 预算用尽"
	case StatusTimeout:
		return "时间用尽"
	case StatusCancelled:
		return "已取消"
	case StatusFailed:
		return "运行失败"
	default:
		return "已结束"
	}
}

func rejectReason(outcome ToolCallOutcome, code string) string {
	switch outcome {
	case OutcomeInvalidArguments:
		return "invalid_arguments"
	case OutcomeRefused:
		return "refused"
	case OutcomeTimedOut:
		return "timeout"
	case OutcomeToolFailure:
		return "tool_failure"
	case OutcomeCancelled:
		return "cancelled"
	case OutcomeUnknownTool:
		return "unknown_tool"
	}
	// 工具给的代码进入审计记录，只接受短代码，防止内容被当成"原因"写进去。
	if len(code) < 1 || len(code) > 48 {
		return "rejected"
	}
	for i := 0; i < len(code); i++ {
		c := code[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
			return "rejected"
		}
	}
	return code
}
