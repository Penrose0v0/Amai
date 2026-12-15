package memorygen

import (
	"context"
	"sync"
	"time"
)

// "现在能不能做重活"的判断（Swift 的 shouldRun）。
//
// # Swift 怎样
//
// AppModel.swift:233-243：三个本机信号，都在同一个进程里直接读——
//
//	if verificationOverride { return true }                                // 验证用的变体包恒真
//	if InferenceGate.shared.interactiveRecentlyActive() { return false }   // 用户正在用助手（交互式推理优先）
//	switch perception.currentPowerProfile {                                // 感知层的电源档位
//	case .performance, .balanced: return true
//	case .saver, .paused: return false                                     // 电池低于 40%、低电量模式或过热
//	}
//
// # Go 怎样
//
// Host 不在采集设备上，也不和助手、推理服务在同一个进程里，这三个信号都读不到了（审计 H.2、K.2）。改成：
//
//   - **电源档位**与**助手最近在用**：由同机的 Client 上报的"运行时提示"（RuntimeHints）。Host 与 Client 不在同一台
//     机器上时，Client 的电源状态与 Host 做不做重活无关，不上报即可。
//   - **本地推理服务最近有交互式请求**：向推理服务查询（InteractiveInference，接 llm/inference 的 Client）。
//     Swift 里它与"助手最近在用"是同一个信号（进程内的 InferenceGate）；拆开之后助手可以在 Client 上、
//     推理服务可以在另一台机器上，各自上报。
//
// 判断顺序与 Swift 相同（先看交互，再看电源）。差别只有一条，而且是有意的：**信号缺失时按允许处理**——
// 没有提示、提示过期、提示里某一项未知、推理服务查不到或不给出这一项，都不推迟运行。Swift 里信号总是读得到。
// 这样 Client 不在线、推理服务不可用都不会让记忆生成永远不跑（引擎本身不可用是另一回事，那由 Engine 决定）。
//
// 不受它限制的情况照 Swift：兜底时间线、空白段只写规则占位、用户发起的"识别人物"（它们不调用模型，
// 或是用户明确要求的操作）。

// RuntimeHint 是同机的 Client 上报的一次运行时提示。两项各自可以未知（nil）。
type RuntimeHint struct {
	// HeavyWorkAllowed：电源状态是否允许现在做重活。对应感知层的电源档位（AppModel.swift:233-243）：
	// performance、balanced 为 true；saver、paused 为 false——电池低于 40%、低电量模式或过热时推迟重活，插电后追赶。
	// nil：不知道（例如 Client 所在的设备没有电池信息）。
	HeavyWorkAllowed *bool
	// AssistantRecentlyActive：用户是否正在用助手（有交互式请求在进行、在排队，或刚刚结束）。
	// 为 true 时后台任务整批推迟：交互式推理优先，不与它争 GPU 和内存。nil：不知道。
	AssistantRecentlyActive *bool
	// ReportedAt：Host 收到这条提示的时间（Host 的时钟）。早于 HeavyWorkGate.HintTTL 的提示按没有处理。
	ReportedAt time.Time
}

// RuntimeHints 给出最近一次运行时提示；从来没有收到过时 ok 为 false。实现必须可以并发调用，并且很快返回。
type RuntimeHints interface {
	RuntimeHint(ctx context.Context) (hint RuntimeHint, ok bool)
}

// RuntimeHintBox 是 RuntimeHints 的内存实现：处理 Client 上报的代码调用 Set，调度器经它读取。
// 提示不持久化：它只在短时间内有效，进程重启后等 Client 重新上报，期间按没有提示（允许）处理。零值可用。
type RuntimeHintBox struct {
	mu   sync.Mutex
	hint RuntimeHint
	set  bool
}

// Set 记下最近一次提示。
func (b *RuntimeHintBox) Set(hint RuntimeHint) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.hint, b.set = hint, true
}

// Clear 丢弃提示（例如上报它的 Client 断开了）。
func (b *RuntimeHintBox) Clear() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.hint, b.set = RuntimeHint{}, false
}

// RuntimeHint 实现 RuntimeHints。
func (b *RuntimeHintBox) RuntimeHint(context.Context) (RuntimeHint, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.hint, b.set
}

// DefaultHintTTL 是运行时提示的有效期：两分钟，等于调度器的查看间隔（SchedulerOptions.Interval）。
// 依据：提示描述的是"此刻"的状态，调度器每个查看间隔用一次；比一个间隔更早的提示说明 Client 已经不再上报
// （退出、断开、休眠），不应继续据此推迟运行。Client 的上报间隔应当明显短于它（协议定稿时确定，建议不超过 30 秒）。
const DefaultHintTTL = 2 * time.Minute

// HeavyWorkGate 把各个信号合成"现在能不能做重活"。把它的 Allowed 方法作为 SchedulerDependencies.ShouldRun。
// 零值可用：没有任何信号，恒为允许。
type HeavyWorkGate struct {
	// AlwaysAllow：恒为允许（Swift 验证用的变体包，VerifyRun.allowsHeavyWork）。
	AlwaysAllow bool
	// Hints：同机 Client 上报的运行时提示；nil 表示没有。
	Hints RuntimeHints
	// HintTTL：提示的有效期；不为正时用 DefaultHintTTL。
	HintTTL time.Duration
	// InteractiveInference：本地推理服务最近是否有交互式请求；nil 表示不查询。查询失败或未知时应返回 false
	// （用 InteractiveInference 函数从推理服务的客户端得到）。
	InteractiveInference func(ctx context.Context) bool
	// Now：时钟；nil 按 time.Now。
	Now func() time.Time
}

// Allowed 报告现在能不能做重活。顺序与 Swift 相同：先看有没有交互式请求，再看电源。
func (g HeavyWorkGate) Allowed(ctx context.Context) bool {
	if g.AlwaysAllow {
		return true
	}
	hint, hinted := g.freshHint(ctx)
	// 用户正在用助手时后台任务整批推迟：Swift 里是进程内的同一个信号，这里是推理服务与 Client 各报各的。
	if g.InteractiveInference != nil && g.InteractiveInference(ctx) {
		return false
	}
	if hinted && hint.AssistantRecentlyActive != nil && *hint.AssistantRecentlyActive {
		return false
	}
	if hinted && hint.HeavyWorkAllowed != nil && !*hint.HeavyWorkAllowed {
		return false
	}
	return true
}

// freshHint 返回还在有效期内的提示。
func (g HeavyWorkGate) freshHint(ctx context.Context) (RuntimeHint, bool) {
	if g.Hints == nil {
		return RuntimeHint{}, false
	}
	hint, ok := g.Hints.RuntimeHint(ctx)
	if !ok {
		return RuntimeHint{}, false
	}
	ttl := g.HintTTL
	if ttl <= 0 {
		ttl = DefaultHintTTL
	}
	now := time.Now
	if g.Now != nil {
		now = g.Now
	}
	if now().Sub(hint.ReportedAt) > ttl {
		return RuntimeHint{}, false
	}
	return hint, true
}

// InteractiveActivitySource 是本地推理服务的"最近有没有交互式请求"。*inference.Client
// （host/internal/llm/inference）满足它：InteractiveRecentlyActive 报告服务那边是否有交互式请求正在进行、
// 在排队，或刚刚结束（服务用的时间窗是 30 秒）；服务不给出这一项时返回 inference.ErrInteractiveActivityUnknown。
type InteractiveActivitySource interface {
	InteractiveRecentlyActive(ctx context.Context) (bool, error)
}

// DefaultInteractiveInferenceTimeout 是查询推理服务的时限：这只是调度前的一次健康检查，不应拖住调度。
const DefaultInteractiveInferenceTimeout = 2 * time.Second

// InteractiveInference 把推理服务的客户端接成 HeavyWorkGate.InteractiveInference。
// 查询失败（服务不可用、超时）或服务不给出这一项时按"没有"处理：不因为推理服务不可用而永远不跑。
// timeout 不为正时用 DefaultInteractiveInferenceTimeout。
func InteractiveInference(source InteractiveActivitySource, timeout time.Duration) func(ctx context.Context) bool {
	if timeout <= 0 {
		timeout = DefaultInteractiveInferenceTimeout
	}
	return func(ctx context.Context) bool {
		ctx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		active, err := source.InteractiveRecentlyActive(ctx)
		return err == nil && active
	}
}
