package mcpserver

import (
	"context"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 只开放了一部分类别的客户端，内容还没有判定类别（刚采集、刚升级时都是这样）。
// 其他测试多半用 open 开放全部类别，或用 judge 预先判定，都碰不到按需判定这一步。

// countingTopics 是 wordTopics（说到 clinic 的是健康，其余是工作），另记下它看到的文字；broken 时失败。
type countingTopics struct {
	wordTopics
	calls  atomic.Int64
	broken atomic.Bool
}

func (c *countingTopics) Classify(ctx context.Context, batch privacy.Batch) (privacy.Result, error) {
	c.calls.Add(1)
	if c.broken.Load() {
		return privacy.Result{}, privacy.ErrTimedOut
	}
	return c.wordTopics.Classify(ctx, batch)
}

func topicsService(s *store.Store, classifier *countingTopics) *privacy.Service {
	options := privacy.DefaultServiceOptions()
	options.Logger = discardLogger()
	return privacy.NewService(s, privacy.StoreDerived(s), func(context.Context) privacy.Availability {
		return privacy.Available(classifier, "").WithTopics(classifier)
	}, options)
}

type unjudged struct {
	activity, clinicActivity, memory string
}

// seedUnjudged：一条工作活动（证据是 obs-work、obs-clinic 与各自的一个内容块）、一条健康活动，
// 一条工作记忆（证据是这两条活动与两个内容块）。等级都是 L1，类别都没有判定。
// 健康的那一块对活动只是覆盖范围：关键证据里的内容块会把类别带给活动，见 TestEvidence_KeyBlockCategoriesReachTheActivity。
func seedUnjudged(t *testing.T, s *store.Store) unjudged {
	t.Helper()
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-work", 0, l1, []store.BlockWrite{block("release plan workwordx", l1)}, nil)
	// 应用与标题超过上限：这条感知数据能不能列出，只看它的内容块。
	writeObservation(t, s, "obs-clinic", time.Minute, domain.Level(domain.Restricted), []store.BlockWrite{block("clinic visit healthwordx", l1)}, nil)
	links := []store.LinkWrite{
		store.KeyLink(store.ObservationTarget("obs-work")), store.KeyLink(store.ObservationTarget("obs-clinic")),
		store.KeyLink(store.BlockTarget(ownerBlock(t, s, "obs-work", "workwordx"))),
		store.CoverageLink(store.BlockTarget(ownerBlock(t, s, "obs-clinic", "healthwordx"))),
	}
	var seeded unjudged
	seeded.activity = writeActivity(t, s, 0, "Release plan", "Wrote the release plan", fixed(domain.Personal), links...)
	seeded.clinicActivity = writeActivity(t, s, 10*time.Minute, "Clinic", "Booked the clinic", fixed(domain.Personal))
	seeded.memory = writeMemory(t, s, "work", "The release plan is written", fixed(domain.Personal), append(slices.Clone(links[2:]),
		store.KeyLink(store.ActivityTarget(seeded.activity)), store.KeyLink(store.ActivityTarget(seeded.clinicActivity)))...)
	return seeded
}

func kindsOf(items []evidenceItem) map[string]int {
	kinds := map[string]int{}
	for _, item := range items {
		kinds[item.Kind]++
	}
	return kinds
}

func unjudgedCount(t *testing.T, s *store.Store, client string, observations ...string) int {
	t.Helper()
	principal := domain.External("mcp:" + client)
	need := must[store.TopicNeed](t)(s.TopicNeed(ctxBg, principal, domain.ScopeObservation))
	return len(must[[]int64](t)(s.ContextIDsMissingTopics(ctxBg, store.RestrictToObservations(observations).MissingTopics(need))))
}

func TestEvidence_JudgesCategoriesForAPartlyGrantedClient(t *testing.T) {
	s := openTestStore(t)
	seeded := seedUnjudged(t, s)
	f := newFixture(t, s, fixtureOptions{classifier: topicsService(s, &countingTopics{})})
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Personal)
	}
	client := f.client("agent")

	// 第一次调用就是 get_evidence：此前没有别的工具替它判定过。
	activity := evidenceOf(t, client, "activity", seeded.activity)
	expect(t, kindsOf(activity)["observation"] == 1 && kindsOf(activity)["block"] == 1, "activity evidence: %+v", activity)
	expect(t, slices.ContainsFunc(activity, func(e evidenceItem) bool { return e.ID == "obs-work" }), "the work screen: %+v", activity)

	memory := evidenceOf(t, client, "memory", seeded.memory)
	expect(t, kindsOf(memory)["activity"] == 1 && kindsOf(memory)["block"] == 1, "memory evidence: %+v", memory)
	expect(t, slices.ContainsFunc(memory, func(e evidenceItem) bool { return e.ID == seeded.activity }), "the work activity: %+v", memory)
	for _, items := range [][]evidenceItem{activity, memory} {
		for _, item := range items {
			expect(t, item.ID != "obs-clinic" && item.ID != seeded.clinicActivity, "health evidence without the category: %+v", item)
		}
	}
	// 健康的活动读不到，回答与不存在的一样。
	hidden := call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": seeded.clinicActivity})
	expect(t, hidden.isError && hidden == call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": missingID}), "hidden: %s", hidden.text)

	// 开放健康之后，同样的证据全部可见。
	f.grant("agent", domain.ScopeMemory("health"), domain.Personal)
	activity = evidenceOf(t, client, "activity", seeded.activity)
	expect(t, len(activity) == 4, "with health: %+v", activity)
	memory = evidenceOf(t, client, "memory", seeded.memory)
	expect(t, len(memory) == 4, "with health: %+v", memory)
}

// 起点与证据都没有等级：先定级，再判定类别。
func TestEvidence_ClassifiesAnUnclassifiedSourceAndItsEvidence(t *testing.T) {
	s := openTestStore(t)
	writeObservation(t, s, "obs-1", 0, nil, []store.BlockWrite{block("release plan workwordx", nil)}, nil)
	activity := writeActivity(t, s, 0, "Release plan", "Wrote the release plan", store.InheritedPrivacy(store.PrivacyFloor{}),
		store.KeyLink(store.ObservationTarget("obs-1")))
	memory := writeMemory(t, s, "work", "The release plan is written", store.InheritedPrivacy(store.PrivacyFloor{}),
		store.KeyLink(store.ActivityTarget(activity)))
	f := newFixture(t, s, fixtureOptions{classifier: topicsService(s, &countingTopics{})})
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Personal)
	}
	client := f.client("agent")
	fromMemory := evidenceOf(t, client, "memory", memory)
	expect(t, len(fromMemory) == 1 && fromMemory[0].ID == activity, "memory: %+v", fromMemory)
	fromActivity := evidenceOf(t, client, "activity", activity)
	expect(t, len(fromActivity) == 1 && fromActivity[0].ID == "obs-1", "activity: %+v", fromActivity)
}

// 只为有授权的层分类；读不到的起点不触发对它的证据的分类；判定失败或没有模型时照旧不交付。
func TestEvidence_ClassifiesOnlyWhatMayBeDelivered(t *testing.T) {
	s := openTestStore(t)
	seeded := seedUnjudged(t, s)
	classifier := &countingTopics{}
	f := newFixture(t, s, fixtureOptions{classifier: topicsService(s, classifier)})

	f.grant("goals-only", domain.ScopeMemory("goals"), domain.Personal)
	outsider := f.client("goals-only")
	for kind, id := range map[string]string{"memory": seeded.memory, "activity": seeded.activity} {
		expect(t, call(t, outsider, "get_evidence", map[string]any{"kind": kind, "id": id}).isError, "%s without a grant", kind)
	}
	expect(t, classifier.calls.Load() == 0, "classified for a client without a grant: %d", classifier.calls.Load())

	// 没有屏幕历史的授权：只判定活动，不碰内容块。
	f.grant("no-screen", domain.ScopeMemory("work"), domain.Personal)
	f.grant("no-screen", domain.ScopeActivity, domain.Personal)
	noScreen := evidenceOf(t, f.client("no-screen"), "memory", seeded.memory)
	expect(t, len(noScreen) == 1 && noScreen[0].ID == seeded.activity, "without screen history: %+v", noScreen)

	f.grant("agent", domain.ScopeMemory("work"), domain.Personal)
	f.grant("agent", domain.ScopeActivity, domain.Personal)
	f.grant("agent", domain.ScopeObservation, domain.Personal)
	expect(t, unjudgedCount(t, s, "agent", "obs-work", "obs-clinic") == 2, "screen content judged without a grant")
	client := f.client("agent")
	// 健康的活动读不到：它的证据不判定。
	before := classifier.calls.Load()
	expect(t, call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": seeded.clinicActivity}).isError, "health activity")
	expect(t, classifier.calls.Load() == before, "classified the evidence of a hidden activity")

	classifier.broken.Store(true)
	expect(t, len(evidenceOf(t, client, "activity", seeded.activity)) == 0, "delivered unjudged evidence after a failure")
	classifier.broken.Store(false)
	expect(t, len(evidenceOf(t, client, "activity", seeded.activity)) == 2, "judged after recovery")
}

// 活动直接引用的内容块判定为健康之后，类别并进活动（ADR-0024）：起点在分类期间变得读不到时，回答与不存在的一样，
// 不把已经找到的证据交出去。
func TestEvidence_KeyBlockCategoriesReachTheActivity(t *testing.T) {
	s := openTestStore(t)
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-1", 0, l1, []store.BlockWrite{block("release plan workwordx", l1), block("clinic visit healthwordx", l1)}, nil)
	activity := writeActivity(t, s, 0, "Release plan", "Wrote the release plan", fixed(domain.Personal),
		store.KeyLink(store.BlockTarget(ownerBlock(t, s, "obs-1", "workwordx"))),
		store.KeyLink(store.BlockTarget(ownerBlock(t, s, "obs-1", "healthwordx"))))
	f := newFixture(t, s, fixtureOptions{classifier: topicsService(s, &countingTopics{})})
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Personal)
	}
	client := f.client("agent")
	hidden := call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": activity})
	expect(t, hidden.isError && hidden == call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": missingID}), "hidden: %s", hidden.text)
}

// 每个工具各自作为第一次调用：内容都还没有判定类别时，只开放了工作的客户端读得到工作的内容，读不到健康的。
func TestTopics_EveryToolJudgesOnItsFirstCall(t *testing.T) {
	for _, test := range []struct {
		name, tool string
		recall     bool
		args       func(unjudged) map[string]any
		want       func(unjudged) string
	}{
		{name: "search_memory recall", tool: "search_memory", recall: true,
			args: func(unjudged) map[string]any { return map[string]any{"query": "release plan", "limit": 50} }, want: func(u unjudged) string { return u.activity }},
		{name: "search_memory keywords", tool: "search_memory",
			args: func(unjudged) map[string]any { return map[string]any{"query": "release plan", "limit": 50} }, want: func(u unjudged) string { return u.activity }},
		{name: "get_timeline", tool: "get_timeline",
			args: func(unjudged) map[string]any { return map[string]any{"date": testDay} }, want: func(u unjudged) string { return u.activity }},
		{name: "get_memory", tool: "get_memory",
			args: func(unjudged) map[string]any { return map[string]any{"category": "work"} }, want: func(u unjudged) string { return u.memory }},
		{name: "search_observations recent", tool: "search_observations",
			args: func(unjudged) map[string]any { return nil }, want: func(unjudged) string { return "obs-work" }},
		{name: "search_observations keywords", tool: "search_observations",
			args: func(unjudged) map[string]any { return map[string]any{"query": "release"} }, want: func(unjudged) string { return "obs-work" }},
		{name: "get_observation", tool: "get_observation",
			args: func(unjudged) map[string]any { return map[string]any{"id": "obs-work"} }, want: func(unjudged) string { return "workwordx" }},
		{name: "get_evidence activity", tool: "get_evidence",
			args: func(u unjudged) map[string]any { return map[string]any{"kind": "activity", "id": u.activity} }, want: func(unjudged) string { return "obs-work" }},
		{name: "get_evidence memory", tool: "get_evidence",
			args: func(u unjudged) map[string]any { return map[string]any{"kind": "memory", "id": u.memory} }, want: func(u unjudged) string { return u.activity }},
	} {
		t.Run(test.name, func(t *testing.T) {
			s := openTestStore(t)
			seeded := seedUnjudged(t, s)
			options := fixtureOptions{classifier: topicsService(s, &countingTopics{})}
			if test.recall {
				options.recall = newTestRecall(t, s).source
			}
			f := newFixture(t, s, options)
			for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
				f.grant("agent", scope, domain.Personal)
			}
			result := call(t, f.client("agent"), test.tool, test.args(seeded))
			expect(t, !result.isError && strings.Contains(result.text, test.want(seeded)), "%s", result.text)
			expectAbsent(t, test.tool, result.text, seeded.clinicActivity, "obs-clinic", "healthwordx")
		})
	}
}
