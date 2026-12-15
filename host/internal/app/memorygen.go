package app

import (
	"context"
	"errors"
	"log/slog"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/privacy"
	"github.com/Penrose0v0/Amai/host/internal/query"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 记忆生成的接线点：Host 与记忆生成之间的最小接口。缺省的实现是 memorygen_adapter.go 里的 DefaultMemoryGeneration
// （memorygen.Scheduler）；Config.MemoryGeneration 可以换成别的工厂（测试、诊断），NoMemoryGeneration 是空实现：
// 记忆生成"没有在运行"，人物识别不可用（PeopleService.IdentifyPeople 返回 UNIMPLEMENTED），感知数据照常保存——
// 与"模型不可用时感知数据照常保存"的原则一致。

// RuntimeHints 是同机的 Client 上报的"运行时提示"（docs/host-client-architecture.md §5.7 的同机资源避让，
// SessionService.ReportRuntimeHints）：Host 据此推迟记忆生成。两项各自可以未知（nil，不据此推迟）。
// Host 部署在独立机器上时没有人上报，按没有提示处理。Host 自己的助手正在回答的信号另走 AssistantTurn。
type RuntimeHints struct {
	// HeavyWorkAllowed：设备的电源是否允许现在做重活（performance、balanced 为 true；saver、paused 为 false）。
	HeavyWorkAllowed *bool
	// AssistantActive：用户是否正在与助手交互（Client 一侧看到的）。
	AssistantActive *bool
	// ReceivedAt：Host 收到提示的时刻（Host 的时钟）。
	ReceivedAt time.Time
}

// MemoryGenerationTick 是立即运行一次（管理端点）的结局。只有种类、状态与数量，不含内容。
type MemoryGenerationTick struct {
	// Kind：memorygen.TickKind（idle、deferred、backingOff、agentRun、fallback、nothingToDescribe、failed），
	// 或 disabled（设置里关闭了记忆生成，没有运行）。
	Kind string `json:"kind"`
	// Mode：incremental | day_close（跑了一段时）。
	Mode string `json:"mode,omitempty"`
	// Status：Agent 运行的状态名（completed、incomplete、failed……）。
	Status string `json:"status,omitempty"`
	// Advanced：做完了——游标推进了，或补做覆盖的范围移除了。
	Advanced bool `json:"advanced"`
	// Regeneration：这一次处理的是待补做的范围（晚到的数据）。
	Regeneration bool `json:"regeneration"`
	// PendingRegenerations：运行之后还待补做的范围数。
	PendingRegenerations int `json:"pending_regenerations"`
}

// MemoryGeneration 是 Host 对记忆生成的全部要求。实现必须可以并发调用。
type MemoryGeneration interface {
	// Start 启动调度器（周期的增量运行、待补做范围的重跑）。在 jobs 启动之后、Host 开始服务之后调用一次。
	// 中断的运行已经由 Host 在调用它之前收尾（store.CloseInterruptedRuns）。
	Start(ctx context.Context) error
	// Stop 停止调度器并等进行中的运行结束（或被取消），到 ctx 的期限为止。关闭时最先调用。
	Stop(ctx context.Context) error
	// Running 报告此刻是否有一次运行在进行（StatusService.GetStatus 的 memory_generation.running）。
	Running() bool
	// IdentifyPeople 是 PeopleService.IdentifyPeople 的实现。
	IdentifyPeople(ctx context.Context) (amaiv1.IdentifyPeopleResult, error)
	// SetRuntimeHints 记下同机 Client 上报的运行时提示。必须尽快返回（在请求的 goroutine 里调用）。
	SetRuntimeHints(hints RuntimeHints)
	// AssistantTurn 在 Host 的助手一轮回答开始（true）与结束（false）时调用：用户正在用助手时推迟重活。
	// 不依赖 Client 上报。必须尽快返回。
	AssistantTurn(active bool)
	// SettingsChanged 在 Host 的设置保存之后调用（记忆模型、记忆语言、主时区、开关可能变了）。必须尽快返回。
	SettingsChanged(snapshot store.SettingsSnapshot)
	// RunNow 立即查看一次：该跑就跑一段（与定时运行互斥），返回结局。管理端点用（诊断、测试）。
	RunNow(ctx context.Context) (MemoryGenerationTick, error)
}

// memoryGenerationReporter 是可选的接口：能报告引擎可用性与运行计数的实现（StatusService.GetStatus）。
type memoryGenerationReporter interface {
	Report(ctx context.Context) (query.GenerationReport, bool)
}

// claudeWorkDirectory 是数据目录里运行 `claude` 检测命令的目录。
const claudeWorkDirectory = "claude-cli"

// MemoryGenerationDeps 是 Host 交给记忆生成的依赖。
type MemoryGenerationDeps struct {
	Store *store.Store
	// Privacy 是 Host 里唯一的按需分类服务。
	Privacy *privacy.Service
	// ClassifierAvailability 是 Privacy 用的同一个 Resolver：每次运行前据此判断这次要不要做读后分类。
	ClassifierAvailability privacy.Resolver
	Secrets                secrets.Store
	// ChatGPT 是 Host 里唯一的 ChatGPT 会话；为 nil 时 ChatGPT 订阅不可用。
	ChatGPT *chatgptplan.Session
	// Inference 是本地推理服务的客户端；没有配置时为 nil。
	Inference *inference.Client
	// StartedAt 是本进程启动的时刻（之前开始的、停在 running 的运行已经收尾）。
	StartedAt time.Time
	Logger    *slog.Logger
	Now       func() time.Time
}

// MemoryGenerationFactory 构造记忆生成。返回错误时 Host 拒绝启动（配置错误应当被看见），
// 模型不可用不是错误（运行时按"模型不可用"处理）。
type MemoryGenerationFactory func(deps MemoryGenerationDeps) (MemoryGeneration, error)

// ErrMemoryGenerationUnavailable：这个 Host 没有装记忆生成。
var ErrMemoryGenerationUnavailable = errors.New("app: memory generation is not available in this build")

// NoMemoryGeneration 是空实现的工厂：不生成记忆（测试与诊断用）。
func NoMemoryGeneration(MemoryGenerationDeps) (MemoryGeneration, error) {
	return noMemoryGeneration{}, nil
}

// noMemoryGeneration 是空实现。
type noMemoryGeneration struct{}

func (noMemoryGeneration) Start(context.Context) error { return nil }
func (noMemoryGeneration) Stop(context.Context) error  { return nil }
func (noMemoryGeneration) Running() bool               { return false }
func (noMemoryGeneration) IdentifyPeople(context.Context) (amaiv1.IdentifyPeopleResult, error) {
	return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_UNSPECIFIED, ErrMemoryGenerationUnavailable
}
func (noMemoryGeneration) SetRuntimeHints(RuntimeHints)           {}
func (noMemoryGeneration) AssistantTurn(bool)                     {}
func (noMemoryGeneration) SettingsChanged(store.SettingsSnapshot) {}
func (noMemoryGeneration) RunNow(context.Context) (MemoryGenerationTick, error) {
	return MemoryGenerationTick{}, ErrMemoryGenerationUnavailable
}
