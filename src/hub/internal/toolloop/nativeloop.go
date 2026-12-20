package toolloop

import (
	"context"
	"errors"
	"reflect"
	"strconv"
	"sync"
	"time"

	"golang.org/x/text/unicode/norm"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// NativeLoopConfig 配置原生循环。用 DefaultNativeLoopConfig 取得默认值，再按需改字段。
type NativeLoopConfig struct {
	// 单次模型调用的输出上限。实际取它与剩余 token 预算中较小的一个。
	MaxOutputTokensPerCall int
	Temperature            float32
	// 一次模型调用失败后最多重试几次（只针对瞬时失败与单次调用超时）。
	MaxModelRetries int
	// 第一次重试前的等待，之后每次翻倍。
	RetryBackoff time.Duration
	// 服务端建议的等待时间（Retry-After）最多遵守到多久。建议比它长时按它等，不放弃重试。
	MaxRetryAfter time.Duration
	// 判断模型调用返回的错误是否值得重试、建议等多久。nil 时用 llm.ClassifyRetry
	// （网络错误、429、5xx、流在结束之前中断）。
	Classify func(error) llm.Retry
}

// DefaultNativeLoopConfig 是默认配置：输出上限 4096、温度 0.3、重试 2 次、退避 1 秒起翻倍、
// Retry-After 最多遵守 60 秒。
func DefaultNativeLoopConfig() NativeLoopConfig {
	return NativeLoopConfig{
		MaxOutputTokensPerCall: 4096,
		Temperature:            0.3,
		MaxModelRetries:        2,
		RetryBackoff:           time.Second,
		MaxRetryAfter:          60 * time.Second,
	}
}

// NativeLoopExecutor 是建在 llm.Model 上的工具调用循环。唯一能直接使用进程内本地模型的执行器，也是其他执行器的参照。
// 对应 Sources/AmaiAgent/NativeLoopExecutor.swift。
//
// 一轮 = 一次模型调用 + 它发出的工具调用（按模型给出的顺序逐个执行）。
// 结束的判定与各家 Runtime 相同：**没有工具调用、并且有正文的一轮就是最终答复**。
//
// 消息列表只追加、不改写（云端的前缀缓存与本地的 KV cache 依赖这一点）：
// 重试时重发同一份请求；提醒模型时在末尾追加消息；不做压缩，上下文的增长靠工具结果的长度预算与各项上限约束。
//
// 没有工具调用的一轮如果正文为空，或者输出撞上了长度上限，就不算结束：
// 提醒模型一次并继续，连续 maxConsecutiveStalledRounds 轮如此则以 failed(no_progress) 结束。
// 模型"只说要做什么、却不调用工具"的一轮与真正的最终答复在这一层无法区分，会被当作结束；
// 这种情况要靠运行记录（工具调用数、写入数）与评测发现。
//
// 重试（与 Swift 当前行为有意不同，见 docs/host-client-architecture.md §12.2）：
//   - 默认判定是 llm.ClassifyRetry，所以云端的网络错误、429、5xx 与流中断都会重试；Swift 的默认判定只认 URLError，
//     云端客户端抛的 CloudError 不在其中。
//   - 遵守服务端建议的等待时间（上限 MaxRetryAfter）。
//   - 等待响应取消（ctx 与 RunHost.Cancel）。
//   - 被重试的调用如果报告过用量（llm.UsageUpdate），计入这次运行的用量与预算。
//
// 整轮重放是安全的：一轮模型调用在成功返回（收到 llm.Finished）之前不执行任何工具，
// 中断的那次调用已经流出来的文字与工具调用全部丢弃。
type NativeLoopExecutor struct {
	model         llm.Model
	principalName string
	config        NativeLoopConfig
}

// NewNativeLoopExecutor 创建执行器。principalName 是访问主体的名称，为空时用模型标识。
// 主体的类别不能指定：由模型是否外发决定。
func NewNativeLoopExecutor(model llm.Model, principalName string, config NativeLoopConfig) *NativeLoopExecutor {
	if principalName == "" {
		principalName = model.Identifier()
	}
	return &NativeLoopExecutor{model: model, principalName: principalName, config: config}
}

func (e *NativeLoopExecutor) Identifier() string      { return "native-loop" }
func (e *NativeLoopExecutor) ModelIdentifier() string { return e.model.Identifier() }
func (e *NativeLoopExecutor) PrincipalName() string   { return e.principalName }

func (e *NativeLoopExecutor) Capabilities() Capabilities {
	offDevice := e.model.SendsDataOffDevice()
	return Capabilities{
		SupportsImageToolResults: e.model.SupportsImages(),
		RunsOnDevice:             !offDevice,
		SendsDataOffDevice:       offDevice,
	}
}

// 连续多少轮"既不调用工具、也没有正常结束"之后以 failed(no_progress) 结束。第一次出现时提醒模型一次。
const maxConsecutiveStalledRounds = 2

// stalledNudge 是模型既没有调用工具、也没有正常结束时追加的提醒（user 消息）。逐字与 Swift 一致。
const stalledNudge = "[宿主提示] 上一轮回复没有调用任何工具，也没有正常结束（内容为空，或者因为长度上限被截断）。" +
	"请继续调用工具完成任务；如果任务已经完成，用几句话说明结果。"

// emptyResponsePlaceholder 是空响应在历史里的占位（assistant 消息）。提醒是一条 user 消息，而上一条往往也是 user 或
// tool 消息：不少对话模板要求角色交替，有的 Provider 又不接受空的 assistant 消息，所以用一段固定的文字占位。
const emptyResponsePlaceholder = "（上一轮没有输出）"

// Run 实现 Executor。
func (e *NativeLoopExecutor) Run(ctx context.Context, request RunRequest, onEvent EventHandler) Result {
	host := NewRunHost(request, e, onEvent)
	// ctx 被取消时让宿主也知道：并发提交给宿主的调用用的可能是别的 ctx。
	stopWatching := context.AfterFunc(ctx, host.Cancel)
	defer stopWatching()
	return e.loop(ctx, request, host)
}

func (e *NativeLoopExecutor) loop(ctx context.Context, request RunRequest, host *RunHost) Result {
	if !request.Tools.IsEmpty() && !e.model.SupportsTools() {
		return host.Finish(Stop{Status: StatusFailed, Failure: FailureToolsUnsupported}, "", "")
	}

	tools := request.Tools.ToolSpecs()
	messages := []llm.Message{llm.UserMessage(request.Task)}
	round := 0
	stalledRounds := 0
	// 没能正常结束时，把模型最后说过的话作为摘要带出去。
	lastText := ""

	for {
		if stop := host.BeginStep(ctx); stop != nil {
			return host.Finish(*stop, "", lastText)
		}
		round++

		maxTokens := max(1, min(e.config.MaxOutputTokensPerCall, host.RemainingTokens()))
		chatRequest := llm.Request{
			System: host.SystemPrompt(), Tools: tools,
			// 复制一份：请求交出去之后，循环还会继续往 messages 里追加。
			Messages:  append([]llm.Message(nil), messages...),
			MaxTokens: maxTokens, Temperature: e.config.Temperature,
		}
		turn, stop, errorType := e.callModel(ctx, chatRequest, host)
		if stop != nil {
			return host.Finish(*stop, errorType, lastText)
		}
		host.RecordUsage(turn.usage)

		text := trimWhitespace(turn.text)
		calls := uniquelyIdentified(turn.toolCalls, round)

		if len(calls) == 0 {
			// llm.Finished 不带结束原因，只能从用量推断"被长度上限截断"。
			truncated := turn.usage.OutputTokens >= maxTokens
			// 模型把占位文字原样抄回来，等同于没有输出。
			empty := text == "" || norm.NFC.String(text) == emptyResponsePlaceholder
			if !empty && !truncated {
				return host.Finish(Stop{Status: StatusCompleted}, "", text)
			}
			if !empty {
				lastText = text
			}
			stalledRounds++
			host.NoteStalledRound()
			if stalledRounds >= maxConsecutiveStalledRounds {
				return host.Finish(Stop{Status: StatusFailed, Failure: FailureNoProgress}, "", lastText)
			}
			// 被截断的那段文字原样保留，模型能看到自己写到了哪里；空响应用占位文字。
			if empty {
				messages = append(messages, llm.AssistantMessage(emptyResponsePlaceholder))
			} else {
				messages = append(messages, llm.Message{Role: llm.RoleAssistant, Text: turn.text, ProviderState: turn.providerState})
			}
			messages = append(messages, llm.UserMessage(stalledNudge))
			continue
		}

		stalledRounds = 0
		if text != "" {
			lastText = text
		}
		messages = append(messages, llm.Message{
			Role: llm.RoleAssistant, Text: turn.text, ToolCalls: calls, ProviderState: turn.providerState,
		})
		// 顺序执行。一旦宿主要求停止，剩下的调用不再提交。
		for _, call := range calls {
			invocation := host.Invoke(ctx, call.ID, call.Name, call.ArgumentsJSON)
			if invocation.Stop != nil {
				return host.Finish(*invocation.Stop, "", lastText)
			}
			images := make([]llm.Image, len(invocation.Images))
			for i, jpeg := range invocation.Images {
				images[i] = llm.Image{JPEG: jpeg}
			}
			messages = append(messages, llm.ToolMessage(invocation.Text, call, images...))
		}
	}
}

// MARK: 模型调用

// modelTurn 是一次模型调用累积出的完整一轮。
type modelTurn struct {
	text          string
	toolCalls     []llm.ToolCall
	providerState string
	usage         llm.Usage
}

// partialUsage 是一次还没结束的模型调用到目前为止报告过的用量。读它的一方（执行器）与写它的一方
// （可能已经被放弃、仍在后台读流的 goroutine）不是同一个，所以加锁。
type partialUsage struct {
	mu       sync.Mutex
	usage    llm.Usage
	reported bool
}

func (p *partialUsage) set(usage llm.Usage) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.usage, p.reported = usage, true
}

func (p *partialUsage) get() (llm.Usage, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.usage, p.reported
}

// callModel 调用模型并把流式事件累积成一轮；瞬时失败按退避重试。重试重发的是同一份请求，已经收到的半截输出丢弃。
// 返回的 stop 非 nil 时运行必须结束（errorType 是失败时错误的类型名）。对应 NativeLoopExecutor.callModel。
func (e *NativeLoopExecutor) callModel(ctx context.Context, request llm.Request, host *RunHost) (modelTurn, *Stop, string) {
	classify := e.config.Classify
	if classify == nil {
		classify = llm.ClassifyRetry
	}
	attempt := 0
	for {
		partial := &partialUsage{}
		outcome := runBounded(ctx, host, host.Budgets().ModelCallTimeout, 0, func(ctx context.Context) (modelTurn, error) {
			var turn modelTurn
			for event, err := range e.model.Stream(ctx, request) {
				if err != nil {
					return modelTurn{}, err
				}
				switch event := event.(type) {
				case llm.TextDelta:
					turn.text += event.Text
				case llm.ToolCallEvent:
					turn.toolCalls = append(turn.toolCalls, event.Call)
				case llm.ProviderState:
					turn.providerState = event.State
				case llm.UsageUpdate:
					partial.set(event.Usage)
				case llm.Finished:
					turn.usage = event.Usage
					return turn, nil
				}
			}
			return modelTurn{}, llm.IncompleteStream{}
		})
		if outcome.kind == boundedValue {
			return outcome.value, nil, ""
		}
		// 没有成功的调用也可能已经消耗了 token：实现报告过的部分计入用量（Swift 没有这一步，中途失败的消耗无从得知）。
		if usage, reported := partial.get(); reported {
			host.RecordUsage(usage)
		}

		var failure Failure
		errorType := ""
		retry := llm.Retry{}
		switch outcome.kind {
		case boundedCancelled:
			host.Cancel()
			if stop := host.Checkpoint(ctx); stop != nil {
				return modelTurn{}, stop, ""
			}
			return modelTurn{}, &Stop{Status: StatusCancelled}, ""
		case boundedTimedOut:
			// 整次运行的时间用完了，还是只是这一次调用太慢。
			if stop := host.Checkpoint(ctx); stop != nil {
				return modelTurn{}, stop, ""
			}
			failure, retry = FailureModelTimeout, llm.Retry{Retryable: true}
		default:
			if stop := host.Checkpoint(ctx); stop != nil {
				return modelTurn{}, stop, ""
			}
			// 只记类型名：错误描述可能带有请求或响应的内容。
			failure, errorType = FailureModelError, errorTypeName(outcome.err)
			retry = classify(outcome.err)
			// 流在 Finished 之前关闭：不管装配方的判定怎么说，都按瞬时错误处理（与 Swift 相同）。
			if errors.As(outcome.err, new(llm.IncompleteStream)) {
				retry.Retryable = true
			}
		}

		if !retry.Retryable || attempt >= e.config.MaxModelRetries {
			return modelTurn{}, &Stop{Status: StatusFailed, Failure: failure}, errorType
		}
		attempt++
		host.NoteModelRetry()
		// 指数退避；位移封顶，重试次数配得很大时也不会溢出（实际等待另受剩余墙钟时间限制）。
		wait := e.config.RetryBackoff * (1 << min(attempt-1, 16))
		// 服务端建议等更久时照它的（有上限）。
		wait = max(wait, min(retry.After, e.config.MaxRetryAfter))
		wait = min(wait, host.RemainingWallClock())
		if wait > 0 {
			timer := time.NewTimer(wait)
			select {
			case <-timer.C:
			case <-ctx.Done():
			case <-host.Done():
			}
			timer.Stop()
		}
		if stop := host.Checkpoint(ctx); stop != nil {
			return modelTurn{}, stop, ""
		}
	}
}

// errorTypeName 给出错误的类型名（不带包名与指针），例如 `CallError`、`IncompleteStream`。
// 对应 Swift 的 String(describing: type(of: error))。
func errorTypeName(err error) string {
	t := reflect.TypeOf(err)
	for t.Kind() == reflect.Pointer {
		t = t.Elem()
	}
	if name := t.Name(); name != "" {
		return name
	}
	return t.String()
}

// uniquelyIdentified：结果要靠调用标识对回去。标识为空或在同一轮里重复时（本地模型的解析结果可能如此）换成确定的替代值。
func uniquelyIdentified(calls []llm.ToolCall, round int) []llm.ToolCall {
	if len(calls) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(calls))
	result := make([]llm.ToolCall, len(calls))
	for index, call := range calls {
		id := call.ID
		if id == "" || seen[id] {
			id = "call_" + strconv.Itoa(round) + "_" + strconv.Itoa(index)
			for seen[id] {
				id += "_"
			}
		}
		seen[id] = true
		call.ID = id
		result[index] = call
	}
	return result
}
