package query

import (
	"context"
	"testing"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
)

// GetStatus 的引擎可用性与运行计数来自装配方的报告；没有报告时不设置。
func TestE2E_StatusCarriesTheGenerationReport(t *testing.T) {
	ctx := context.Background()
	last := at(42)
	h := newHarness(t, func(d *Deps) {
		d.GenerationReport = func(context.Context) (GenerationReport, bool) {
			return GenerationReport{
				Readiness: amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_CLOUD_NOT_CONFIRMED,
				AgentRuns: 3, FallbackRuns: 2, ConsecutiveFailures: 1, LastRunAt: &last,
			}, true
		}
	})
	g := must(h.owner().status.GetStatus(ctx, req(&amaiv1.GetStatusRequest{}))).GetMemoryGeneration()
	if g.GetEngineReadiness() != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_CLOUD_NOT_CONFIRMED || g.GetAgentRuns() != 3 ||
		g.GetFallbackRuns() != 2 || g.GetConsecutiveFailures() != 1 || !g.GetLastRunTime().AsTime().Equal(last) {
		t.Fatalf("generation = %v", g)
	}

	bare := must(newHarness(t).owner().status.GetStatus(ctx, req(&amaiv1.GetStatusRequest{}))).GetMemoryGeneration()
	if bare.GetEngineReadiness() != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNSPECIFIED || bare.GetLastRunTime() != nil {
		t.Fatalf("generation without a report = %v", bare)
	}
}
