package app

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 引擎可用性（GetStatus 的 engine_readiness）：与 Swift 的 AppModel.scanMemoryGeneration 同样的判断，缓存几秒。
// 不调用任何模型：API Key 模式只构造客户端。
func TestMemoryGenerationAdapter_EngineReadiness(t *testing.T) {
	g, db, clock := newAdapter(t)
	ctx := context.Background()
	readiness := func() amaiv1.MemoryEngineReadiness {
		t.Helper()
		clock.advance(readinessTTL + time.Second)
		report, ok := g.Report(ctx)
		if !ok {
			t.Fatal("no report")
		}
		return report.Readiness
	}

	// 未配置（包括旧设置里已移除的本机模型）：NOT_CONFIGURED。
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_NOT_CONFIGURED {
		t.Fatalf("unconfigured = %v", got)
	}
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = json.RawMessage(`{"mode":"local"}`) })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_NOT_CONFIGURED {
		t.Fatalf("legacy local = %v", got)
	}
	// 本机的外部模型服务：不需要确认，也不强制要求 Key → READY。
	model, _ := json.Marshal(map[string]string{"mode": "apiKey", "provider": "openai", "openaiModel": "qwen3.5", "openaiBaseURL": "http://127.0.0.1:11434/v1"})
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = model })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY {
		t.Fatalf("on-device service = %v", got)
	}
	// 云端（有 Key）：没有确认 → CLOUD_NOT_CONFIRMED；确认之后 READY。
	model, _ = json.Marshal(map[string]string{"mode": "apiKey", "provider": "anthropic", "anthropicModel": "claude-test-model"})
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = model })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_CLOUD_NOT_CONFIRMED {
		t.Fatalf("unconfirmed = %v", got)
	}
	name := "anthropic:claude-test-model"
	updateSettings(t, db, func(s *store.HostSettings) { s.ConfirmedCloudEngine = &name })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY {
		t.Fatalf("confirmed = %v", got)
	}
	// 没有 Key 的 Provider：UNAVAILABLE。
	model, _ = json.Marshal(map[string]string{"mode": "apiKey", "provider": "openai", "openaiModel": "gpt-test"})
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = model })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNAVAILABLE {
		t.Fatalf("no key = %v", got)
	}
	// 找不到 Claude Code：UNAVAILABLE。
	model, _ = json.Marshal(map[string]string{"mode": "claudeCode", "claudeCodeModel": "sonnet", "claudeCodePath": "/nonexistent/claude"})
	updateSettings(t, db, func(s *store.HostSettings) { s.MemoryModel = model })
	if got := readiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNAVAILABLE {
		t.Fatalf("claude missing = %v", got)
	}
	// 缓存：同一份设置在有效期内不重新计算。
	report1, _ := g.Report(ctx)
	g.readinessMu.Lock()
	g.readinessLast = amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY
	g.readinessMu.Unlock()
	if report2, _ := g.Report(ctx); report2.Readiness != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY || report1.Readiness == report2.Readiness {
		t.Fatalf("cache not used: %v %v", report1.Readiness, report2.Readiness)
	}
	if report1.AgentRuns != 0 || report1.FallbackRuns != 0 || report1.LastRunAt != nil {
		t.Fatalf("counts before any run: %+v", report1)
	}
}
