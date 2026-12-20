package query

import (
	"context"
	"testing"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
)

// 助手授权的整体同步：给出的范围写成给出的上限，其余撤销；非法的请求不改变授权表；只有 owner 能调用。
func TestE2E_SyncAssistantGrants(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()

	assistantGrants := func() map[string]*amaiv1.AccessGrant {
		out := map[string]*amaiv1.AccessGrant{}
		for _, g := range must(c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{}))).GetGrants() {
			if g.GetPrincipal() == "assistant" {
				out[g.GetScope()] = g
			}
		}
		return out
	}
	must(c.privacy.SetGrant(ctx, req(&amaiv1.SetGrantRequest{Principal: "external:claude", Scope: "activity", MaxLevel: pL0})))
	must(c.privacy.SyncAssistantGrants(ctx, req(&amaiv1.SyncAssistantGrantsRequest{Ceilings: []*amaiv1.AssistantGrantCeiling{
		{Scope: "memory:work", MaxLevel: pL1}, {Scope: "activity", MaxLevel: pL2}, {Scope: "observation", MaxLevel: pL0},
	}})))
	got := assistantGrants()
	if len(got) != 3 || got["memory:work"].GetMaxLevel() != pL1 || got["activity"].GetMaxLevel() != pL2 ||
		!got["activity"].GetSensitiveConfirmed() || got["memory:work"].GetSensitiveConfirmed() || got["observation"].GetAllowsImages() {
		t.Fatalf("grants = %v", got)
	}

	// 第二次同步：撤销没给出的范围。
	must(c.privacy.SyncAssistantGrants(ctx, req(&amaiv1.SyncAssistantGrantsRequest{Ceilings: []*amaiv1.AssistantGrantCeiling{
		{Scope: "memory:goals", MaxLevel: pL1},
	}})))
	got = assistantGrants()
	if len(got) != 1 || got["memory:goals"].GetMaxLevel() != pL1 {
		t.Fatalf("grants = %v", got)
	}

	// 非法：L3、未知范围、engine、重复范围、未分级。都不改变授权表。
	for _, bad := range [][]*amaiv1.AssistantGrantCeiling{
		{{Scope: "activity", MaxLevel: pL3}},
		{{Scope: "memory:unknown", MaxLevel: pL1}},
		{{Scope: "engine", MaxLevel: pL1}},
		{{Scope: "activity", MaxLevel: pL1}, {Scope: "activity", MaxLevel: pL0}},
		{{Scope: "activity"}},
	} {
		_, err := c.privacy.SyncAssistantGrants(ctx, req(&amaiv1.SyncAssistantGrantsRequest{Ceilings: bad}))
		expectCode(t, err, connect.CodeInvalidArgument)
	}
	if got = assistantGrants(); len(got) != 1 || got["memory:goals"] == nil {
		t.Fatalf("grants after invalid requests = %v", got)
	}

	// 空：撤销全部；外部主体的授权不受影响。
	must(c.privacy.SyncAssistantGrants(ctx, req(&amaiv1.SyncAssistantGrantsRequest{})))
	if got = assistantGrants(); len(got) != 0 {
		t.Fatalf("grants = %v", got)
	}
	if n := len(must(c.privacy.ListGrants(ctx, req(&amaiv1.ListGrantsRequest{}))).GetGrants()); n != 1 {
		t.Fatalf("external grant lost: %d grants", n)
	}

	for _, principal := range []string{"external:claude", "assistant"} {
		_, err := h.as(principal).privacy.SyncAssistantGrants(ctx, req(&amaiv1.SyncAssistantGrantsRequest{}))
		expectCode(t, err, connect.CodePermissionDenied)
	}
}
