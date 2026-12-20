package app

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/memorygen"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 适配器的单元测试：云端引擎授权随设置同步、开关、运行时提示的换算与助手信号的窗口。
// 不调用任何模型：API Key 模式的客户端只在构造时读配置，不发请求。

type adapterClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *adapterClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *adapterClock) advance(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func newAdapter(t *testing.T) (*schedulerGeneration, *store.Store, *adapterClock) {
	t.Helper()
	ctx := context.Background()
	clock := &adapterClock{t: time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)}
	db, err := store.Open(ctx, t.TempDir(), store.Options{Now: clock.now})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	keys := secrets.NewMemory()
	if err := keys.Set(secrets.NameAnthropic, []byte("sk-test-not-a-real-key")); err != nil {
		t.Fatal(err)
	}
	mg, err := DefaultMemoryGeneration(MemoryGenerationDeps{Store: db, Secrets: keys, Now: clock.now})
	if err != nil {
		t.Fatal(err)
	}
	g := mg.(*schedulerGeneration)
	t.Cleanup(func() {
		stop, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		_ = g.Stop(stop)
	})
	return g, db, clock
}

func updateSettings(t *testing.T, db *store.Store, change func(*store.HostSettings)) {
	t.Helper()
	snap, err := db.Settings(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.UpdateSettings(context.Background(), snap.Version, func(s *store.HostSettings) error {
		change(s)
		return nil
	}, time.Now()); err != nil {
		t.Fatal(err)
	}
}

func engineGrants(t *testing.T, db *store.Store) []string {
	t.Helper()
	grants, err := db.Grants(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	prefix := domain.CloudEngine("").Identifier()
	var out []string
	for _, grant := range grants {
		if strings.HasPrefix(grant.Principal, prefix) {
			out = append(out, strings.TrimPrefix(grant.Principal, prefix))
		}
	}
	return out
}

func TestMemoryGenerationAdapter_CloudEngineGrantFollowsTheSettings(t *testing.T) {
	g, db, _ := newAdapter(t)
	ctx := context.Background()
	model, _ := json.Marshal(map[string]string{"mode": "apiKey", "provider": "anthropic", "anthropicModel": "claude-test-model"})
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = model })
	settings, err := g.readSettings(ctx)
	if err != nil {
		t.Fatal(err)
	}
	name, offDevice, ok := g.engineFactory().Principal(ctx, memoryModelConfiguration(settings))
	if !ok || !offDevice || name == "" {
		t.Fatalf("principal %q %v %v", name, offDevice, ok)
	}

	// 没有确认发送范围：不写授权，引擎是兜底。
	g.sync(ctx)
	if grants := engineGrants(t, db); len(grants) != 0 {
		t.Fatalf("grants before confirmation: %v", grants)
	}
	if engine := g.engine(ctx); !engine.IsFallback() || engine.Reason != memorygen.CloudEngineNotConfirmedReason {
		t.Fatalf("engine before confirmation: %+v", engine)
	}
	// 确认之后写下授权，引擎可用，定时运行开着。
	updateSettings(t, db, func(s *store.HostSettings) { s.ConfirmedCloudEngine = &name })
	g.sync(ctx)
	if grants := engineGrants(t, db); len(grants) != 1 || grants[0] != name {
		t.Fatalf("grants after confirmation: %v", grants)
	}
	if engine := g.engine(ctx); engine.IsFallback() {
		t.Fatalf("engine after confirmation: %+v", engine)
	}
	g.mu.Lock()
	looping := g.looping
	g.mu.Unlock()
	if !looping {
		t.Fatal("the scheduler is not running while memory generation is enabled")
	}

	// 关闭记忆生成：撤销授权、停掉定时运行；识别人物与立即运行都报告关闭。
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryGenerationEnabled = false })
	g.sync(ctx)
	if grants := engineGrants(t, db); len(grants) != 0 {
		t.Fatalf("grants after disabling: %v", grants)
	}
	g.mu.Lock()
	looping = g.looping
	g.mu.Unlock()
	if looping {
		t.Fatal("the scheduler still runs after disabling")
	}
	if result, err := g.IdentifyPeople(ctx); err != nil || result != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_GENERATION_DISABLED {
		t.Fatalf("identify while disabled: %v %v", result, err)
	}
	if tick, err := g.RunNow(ctx); err != nil || tick.Kind != "disabled" {
		t.Fatalf("run while disabled: %+v %v", tick, err)
	}
}

func TestMemoryGenerationAdapter_RuntimeHintsAndAssistantTurns(t *testing.T) {
	g, _, clock := newAdapter(t)
	ctx := context.Background()
	gate := memorygen.HeavyWorkGate{Hints: &g.hints, AssistantActive: g.interactive, Now: g.now}
	if !gate.Allowed(ctx) {
		t.Fatal("no hints must not defer")
	}
	saver := runtimeHintsFrom(&amaiv1.ReportRuntimeHintsRequest{PowerProfile: amaiv1.PowerProfile_POWER_PROFILE_SAVER}, clock.now())
	if saver.HeavyWorkAllowed == nil || *saver.HeavyWorkAllowed || saver.AssistantActive != nil {
		t.Fatalf("saver hints %+v", saver)
	}
	g.SetRuntimeHints(saver)
	if gate.Allowed(ctx) {
		t.Fatal("saver must defer")
	}
	// 提示过期之后按没有提示处理。
	clock.advance(memorygen.DefaultHintTTL + time.Second)
	if !gate.Allowed(ctx) {
		t.Fatal("an expired hint must not defer")
	}
	active := true
	g.SetRuntimeHints(runtimeHintsFrom(&amaiv1.ReportRuntimeHintsRequest{
		PowerProfile: amaiv1.PowerProfile_POWER_PROFILE_BALANCED, AssistantActive: &active,
	}, clock.now()))
	if gate.Allowed(ctx) {
		t.Fatal("assistant active on the client must defer")
	}
	unknown := runtimeHintsFrom(&amaiv1.ReportRuntimeHintsRequest{}, clock.now())
	if unknown.HeavyWorkAllowed != nil || unknown.AssistantActive != nil {
		t.Fatalf("unspecified hints %+v", unknown)
	}
	g.SetRuntimeHints(unknown)
	if !gate.Allowed(ctx) {
		t.Fatal("unknown hints must not defer")
	}

	// Host 自己的助手：一轮进行中、结束后 30 秒之内推迟；两轮重叠时按轮数计。
	g.AssistantTurn(true)
	g.AssistantTurn(true)
	g.AssistantTurn(false)
	if gate.Allowed(ctx) {
		t.Fatal("an assistant turn in progress must defer")
	}
	g.AssistantTurn(false)
	clock.advance(assistantRecentWindow - time.Second)
	if gate.Allowed(ctx) {
		t.Fatal("a turn that just ended must defer")
	}
	clock.advance(2 * time.Second)
	if !gate.Allowed(ctx) {
		t.Fatal("the assistant window has passed")
	}
}

func TestMemoryGenerationAdapter_LanguageAndTimeZoneComeFromTheSettings(t *testing.T) {
	if memoryLanguage("en") != memorygen.LanguageEn || memoryLanguage("xx") != memorygen.DefaultLanguage {
		t.Fatal("language mapping")
	}
	g, db, _ := newAdapter(t)
	updateSettings(t, db, func(s *store.HostSettings) { s.PrimaryTimeZone = "Asia/Tokyo" })
	if _, err := g.readSettings(context.Background()); err != nil {
		t.Fatal(err)
	}
	if location(g.currentSettings().PrimaryTimeZone).String() != "Asia/Tokyo" {
		t.Fatal("primary time zone")
	}
}
