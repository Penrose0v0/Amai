package memorygen

import (
	"context"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 运行与调度测试的公共部分。对应 MemoryGenerationSchedulerTests 里的 Clock / Box / seeded / scheduler / finishing
// 与 MemoryGenerationTaskTests 里的 Morning。全部是合成数据，写进临时目录里的真实数据库，不调用任何真实模型。

// sgClock 是可以拨动的墙钟。
type sgClock struct {
	mu  sync.Mutex
	now time.Time
}

func newSGClock(now time.Time) *sgClock { return &sgClock{now: now} }

func (c *sgClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *sgClock) Set(t time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = t
}

// sgBox 是并发安全的一个值。
type sgBox[T any] struct {
	mu    sync.Mutex
	value T
}

func (b *sgBox[T]) Get() T {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.value
}

func (b *sgBox[T]) Set(value T) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.value = value
}

func (b *sgBox[T]) Update(change func(T) T) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.value = change(b.value)
}

// sgOpenStore 在 dir 里打开数据库；存储层的时钟（接收时间、写入时间）跟着 clock。
func sgOpenStore(t *testing.T, dir string, clock *sgClock) *store.Store {
	t.Helper()
	database, err := store.Open(wtCtx, dir, store.Options{Now: clock.Now, Logger: wtQuietLogger()})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = database.Close() })
	return database
}

// sgSeeded：基准时刻起 0–40 分钟每分钟一次采集（MemoryGenerationSchedulerTests.seeded）。
func sgSeeded(t *testing.T, clock *sgClock) *store.Store {
	t.Helper()
	database := sgOpenStore(t, t.TempDir(), clock)
	sgSeed(t, database)
	return database
}

func sgSeed(t *testing.T, database *store.Store) {
	t.Helper()
	for minute := 0; minute <= 40; minute++ {
		n := strconv.Itoa(minute)
		wtObserve(t, database, float64(minute), "obs-"+n, []wtLine{{"第 " + n + " 行 迁移方案", wtL1}}, wtTitle("Plan.md"))
	}
}

type sgConfig struct {
	shouldRun func() bool
	ingested  *sgBox[time.Time]
	sleep     func() time.Duration
	options   func(*SchedulerOptions)
	deps      func(*SchedulerDependencies)
}

type sgOption func(*sgConfig)

func sgShouldRun(f func() bool) sgOption             { return func(c *sgConfig) { c.shouldRun = f } }
func sgIngested(box *sgBox[time.Time]) sgOption      { return func(c *sgConfig) { c.ingested = box } }
func sgSleep(f func() time.Duration) sgOption        { return func(c *sgConfig) { c.sleep = f } }
func sgOptions(f func(*SchedulerOptions)) sgOption   { return func(c *sgConfig) { c.options = f } }
func sgDeps(f func(*SchedulerDependencies)) sgOption { return func(c *sgConfig) { c.deps = f } }
func sgReadClassification(c *ReadClassification) sgOption {
	return sgDeps(func(d *SchedulerDependencies) {
		d.ReadClassification = func(context.Context) *ReadClassification { return c }
	})
}

// sgScheduler 对应 MemoryGenerationSchedulerTests.scheduler：初次回填 1 小时、UTC、简体中文；
// 入库水位默认是"现在"，系统没有睡过。
func sgScheduler(t *testing.T, database *store.Store, clock *sgClock, engine func() Engine, options ...sgOption) *Scheduler {
	t.Helper()
	config := sgConfig{sleep: func() time.Duration { return 0 }}
	for _, option := range options {
		option(&config)
	}
	deps := SchedulerDependencies{
		Store:    database,
		Language: func(context.Context) Language { return LanguageZhHans },
		Location: func() *time.Location { return time.UTC },
		Engine:   func(context.Context) Engine { return engine() },
		IngestedUntil: func(_ context.Context, now time.Time) (time.Time, error) {
			if config.ingested != nil {
				return config.ingested.Get(), nil
			}
			return clock.Now(), nil
		},
		Now:             clock.Now,
		SystemSleepTime: config.sleep,
		Logger:          wtQuietLogger(),
	}
	if config.shouldRun != nil {
		deps.ShouldRun = func(context.Context) bool { return config.shouldRun() }
	}
	if config.deps != nil {
		config.deps(&deps)
	}
	schedulerOptions := DefaultSchedulerOptions()
	schedulerOptions.InitialBackfill = time.Hour
	if config.options != nil {
		config.options(&schedulerOptions)
	}
	return NewScheduler(deps, schedulerOptions)
}

func sgAgent(executor toolloop.Executor) func() Engine {
	return func() Engine { return AgentEngine(executor) }
}

func sgExecutorConfig() toolloop.ScriptedConfig {
	config := toolloop.DefaultScriptedConfig()
	config.PrincipalName = "tester"
	return config
}

func sgScripted(script toolloop.Script) *toolloop.ScriptedExecutor {
	return toolloop.NewScriptedExecutor(sgExecutorConfig(), script)
}

func sgActions(actions ...toolloop.Action) *toolloop.ScriptedExecutor {
	return toolloop.NewScriptedExecutorWithActions(sgExecutorConfig(), actions...)
}

// sgOverviewCall 读这段时间的概览（MemoryGenerationSchedulerTests 的 overview）。
func sgOverviewCall(t *testing.T) toolloop.ScriptedCall {
	return toolloop.Call("get_perception_overview", wtJSON(t, map[string]any{"from": wtTime(0), "to": wtTime(120)}))
}

// sgFinishing：读一遍这段时间的概览就结束，什么都不写（MemoryGenerationSchedulerTests.finishing）。
func sgFinishing(t *testing.T, runs *atomic.Int64) *toolloop.ScriptedExecutor {
	call := sgOverviewCall(t)
	return sgScripted(func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
		if round != 0 {
			return toolloop.FinishWith("done")
		}
		runs.Add(1)
		return toolloop.Calls(call)
	})
}

// sgFailing：连续三次调用不存在的工具，以 failed(invalid_tool_calls) 结束。
func sgFailing() *toolloop.ScriptedExecutor {
	return sgActions(toolloop.Calls(toolloop.Call("delete_everything"), toolloop.Call("delete_everything"), toolloop.Call("delete_everything")))
}

func sgCursor(t *testing.T, database *store.Store, name string) *time.Time {
	t.Helper()
	cursor, err := database.Cursor(wtCtx, name)
	if err != nil {
		t.Fatalf("cursor %s: %v", name, err)
	}
	return cursor
}

func sgLatestRun(t *testing.T, database *store.Store) store.AgentRunRecord {
	t.Helper()
	runs, err := database.RecentAgentRuns(wtCtx, wtOwner, 1)
	if err != nil || len(runs) == 0 {
		t.Fatalf("recent runs: %v (%d)", err, len(runs))
	}
	return runs[0]
}

func sgActivities(t *testing.T, database *store.Store) []store.ActivityRecord {
	t.Helper()
	query := store.NewActivityQuery()
	query.Limit = 2000
	activities, err := database.SearchActivities(wtCtx, wtOwner, query)
	if err != nil {
		t.Fatalf("activities: %v", err)
	}
	sortActivities(activities)
	return activities
}

func sortActivities(activities []store.ActivityRecord) {
	for i := 1; i < len(activities); i++ {
		for j := i; j > 0 && activities[j].Start.Before(activities[j-1].Start); j-- {
			activities[j], activities[j-1] = activities[j-1], activities[j]
		}
	}
}

func sgTick(kind TickKind, mode Mode, status string, advanced bool) Tick {
	return Tick{Kind: kind, Mode: mode, Status: status, Advanced: advanced}
}

func sgAgentRun(status string, advanced bool) Tick {
	return sgTick(TickAgentRun, ModeIncremental, status, advanced)
}

func sgExpectTick(t *testing.T, got, want Tick) {
	t.Helper()
	if got != want {
		t.Fatalf("tick = %+v, want %+v", got, want)
	}
}

func sgTimeEqual(a *time.Time, b time.Time) bool { return a != nil && a.Equal(b) }
