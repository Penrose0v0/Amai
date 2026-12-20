package mcpserver

import (
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 感知数据工具：访问由主数据库按客户端（外部主体）强制，逐内容块过滤。
// 移植自 Tests/AmaiMCPTests/MCPObservationTests.swift 与 MCPOnDemandClassificationTests.swift。

// refusedWithoutGrant
func TestObservations_RefusedWithoutGrant(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	client := f.client(desktop)
	result := call(t, client, "search_observations", nil)
	expect(t, result.isError && strings.Contains(result.text, "has not been granted") && !strings.Contains(result.text, "release"), "search: %s", result.text)
	expect(t, call(t, client, "get_observation", map[string]any{"id": "obs-1"}).isError, "get_observation without a grant")
}

// filteredByGrant
func TestObservations_OnlyBlocksWithinTheCeiling(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	client := f.client(desktop)

	search := call(t, client, "search_observations", map[string]any{"query": "project"})
	expect(t, !search.isError, "search: %s", search.text)
	expect(t, strings.Contains(search.text, "obs-1") && strings.Contains(search.text, `"partial" : true`), "search: %s", search.text)
	detail := call(t, client, "get_observation", map[string]any{"id": "obs-1"})
	expect(t, strings.Contains(detail.text, "release") && strings.Contains(detail.text, "project"), "detail: %s", detail.text)
	for _, hidden := range []string{"salary", "工资条", "unknown", "来历不明", "私人页面"} {
		expect(t, !strings.Contains(search.text, hidden), "%s leaked through search", hidden)
		expect(t, !strings.Contains(detail.text, hidden), "%s leaked through get_observation", hidden)
	}
	// 只命中看不到的块：搜不到。
	none := call(t, client, "search_observations", map[string]any{"query": "salary"})
	expect(t, !strings.Contains(none.text, "obs-1"), "salary search: %s", none.text)
	// 授权是按客户端的：另一个客户端仍被拒绝。
	expect(t, call(t, f.client("another-agent"), "search_observations", nil).isError, "another client searched")
}

// failClosed（主数据库缺失在 Host 里不存在）
func TestObservations_SwitchOffFailsClosed(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{disabled: true})
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	result := call(t, f.client(desktop), "search_observations", nil)
	expect(t, result.isError && strings.Contains(result.text, "turned off"), "disabled: %s", result.text)
}

// badArguments
func TestObservations_BadArgumentsAreToolErrors(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	client := f.client(desktop)
	from := call(t, client, "search_observations", map[string]any{"from": "上周"})
	expect(t, from.isError && from.text == "from must be an ISO 8601 time such as 2026-11-27T09:30:00+09:00", "from: %s", from.text)
	expect(t, call(t, client, "get_observation", map[string]any{}).text == "id is required", "missing id")
	nope := call(t, client, "get_observation", map[string]any{"id": "nope"})
	expect(t, nope.isError && nope.text == "No such observation, or this client may not read it", "nope: %s", nope.text)
	ranged := call(t, client, "search_observations", map[string]any{"from": "2026-10-19T00:00:00Z", "to": "2026-10-20T00:00:00Z", "limit": 1e300})
	expect(t, !ranged.isError && strings.Contains(ranged.text, "obs-1"), "ranged: %s", ranged.text)
	fractional := call(t, client, "search_observations", map[string]any{"from": "2026-10-19T09:00:00.500+09:00"})
	expect(t, !fractional.isError, "fractional seconds: %s", fractional.text)
}

// MARK: 按需分类（MCPOnDemandClassificationTests）

func classifiedFixture(t *testing.T, level *domain.PrivacyLevel, authorize bool) (*fixture, *fakeClassifier) {
	t.Helper()
	s := openTestStore(t)
	seedObservation(t, s)
	if authorize {
		noError(t, s.AuthorizeCloudEngine(ctxBg, "fake-cloud", false, base))
	}
	fake := &fakeClassifier{level: level}
	service := newService(s, fake)
	t.Cleanup(service.Close)
	f := newFixture(t, s, fixtureOptions{classifier: service})
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	return f, fake
}

// classifiedThenDelivered
func TestOnDemand_ClassifiedThenDelivered(t *testing.T) {
	f, _ := classifiedFixture(t, domain.Level(domain.Personal), true)
	detail := call(t, f.client(desktop), "get_observation", map[string]any{"id": "obs-1"})
	expect(t, strings.Contains(detail.text, "unknown") && !strings.Contains(detail.text, "salary"), "detail: %s", detail.text)
	stats, err := f.store.PrivacyClassificationStats(ctxBg, time.Unix(0, 0))
	noError(t, err)
	expect(t, len(stats) > 0 && strings.HasPrefix(stats[0].Trigger, "downstream"), "stats: %+v", stats)
}

// 带关键词的检索：命中的未分类块经分类后交付。
func TestOnDemand_KeywordSearchClassifiesMatchedBlocks(t *testing.T) {
	f, fake := classifiedFixture(t, domain.Level(domain.Shareable), true)
	search := call(t, f.client(desktop), "search_observations", map[string]any{"query": "unknown"})
	expect(t, strings.Contains(search.text, "unknown"), "search: %s", search.text)
	expect(t, fake.calls.Load() > 0, "the classifier was not called")
}

// failedIsWithheld
func TestOnDemand_FailedIsWithheld(t *testing.T) {
	f, _ := classifiedFixture(t, nil, true)
	client := f.client(desktop)
	detail := call(t, client, "get_observation", map[string]any{"id": "obs-1"})
	expect(t, !strings.Contains(detail.text, "unknown"), "detail: %s", detail.text)
	search := call(t, client, "search_observations", map[string]any{"query": "unknown"})
	expect(t, !strings.Contains(search.text, "unknown"), "search: %s", search.text)
}

// unauthorizedIsWithheld
func TestOnDemand_UnauthorizedEngineIsNotCalled(t *testing.T) {
	f, fake := classifiedFixture(t, domain.Level(domain.Shareable), false)
	detail := call(t, f.client(desktop), "get_observation", map[string]any{"id": "obs-1"})
	expect(t, !strings.Contains(detail.text, "unknown"), "detail: %s", detail.text)
	expect(t, fake.calls.Load() == 0, "the unauthorized classifier was called")
}

// classifiedAboveCeiling
func TestOnDemand_ClassifiedAboveCeilingStaysHidden(t *testing.T) {
	f, _ := classifiedFixture(t, domain.Level(domain.Sensitive), true)
	search := call(t, f.client(desktop), "search_observations", map[string]any{"query": "unknown"})
	expect(t, !strings.Contains(search.text, "unknown"), "search: %s", search.text)
}

// 派生数据（记忆、活动、笔记）同样先分类再交付；L4 永远不交付（分类器给的等级不能把用户设定的 L4 降下来）。
func TestOnDemand_DerivedDataClassifiedThenDelivered(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	noError(t, s.AuthorizeCloudEngine(ctxBg, "fake-cloud", false, base))
	fake := &fakeClassifier{level: domain.Level(domain.Shareable)}
	service := newService(s, fake)
	t.Cleanup(service.Close)
	f := newFixture(t, s, fixtureOptions{classifier: service})
	f.grant(desktop, domain.ScopeMemory("general"), domain.Sensitive)
	f.grant(desktop, domain.ScopeActivity, domain.Personal)
	client := f.client(desktop)

	general := call(t, client, "get_memory", map[string]any{"category": "general"})
	expect(t, strings.Contains(general.text, "mystery project fact"), "classified memory not delivered: %s", general.text)
	expectAbsent(t, "general", general.text, "vault", "passphrase", "Zephyrine")
	timeline := call(t, client, "get_timeline", map[string]any{"date": testDay})
	expect(t, strings.Contains(timeline.text, "Unsorted browsing") && strings.Contains(timeline.text, "scribble"), "timeline: %s", timeline.text)
	search := call(t, client, "search_memory", map[string]any{"query": "vault passphrase project"})
	expectAbsent(t, "search", search.text, "vault", "passphrase")
}
