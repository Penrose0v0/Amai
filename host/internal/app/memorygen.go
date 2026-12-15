package app

import (
	"context"
	"errors"
	"log/slog"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/privacy"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 记忆生成的接线点。记忆生成（memorygen）在另一个任务里移植，还没有合入；这里先定下 Host 与它之间的最小接口，
// 默认装一个空实现：记忆生成"没有在运行"，人物识别不可用（PeopleService.IdentifyPeople 返回 UNIMPLEMENTED），
// 感知数据照常保存——与"模型不可用时感知数据照常保存"的原则一致。合入之后由 Config.MemoryGeneration 给出工厂即可。

// RuntimeHints 是"运行时提示"（docs/host-client-architecture.md §5.5 的资源避让）：同机时 Host 据此推迟记忆生成。
// Host 部署在独立机器上时这些提示没有意义，保持零值。
type RuntimeHints struct {
	// AssistantActive：用户正在与助手交互（有一轮正在进行）。Host 的助手 RPC 在每一轮开始与结束时更新它。
	AssistantActive bool
	// LowPower：同机的 Client 报告设备在电池供电或低电量模式。契约里还没有上报它的 RPC，现在总是 false。
	LowPower bool
	// UpdatedAt：最近一次更新的时刻。
	UpdatedAt time.Time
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
	// SetRuntimeHints 更新运行时提示。必须尽快返回（在请求的 goroutine 里调用）。
	SetRuntimeHints(hints RuntimeHints)
	// SettingsChanged 在 Host 的设置保存之后调用（记忆模型、记忆语言、主时区、开关可能变了）。必须尽快返回。
	SettingsChanged(snapshot store.SettingsSnapshot)
}

// MemoryGenerationDeps 是 Host 交给记忆生成的依赖。
type MemoryGenerationDeps struct {
	Store *store.Store
	// Privacy 是 Host 里唯一的按需分类服务。
	Privacy *privacy.Service
	Secrets secrets.Store
	// Inference 是本地推理服务的客户端；没有配置时为 nil。
	Inference *inference.Client
	// SelectModel 按当前设置里的记忆模型配置选出模型来源（还没有包外发闸门：原生循环的模型一律用 llm.NewGatedModel 包装）。
	SelectModel func(ctx context.Context, priority inference.Priority) (modelconfig.Selection, store.SettingsSnapshot, error)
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

// noMemoryGeneration 是空实现。
type noMemoryGeneration struct{}

func (noMemoryGeneration) Start(context.Context) error { return nil }
func (noMemoryGeneration) Stop(context.Context) error  { return nil }
func (noMemoryGeneration) Running() bool               { return false }
func (noMemoryGeneration) IdentifyPeople(context.Context) (amaiv1.IdentifyPeopleResult, error) {
	return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_UNSPECIFIED, ErrMemoryGenerationUnavailable
}
func (noMemoryGeneration) SetRuntimeHints(RuntimeHints)           {}
func (noMemoryGeneration) SettingsChanged(store.SettingsSnapshot) {}
