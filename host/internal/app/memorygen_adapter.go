package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/memorygen"
	"github.com/Penrose0v0/Amai/host/internal/query"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 记忆生成的缺省实现：把 memorygen.Scheduler 接到 Host 上。
//
// 放在 app 包而不是 memorygen 包：适配的另一边全是 Host 的东西——设置表的解析（memoryModelConfiguration、主时区）、
// 契约里的结果枚举（amaiv1.IdentifyPeopleResult）、运行时提示的两个来源（同机 Client 的上报与 Host 自己的助手）、
// Host 里唯一的 privacy.Service 与它的 Resolver。memorygen 保持不依赖契约与装配，单独可测。
//
// 与 Swift（AppModel.syncMemoryGeneration、AppModel.swift:408-450）的对应：
//   - 开关 memoryGenerationEnabled（Swift 的 memoryGeneration.enabled，缺字段时按开启）：关闭时停掉定时运行、
//     撤销云端引擎的授权，"识别人物"返回 GENERATION_DISABLED；打开时再开始。设置每次保存后都同步一次。
//   - 引擎每次运行前按设置现取（EngineFactory.Engine：造执行器，再看云端引擎是否已确认）；原生循环的模型
//     由 memorygen.NativeLoopEngine 包上 llm.NewGatedModel。
//   - 读后分类只在分类器可用时注入（与 Swift 的 readClassification 闭包相同）。
//   - 初次回填的小时数在创建调度器时读一次（Swift 同样只在创建时读）。

// assistantRecentWindow：助手一轮结束之后多久之内仍算"用户正在用助手"。与推理服务的交互窗口相同（30 秒，
// InferenceGate.interactiveRecentlyActive）：用户读完回答常常紧接着再问，不在两轮之间插进一次后台运行。
const assistantRecentWindow = 30 * time.Second

// localModelCheckTimeout：查询推理服务"本机模型是否已下载"的时限。
const localModelCheckTimeout = 5 * time.Second

// DefaultMemoryGeneration 是缺省的记忆生成工厂（Config.MemoryGeneration 为 nil 时用它）。
func DefaultMemoryGeneration(deps MemoryGenerationDeps) (MemoryGeneration, error) {
	if deps.Store == nil {
		return nil, errors.New("app: memory generation needs the store")
	}
	g := &schedulerGeneration{deps: deps, log: deps.Logger, now: deps.Now, kick: make(chan struct{}, 1)}
	if g.log == nil {
		g.log = slog.Default()
	}
	if g.now == nil {
		g.now = time.Now
	}
	g.base, g.cancelBase = context.WithCancel(context.Background())

	options := memorygen.DefaultSchedulerOptions()
	settings := store.DefaultHostSettings()
	if snap, err := deps.Store.Settings(g.base); err == nil {
		settings = snap.Settings
	} else {
		g.log.Error("memory generation: settings unavailable at startup; using defaults", "error_type", errorType(err))
	}
	g.settings.Store(&settings)
	options.InitialBackfill = time.Duration(settings.InitialBackfillHours) * time.Hour

	gate := memorygen.HeavyWorkGate{Hints: &g.hints, InteractiveInference: g.interactive, Now: g.now}
	g.scheduler = memorygen.NewScheduler(memorygen.SchedulerDependencies{
		Store:     deps.Store,
		Language:  func(context.Context) memorygen.Language { return memoryLanguage(g.currentSettings().MemoryLanguage) },
		Location:  func() *time.Location { return location(g.currentSettings().PrimaryTimeZone) },
		Engine:    g.engine,
		ShouldRun: gate.Allowed,
		IngestedUntil: func(ctx context.Context, now time.Time) (time.Time, error) {
			watermark, err := memorygen.StoreIngestWatermark(ctx, deps.Store, now, options.OfflineDeviceWait)
			return watermark.Until, err
		},
		Now:                deps.Now,
		ReadClassification: g.readClassification,
		Background:         g.base,
		Logger:             g.log,
	}, options)
	return g, nil
}

// schedulerGeneration 实现 MemoryGeneration。
type schedulerGeneration struct {
	deps      MemoryGenerationDeps
	log       *slog.Logger
	now       func() time.Time
	scheduler *memorygen.Scheduler
	// hints：同机 Client 上报的运行时提示（有效期由 HeavyWorkGate 判断）。
	hints memorygen.RuntimeHintBox
	// assistant：Host 自己的助手正在回答的轮数与最近一轮结束的时刻。
	assistantMu     sync.Mutex
	assistantActive int
	assistantEnded  time.Time

	// settings：最近读到的设置（每次取引擎、每次设置变化时更新）。时区与语言从这里取，不必每次读数据库。
	settings atomic.Pointer[store.HostSettings]

	// base 是调度器与读后分类的生命周期：Stop 时取消。
	base       context.Context
	cancelBase context.CancelFunc

	// readiness：最近一次算出的引擎可用性与算出的时刻（本机模型要问推理服务，状态查询每 2 秒一次，不必每次都问）。
	readinessMu   sync.Mutex
	readinessKey  string
	readinessAt   time.Time
	readinessLast amaiv1.MemoryEngineReadiness

	mu sync.Mutex
	// started：Start 之后、Stop 之前。looping：调度器的定时运行开着（由同步协程改动）。
	started bool
	looping bool
	kick    chan struct{}
	done    chan struct{}
}

func (g *schedulerGeneration) currentSettings() store.HostSettings {
	if settings := g.settings.Load(); settings != nil {
		return *settings
	}
	return store.DefaultHostSettings()
}

// readSettings 读当前设置并更新缓存。
func (g *schedulerGeneration) readSettings(ctx context.Context) (store.HostSettings, error) {
	snap, err := g.deps.Store.Settings(ctx)
	if err != nil {
		return store.HostSettings{}, err
	}
	settings := snap.Settings
	g.settings.Store(&settings)
	return settings, nil
}

// memoryLanguage 把设置里的记忆语言换成 memorygen.Language；不认识的按默认语言。
func memoryLanguage(name string) memorygen.Language {
	for _, language := range memorygen.Languages {
		if string(language) == name {
			return language
		}
	}
	return memorygen.DefaultLanguage
}

// engineFactory 按设置造出引擎工厂：凭据、ChatGPT 会话、推理服务、本机模型标签都来自 Host。
func (g *schedulerGeneration) engineFactory(settings store.HostSettings) memorygen.EngineFactory {
	factory := memorygen.EngineFactory{
		Models: modelconfig.Dependencies{
			Secrets: g.deps.Secrets, ChatGPT: g.deps.ChatGPT, Inference: g.deps.Inference, LocalModelTag: settings.LocalModelTag,
		},
	}
	if client := g.deps.Inference; client != nil {
		factory.LocalModelInstalled = func(ctx context.Context, tag string) (bool, error) {
			ctx, cancel := context.WithTimeout(ctx, localModelCheckTimeout)
			defer cancel()
			models, err := client.Models(ctx)
			if err != nil {
				return false, err
			}
			for _, model := range models.Models {
				if model.Tag == tag {
					return model.Installed, nil
				}
			}
			return false, nil
		}
	}
	return factory
}

func confirmedEngine(settings store.HostSettings) string {
	if settings.ConfirmedCloudEngine == nil {
		return ""
	}
	return *settings.ConfirmedCloudEngine
}

// engine 是调度器每次运行前取的引擎。
func (g *schedulerGeneration) engine(ctx context.Context) memorygen.Engine {
	settings, err := g.readSettings(ctx)
	if err != nil {
		return memorygen.FallbackEngine("settings unavailable")
	}
	if !settings.MemoryGenerationEnabled {
		return memorygen.FallbackEngine("memory generation disabled")
	}
	return g.engineFactory(settings).Engine(ctx, memoryModelConfiguration(settings), confirmedEngine(settings))
}

// readClassification：分类器可用时把读到的未分类数据交给 Host 唯一的 privacy.Service；不可用时不注入，
// 由模型用 classify_content 定级（AppModel.swift:431-438）。
func (g *schedulerGeneration) readClassification(ctx context.Context) *memorygen.ReadClassification {
	if g.deps.Privacy == nil || g.deps.ClassifierAvailability == nil {
		return nil
	}
	if availability := g.deps.ClassifierAvailability(ctx); availability.Classifier == nil {
		return nil
	}
	classification := memorygen.ReadClassificationFromService(g.deps.Privacy)
	return &classification
}

// interactive 是"用户正在用助手"：Host 自己的助手在回答（或刚答完），或本地推理服务报告最近有交互式请求。
func (g *schedulerGeneration) interactive(ctx context.Context) bool {
	if g.assistantRecentlyActive() {
		return true
	}
	if g.deps.Inference == nil {
		return false
	}
	return memorygen.InteractiveInference(g.deps.Inference, 0)(ctx)
}

func (g *schedulerGeneration) assistantRecentlyActive() bool {
	g.assistantMu.Lock()
	defer g.assistantMu.Unlock()
	if g.assistantActive > 0 {
		return true
	}
	return !g.assistantEnded.IsZero() && g.now().Sub(g.assistantEnded) < assistantRecentWindow
}

// AssistantTurn 实现 MemoryGeneration。几轮可以同时进行（不同的设备、不同的会话），按轮数计。
func (g *schedulerGeneration) AssistantTurn(active bool) {
	g.assistantMu.Lock()
	defer g.assistantMu.Unlock()
	if active {
		g.assistantActive++
		return
	}
	if g.assistantActive > 0 {
		g.assistantActive--
	}
	g.assistantEnded = g.now()
}

// SetRuntimeHints 实现 MemoryGeneration。
func (g *schedulerGeneration) SetRuntimeHints(hints RuntimeHints) {
	g.hints.Set(memorygen.RuntimeHint{
		HeavyWorkAllowed: hints.HeavyWorkAllowed, AssistantRecentlyActive: hints.AssistantActive, ReportedAt: hints.ReceivedAt,
	})
}

// Running 实现 MemoryGeneration。
func (g *schedulerGeneration) Running() bool { return g.scheduler.Running() }

// Start 实现 MemoryGeneration：开始同步协程，第一次同步按设置决定要不要开始定时运行。
func (g *schedulerGeneration) Start(context.Context) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.started {
		return nil
	}
	g.started = true
	g.done = make(chan struct{})
	go g.syncLoop(g.done)
	g.requestSync()
	return nil
}

// SettingsChanged 实现 MemoryGeneration：只记下设置并请求一次同步（停掉调度器要等进行中的运行，不能在请求里做）。
func (g *schedulerGeneration) SettingsChanged(snapshot store.SettingsSnapshot) {
	settings := snapshot.Settings
	g.settings.Store(&settings)
	g.requestSync()
}

func (g *schedulerGeneration) requestSync() {
	select {
	case g.kick <- struct{}{}:
	default:
	}
}

// syncLoop 串行地处理同步请求（合并排队期间的多次请求），直到 Stop。
func (g *schedulerGeneration) syncLoop(done chan struct{}) {
	defer close(done)
	for {
		select {
		case <-g.base.Done():
			return
		case <-g.kick:
			g.sync(g.base)
		}
	}
}

// sync 让云端引擎的授权与定时运行的开关跟上设置（AppModel.syncMemoryGeneration）。
func (g *schedulerGeneration) sync(ctx context.Context) {
	settings, err := g.readSettings(ctx)
	if err != nil {
		if ctx.Err() == nil {
			g.log.Error("memory generation: settings unavailable; nothing changed", "error_type", errorType(err))
		}
		return
	}
	g.syncGrant(ctx, settings)
	g.mu.Lock()
	looping := g.looping
	g.mu.Unlock()
	switch {
	case settings.MemoryGenerationEnabled && !looping:
		g.scheduler.Start(g.base)
		g.setLooping(true)
		g.log.Info("memory generation started")
	case !settings.MemoryGenerationEnabled && looping:
		// 等进行中的定时运行以 cancelled 结束（运行记录照常写完，游标不动）。
		g.scheduler.Stop()
		g.setLooping(false)
		g.log.Info("memory generation stopped", "reason", "disabled in settings")
	}
}

func (g *schedulerGeneration) setLooping(looping bool) {
	g.mu.Lock()
	g.looping = looping
	g.mu.Unlock()
}

// syncGrant 让存储里的云端引擎授权与设置一致（ADR-0015：用户的选择即授权）。失败只记日志：
// 授权没写上时云端引擎的读取被存储层拒绝（fail-closed），没撤掉时下一次同步再撤。
func (g *schedulerGeneration) syncGrant(ctx context.Context, settings store.HostSettings) {
	name, offDevice, ok := g.engineFactory(settings).Principal(ctx, memoryModelConfiguration(settings))
	desired, _ := memorygen.DesiredCloudEnginePrincipal(settings.MemoryGenerationEnabled, ok && offDevice, name, confirmedEngine(settings))
	revoked, err := memorygen.SyncCloudEngineGrant(ctx, g.deps.Store, desired, settings.CloudEngineImages, g.now())
	if err != nil {
		if ctx.Err() == nil {
			g.log.Error("cloud engine grant sync failed", "error_type", errorType(err))
		}
		return
	}
	if len(revoked) > 0 {
		g.log.Info("revoked cloud engine grants", "count", len(revoked))
	}
}

// Stop 实现 MemoryGeneration：先停同步协程（之后不会再开始定时运行），再停调度器，到 ctx 的期限为止。
func (g *schedulerGeneration) Stop(ctx context.Context) error {
	g.mu.Lock()
	started, done := g.started, g.done
	g.started = false
	g.mu.Unlock()
	g.cancelBase()
	stopped := make(chan struct{})
	go func() {
		if started {
			<-done
		}
		g.scheduler.Stop()
		close(stopped)
	}()
	select {
	case <-stopped:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("app: memory generation did not stop in time: %w", ctx.Err())
	}
}

// IdentifyPeople 实现 MemoryGeneration。记忆生成关闭时不运行（云端引擎的授权也只在开启时存在）。
func (g *schedulerGeneration) IdentifyPeople(ctx context.Context) (amaiv1.IdentifyPeopleResult, error) {
	settings, err := g.readSettings(ctx)
	if err != nil {
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_UNSPECIFIED, err
	}
	if !settings.MemoryGenerationEnabled {
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_GENERATION_DISABLED, nil
	}
	return identifyPeopleResult(g.scheduler.IdentifyPeople(ctx)), nil
}

func identifyPeopleResult(result memorygen.PeopleIdentification) amaiv1.IdentifyPeopleResult {
	switch result.Kind {
	case memorygen.PeopleFinished:
		if result.Completed {
			return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_COMPLETED
		}
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_INCOMPLETE
	case memorygen.PeopleBusy:
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_BUSY
	case memorygen.PeopleUnavailable:
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_MODEL_UNAVAILABLE
	default:
		return amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_FAILED
	}
}

// RunNow 实现 MemoryGeneration。
func (g *schedulerGeneration) RunNow(ctx context.Context) (MemoryGenerationTick, error) {
	settings, err := g.readSettings(ctx)
	if err != nil {
		return MemoryGenerationTick{}, err
	}
	if !settings.MemoryGenerationEnabled {
		return MemoryGenerationTick{Kind: "disabled"}, nil
	}
	tick := g.scheduler.RunOnce(ctx)
	pending, err := g.scheduler.PendingRegenerations(ctx)
	if err != nil {
		return MemoryGenerationTick{}, err
	}
	return MemoryGenerationTick{
		Kind: string(tick.Kind), Mode: string(tick.Mode), Status: tick.Status, Advanced: tick.Advanced,
		Regeneration: tick.Regeneration, PendingRegenerations: len(pending),
	}, nil
}

// readinessTTL：引擎可用性的缓存时长。
const readinessTTL = 5 * time.Second

// Report 实现 memoryGenerationReporter：引擎此刻能不能用（与 Swift 的 AppModel.scanMemoryGeneration 同样的判断）与运行计数。
//
//	本机模型 → 推理服务上有这个模型时 READY，没有（或推理服务不可用）时 LOCAL_MODEL_MISSING
//	云端模型 → 造不出引擎（没有 Key、找不到 Claude Code……）时 UNAVAILABLE；确认过的引擎就是它时 READY，否则 CLOUD_NOT_CONFIRMED
func (g *schedulerGeneration) Report(ctx context.Context) (query.GenerationReport, bool) {
	status := g.scheduler.Status()
	report := query.GenerationReport{
		AgentRuns: status.AgentRuns, FallbackRuns: status.FallbackRuns, ConsecutiveFailures: status.ConsecutiveFailures,
		LastRunAt: status.LastRunAt,
	}
	settings, err := g.readSettings(ctx)
	if err != nil {
		return report, true
	}
	report.Readiness = g.readiness(ctx, settings)
	return report, true
}

func (g *schedulerGeneration) readiness(ctx context.Context, settings store.HostSettings) amaiv1.MemoryEngineReadiness {
	config := memoryModelConfiguration(settings)
	key := string(settings.MemoryModel) + "|" + settings.LocalModelTag + "|" + confirmedEngine(settings)
	g.readinessMu.Lock()
	if key == g.readinessKey && g.now().Sub(g.readinessAt) < readinessTTL {
		defer g.readinessMu.Unlock()
		return g.readinessLast
	}
	g.readinessMu.Unlock()

	factory := g.engineFactory(settings)
	var readiness amaiv1.MemoryEngineReadiness
	if !config.Mode.IsCloud() {
		readiness = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_LOCAL_MODEL_MISSING
		if factory.LocalModelInstalled != nil {
			if installed, err := factory.LocalModelInstalled(ctx, settings.LocalModelTag); err == nil && installed {
				readiness = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY
			}
		}
	} else {
		name, offDevice, ok := factory.Principal(ctx, config)
		switch {
		case !ok || !offDevice:
			readiness = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNAVAILABLE
		case confirmedEngine(settings) == name:
			readiness = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY
		default:
			readiness = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_CLOUD_NOT_CONFIRMED
		}
	}
	g.readinessMu.Lock()
	g.readinessKey, g.readinessAt, g.readinessLast = key, g.now(), readiness
	g.readinessMu.Unlock()
	return readiness
}

// runtimeHintsFrom 把契约里的上报换成 RuntimeHints。电源档位与 Swift 的判断相同（AppModel.swift:233-243）：
// performance、balanced 允许重活；saver、paused 推迟；未知不据此推迟。
func runtimeHintsFrom(report *amaiv1.ReportRuntimeHintsRequest, receivedAt time.Time) RuntimeHints {
	hints := RuntimeHints{ReceivedAt: receivedAt}
	var allowed *bool
	switch report.GetPowerProfile() {
	case amaiv1.PowerProfile_POWER_PROFILE_PERFORMANCE, amaiv1.PowerProfile_POWER_PROFILE_BALANCED:
		yes := true
		allowed = &yes
	case amaiv1.PowerProfile_POWER_PROFILE_SAVER, amaiv1.PowerProfile_POWER_PROFILE_PAUSED:
		no := false
		allowed = &no
	}
	hints.HeavyWorkAllowed = allowed
	if report.AssistantActive != nil {
		active := report.GetAssistantActive()
		hints.AssistantActive = &active
	}
	return hints
}
