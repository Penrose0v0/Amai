package memorygen

import (
	"context"
	"errors"
	"iter"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/agent"
	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// Engine 是这一次用什么来生成：一个执行器，或者没有可用的模型（跑兜底时间线）。
// 对应 MemoryGenerationScheduler.Engine（MemoryGenerationScheduler.swift:21-26）的两种情况。
// 用 AgentEngine / NativeLoopEngine / FallbackEngine 构造。
type Engine struct {
	// Executor 非 nil：用这个执行器跑记忆生成 Agent。
	Executor agent.Executor
	// Reason：没有可用的模型时的原因（未安装、未配置、未确认云端发送范围……）。只给日志与状态显示，是固定的短语。
	Reason string
	// ModelFailures：原生循环的模型调用失败的记录（见 ModelFailureRecorder）；其他执行器为 nil。
	ModelFailures *ModelFailureRecorder
}

// AgentEngine 对应 `.agent(executor)`。
func AgentEngine(executor agent.Executor) Engine { return Engine{Executor: executor} }

// FallbackEngine 对应 `.fallback(reason:)`。
func FallbackEngine(reason string) Engine { return Engine{Reason: reason} }

// IsFallback 报告是否没有可用的模型。
func (e Engine) IsFallback() bool { return e.Executor == nil }

// NativeLoopEngine 用原生循环驱动 model：model 先经 llm.NewGatedModel（外发闸门，缺省选项：system 与每条消息
// 做凭据替换，图像不配过滤器、一律不发；本机模型的请求原样通过），再交给 agent.NativeLoopExecutor。
// 对应 MemoryGenerationEngine.swift:50、62、66 的 `NativeLoopExecutor(model: GatedChatModel(...))`。
//
// 闸门外面再包一层只记录失败类别的观察（ModelFailureRecorder），用于区分"重试用尽"与"不可重试"（见它的说明）。
// principalName 为空时用模型标识（与 modelconfig.Selection.PrincipalName 相同）。
func NativeLoopEngine(model llm.Model, principalName string, config agent.NativeLoopConfig) Engine {
	recorder := &ModelFailureRecorder{classify: config.Classify}
	observed := &failureObservingModel{Model: llm.NewGatedModel(model), recorder: recorder}
	if principalName == "" {
		principalName = model.Identifier()
	}
	return Engine{Executor: agent.NewNativeLoopExecutor(observed, principalName, config), ModelFailures: recorder}
}

// CloudEngineNotConfirmedReason 是云端引擎没有确认发送范围时的原因（MemoryGenerationEngine.swift:88）。
const CloudEngineNotConfirmedReason = "cloud engine not confirmed"

// Confirmed 是调度方每次运行前取引擎时的最后一道规则：云端模型没有确认过发送范围时不给执行器（改跑兜底时间线），
// 存储层也没有它的授权。对应 MemoryGenerationEngineFactory.engine（MemoryGenerationEngine.swift:82-92）。
//
//   - 已经是兜底：原样返回。
//   - 执行器会把内容发到本机之外，并且它的主体名不等于用户确认过的那个云端引擎（confirmed）→
//     FallbackEngine("cloud engine not confirmed")。换了模型要重新确认。
//   - 其余原样返回。本机执行器不需要确认。
//
// confirmed 为空表示用户没有确认过任何云端引擎（Swift 的 nil）。Swift 里主体名与确认过的名字都是空串时两者相等、
// 会放行；这里空串一律按"没有确认过"处理（只会更严，执行器的主体名实际上不会为空）。
func (e Engine) Confirmed(confirmed string) Engine {
	if e.IsFallback() {
		return e
	}
	if e.Executor.Capabilities().SendsDataOffDevice && (confirmed == "" || e.Executor.PrincipalName() != confirmed) {
		return FallbackEngine(CloudEngineNotConfirmedReason)
	}
	return e
}

// ConfirmedEngine 等于 AgentEngine(executor).Confirmed(confirmed)；executor 为 nil 时是 FallbackEngine(unavailableReason)。
func ConfirmedEngine(executor agent.Executor, unavailableReason, confirmed string) Engine {
	if executor == nil {
		return FallbackEngine(unavailableReason)
	}
	return AgentEngine(executor).Confirmed(confirmed)
}

// MARK: 引擎工厂

// EngineFactory 按"记忆整理"的模型配置造出执行器。对应 MemoryGenerationEngineFactory（MemoryGenerationEngine.swift:20-75）。
//
// | 记忆整理的来源 | 执行器 | 访问主体 |
// |---|---|---|
// | 本机模型（local） | NativeLoopEngine(推理服务上的模型，后台优先级) | onDevice（推理服务在本机时），不需要授权 |
// | API Key（apiKey） | NativeLoopEngine(Anthropic / OpenAI 兼容客户端) | cloudEngine(<模型标识>) |
// | ChatGPT 订阅（chatgptPlan） | NativeLoopEngine(ChatGPT 订阅客户端) | cloudEngine(<模型标识>) |
// | Claude 订阅（claudeCode） | agentmcp.ClaudeCodeExecutor | cloudEngine("claude-code:<模型>") |
//
// "选哪个模型、凭据在不在"由 modelconfig.Select 判断（不可用时的原因与 Swift 的短语相同）；这里只补上执行器、
// 外发闸门与 Claude Code 的查找。云端引擎是否已确认由 Engine.Confirmed 判断（Engine 方法一并做）。
//
// 与 Swift 的差别：
//   - 本机模型经推理服务调用（Swift 是进程内的 MLX）。Swift 在这里检查模型是否已安装（"local model not installed"）；
//     Go 只在 LocalModelInstalled 给出时检查（它会访问推理服务），否则由推理服务在调用时报错，运行失败并退避。
//   - Claude Code 没有转接进程（agentmcp 的内部入口是回环 HTTP），没有 "relay not bundled" 这一种不可用。
type EngineFactory struct {
	// Models 是构造模型的共享依赖（凭据、ChatGPT 会话、推理服务、本机模型标签）。LocalPriority 由工厂固定为
	// inference.PriorityBackground：用户在用助手时让路（Swift 的 `priority: .background`，MemoryGenerationEngine.swift:49-50）。
	Models modelconfig.Dependencies
	// LocalModelInstalled 报告本机模型是否已下载；nil 时不检查。出错时按"不知道"处理，不阻止运行。
	LocalModelInstalled func(ctx context.Context, modelTag string) (bool, error)
	// Home 是查找 `claude` 时展开 `~` 与候选位置所用的主目录；空时由 agentmcp.Locate 自己取。
	Home string
	// NativeLoop 是原生循环的配置；nil 时用 agent.DefaultNativeLoopConfig()。
	NativeLoop *agent.NativeLoopConfig
}

func (f EngineFactory) nativeLoopConfig() agent.NativeLoopConfig {
	if f.NativeLoop == nil {
		return agent.DefaultNativeLoopConfig()
	}
	return *f.NativeLoop
}

// Make 按配置造出引擎（还没有检查云端引擎是否已确认）。造不出时是 FallbackEngine(原因)。
// 对应 MemoryGenerationEngineFactory.make（MemoryGenerationEngine.swift:43-68）。
func (f EngineFactory) Make(ctx context.Context, config modelconfig.Configuration) Engine {
	deps := f.Models
	deps.LocalPriority = inference.PriorityBackground
	selection, err := modelconfig.Select(config, deps)
	if err != nil {
		var unavailable *modelconfig.Unavailable
		if errors.As(err, &unavailable) {
			return FallbackEngine(unavailable.Reason)
		}
		return FallbackEngine("no chat model")
	}
	if selection.ClaudeCode != nil {
		executable, ok := agentmcp.Locate(selection.ClaudeCode.Path, f.Home)
		if !ok {
			return FallbackEngine("claude not found")
		}
		executor := agentmcp.NewClaudeCodeExecutor(executable, selection.ClaudeCode.Model)
		executor.Principal = selection.ClaudeCode.PrincipalName()
		return AgentEngine(executor)
	}
	if config.Mode == modelconfig.ModeLocal && f.LocalModelInstalled != nil {
		if installed, err := f.LocalModelInstalled(ctx, deps.LocalModelTag); err == nil && !installed {
			return FallbackEngine("local model not installed")
		}
	}
	return NativeLoopEngine(selection.Model, selection.PrincipalName(), f.nativeLoopConfig())
}

// Engine 是调度方每次运行前取一次的引擎：Make 之后经 Confirmed。confirmed 是用户确认过发送范围的云端引擎的主体名
// （Swift 的 MemoryGenerationConfiguration.confirmedCloudEngine），空表示没有。
// 对应 MemoryGenerationEngineFactory.engine（MemoryGenerationEngine.swift:82-92）。
func (f EngineFactory) Engine(ctx context.Context, config modelconfig.Configuration, confirmed string) Engine {
	return f.Make(ctx, config).Confirmed(confirmed)
}

// Principal 是设置界面显示与确认用的访问主体名与它是否外发；造不出执行器时 ok 为 false。
// 对应 MemoryGenerationEngineFactory.principal（MemoryGenerationEngine.swift:71-74）。
func (f EngineFactory) Principal(ctx context.Context, config modelconfig.Configuration) (name string, sendsDataOffDevice, ok bool) {
	engine := f.Make(ctx, config)
	if engine.IsFallback() {
		return "", false, false
	}
	return engine.Executor.PrincipalName(), engine.Executor.Capabilities().SendsDataOffDevice, true
}

// MARK: 模型调用失败的类别（Q2）

// ModelFailureRecorder 记下一次运行里最近一次失败的模型调用的类别，以及它是不是瞬时失败。
//
// Swift 怎样：AgentRunHost.noteModelFailure（AgentRunHost.swift:166-169）由 NativeLoopExecutor 在放弃时调用，
// 运行记录里有 modelFailureCategory / modelFailureTransient（只在运行因模型调用失败而结束时），调度器据此区分
// "重试用尽"与"不可重试"（MemoryGenerationScheduler.swift:361-365）。
// Go 怎样：agent.Record 还没有这两项（agent 包不在这次的改动范围里），所以在原生循环的模型外面包一层观察：
// 每次流以错误结束时，按与执行器相同的判定（NativeLoopConfig.Classify，缺省 llm.ClassifyRetry；流在结束之前关闭
// 一律算瞬时）记下类别。
// 运行以 model_error 结束时，最后一次记下的就是让它结束的那次失败（执行器拿到错误立即判断，不会再调用模型）；
// 以 model_timeout 结束时类别是 timeout、瞬时（与 Swift 相同）。
// 差别：Claude Code 执行器没有这项记录（Swift 里它也不报告），失败按 incomplete 归类；重试按类别的计数
// （modelRetryCategories）没有移植。
type ModelFailureRecorder struct {
	// classify 与执行器的判定相同（NativeLoopConfig.Classify）；nil 时用 llm.ClassifyRetry。
	classify func(error) llm.Retry

	mu        sync.Mutex
	category  string
	errorType string
	retry     bool
	recorded  bool
}

func (r *ModelFailureRecorder) note(err error) {
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		// 取消与单次调用的超时由执行器自己判定（cancelled / model_timeout），不是模型给出的失败。
		return
	}
	classify := r.classify
	if classify == nil {
		classify = llm.ClassifyRetry
	}
	retryable := classify(err).Retryable
	var incomplete llm.IncompleteStream
	if errors.As(err, &incomplete) {
		retryable = true
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.category, r.errorType, r.retry, r.recorded = modelFailureCategory(err), errorTypeName(err), retryable, true
}

// errorTypeName 与 agent 包记进 Record.ErrorType 的写法相同：类型名，不带包名与指针。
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

func (r *ModelFailureRecorder) reset() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.category, r.errorType, r.retry, r.recorded = "", "", false, false
}

// Last 返回最近一次记下的失败（类别、错误的类型名、是否瞬时）；没有时 ok 为 false。
func (r *ModelFailureRecorder) Last() (category, errorType string, transient, ok bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.category, r.errorType, r.retry, r.recorded
}

// modelFailureCategory 是 Swift 的 TransientFailure.failureCategory 的对应物：固定的短代码，不含内容。
// 与 host/internal/llm/internal/clienttest.Category 的换算相同（那个包不能从这里导入），另加 incomplete_stream
// （NativeLoopExecutor.swift:210）。
func modelFailureCategory(err error) string {
	var incomplete llm.IncompleteStream
	if errors.As(err, &incomplete) {
		return "incomplete_stream"
	}
	var call *llm.CallError
	if !errors.As(err, &call) {
		return "other"
	}
	switch call.Kind {
	case llm.KindStreamInterrupted:
		return "network"
	case llm.KindServer:
		return "server_" + strconv.Itoa(call.StatusCode)
	case llm.KindUsageLimit:
		return "plan_usage_limit"
	default:
		return string(call.Kind)
	}
}

// failureObservingModel 把模型的失败交给 ModelFailureRecorder，其余原样转发。
type failureObservingModel struct {
	llm.Model
	recorder *ModelFailureRecorder
}

func (m *failureObservingModel) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		for event, err := range m.Model.Stream(ctx, request) {
			if err != nil {
				m.recorder.note(err)
			}
			if !yield(event, err) {
				return
			}
		}
	}
}

// modelFailureOf 给出一次运行因模型调用失败而结束时的类别与是否瞬时；不是因此结束、或不知道时 transient 为 nil。
// 对应 AgentRunHost 里 endedByModelFailure 的条件（AgentRunHost.swift:381-382、522-524）。
func modelFailureOf(record agent.Record, recorder *ModelFailureRecorder) (category string, transient *bool) {
	if record.Status != agent.StatusFailed {
		return "", nil
	}
	switch record.Failure {
	case agent.FailureModelTimeout:
		yes := true
		return "timeout", &yes
	case agent.FailureModelError:
		if record.ErrorType == "IncompleteStream" {
			// 流没有给出错误就关闭了：执行器自己造出 IncompleteStream，模型那边没有错误可记（NativeLoopExecutor.swift:210）。
			yes := true
			return "incomplete_stream", &yes
		}
		if recorder == nil {
			return "", nil
		}
		// 只认与运行记录里的错误类型一致的那一次：记下的是让运行结束的失败，而不是之前某次已经重试成功的失败。
		if category, errorType, retryable, ok := recorder.Last(); ok && errorType == record.ErrorType {
			return category, &retryable
		}
	}
	return "", nil
}

// MARK: 云端引擎的授权

// DesiredCloudEnginePrincipal 给出应当持有引擎授权的主体名；ok 为 false 表示不应有任何云端引擎授权。
// 对应 CloudEngineGrant.desiredPrincipal（MemoryGenerationScheduler.swift:384-390）。
//
// 云端引擎的授权记录（ADR-0015：用户的选择即授权）只有同时满足下面三条时才存在：记忆生成已开启；
// 用户为记忆整理选的是这个云端模型；用户在设置里对**这一个**模型确认过发送范围（换了模型要重新确认）。
// 其余情况撤销已有的引擎授权——包括之前确认过、后来换掉的那个。本机引擎不需要授权记录。
// principalName、confirmedPrincipal 为空对应 Swift 的 nil。
func DesiredCloudEnginePrincipal(
	generationEnabled, engineSendsDataOffDevice bool, principalName, confirmedPrincipal string,
) (name string, ok bool) {
	if !generationEnabled || !engineSendsDataOffDevice || principalName == "" || principalName != confirmedPrincipal {
		return "", false
	}
	return principalName, true
}

// SyncCloudEngineGrant 让存储里的引擎授权与 desired 一致：写下（或刷新图像开关）desired 的授权，撤销其他云端引擎的授权。
// desired 为空表示不应有任何云端引擎授权。返回撤销的主体名。
// 助手不借用引擎授权（它是下游主体 assistant），这里只有记忆生成引擎。
// 对应 CloudEngineGrant.sync（MemoryGenerationScheduler.swift:395-406）。
//
// Swift 在设置变化时由 AppModel.syncMemoryGeneration 调用；Host 里由处理设置变更的代码调用（设置在 Client 改、
// 授权表在 Host，见审计 H.2）。
func SyncCloudEngineGrant(ctx context.Context, database *store.Store, desired string, allowsImages bool, now time.Time) ([]string, error) {
	prefix := domain.CloudEngine("").Identifier()
	engineScope := domain.ScopeEngine.StorageValue()
	grants, err := database.Grants(ctx)
	if err != nil {
		return nil, err
	}
	var revoked []string
	for _, grant := range grants {
		if grant.Scope != engineScope || !strings.HasPrefix(grant.Principal, prefix) {
			continue
		}
		name := strings.TrimPrefix(grant.Principal, prefix)
		if desired != "" && name == desired {
			continue
		}
		if err := database.RevokeCloudEngine(ctx, name); err != nil {
			return revoked, err
		}
		revoked = append(revoked, name)
	}
	if desired != "" {
		if err := database.AuthorizeCloudEngine(ctx, desired, allowsImages, now); err != nil {
			return revoked, err
		}
	}
	return revoked, nil
}
