package memorygen

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 四条游标的名字（MemoryGenerationScheduler.swift:119-122）。Agent 与兜底时间线的游标分开：
// 兜底时间线写过的时段，之后有了模型仍会被 Agent 处理（它的运行会清掉被正式活动覆盖的占位）。
const (
	// IncrementalCursor 也是存储层判断"晚到的数据"所用的游标（store.MemoryGenerationCursor）。
	IncrementalCursor         = store.MemoryGenerationCursor
	DayCloseCursor            = "memory-generation.day-close"
	FallbackIncrementalCursor = "memory-generation.fallback.incremental"
	FallbackDayCloseCursor    = "memory-generation.fallback.day-close"
)

// TaskRequest 是调度器要跑的一次运行：范围、执行器，以及这次运行现取的语言、时区与配置。
type TaskRequest struct {
	Run      Run
	Executor toolloop.Executor
	// ModelFailures 是引擎带的模型失败记录（Engine.ModelFailures），可以为 nil。
	ModelFailures *ModelFailureRecorder
	Language      Language
	Location      *time.Location
	Config        TaskConfig
}

// RunTaskFunc 跑一次记忆生成运行。默认是 Task.Run；测试里换成假的。约定与 Task.Run 相同：
// 结束状态都在返回的 Outcome 里，取消 ctx 时以 cancelled 结束并照常返回；只有存储层出错时才返回错误。
type RunTaskFunc func(ctx context.Context, request TaskRequest) (Outcome, error)

// SchedulerDependencies 对应 MemoryGenerationScheduler.Dependencies（MemoryGenerationScheduler.swift:28-62）。
// 带"现取"字样的函数每次运行前调用一次：设置改了（换模型、确认发送范围、换语言、换时区）之后下一次运行就用新的。
type SchedulerDependencies struct {
	Store *store.Store
	// Language 现取记忆语言；nil 按 DefaultLanguage。
	Language func(ctx context.Context) Language
	// Location 现取"一天"的时区：Hub 设置里的主时区。nil、或返回 nil 时按 time.Local（Hub 进程的本地时区）。
	//
	// Swift 怎样：Dependencies.timeZone 默认 TimeZone.current，App 没有显式传入（审计 J.3 第 12 条），
	// 所以"一天"跟着进程所在的时区走，而且在调度器创建时就定下了。
	// Go 怎样：由 Hub 的设置给出，每次计划前现取；规划、Task（写入的归日、工具里的本地时间）与兜底时间线都用同一个。
	// 差别：单机、不改设置时行为相同（默认就是进程的本地时区）；采集设备与 Hub 不在同一个时区时，
	// "一天"按设置的主时区划分，不随任何一台设备变化。
	Location func() *time.Location
	// Engine 现取引擎。装配代码通常是 EngineFactory.Engine（按模型配置造出执行器，再检查云端引擎是否已确认）。
	// nil 时按 FallbackEngine("no engine")。
	Engine func(ctx context.Context) Engine
	// ShouldRun 报告现在能不能做重活；nil 按允许。通常是 HeavyWorkGate.Allowed（见 scheduler_gate.go）。
	// 只限制要调用模型的定时运行：兜底时间线、空白段只写规则占位、用户发起的"识别人物"不受它限制。
	ShouldRun func(ctx context.Context) bool
	// IngestedUntil 给出感知数据已经完整入库到的时刻（入库水位）；nil 时按各设备发件流的确认状态计算
	// （StoreIngestWatermark，等待上限是 SchedulerOptions.OfflineDeviceWait，见 scheduler_watermark.go）。
	IngestedUntil func(ctx context.Context, now time.Time) (time.Time, error)
	// Now 是墙钟；nil 按 time.Now。
	Now func() time.Time
	// ReadClassification 现取"运行中读到的未分类感知数据怎样做 L0–L3 分类"（ADR-0015，2026-11-28：只分类实际读到的，
	// 不预先分类整段时间）。函数为 nil、或返回 nil 表示这次不自动分类。失败不影响运行：引擎本来就能读未分类的内容，
	// 没分好的只是暂时不对下游开放。兜底时间线不调用它。
	ReadClassification func(ctx context.Context) *ReadClassification
	// SystemSleepTime 返回系统累计睡了多久。只比较两次读数的差：上一次查看之后、或一次运行期间，系统睡过没有。
	// nil 时用 NewSleepMeter().Asleep（见 scheduler_sleep.go）。
	SystemSleepTime func() time.Duration
	// RunTask 跑一次运行；nil 时用 Task.Run。
	RunTask RunTaskFunc
	// Background 是读后分类请求的生命周期（通常是 Hub 的生命周期），交给 Task；nil 按 context.Background()。
	Background context.Context
	// Logger：nil 按 slog.Default()。只记结构信息。
	Logger *slog.Logger
}

// SchedulerOptions 对应 MemoryGenerationScheduler.Options（MemoryGenerationScheduler.swift:64-77），
// 加上 Go 侧新增的几项（一批的大小、等待上限、晚到数据的补做）。**用 DefaultSchedulerOptions 取默认值，再按需改字段**（零值不是默认值）。
type SchedulerOptions struct {
	// Interval：没有要跑的时多久再看一次。
	Interval time.Duration
	// BacklogDelay：刚跑完一段之后多久再看（积压时紧接着看下一段，每段都有自己的预算）。
	BacklogDelay time.Duration
	// FailureBackoff：运行失败（非正常结束）之后多久内不再调用引擎。
	FailureBackoff time.Duration
	// SleepTolerance：两次读数之间系统睡了至少这么久才算"睡过"；两次读时钟之间的抖动远小于它。
	SleepTolerance time.Duration
	// InitialBackfill：第一次运行（没有游标）时往回处理多久，不回头处理全部历史。
	InitialBackfill time.Duration
	// MaxIncrementalContents：一次增量运行最多覆盖多少份不同的内容（识别出的文字与辅助功能读到的各算一份），
	// 到了就在那一刻切断，剩下的留给下一次；不为正时不限。见 scheduler_batch.go。
	MaxIncrementalContents int
	// MinIncrementalSpan：按内容多少切、或者超限之后减半时，一次至少覆盖多长时间。
	MinIncrementalSpan time.Duration
	Planner            PlannerConfig
	Task               TaskConfig

	// OfflineDeviceWait：入库水位最多为一台设备等多久（见 scheduler_watermark.go）。不为正时用 DefaultOfflineDeviceWait。
	OfflineDeviceWait time.Duration

	// ProvisionalLateDataRegeneration：**临时行为，等补做算法定稿。**
	//
	// 晚到的数据（批次时间早于增量游标，ADR-0021 第 7 条）由存储层记入待补做。补做运行"如何结合已有的活动与记忆"
	// 的算法尚未定稿。在定稿之前，开启这一项时调度器把待补做的范围**按现有的增量 / 日终运行方式重新运行**
	// （同样的提示词、工具与写入规则，没有任何新的规则），范围只在覆盖它的运行成功之后移除；
	// 关闭时待补做的范围只累积、对外可见（Scheduler.PendingRegenerations），不运行。默认开启。
	// 细节见 scheduler_regen.go。
	ProvisionalLateDataRegeneration bool
}

// DefaultSchedulerOptions 给出默认值：与 Swift 逐值相同（间隔 120 秒、刚跑完 1 秒、失败退避 30 分钟、
// 睡眠容差 1 秒、初次回填 24 小时）；一批最多 200 份内容、切小时至少 2 分钟，等待上限 10 分钟，晚到数据的临时补做开启。
func DefaultSchedulerOptions() SchedulerOptions {
	return SchedulerOptions{
		Interval:                        120 * time.Second,
		BacklogDelay:                    time.Second,
		FailureBackoff:                  30 * time.Minute,
		SleepTolerance:                  time.Second,
		InitialBackfill:                 24 * time.Hour,
		MaxIncrementalContents:          200,
		MinIncrementalSpan:              2 * time.Minute,
		Planner:                         DefaultPlannerConfig(),
		Task:                            DefaultTaskConfig(),
		OfflineDeviceWait:               DefaultOfflineDeviceWait,
		ProvisionalLateDataRegeneration: true,
	}
}

// TickKind 是一次 RunOnce 的结局的种类。
type TickKind string

const (
	// 没有到该跑的时候（数据不够、还没稳定、已入库的都处理完了）。
	TickIdle TickKind = "idle"
	// 该跑了，但现在不允许做重活（或系统刚睡过、另一次运行正在进行）。
	TickDeferred TickKind = "deferred"
	// 上次失败后的退避期内。
	TickBackingOff TickKind = "backingOff"
	// 跑了一次 Agent。
	TickAgentRun TickKind = "agentRun"
	// 写了兜底时间线（或跳过了兜底时间线不需要的日终）。
	TickFallback TickKind = "fallback"
	// 这段时间没有采到任何内容（暂停、只有被隐私策略跳过的采集）：没有调用模型，只由规则写下空白时段，游标推进。
	TickNothingToDescribe TickKind = "nothingToDescribe"
	// 存储出错（读游标、写运行记录）。
	TickFailed TickKind = "failed"
)

// Tick 是一次 RunOnce 的结局。只有数量与状态，不含内容。对应 MemoryGenerationScheduler.Tick
// （MemoryGenerationScheduler.swift:80-95）：Swift 的带关联值的枚举在这里是一个可比较的结构，用不到的字段是零值。
type Tick struct {
	Kind TickKind
	// Mode：agentRun、fallback、nothingToDescribe。
	Mode Mode
	// Status：agentRun 的状态名（Outcome.StatusLabel）。
	Status string
	// Advanced：agentRun 做完了——游标推进了；补做运行则是它覆盖的待补做范围移除了。
	Advanced bool
	// Until：backingOff 的结束时刻（UTC）。
	Until time.Time
	// ErrorType：failed 的错误类型名。
	ErrorType string
	// Regeneration：这一次处理的是待补做的范围（晚到的数据），不是游标之后的新数据。Swift 没有这种运行。
	Regeneration bool
}

// SchedulerStatus 对应 MemoryGenerationScheduler.Status（MemoryGenerationScheduler.swift:107-117）。
type SchedulerStatus struct {
	LastTick  *Tick
	LastRunAt *time.Time
	// ConsecutiveFailures、LastFailureKind、BackoffUntil 来自数据库里的退避状态（见 scheduler_backoff.go），
	// 进程重启后在第一次查看时恢复。运行成功后清空。
	ConsecutiveFailures int
	LastFailureKind     FailureKind
	BackoffUntil        *time.Time
	AgentRuns           int
	FallbackRuns        int
	// PendingRegenerations 是上一次查看时待补做的范围数（含"重新做日终"的行）。
	PendingRegenerations int
}

// PeopleKind 是一次"识别人物"的结局的种类。
type PeopleKind string

const (
	// 运行结束。Completed 为 false 表示中途停下（超限、超时、取消、失败）：已经写下的关联保留，可以再运行一次继续。
	PeopleFinished PeopleKind = "finished"
	// 另一次记忆生成运行正在进行，稍后再试。
	PeopleBusy PeopleKind = "busy"
	// 没有可用的模型（未开启、未安装、未确认云端发送范围）。
	PeopleUnavailable PeopleKind = "unavailable"
	PeopleFailed      PeopleKind = "failed"
)

// PeopleIdentification 是一次"识别人物"运行的结局。只有状态与数量，不含内容。
// 对应 MemoryGenerationScheduler.PeopleIdentification（MemoryGenerationScheduler.swift:189-197）。
type PeopleIdentification struct {
	Kind PeopleKind
	// finished：
	Completed bool
	Status    string
	Accepted  int
	Rejected  int
	// unavailable 的原因。
	Reason string
	// failed 的错误类型名。
	ErrorType string
}

// Scheduler 是记忆生成的定时运行（ADR-0013）：按 Planner 决定何时跑增量、何时跑日终，游标存在主数据库。
// 对应 MemoryGenerationScheduler（MemoryGenerationScheduler.swift:20-375）。
//
//   - 有引擎时跑 Task；没有可用的模型时跑无模型的兜底时间线（FallbackTimeline）。两者的游标分开。
//   - 只有 Outcome.AdvancesCursor（模型自己正常结束，并且确实做完了）时推进游标；其他结局下次得到同一段时间，
//     失败后按 FailureBackoff 退避，不反复调用一个出错的引擎。
//   - 能否做重活由 ShouldRun 给出。兜底时间线不调用模型、很便宜，不受它限制。
//   - 系统睡眠：上一次查看之后系统睡过，这一次就不启动运行；运行期间系统睡过而没有做完的，不算引擎的失败。
//   - 第一次运行（没有游标）时从 InitialBackfill 之前开始。
//   - 取消 = Stop：进行中的运行以 cancelled 结束并写完运行记录，游标不动。
//
// 这里只调度，不读任何内容：读内容的是那次运行，它带着执行器决定的访问主体。
//
// 判断顺序与 Swift 的 plan() 逐步一致（审计 A.2 的 1–11 步），只有下面几处按 Hub–Node 架构重新设计，
// 各自的说明在对应的文件里：入库水位（scheduler_watermark.go）、晚到的数据（scheduler_regen.go）、
// 能否做重活（scheduler_gate.go）、系统睡眠的检测（scheduler_sleep.go）、"一天"的时区（SchedulerDependencies.Location）、
// 失败退避的持久化（scheduler_backoff.go）、一批的大小（scheduler_batch.go）、运行的互斥（下面的 busy）。
//
// # 互斥
//
// Swift 怎样：actor 的 agentBusy。定时运行与用户发起的"识别人物"不同时进行；actor 在等待执行器时可以重入，
// 所以要一个显式的标志。
// Go 怎样：同一把进程内的互斥（busy）。同一时间只有一次 Agent 运行——定时的增量 / 日终、补做，或"识别人物"；
// 后来的一方不排队：定时运行这一次推迟（deferred），"识别人物"返回 busy。另外 RunOnce 之间也互斥（planning），
// 两个并发的 RunOnce 不会对同一段时间各跑一遍。
// 前提：**Hub 是唯一打开主数据库的进程，并且只创建一个 Scheduler**。不需要跨进程的锁或持久的队列。
//
// 全部方法可以并发调用。
type Scheduler struct {
	deps    SchedulerDependencies
	options SchedulerOptions
	// created：调度器创建的时刻。此刻之前开始的运行都属于上一次进程（CloseInterruptedRuns）。
	created time.Time

	// planning 让 RunOnce 一次只有一个在进行。
	planning sync.Mutex

	mu     sync.Mutex
	status SchedulerStatus
	// busy：有一次 Agent 运行正在进行（定时的，或用户发起的"识别人物"）。
	busy bool
	// sleepSeen：上一次查看时系统累计睡了多久。这一次的读数比它大，说明两次查看之间系统睡过——多半是刚醒，
	// 也可能只是后台唤醒的几秒。
	sleepSeen *time.Duration
	// lastLogged：上一次记进日志的决策（只在决策的种类变化时记一条，免得每两分钟一条）。
	lastLogged string
	// lastInputs：这一次 plan 看到的时间（游标、已入库到、最早的数据），决策为 idle 时记进日志。只有时间，没有内容。
	lastInputs string
	// volatileBackoffUntil：退避状态没能写进数据库时的内存兜底（见 scheduler_backoff.go）。
	volatileBackoffUntil *time.Time
	// closedInterrupted：上一次进程留下的运行已经收尾过。
	closedInterrupted bool
	cancel            context.CancelFunc
	done              chan struct{}

	sleepTime func() time.Duration
}

// NewScheduler 创建调度器。不启动任何东西：调用 Start 开始定时运行，或直接调用 RunOnce。
func NewScheduler(dependencies SchedulerDependencies, options SchedulerOptions) *Scheduler {
	s := &Scheduler{deps: dependencies, options: options}
	s.created = s.now()
	s.sleepTime = dependencies.SystemSleepTime
	if s.sleepTime == nil {
		s.sleepTime = NewSleepMeter().Asleep
	}
	return s
}

func (s *Scheduler) now() time.Time {
	if s.deps.Now != nil {
		return s.deps.Now()
	}
	return time.Now()
}

func (s *Scheduler) logger() *slog.Logger {
	if s.deps.Logger != nil {
		return s.deps.Logger
	}
	return slog.Default()
}

func (s *Scheduler) location() *time.Location {
	if s.deps.Location != nil {
		if location := s.deps.Location(); location != nil {
			return location
		}
	}
	return time.Local
}

func (s *Scheduler) language(ctx context.Context) Language {
	if s.deps.Language != nil {
		return s.deps.Language(ctx)
	}
	return DefaultLanguage
}

func (s *Scheduler) engine(ctx context.Context) Engine {
	if s.deps.Engine != nil {
		return s.deps.Engine(ctx)
	}
	return FallbackEngine("no engine")
}

func (s *Scheduler) taskConfig(ctx context.Context) TaskConfig {
	config := s.options.Task
	config.ReadClassification = nil
	if s.deps.ReadClassification != nil {
		config.ReadClassification = s.deps.ReadClassification(ctx)
	}
	return config
}

func (s *Scheduler) runTask(ctx context.Context, request TaskRequest) (Outcome, error) {
	if s.deps.RunTask != nil {
		return s.deps.RunTask(ctx, request)
	}
	return Task{
		Store: s.deps.Store, Executor: request.Executor, ModelFailures: request.ModelFailures,
		Language: request.Language, Location: request.Location, Config: request.Config,
		Background: s.deps.Background, Now: s.deps.Now, Logger: s.deps.Logger,
	}.Run(ctx, request.Run, nil)
}

func (s *Scheduler) timeline(ctx context.Context, location *time.Location) FallbackTimeline {
	return FallbackTimeline{
		Store: s.deps.Store, Language: s.language(ctx), Location: location, Now: s.deps.Now,
	}
}

// Status 返回最近一次运行的状态。
func (s *Scheduler) Status() SchedulerStatus {
	s.mu.Lock()
	defer s.mu.Unlock()
	status := s.status
	if status.LastTick != nil {
		tick := *status.LastTick
		status.LastTick = &tick
	}
	return status
}

// PendingRegenerations 返回当前待补做的时间范围（晚到的数据，以及要重新做日终的日子），按开始时间。
// 只有设备标识、时间与原因。补做关闭时范围只累积，界面经它如实显示。
func (s *Scheduler) PendingRegenerations(ctx context.Context) ([]store.PendingRegeneration, error) {
	return s.deps.Store.PendingRegenerations(ctx)
}

// Start 开始定时运行；已经在运行时什么都不做。ctx 是调度器的生命周期（通常是 Hub 的）：它被取消等同于 Stop。
//
// 开始之前先把上一次进程留下的、停在 running 的运行记录收尾（Swift 在 AppModel.swift:444-453 里做）：
// 重跑由游标保证，这里只是让运行记录不再停在 running。每个 Scheduler 只做一次。
func (s *Scheduler) Start(ctx context.Context) {
	s.mu.Lock()
	if s.cancel != nil {
		s.mu.Unlock()
		return
	}
	loop, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	s.cancel, s.done = cancel, done
	s.mu.Unlock()

	go func() {
		defer func() {
			cancel()
			s.mu.Lock()
			if s.done == done {
				s.cancel, s.done = nil, nil
			}
			s.mu.Unlock()
			close(done)
		}()
		s.closeInterruptedRuns(loop)
		for loop.Err() == nil {
			tick := s.RunOnce(loop)
			// 刚跑完一段：积压时紧接着看下一段（每段都有自己的预算）；否则按间隔再看。
			ran := tick.Kind == TickFallback || tick.Kind == TickNothingToDescribe || (tick.Kind == TickAgentRun && tick.Advanced)
			delay := s.options.Interval
			if delay <= 0 {
				delay = 120 * time.Second
			}
			if ran {
				delay = s.options.BacklogDelay
			}
			timer := time.NewTimer(delay)
			select {
			case <-loop.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
		}
	}()
}

// Stop 停止定时运行，并等它结束。进行中的定时运行被取消（执行器以 cancelled 结束、运行记录照常写完），游标不动。
// 用户发起的"识别人物"不由它取消：那次调用带着调用方自己的 ctx。停止之后可以再次 Start。
func (s *Scheduler) Stop() {
	s.mu.Lock()
	cancel, done := s.cancel, s.done
	s.cancel, s.done = nil, nil
	s.mu.Unlock()
	if cancel == nil {
		return
	}
	cancel()
	<-done
}

func (s *Scheduler) closeInterruptedRuns(ctx context.Context) {
	s.mu.Lock()
	closed := s.closedInterrupted
	s.mu.Unlock()
	if closed {
		return
	}
	count, err := s.deps.Store.CloseInterruptedRuns(ctx, s.created, s.now())
	if err != nil {
		s.logger().Error("could not close interrupted runs", "error", fmt.Sprintf("%T", err))
		return
	}
	s.mu.Lock()
	s.closedInterrupted = true
	s.mu.Unlock()
	if count > 0 {
		s.logger().Info("closed interrupted generation runs", "count", count)
	}
}

// RunOnce 查看一次：该跑就跑一段，返回结局。对应 runOnce（MemoryGenerationScheduler.swift:170-184）。
func (s *Scheduler) RunOnce(ctx context.Context) Tick {
	s.planning.Lock()
	defer s.planning.Unlock()
	tick, err := s.plan(ctx)
	if err != nil {
		if ctx.Err() != nil || errors.Is(err, context.Canceled) {
			tick = Tick{Kind: TickIdle}
		} else {
			tick = Tick{Kind: TickFailed, ErrorType: fmt.Sprintf("%T", err)}
			s.logger().Error("memory generation schedule failed", "error", tick.ErrorType)
		}
	}
	s.mu.Lock()
	recorded := tick
	s.status.LastTick = &recorded
	s.mu.Unlock()
	s.logDecision(tick)
	return tick
}

// logDecision 把调度决策写进日志：只在种类变化时写（MemoryGenerationScheduler.swift:236-249）。
func (s *Scheduler) logDecision(tick Tick) {
	kind := string(tick.Kind)
	s.mu.Lock()
	if kind == s.lastLogged {
		s.mu.Unlock()
		return
	}
	s.lastLogged = kind
	inputs := s.lastInputs
	s.mu.Unlock()
	if tick.Kind == TickIdle {
		s.logger().Info("schedule decision", "kind", kind, "inputs", inputs)
		return
	}
	s.logger().Info("schedule decision", "kind", kind)
}

// tryAcquire 取运行的互斥；已经有一次运行在进行时返回 false（不等待）。
func (s *Scheduler) tryAcquire() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.busy {
		return false
	}
	s.busy = true
	return true
}

func (s *Scheduler) release() {
	s.mu.Lock()
	s.busy = false
	s.mu.Unlock()
}

func (s *Scheduler) isBusy() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.busy
}

// Running 报告此刻是否有一次 Agent 运行在进行（定时的增量 / 日终、补做，或"识别人物"）。
// 兜底时间线与只写规则占位的空白段不调用模型，不算。给状态显示用。
func (s *Scheduler) Running() bool { return s.isBusy() }

func (s *Scheduler) noteRun(agentRun bool) {
	at := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	if agentRun {
		s.status.AgentRuns++
	} else {
		s.status.FallbackRuns++
	}
	s.status.LastRunAt = &at
}

// IdentifyPeople 把已有的长期记忆关联到人物档案（ADR-0016）。由用户在界面上发起，不在定时计划里，也不动任何游标。
// 对应 identifyPeople（MemoryGenerationScheduler.swift:199-233）。
//
// 用的是记忆生成的同一个引擎与同样的访问权限；没有引擎时不运行（兜底时间线与人物无关）。
// 用户明确要求的操作，不受"能否做重活"的限制，也不看退避与系统睡眠；但不与另一次 Agent 运行同时进行。
// 取消 ctx 时这次运行以 cancelled 结束（Completed 为 false）。
//
// 与 Swift 的一处差别：Swift 取了两次引擎（一次判断、一次取原因，审计 J.3 第 9 条），两次之间设置变了的话
// 返回的原因可能对不上；这里只取一次。
func (s *Scheduler) IdentifyPeople(ctx context.Context) PeopleIdentification {
	if s.isBusy() {
		return PeopleIdentification{Kind: PeopleBusy}
	}
	engine := s.engine(ctx)
	if engine.IsFallback() {
		return PeopleIdentification{Kind: PeopleUnavailable, Reason: engine.Reason}
	}
	if !s.tryAcquire() {
		return PeopleIdentification{Kind: PeopleBusy}
	}
	defer s.release()
	now := s.now()
	outcome, err := s.runTask(ctx, TaskRequest{
		Run: Run{Mode: ModePeople, Start: now, End: now}, Executor: engine.Executor, ModelFailures: engine.ModelFailures,
		Language: s.language(ctx), Location: s.location(), Config: s.taskConfig(ctx),
	})
	if err != nil {
		errorType := fmt.Sprintf("%T", err)
		s.logger().Error("people identification failed", "error", errorType)
		return PeopleIdentification{Kind: PeopleFailed, ErrorType: errorType}
	}
	s.noteRun(true)
	s.logger().Info("people identification run",
		"status", outcome.StatusLabel(), "steps", outcome.Result.Steps(),
		"accepted", outcome.WritesAccepted, "rejected", outcome.WritesRejected)
	return PeopleIdentification{
		Kind: PeopleFinished, Completed: outcome.IsComplete(), Status: outcome.StatusLabel(),
		Accepted: outcome.WritesAccepted, Rejected: outcome.WritesRejected,
	}
}

// plan 对应 plan()（MemoryGenerationScheduler.swift:251-374）。步骤的编号是审计 A.2 的编号。
func (s *Scheduler) plan(ctx context.Context) (Tick, error) {
	db := s.deps.Store
	log := s.logger()
	// 1. 取引擎。
	engine := s.engine(ctx)
	fallback := engine.IsFallback()
	// 2. 按引擎选游标。
	incrementalName, dayCloseName := IncrementalCursor, DayCloseCursor
	if fallback {
		incrementalName, dayCloseName = FallbackIncrementalCursor, FallbackDayCloseCursor
	}
	now := s.now()
	// 3. 系统累计睡眠时间：上一次查看之后睡了多久。第一次查看只记下读数。
	asleepTotal := s.sleepTime()
	s.mu.Lock()
	var sleptSinceLastLook time.Duration
	if s.sleepSeen != nil {
		sleptSinceLastLook = asleepTotal - *s.sleepSeen
	}
	s.sleepSeen = &asleepTotal
	s.mu.Unlock()
	// "一天"的时区每次计划前现取（重新设计，见 SchedulerDependencies.Location）。
	location := s.location()
	planner := Planner{Config: s.options.Planner, Location: location}

	// 4. 游标不存在时初始化：从回填范围的起点开始；那一天之前的日子视为已经做过日终（不回头整理全部历史）。
	incremental, err := db.Cursor(ctx, incrementalName)
	if err != nil {
		return Tick{}, err
	}
	dayClose, err := db.Cursor(ctx, dayCloseName)
	if err != nil {
		return Tick{}, err
	}
	if incremental == nil || dayClose == nil {
		start := now.Add(-s.options.InitialBackfill)
		if incremental == nil {
			if err := db.SetCursor(ctx, incrementalName, start, now); err != nil {
				return Tick{}, err
			}
			incremental = &start
		}
		if dayClose == nil {
			day := startOfDay(start, location)
			if err := db.SetCursor(ctx, dayCloseName, day, now); err != nil {
				return Tick{}, err
			}
			dayClose = &day
		}
	}
	// 5. 入库水位（重新设计，见 scheduler_watermark.go）。还在等事后识别的感知数据缺着文字：不越过它（与 Swift 相同）。
	ingested, err := s.ingestedUntil(ctx, now)
	if err != nil {
		return Tick{}, err
	}
	pendingRecognition, err := db.EarliestPendingDeferredRecognition(ctx)
	if err != nil {
		return Tick{}, err
	}
	if pendingRecognition != nil && pendingRecognition.Before(ingested) {
		ingested = *pendingRecognition
	}
	// 6. 两条游标之后的第一条数据。
	nextIncremental, err := db.FirstCaptureTime(ctx, *incremental)
	if err != nil {
		return Tick{}, err
	}
	nextDayClose, err := db.FirstCaptureTime(ctx, *dayClose)
	if err != nil {
		return Tick{}, err
	}
	s.mu.Lock()
	s.lastInputs = "incremental=" + stamp(incremental) + " ingested=" + stamp(&ingested) + " nextData=" + stamp(nextIncremental)
	s.mu.Unlock()
	// 7. 规划。
	run := planner.NextRun(now, incremental, dayClose, ingested, nextIncremental, nextDayClose)

	// 7a. 待补做的范围（重新设计，临时行为，见 scheduler_regen.go）。范围总是读出来，供状态显示；
	// 只有 Agent 引擎、并且开关开启时才安排补做。
	pending, err := db.PendingRegenerations(ctx)
	if err != nil {
		return Tick{}, err
	}
	s.mu.Lock()
	s.status.PendingRegenerations = len(pending)
	s.mu.Unlock()
	var regeneration *regenerationRun
	if !fallback && s.options.ProvisionalLateDataRegeneration {
		regeneration = chooseRegeneration(run, pending, now, *incremental, ingested, s.options.Planner, location)
		if regeneration != nil {
			run = &regeneration.run
		}
	}
	if run == nil {
		return Tick{Kind: TickIdle}, nil
	}
	// 7b. 内容多的时候分小批（重新设计，见 scheduler_batch.go）。run 指向 regeneration.run 时，补做的范围随之改小。
	if !fallback {
		if err := s.limitBatch(ctx, run); err != nil {
			return Tick{}, err
		}
	}
	cursor := incrementalName
	if run.Mode != ModeIncremental {
		cursor = dayCloseName
	}
	// 运行结束之后的记账不受取消影响：一次已经做完的运行，游标照常推进。
	durable := context.WithoutCancel(ctx)

	// 8. 没有可用的模型：兜底时间线。日终对兜底时间线没有意义：只推进游标。不受 ShouldRun 限制。
	if fallback {
		if run.Mode == ModeIncremental {
			report, err := s.timeline(ctx, location).Fill(ctx, run.Start, run.End, nil)
			if err != nil {
				return Tick{}, err
			}
			log.Info("fallback timeline", "reason", engine.Reason,
				"created", report.Created, "unchanged", report.Unchanged, "removed", report.Removed, "covered", report.Covered)
		}
		if err := db.SetCursor(durable, cursor, run.End, s.now()); err != nil {
			return Tick{}, err
		}
		s.noteRun(false)
		return Tick{Kind: TickFallback, Mode: run.Mode}, nil
	}

	// 9. Agent 引擎。先看退避（重新设计：状态在数据库里，见 scheduler_backoff.go）。
	backoff, err := s.loadBackoff(ctx)
	if err != nil {
		return Tick{}, err
	}
	if until := s.backingOffUntil(backoff, now); until != nil {
		return Tick{Kind: TickBackingOff, Until: *until, Regeneration: regeneration != nil}, nil
	}
	// 没有可描述的内容就不调用模型（2026-11-30：暂停的 7.5 小时里每 20 分钟一次空跑，每次约 2.2 万输入 token）。
	// 空白时段与一次正常完成的运行一样由规则写下。不调用模型，所以不受 ShouldRun 限制。
	recorded, err := db.HasRecordedContent(ctx, run.Start, run.End)
	if err != nil {
		return Tick{}, err
	}
	if !recorded {
		report, err := s.timeline(ctx, location).Fill(ctx, run.Start, run.End, RuleOrigins)
		if err != nil {
			return Tick{}, err
		}
		if regeneration != nil {
			// 没有内容的补做：范围照样算覆盖了，但不必为它重新做日终。
			if err := s.resolveRegeneration(durable, regeneration, now, false); err != nil {
				return Tick{}, err
			}
		} else if err := s.advance(durable, cursor, *run); err != nil {
			return Tick{}, err
		}
		log.Info("memory generation: nothing recorded, model not called",
			"mode", string(run.Mode), "regeneration", regeneration != nil, "created", report.Created, "removed", report.Removed)
		return Tick{Kind: TickNothingToDescribe, Mode: run.Mode, Regeneration: regeneration != nil}, nil
	}
	if s.deps.ShouldRun != nil && !s.deps.ShouldRun(ctx) {
		return Tick{Kind: TickDeferred, Regeneration: regeneration != nil}, nil
	}
	// 上一次查看之后系统睡过：现在可能只是合盖期间几秒钟的后台唤醒，启动的运行会被睡眠打断。
	// 等到下一次查看（系统在这之间一直醒着）再跑；真的醒来时只晚一个查看间隔。
	if sleptSinceLastLook >= s.options.SleepTolerance {
		log.Info("memory generation deferred: system slept since the last look",
			"mode", string(run.Mode), "asleepSeconds", int(sleptSinceLastLook.Seconds()))
		return Tick{Kind: TickDeferred, Regeneration: regeneration != nil}, nil
	}
	// 另一次运行（用户发起的"识别人物"）正在进行：等它结束。
	if !s.tryAcquire() {
		return Tick{Kind: TickDeferred, Regeneration: regeneration != nil}, nil
	}
	defer s.release()

	// 10. 跑一次。
	request := TaskRequest{
		Run: *run, Executor: engine.Executor, ModelFailures: engine.ModelFailures,
		Language: s.language(ctx), Location: location, Config: s.taskConfig(ctx),
	}
	asleepBeforeRun := s.sleepTime()
	startedAt := s.now()
	outcome, err := s.runTask(ctx, request)
	if err != nil {
		return Tick{}, err
	}
	sleptDuringRun := s.sleepTime() - asleepBeforeRun
	s.noteRun(true)
	record := outcome.Result.Record
	// 逐步的结构只有数量：每步的 token 与工具调用的结局。
	notOK := 0
	for _, step := range record.StepTrace {
		for _, call := range step.ToolCalls {
			if call.Outcome != toolloop.OutcomeOK {
				notOK++
			}
		}
	}
	log.Info("memory generation run",
		"mode", string(run.Mode), "regeneration", regeneration != nil, "run", outcome.RunID, "status", outcome.StatusLabel(),
		"steps", record.Steps, "toolCalls", record.ToolCalls, "toolCallsNotOK", notOK,
		"inputTokens", record.Usage.InputTokens, "outputTokens", record.Usage.OutputTokens,
		"accepted", outcome.WritesAccepted, "rejected", outcome.WritesRejected)

	// 11. 结局。
	switch {
	case outcome.AdvancesCursor():
		if regeneration != nil {
			if err := s.resolveRegeneration(durable, regeneration, startedAt, true); err != nil {
				return Tick{}, err
			}
		} else if err := s.advance(durable, cursor, *run); err != nil {
			return Tick{}, err
		}
		s.clearBackoff(durable, backoff)
	case outcome.Result.Status() != toolloop.StatusCancelled:
		if sleptDuringRun >= s.options.SleepTolerance {
			// 运行期间系统睡过：没做完是被睡眠打断的（连接断了、墙钟上限在睡眠里过期），不是引擎出了问题。
			// 不计失败、不退避；游标没动，系统醒着之后重跑同一段时间。
			log.Info("memory generation run interrupted by system sleep, not counted as a failure",
				"mode", string(run.Mode), "run", outcome.RunID, "status", outcome.StatusLabel(),
				"asleepSeconds", int(sleptDuringRun.Seconds()))
		} else {
			s.recordFailure(durable, *run, outcome)
		}
	}
	return Tick{
		Kind: TickAgentRun, Mode: run.Mode, Status: outcome.StatusLabel(), Advanced: outcome.AdvancesCursor(),
		Regeneration: regeneration != nil,
	}, nil
}

// advance 把游标推进到这次运行的终点。日终做完的那一天如果还记着"要重新做日终"，一并移除：刚做的这一次就是。
func (s *Scheduler) advance(ctx context.Context, cursor string, run Run) error {
	if err := s.deps.Store.SetCursor(ctx, cursor, run.End, s.now()); err != nil {
		return err
	}
	if run.Mode == ModeDayClose {
		if _, err := s.deps.Store.ResolvePendingDayClose(ctx, run.Start); err != nil {
			return err
		}
	}
	return nil
}

func (s *Scheduler) ingestedUntil(ctx context.Context, now time.Time) (time.Time, error) {
	if s.deps.IngestedUntil != nil {
		return s.deps.IngestedUntil(ctx, now)
	}
	watermark, err := StoreIngestWatermark(ctx, s.deps.Store, now, s.options.OfflineDeviceWait)
	if err != nil {
		return time.Time{}, err
	}
	return watermark.Until, nil
}

// stamp 是日志里的时间写法（ISO 8601，UTC）；没有时是 "-"。
func stamp(t *time.Time) string {
	if t == nil {
		return "-"
	}
	return t.UTC().Format("2006-01-02T15:04:05Z")
}
