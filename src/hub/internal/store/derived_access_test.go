package store

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 四类访问主体在活动、各分区记忆、笔记、证据查询与反向查询上的可见范围（ADR-0015）。规则与感知数据相同：
//   - 用户本人：全部；
//   - Amai 自己的引擎（本机的 local、用户选定的云端模型 cloudEngine）：L4 之外的全部，包括未分类的与 L3。
//     L0–L3 只用来限制下游 Agent，不限制引擎；云端引擎要先有用户的引擎授权；
//   - 下游 Agent（downstream）：必须有对应范围的授权，只读得到已分类、不超过上限的内容（默认 L1，L2 需额外确认），
//     读不到未分类、L3、L4。
//
// 对应 Tests/AmaiStoreTests/DerivedAccessTests.swift、AccessibilityDerivedTests.swift，
// 以及 AssistantAccessTests.swift 里用记忆验证的那一条。

// daEveryLevel：每个等级各一个，最后是未分类。
var daEveryLevel = []*domain.PrivacyLevel{l0, l1, l2, l3, l4, nil}

// daEngines：Amai 自己的两种引擎。它们的可见范围相同，所以相关的测试对两者各跑一遍。
var daEngines = []domain.Principal{local, cloudEngine}

func daName(level *domain.PrivacyLevel) string {
	if level == nil {
		return "unclassified"
	}
	return fmt.Sprintf("L%d", int(*level))
}

// daWritable：规则与导入给不出 L4（它只来自本地检测与用户）：这样的行先按 L3 写入，再由用户设成 L4。
func daWritable(level *domain.PrivacyLevel) *domain.PrivacyLevel {
	if level != nil && *level == domain.CloudProhibited {
		return l3
	}
	return level
}

// daAuthorizeEngine：用户选定这个云端模型作为引擎。本机引擎不需要这一步。
func daAuthorizeEngine(t *testing.T, s *Store) {
	t.Helper()
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
}

// daDenied 断言一次读取因为没有授权被拒绝，并核对被拒绝的主体与范围。
func daDenied(t *testing.T, scope string, principal domain.Principal, err error) {
	t.Helper()
	expectDenied(t, err, principal.Identifier(), scope)
}

// daExpectNoGrantPossible：引擎不按范围授权：给它设授权（想把它"收紧"到某个等级）是不允许的。
func daExpectNoGrantPossible(t *testing.T, s *Store, principal domain.Principal, scope domain.AccessScope) {
	t.Helper()
	err := s.SetGrant(ctxBg, principal, scope, domain.Personal, GrantOptions{}, at(0))
	if err == nil {
		t.Fatal("an engine must not take a scoped grant")
	}
	expectError(t, err, domain.ErrInvalidGrant)
}

// daExpectStoreError 对应 Swift 的 #expect(throws: StoreError.self)：必须失败，而且是存储层自己的错误。
func daExpectStoreError(t *testing.T, err error) {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) {
		t.Fatalf("error = %v, want a store error", err)
	}
}

// daEachEngine 对两种引擎各跑一遍（Swift 的 @Test(arguments: engines)）。
func daEachEngine(t *testing.T, body func(t *testing.T, engine domain.Principal)) {
	t.Helper()
	for _, engine := range daEngines {
		t.Run(engine.Identifier(), func(t *testing.T) { body(t, engine) })
	}
}

// daSecondWord 取"前缀 名字 其余"里的名字。
func daSecondWord(text string) string { return strings.Split(text, " ")[1] }

func daActivitySearch(s *Store, principal domain.Principal, configure func(q *ActivityQuery)) ([]ActivityRecord, error) {
	q := NewActivityQuery()
	if configure != nil {
		configure(&q)
	}
	return s.SearchActivities(ctxBg, principal, q)
}

func daMemorySearch(s *Store, principal domain.Principal, configure func(q *MemoryQuery)) ([]MemoryRecord, error) {
	q := NewMemoryQuery()
	if configure != nil {
		configure(&q)
	}
	return s.SearchMemories(ctxBg, principal, q)
}

// daActivity、daMemory 以给定主体按标识读取；不存在或不可见时为 nil。
func daActivity(t *testing.T, s *Store, principal domain.Principal, id string) *ActivityRecord {
	t.Helper()
	record, err := s.Activity(ctxBg, principal, id)
	noError(t, err)
	return record
}

func daMemory(t *testing.T, s *Store, principal domain.Principal, id string) *MemoryRecord {
	t.Helper()
	record, err := s.Memory(ctxBg, principal, id)
	noError(t, err)
	return record
}

// daID 取夹具里的标识；名字写错时测试失败（Swift 的 #require(ids[...])）。
func daID(t *testing.T, ids map[string]string, key string) string {
	t.Helper()
	id, ok := ids[key]
	if !ok {
		t.Fatalf("fixture has no %q", key)
	}
	return id
}

var daAllMemoryStatuses = []MemoryStatus{MemoryActive, MemoryRetired, MemoryMerged}

// MARK: ActivityAccessTests

// daSeededActivities：每个等级各一条活动，标题里带着等级名。返回 等级名 → 标识。
func daSeededActivities(t *testing.T) (*Store, map[string]string) {
	t.Helper()
	s := openStore(t)
	ids := map[string]string{}
	for index, level := range daEveryLevel {
		id := addActivity(t, s, activityWrite(
			float64(index)*1000, actTitle(fmt.Sprintf("活动 %s marker%d", daName(level), index)), actPrivacy(fixed(daWritable(level))),
		), nil, domain.AuthorSystem("legacy:extraction"))
		if level != nil && *level == domain.CloudProhibited {
			noError(t, s.SetActivityPrivacy(ctxBg, id, domain.CloudProhibited))
		}
		ids[daName(level)] = id
	}
	return s, ids
}

func daVisibleActivities(t *testing.T, s *Store, principal domain.Principal) []string {
	t.Helper()
	var out []string
	for _, a := range searchActivities(t, s, principal, nil) {
		out = append(out, daSecondWord(a.Title))
	}
	return out
}

func TestActivityAccess_OwnerSeesEverything(t *testing.T) {
	s, ids := daSeededActivities(t)
	sameSet(t, "visible", daVisibleActivities(t, s, owner), []string{"L0", "L1", "L2", "L3", "L4", "unclassified"})
	for name, id := range ids {
		if daActivity(t, s, owner, id) == nil {
			t.Fatalf("the owner cannot read the %s activity", name)
		}
	}
}

// 引擎读得到未分类与 L3（那些等级只限制下游 Agent），读不到 L4；也不能被授权记录"收紧"。
func TestActivityAccess_EnginesSeeEverythingExceptCloudProhibited(t *testing.T) {
	daEachEngine(t, func(t *testing.T, engine domain.Principal) {
		s, ids := daSeededActivities(t)
		daAuthorizeEngine(t, s)
		want := []string{"L0", "L1", "L2", "L3", "unclassified"}
		sameSet(t, "visible", daVisibleActivities(t, s, engine), want)
		equal(t, "L3 level", levelInt(requireActivity(t, s, engine, daID(t, ids, "L3")).PrivacyLevel), 3)
		requireActivity(t, s, engine, daID(t, ids, "unclassified"))
		if daActivity(t, s, engine, daID(t, ids, "L4")) != nil {
			t.Fatal("an engine read an L4 activity")
		}
		// 关键词、时间范围也带不出 L4 的那条。
		equal(t, "L4 by keyword", len(searchActivities(t, s, engine, func(q *ActivityQuery) { q.Keywords = "marker4" })), 0)
		equal(t, "L4 by keyword as owner", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Keywords = "marker4" })), 1)
		from, to := at(4000), at(4600)
		equal(t, "L4 by range", len(searchActivities(t, s, engine, func(q *ActivityQuery) { q.From, q.To = &from, &to })), 0)

		daExpectNoGrantPossible(t, s, engine, domain.ScopeActivity)
		sameSet(t, "visible after the refused grant", daVisibleActivities(t, s, engine), want)
	})
}

// 云端引擎必须有用户选择它时写下的引擎授权；本机引擎不需要。
func TestActivityAccess_CloudEngineNeedsTheUsersAuthorization(t *testing.T) {
	s, ids := daSeededActivities(t)
	equal(t, "local", len(daVisibleActivities(t, s, local)), 5)
	_, err := s.SearchActivities(ctxBg, cloudEngine, NewActivityQuery())
	daDenied(t, "engine", cloudEngine, err)
	_, err = s.Activity(ctxBg, cloudEngine, daID(t, ids, "L0"))
	daDenied(t, "engine", cloudEngine, err)
	_, err = daActivitySearch(s, cloudEngine, func(q *ActivityQuery) { q.Keywords = "the of" })
	daDenied(t, "engine", cloudEngine, err)
	// 给同名的下游 Agent 的授权不是引擎授权。
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	_, err = s.SearchActivities(ctxBg, cloudEngine, NewActivityQuery())
	daDenied(t, "engine", cloudEngine, err)

	daAuthorizeEngine(t, s)
	equal(t, "cloud engine", len(daVisibleActivities(t, s, cloudEngine)), 5)
	// 另一个云端模型没有被选中。
	other := domain.CloudEngine("other")
	_, err = s.SearchActivities(ctxBg, other, NewActivityQuery())
	daDenied(t, "engine", other, err)
	// 用户换掉它之后，它立刻读不到。
	noError(t, s.RevokeCloudEngine(ctxBg, "claude"))
	_, err = s.SearchActivities(ctxBg, cloudEngine, NewActivityQuery())
	daDenied(t, "engine", cloudEngine, err)
}

// 没有授权的下游 Agent 得到的是明确的拒绝，不是空结果。
func TestActivityAccess_DownstreamAgentWithoutGrantIsDenied(t *testing.T) {
	s, ids := daSeededActivities(t)
	_, err := s.SearchActivities(ctxBg, downstream, NewActivityQuery())
	daDenied(t, "activity", downstream, err)
	_, err = s.Activity(ctxBg, downstream, daID(t, ids, "L0"))
	daDenied(t, "activity", downstream, err)
	// 即使这次查询本来就不会有结果，也是拒绝。
	_, err = daActivitySearch(s, downstream, func(q *ActivityQuery) { q.Keywords = "the of" })
	daDenied(t, "activity", downstream, err)
	_, err = s.Activity(ctxBg, downstream, "not-a-uuid")
	daDenied(t, "activity", downstream, err)
	// 其他范围的授权不算数；同名云端引擎的授权也不算数。
	grantFully(t, s, downstream, domain.ScopeObservation, domain.Personal, GrantOptions{})
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	daAuthorizeEngine(t, s)
	_, err = s.SearchActivities(ctxBg, downstream, NewActivityQuery())
	daDenied(t, "activity", downstream, err)
}

// 下游 Agent：默认上限 L1；L2 需要额外授权；未分类、L3、L4 永远读不到。
func TestActivityAccess_DownstreamAgentSeesOnlyWhatItsGrantAllows(t *testing.T) {
	s, ids := daSeededActivities(t)
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Shareable, GrantOptions{})
	sameSet(t, "at L0", daVisibleActivities(t, s, downstream), []string{"L0"})
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	sameSet(t, "at L1", daVisibleActivities(t, s, downstream), []string{"L0", "L1"})
	for _, hidden := range []string{"L2", "L3", "L4", "unclassified"} {
		if daActivity(t, s, downstream, daID(t, ids, hidden)) != nil {
			t.Fatalf("the downstream agent read the %s activity", hidden)
		}
	}
	equal(t, "L1 level", levelInt(requireActivity(t, s, downstream, daID(t, ids, "L1")).PrivacyLevel), 1)
	// 时间范围、分类、关键词都不能把看不见的活动带出来。
	equal(t, "hidden by keyword", len(searchActivities(t, s, downstream, func(q *ActivityQuery) {
		q.Keywords = "marker2 marker3 marker4 marker5"
		q.Match = MatchAny
	})), 0)
	from, to := at(2000), at(9000)
	equal(t, "hidden by range", len(searchActivities(t, s, downstream, func(q *ActivityQuery) { q.From, q.To = &from, &to })), 0)
	equal(t, "by category", len(searchActivities(t, s, downstream, func(q *ActivityQuery) { q.Categories = []string{"work"} })), 2)

	grantFully(t, s, downstream, domain.ScopeActivity, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	sameSet(t, "at L2", daVisibleActivities(t, s, downstream), []string{"L0", "L1", "L2"})
	// L3 与 L4 不能授予下游 Agent。
	for _, level := range []domain.PrivacyLevel{domain.Restricted, domain.CloudProhibited} {
		daExpectStoreError(t, s.SetGrant(ctxBg, downstream, domain.ScopeActivity, level, GrantOptions{SensitiveConfirmed: true}, at(0)))
	}
	sameSet(t, "after the refused grants", daVisibleActivities(t, s, downstream), []string{"L0", "L1", "L2"})
	// 另一个下游 Agent 仍然没有授权。
	other := domain.External("other")
	_, err := s.SearchActivities(ctxBg, other, NewActivityQuery())
	daDenied(t, "activity", other, err)
}

// MARK: MemoryAccessTests

// daSeededMemories：work 分区每个等级各一条；health 有 L1 与 L2；goals 有一条 L0。返回 "分区/等级名" → 标识。
// 文字里的 token 依次是：work 的 L0–L4 为 token0–token4、未分类 token5，health 为 token6、token7，goals 为 token8。
func daSeededMemories(t *testing.T) (*Store, map[string]string) {
	t.Helper()
	s := openStore(t)
	ids := map[string]string{}
	add := func(category string, level *domain.PrivacyLevel) {
		key := category + "/" + daName(level)
		id := addMemory(t, s, memoryWrite(
			fmt.Sprintf("记忆 %s token%d", key, len(ids)), memCategory(category), memPrivacy(fixed(daWritable(level))),
		), nil, importer)
		if level != nil && *level == domain.CloudProhibited {
			noError(t, s.SetMemoryPrivacy(ctxBg, id, domain.CloudProhibited))
		}
		ids[key] = id
	}
	for _, level := range daEveryLevel {
		add("work", level)
	}
	add("health", l1)
	add("health", l2)
	add("goals", l0)
	return s, ids
}

func daVisibleMemories(t *testing.T, s *Store, principal domain.Principal, categories ...string) []string {
	t.Helper()
	var out []string
	for _, m := range searchMemories(t, s, principal, func(q *MemoryQuery) { q.Categories = categories }) {
		out = append(out, daSecondWord(m.Text))
	}
	return out
}

func TestMemoryAccess_OwnerSeesEverything(t *testing.T) {
	s, ids := daSeededMemories(t)
	equal(t, "visible", len(daVisibleMemories(t, s, owner)), 9)
	equal(t, "L4 level", levelInt(requireMemory(t, s, owner, daID(t, ids, "work/L4")).PrivacyLevel), 4)
}

// 引擎：所有分区里 L4 之外的全部，不需要、也不接受按分区的授权。
func TestMemoryAccess_EnginesSeeEverythingExceptCloudProhibited(t *testing.T) {
	daEachEngine(t, func(t *testing.T, engine domain.Principal) {
		s, ids := daSeededMemories(t)
		daAuthorizeEngine(t, s)
		sameSet(t, "visible", daVisibleMemories(t, s, engine), []string{
			"work/L0", "work/L1", "work/L2", "work/L3", "work/unclassified", "health/L1", "health/L2", "goals/L0",
		})
		requireMemory(t, s, engine, daID(t, ids, "work/L3"))
		requireMemory(t, s, engine, daID(t, ids, "work/unclassified"))
		if daMemory(t, s, engine, daID(t, ids, "work/L4")) != nil {
			t.Fatal("an engine read an L4 memory")
		}
		equal(t, "L4 by keyword", len(searchMemories(t, s, engine, func(q *MemoryQuery) { q.Keywords = "token4" })), 0)
		equal(t, "L3 by keyword", len(searchMemories(t, s, engine, func(q *MemoryQuery) { q.Keywords = "token3" })), 1)
		equal(t, "every status", len(searchMemories(t, s, engine, func(q *MemoryQuery) { q.Statuses = daAllMemoryStatuses })), 8)

		daExpectNoGrantPossible(t, s, engine, domain.ScopeMemory("health"))
		sameSet(t, "health", daVisibleMemories(t, s, engine, "health"), []string{"health/L1", "health/L2"})
	})
}

func TestMemoryAccess_CloudEngineNeedsTheUsersAuthorization(t *testing.T) {
	s, ids := daSeededMemories(t)
	_, err := s.SearchMemories(ctxBg, cloudEngine, NewMemoryQuery())
	daDenied(t, "engine", cloudEngine, err)
	_, err = daMemorySearch(s, cloudEngine, func(q *MemoryQuery) { q.Categories = []string{"work"} })
	daDenied(t, "engine", cloudEngine, err)
	_, err = s.Memory(ctxBg, cloudEngine, daID(t, ids, "work/L0"))
	daDenied(t, "engine", cloudEngine, err)
	// 下游 Agent 的分区授权不是引擎授权。
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	_, err = s.SearchMemories(ctxBg, cloudEngine, NewMemoryQuery())
	daDenied(t, "engine", cloudEngine, err)
	daAuthorizeEngine(t, s)
	equal(t, "visible", len(daVisibleMemories(t, s, cloudEngine)), 8)
}

func TestMemoryAccess_DownstreamAgentWithoutAnyGrantIsDenied(t *testing.T) {
	s, ids := daSeededMemories(t)
	_, err := s.SearchMemories(ctxBg, downstream, NewMemoryQuery())
	daDenied(t, "memory:general", downstream, err)
	_, err = daMemorySearch(s, downstream, func(q *MemoryQuery) { q.Categories = []string{"work"} })
	daDenied(t, "memory:work", downstream, err)
	_, err = s.Memory(ctxBg, downstream, daID(t, ids, "work/L0"))
	daDenied(t, "memory:work", downstream, err)
	// 活动与感知数据的授权不等于记忆的授权。
	grant(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	grant(t, s, downstream, domain.ScopeObservation, domain.Personal, GrantOptions{})
	_, err = s.SearchMemories(ctxBg, downstream, NewMemoryQuery())
	daDenied(t, "memory:general", downstream, err)
	// 不存在的标识：没有可以判断授权的分区，返回 nil。
	if daMemory(t, s, downstream, "m-missing") != nil {
		t.Fatal("a missing memory was returned")
	}
}

// 授权按分区：跨分区检索只返回有授权的分区，一个都没有才拒绝。
func TestMemoryAccess_CrossCategorySearchReturnsOnlyGrantedCategories(t *testing.T) {
	s, ids := daSeededMemories(t)
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	sameSet(t, "all categories", daVisibleMemories(t, s, downstream), []string{"work/L0", "work/L1"})
	sameSet(t, "three categories", daVisibleMemories(t, s, downstream, "work", "health", "goals"), []string{"work/L0", "work/L1"})
	_, err := daMemorySearch(s, downstream, func(q *MemoryQuery) { q.Categories = []string{"health"} })
	daDenied(t, "memory:health", downstream, err)
	_, err = daMemorySearch(s, downstream, func(q *MemoryQuery) { q.Categories = []string{"health", "goals"} })
	daDenied(t, "memory:health", downstream, err)
	// 按标识读取没有授权的分区里的记忆：拒绝。
	_, err = s.Memory(ctxBg, downstream, daID(t, ids, "health/L1"))
	daDenied(t, "memory:health", downstream, err)
	// 有授权的分区里超过上限、未分类、L3、L4 的：读不到。
	for _, hidden := range []string{"work/L2", "work/L3", "work/L4", "work/unclassified"} {
		if daMemory(t, s, downstream, daID(t, ids, hidden)) != nil {
			t.Fatalf("the downstream agent read %s", hidden)
		}
	}
	equal(t, "category", requireMemory(t, s, downstream, daID(t, ids, "work/L1")).Category, "work")
	// 关键词、状态筛选都带不出看不见的条目（token6 在没有授权的分区里）。
	equal(t, "hidden by keyword", len(searchMemories(t, s, downstream, func(q *MemoryQuery) {
		q.Keywords = "token2 token3 token4 token5 token6"
		q.Match = MatchAny
	})), 0)
	equal(t, "every status", len(searchMemories(t, s, downstream, func(q *MemoryQuery) { q.Statuses = daAllMemoryStatuses })), 2)

	// 各分区的上限彼此独立；L2 需要额外授权。
	grant(t, s, downstream, domain.ScopeMemory("health"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	grant(t, s, downstream, domain.ScopeMemory("goals"), domain.Shareable, GrantOptions{})
	sameSet(t, "three grants", daVisibleMemories(t, s, downstream), []string{"work/L0", "work/L1", "health/L1", "health/L2", "goals/L0"})
	noError(t, s.RemoveGrant(ctxBg, downstream, domain.ScopeMemory("work")))
	sameSet(t, "without work", daVisibleMemories(t, s, downstream), []string{"health/L1", "health/L2", "goals/L0"})
}

// 被合并掉的旧标识按保留的那条判断权限。
func TestMemoryAccess_MergedIdsFollowTheSurvivorsVisibility(t *testing.T) {
	s := openStore(t)
	kept := addMemory(t, s, memoryWrite("保留的", memPrivacy(fixed(l2))), nil, importer)
	old := addMemory(t, s, memoryWrite("旧的", memPrivacy(fixed(l0))), nil, importer)
	noError(t, s.MergeMemories(ctxBg, kept, []string{old}, user, at(1)))
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	if daMemory(t, s, downstream, old) != nil {
		t.Fatal("the merged id is readable although the survivor is above the ceiling")
	}
	equal(t, "survivor for the engine", requireMemory(t, s, local, old).ID, kept)
	// 保留的那条被用户设成 L4 之后，旧标识对引擎同样读不到。
	noError(t, s.SetMemoryPrivacy(ctxBg, kept, domain.CloudProhibited))
	if daMemory(t, s, local, old) != nil {
		t.Fatal("the merged id is readable by the engine although the survivor is L4")
	}
	equal(t, "survivor for the owner", requireMemory(t, s, owner, old).ID, kept)
}

// 历史版本里可能有用户已经改掉的内容：只有用户本人可读，引擎也不行。
func TestMemoryAccess_RevisionsAreOwnerOnly(t *testing.T) {
	s := openStore(t)
	id := addMemory(t, s, memoryWrite("初稿"), nil, agent)
	_, err := s.UpdateMemory(ctxBg, id, MemoryChange{Text: Str("改稿")}, nil, agent, at(1))
	noError(t, err)
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	daAuthorizeEngine(t, s)
	revisions, err := s.MemoryRevisions(ctxBg, owner, id)
	noError(t, err)
	equal(t, "revisions", len(revisions), 1)
	for _, principal := range append(append([]domain.Principal{}, daEngines...), downstream) {
		_, err := s.MemoryRevisions(ctxBg, principal, id)
		daDenied(t, "memory_revision", principal, err)
	}
}

// MARK: NoteAccessTests

// daAddNote：每个等级各一条。L4 只有用户本人能给，其余的按导入时的规则给。
func daAddNote(t *testing.T, s *Store, scope NoteScope, level *domain.PrivacyLevel) {
	t.Helper()
	var err error
	switch {
	case level != nil && *level == domain.CloudProhibited:
		_, err = s.CreateNote(ctxBg, scope, daName(level), &domain.PrivacyVerdict{Level: level, Basis: domain.BasisUser}, NoteAuthorUser, at(0))
	case level != nil:
		_, err = s.CreateNote(ctxBg, scope, daName(level), &domain.PrivacyVerdict{Level: level, Basis: domain.BasisRule("migration")}, NoteAuthorImporter, at(0))
	default:
		_, err = s.CreateNote(ctxBg, scope, daName(level), nil, NoteAuthorImporter, at(0))
	}
	noError(t, err)
}

func daSeededNotes(t *testing.T) *Store {
	t.Helper()
	s := openStore(t)
	for _, level := range daEveryLevel {
		daAddNote(t, s, CategoryNotes("work"), level)
		daAddNote(t, s, DayNotes("2026-10-19"), level)
	}
	daAddNote(t, s, CategoryNotes("health"), l1)
	return s
}

func daNoteBodies(t *testing.T, s *Store, scope NoteScope, principal domain.Principal) []string {
	t.Helper()
	notes, err := s.Notes(ctxBg, principal, scope)
	noError(t, err)
	out := make([]string, len(notes))
	for i, n := range notes {
		out[i] = n.Body
	}
	return out
}

// 引擎读得到所有位置上 L4 之外的笔记；云端引擎要先有引擎授权。
func TestNoteAccess_OwnerAndEngines(t *testing.T) {
	s := daSeededNotes(t)
	equalSlices(t, "owner", daNoteBodies(t, s, CategoryNotes("work"), owner), []string{"L0", "L1", "L2", "L3", "L4", "unclassified"})
	_, err := s.Notes(ctxBg, cloudEngine, CategoryNotes("work"))
	daDenied(t, "engine", cloudEngine, err)
	_, err = s.Notes(ctxBg, cloudEngine, DayNotes("2026-10-19"))
	daDenied(t, "engine", cloudEngine, err)
	daAuthorizeEngine(t, s)
	for _, engine := range daEngines {
		want := []string{"L0", "L1", "L2", "L3", "unclassified"}
		equalSlices(t, engine.Identifier()+" work", daNoteBodies(t, s, CategoryNotes("work"), engine), want)
		equalSlices(t, engine.Identifier()+" day", daNoteBodies(t, s, DayNotes("2026-10-19"), engine), want)
		equalSlices(t, engine.Identifier()+" health", daNoteBodies(t, s, CategoryNotes("health"), engine), []string{"L1"})
	}
}

// 下游 Agent：笔记与所在的位置同范围——分区的笔记按该分区的授权，某一天的笔记按活动记录的授权。
func TestNoteAccess_NotesFollowTheScopeTheyLiveIn(t *testing.T) {
	s := daSeededNotes(t)
	_, err := s.Notes(ctxBg, downstream, CategoryNotes("work"))
	daDenied(t, "memory:work", downstream, err)
	_, err = s.Notes(ctxBg, downstream, DayNotes("2026-10-19"))
	daDenied(t, "activity", downstream, err)
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	equalSlices(t, "work", daNoteBodies(t, s, CategoryNotes("work"), downstream), []string{"L0", "L1"})
	// 分区的授权不带来另一个分区，也不带来某一天的笔记。
	_, err = s.Notes(ctxBg, downstream, CategoryNotes("health"))
	daDenied(t, "memory:health", downstream, err)
	_, err = s.Notes(ctxBg, downstream, DayNotes("2026-10-19"))
	daDenied(t, "activity", downstream, err)
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	equalSlices(t, "day", daNoteBodies(t, s, DayNotes("2026-10-19"), downstream), []string{"L0", "L1", "L2"})
}

// 没有等级的笔记：引擎读得到，下游 Agent 读不到；用户设定等级后按等级开放，设成 L4 则只有用户本人读得到。
func TestNoteAccess_LevelsSetByTheUserDecideWhoReadsANote(t *testing.T) {
	s := openStore(t)
	id, err := s.CreateNote(ctxBg, CategoryNotes("work"), "手写的一段", nil, NoteAuthorUser, at(0))
	noError(t, err)
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	daAuthorizeEngine(t, s)
	readers := func() []bool {
		t.Helper()
		var result []bool
		for _, principal := range []domain.Principal{downstream, local, cloudEngine, owner} {
			result = append(result, len(daNoteBodies(t, s, CategoryNotes("work"), principal)) > 0)
		}
		return result
	}
	equalSlices(t, "unclassified", readers(), []bool{false, true, true, true})
	noError(t, s.SetNotePrivacy(ctxBg, id, domain.Personal))
	equalSlices(t, "L1", readers(), []bool{true, true, true, true})
	notes, err := s.Notes(ctxBg, downstream, CategoryNotes("work"))
	noError(t, err)
	if len(notes) == 0 || notes[0].PrivacyBasis == nil || *notes[0].PrivacyBasis != domain.BasisUser {
		t.Fatalf("notes = %+v, want the basis to be the user", notes)
	}
	noError(t, s.SetNotePrivacy(ctxBg, id, domain.Restricted))
	equalSlices(t, "L3", readers(), []bool{false, true, true, true})
	noError(t, s.SetNotePrivacy(ctxBg, id, domain.CloudProhibited))
	equalSlices(t, "L4", readers(), []bool{false, false, false, true})
	err = s.SetNotePrivacy(ctxBg, "n-missing", domain.Personal)
	var se *domain.Error
	if !errors.As(err, &se) || se.Kind != domain.KindNotFound || se.RecordKind != "note" || se.ID != "n-missing" {
		t.Fatalf("error = %v, want not found (note n-missing)", err)
	}
}

// L4 只来自本地检测与用户：导入不能给笔记标 L4。
func TestNoteAccess_ImportCannotMarkANoteCloudProhibited(t *testing.T) {
	s := openStore(t)
	_, err := s.CreateNote(
		ctxBg, CategoryNotes("work"), "x", &domain.PrivacyVerdict{Level: l4, Basis: domain.BasisRule("migration")}, NoteAuthorImporter, at(0),
	)
	daExpectStoreError(t, err)
	equal(t, "notes", rowCount(t, s, "note"), 0)
}

// MARK: EvidenceAccessTests

type daEvidenceFixture struct {
	store              *Store
	memory             string
	personalActivity   string
	restrictedActivity string
	prohibitedActivity string
	personalBlock      int64
	unclassifiedBlock  int64
}

// daEvidence：一条 L1 的记忆，证据里各种等级都有（共 9 条）：
// 活动 L1、活动 L3、活动 L4、一条随后被删除的活动；
// 感知数据 o-c-0.0（一行 L1、一行未分类，应用 L1）、o-c-100.0（内容与应用都是 L2，覆盖范围）、o-c-200.0（内容与应用都是 L4）；
// 内容块 L1、内容块未分类。
func daEvidence(t *testing.T) daEvidenceFixture {
	t.Helper()
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("可以看的一行\n没分类的一行"), withLevels(l1, nil), withAppLevel(l1)))
	mustWrite(t, s, capture(100, withText("敏感的一行"), withLevels(l2), withApp("Bank", "com.example.bank"), withAppLevel(l2)))
	mustWrite(t, s, capture(200, withText("不能发给云端的一行"), withLevels(l4), withApp("Vault", "com.example.vault"), withAppLevel(l4)))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	equal(t, "blocks of o-c-0.0", len(blocks), 2)
	system := domain.AuthorSystem("legacy:extraction")
	personal := addActivity(t, s, activityWrite(0, actPrivacy(fixed(l1))), nil, system)
	restricted := addActivity(t, s, activityWrite(1000, actPrivacy(fixed(l3))), nil, system)
	prohibited := addActivity(t, s, activityWrite(2000, actPrivacy(fixed(l3))), nil, system)
	noError(t, s.SetActivityPrivacy(ctxBg, prohibited, domain.CloudProhibited))
	doomed := addActivity(t, s, activityWrite(3000, actPrivacy(fixed(l1))), nil, system)
	memory := addMemory(t, s, memoryWrite("有各种证据的记忆", memPrivacy(fixed(l1))), []LinkWrite{
		KeyLink(ActivityTarget(personal)), KeyLink(ActivityTarget(restricted)), KeyLink(ActivityTarget(prohibited)),
		KeyLink(ActivityTarget(doomed)),
		KeyLink(ObservationTarget("o-c-0.0")), CoverageLink(ObservationTarget("o-c-100.0")),
		KeyLink(ObservationTarget("o-c-200.0")),
		KeyLink(BlockTarget(blocks[0])), KeyLink(BlockTarget(blocks[1])),
	}, importer)
	_, err := s.DeleteActivity(ctxBg, doomed, user)
	noError(t, err)
	return daEvidenceFixture{
		store: s, memory: memory, personalActivity: personal, restrictedActivity: restricted, prohibitedActivity: prohibited,
		personalBlock: blocks[0], unclassifiedBlock: blocks[1],
	}
}

// daEvidenceOf 读取证据；起点不可见时为 nil。
func daEvidenceOf(t *testing.T, s *Store, principal domain.Principal, source DerivedRef) *EvidenceList {
	t.Helper()
	list, err := s.Evidence(ctxBg, principal, source)
	noError(t, err)
	return list
}

// daRequireEvidence 读取证据；起点不可见时测试失败。
func daRequireEvidence(t *testing.T, s *Store, principal domain.Principal, source DerivedRef) *EvidenceList {
	t.Helper()
	list := daEvidenceOf(t, s, principal, source)
	if list == nil {
		t.Fatalf("%s %s has no evidence list for %s", source.Kind(), source.ID(), principal.Identifier())
	}
	return list
}

func daHasTarget(list *EvidenceList, target EvidenceTarget) bool {
	for _, l := range list.Links {
		if l.Target == target {
			return true
		}
	}
	return false
}

func daCountState(list *EvidenceList, state LinkState) int {
	n := 0
	for _, l := range list.Links {
		if l.State == state {
			n++
		}
	}
	return n
}

// daExpectTargets 核对证据的终点作为集合相同（没有重复）。
func daExpectTargets(t *testing.T, what string, list *EvidenceList, want ...EvidenceTarget) {
	t.Helper()
	got := map[EvidenceTarget]bool{}
	for _, l := range list.Links {
		got[l.Target] = true
	}
	ok := len(got) == len(want)
	for _, w := range want {
		ok = ok && got[w]
	}
	if !ok {
		t.Fatalf("%s = %v, want %v", what, list.Links, want)
	}
}

// daExpectHidden 核对"还有几条看不到的证据"；want 为 -1 表示不透露（nil）。
func daExpectHidden(t *testing.T, list *EvidenceList, want int) {
	t.Helper()
	switch {
	case want < 0 && list.HiddenCount != nil:
		t.Fatalf("hidden count = %d, want it withheld", *list.HiddenCount)
	case want >= 0 && (list.HiddenCount == nil || *list.HiddenCount != want):
		t.Fatalf("hidden count = %v, want %d", list.HiddenCount, want)
	}
}

func TestEvidenceAccess_OwnerSeesAllEvidence(t *testing.T) {
	f := daEvidence(t)
	evidence := daRequireEvidence(t, f.store, owner, MemoryRef(f.memory))
	equal(t, "links", len(evidence.Links), 9)
	daExpectHidden(t, evidence, 0)
	equal(t, "source deleted", daCountState(evidence, LinkSourceDeleted), 1)
	// 关键证据在前。
	equal(t, "last role", evidence.Links[len(evidence.Links)-1].Role, LinkCoverage)
	if daEvidenceOf(t, f.store, owner, MemoryRef("m-missing")) != nil {
		t.Fatal("a missing memory has an evidence list")
	}
}

// 引擎：看不到的只有 L4 的活动与内容全是 L4 的感知数据；L3 的活动、未分类的内容块、失效的关联都拿得到，
// 并且知道还有几条它看不到的证据。
func TestEvidenceAccess_EnginesSeeEvidenceExceptCloudProhibited(t *testing.T) {
	daEachEngine(t, func(t *testing.T, engine domain.Principal) {
		f := daEvidence(t)
		daAuthorizeEngine(t, f.store)
		evidence := daRequireEvidence(t, f.store, engine, MemoryRef(f.memory))
		equal(t, "links", len(evidence.Links), 7)
		equal(t, "L4 activity", daHasTarget(evidence, ActivityTarget(f.prohibitedActivity)), false)
		equal(t, "L4 observation", daHasTarget(evidence, ObservationTarget("o-c-200.0")), false)
		equal(t, "L3 activity", daHasTarget(evidence, ActivityTarget(f.restrictedActivity)), true)
		equal(t, "unclassified block", daHasTarget(evidence, BlockTarget(f.unclassifiedBlock)), true)
		equal(t, "L2 observation", daHasTarget(evidence, ObservationTarget("o-c-100.0")), true)
		equal(t, "has a source-deleted link", daCountState(evidence, LinkSourceDeleted) > 0, true)
		daExpectHidden(t, evidence, 2)
		// 返回的每一条，用同一个主体去读都读得到；没返回的都读不到。
		equal(t, "reads the L3 activity", daActivity(t, f.store, engine, f.restrictedActivity) != nil, true)
		equal(t, "reads the L4 activity", daActivity(t, f.store, engine, f.prohibitedActivity) != nil, false)
		equal(t, "reads o-c-0.0", observation(t, f.store, engine, "o-c-0.0") != nil, true)
		equal(t, "reads o-c-200.0", observation(t, f.store, engine, "o-c-200.0") != nil, false)
	})
}

// 下游 Agent：每一类证据按它在那个范围的授权过滤；看不到的不返回，也不告诉它还有多少。
func TestEvidenceAccess_DownstreamAgentSeesOnlyEvidenceItMayRead(t *testing.T) {
	f := daEvidence(t)
	s := f.store
	_, err := s.Evidence(ctxBg, downstream, MemoryRef(f.memory))
	daDenied(t, "memory:work", downstream, err)

	// 只有记忆分区的授权：读得到记忆，但活动与感知数据一条都看不到。
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	evidence := daRequireEvidence(t, s, downstream, MemoryRef(f.memory))
	equal(t, "links with only the memory grant", len(evidence.Links), 0)
	daExpectHidden(t, evidence, -1)

	grantFully(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	evidence = daRequireEvidence(t, s, downstream, MemoryRef(f.memory))
	// L3、L4 的活动与来源已删除的那条都不返回。
	equal(t, "links with the activity grant", len(evidence.Links), 1)
	equal(t, "the only link", evidence.Links[0].Target, ActivityTarget(f.personalActivity))

	grantFully(t, s, downstream, domain.ScopeObservation, domain.Personal, GrantOptions{})
	evidence = daRequireEvidence(t, s, downstream, MemoryRef(f.memory))
	// 内容与应用都是 L2 / L4 的感知数据、未分类的内容块：不返回。
	daExpectTargets(t, "targets at L1", evidence,
		ActivityTarget(f.personalActivity), ObservationTarget("o-c-0.0"), BlockTarget(f.personalBlock))
	equal(t, "all valid", daCountState(evidence, LinkValid), len(evidence.Links))
	daExpectHidden(t, evidence, -1)

	// 返回的每一条，用同一个主体去读都读得到；没返回的都读不到。
	equal(t, "reads o-c-0.0", observation(t, s, downstream, "o-c-0.0") != nil, true)
	equal(t, "reads o-c-100.0", observation(t, s, downstream, "o-c-100.0") != nil, false)
	equal(t, "reads o-c-200.0", observation(t, s, downstream, "o-c-200.0") != nil, false)
	equal(t, "reads the L3 activity", daActivity(t, s, downstream, f.restrictedActivity) != nil, false)

	// 授权到最高（L2）：多出 L2 的那条感知数据；未分类的内容块、L3 与 L4 的仍然没有。
	grantFully(t, s, downstream, domain.ScopeObservation, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	evidence = daRequireEvidence(t, s, downstream, MemoryRef(f.memory))
	daExpectTargets(t, "targets at L2", evidence,
		ActivityTarget(f.personalActivity), ObservationTarget("o-c-0.0"), ObservationTarget("o-c-100.0"), BlockTarget(f.personalBlock))
}

// 起点本身看不到时，证据查询什么都不返回；没有授权时是明确的拒绝。
func TestEvidenceAccess_EvidenceOfAnInvisibleSourceIsNotReturned(t *testing.T) {
	f := daEvidence(t)
	s := f.store
	_, err := s.Evidence(ctxBg, cloudEngine, MemoryRef(f.memory))
	daDenied(t, "engine", cloudEngine, err)
	daAuthorizeEngine(t, s)
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})

	// 记忆被调到 L3：下游 Agent 即使授权到最高也读不到；引擎照常。
	noError(t, s.SetMemoryPrivacy(ctxBg, f.memory, domain.Restricted))
	equal(t, "downstream at L3", daEvidenceOf(t, s, downstream, MemoryRef(f.memory)) != nil, false)
	for _, engine := range daEngines {
		equal(t, engine.Identifier()+" at L3", daEvidenceOf(t, s, engine, MemoryRef(f.memory)) != nil, true)
	}
	// 调到 L4：引擎也读不到，连同它的证据列表。
	noError(t, s.SetMemoryPrivacy(ctxBg, f.memory, domain.CloudProhibited))
	for _, engine := range daEngines {
		equal(t, engine.Identifier()+" at L4", daEvidenceOf(t, s, engine, MemoryRef(f.memory)) != nil, false)
	}
	equal(t, "owner at L4", daEvidenceOf(t, s, owner, MemoryRef(f.memory)) != nil, true)

	// 活动的证据：下游 Agent 按活动记录的授权。
	_, err = s.AddLinks(ctxBg, ActivityRef(f.personalActivity), []LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent, at(1))
	noError(t, err)
	_, err = s.Evidence(ctxBg, downstream, ActivityRef(f.personalActivity))
	daDenied(t, "activity", downstream, err)
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	// 没有感知数据的授权：活动读得到，它的证据看不到。
	equal(t, "downstream links of the L1 activity", len(daRequireEvidence(t, s, downstream, ActivityRef(f.personalActivity)).Links), 0)
	equal(t, "downstream evidence of the L3 activity", daEvidenceOf(t, s, downstream, ActivityRef(f.restrictedActivity)) != nil, false)
	for _, engine := range daEngines {
		equal(t, engine.Identifier()+" links of the L1 activity", len(daRequireEvidence(t, s, engine, ActivityRef(f.personalActivity)).Links), 1)
		equal(t, engine.Identifier()+" evidence of the L4 activity", daEvidenceOf(t, s, engine, ActivityRef(f.prohibitedActivity)) != nil, false)
	}
}

// 反向查询：只返回这个主体看得到的活动与记忆。
func TestEvidenceAccess_ReverseLookupIsFilteredBySourceVisibility(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("被引用的一行"), withLevels(l1), withAppLevel(l1)))
	target := ObservationTarget("o-c-0.0")
	link := []LinkWrite{KeyLink(target)}
	system := domain.AuthorSystem("legacy:extraction")
	personal := addActivity(t, s, activityWrite(0, actPrivacy(fixed(l1))), link, system)
	restricted := addActivity(t, s, activityWrite(1000, actPrivacy(fixed(l3))), link, system)
	prohibited := addActivity(t, s, activityWrite(2000, actPrivacy(fixed(l3))), link, system)
	noError(t, s.SetActivityPrivacy(ctxBg, prohibited, domain.CloudProhibited))
	work := addMemory(t, s, memoryWrite("工作记忆", memPrivacy(fixed(l1))), []LinkWrite{KeyLink(target), KeyLink(ActivityTarget(personal))}, importer)
	health := addMemory(t, s, memoryWrite("健康记忆", memCategory("health"), memPrivacy(fixed(l1))), link, importer)
	unclassified := addMemory(t, s, memoryWrite("没分类的记忆", memPrivacy(fixed(nil))), link, importer)
	// expectSources 核对引用方作为集合相同（没有重复）。
	expectSources := func(what string, principal domain.Principal, to EvidenceTarget, want ...DerivedRef) {
		t.Helper()
		references, err := s.References(ctxBg, principal, to)
		noError(t, err)
		got := map[DerivedRef]bool{}
		for _, r := range references {
			got[r.Source] = true
		}
		ok := len(got) == len(want)
		for _, w := range want {
			ok = ok && got[w]
		}
		if !ok {
			t.Fatalf("%s = %v, want %v", what, references, want)
		}
	}

	expectSources("owner", owner, target,
		ActivityRef(personal), ActivityRef(restricted), ActivityRef(prohibited), MemoryRef(work), MemoryRef(health), MemoryRef(unclassified))
	// 引擎：L4 的活动之外的全部，包括 L3 的活动与没分类的记忆。云端引擎没有引擎授权时被拒绝。
	_, err := s.References(ctxBg, cloudEngine, target)
	daDenied(t, "engine", cloudEngine, err)
	_, err = s.References(ctxBg, cloudEngine, ActivityTarget(personal))
	daDenied(t, "engine", cloudEngine, err)
	daAuthorizeEngine(t, s)
	for _, engine := range daEngines {
		expectSources(engine.Identifier(), engine, target,
			ActivityRef(personal), ActivityRef(restricted), MemoryRef(work), MemoryRef(health), MemoryRef(unclassified))
		expectSources(engine.Identifier()+" by activity", engine, ActivityTarget(personal), MemoryRef(work))
	}

	// 下游 Agent 一个范围的授权都没有：拒绝。
	_, err = s.References(ctxBg, downstream, target)
	daDenied(t, "activity", downstream, err)
	_, err = s.References(ctxBg, downstream, ActivityTarget(personal))
	daDenied(t, "memory:general", downstream, err)
	// 感知数据的授权不等于能看到谁引用了它。
	grant(t, s, downstream, domain.ScopeObservation, domain.Personal, GrantOptions{})
	_, err = s.References(ctxBg, downstream, target)
	daDenied(t, "activity", downstream, err)

	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	// 同一分区里没分类的那条记忆不返回。
	expectSources("downstream with work", downstream, target, MemoryRef(work))
	expectSources("downstream with work, by activity", downstream, ActivityTarget(personal), MemoryRef(work))
	grant(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	// 没有判定过类别的活动按涉及全部类别处理；判定为工作之后，开放了工作就看得到。
	expectSources("downstream with activity", downstream, target, MemoryRef(work))
	topic := domain.TopicsOf("work")
	noError(t, s.SetActivityTopics(ctxBg, personal, &topic))
	expectSources("downstream with activity about work", downstream, target, ActivityRef(personal), MemoryRef(work))
	grant(t, s, downstream, domain.ScopeMemory("health"), domain.Personal, GrantOptions{})
	expectSources("downstream with health", downstream, target, ActivityRef(personal), MemoryRef(work), MemoryRef(health))

	// 来源已删除的关联给用户本人与引擎，不给下游 Agent。
	_, err = s.DeleteActivity(ctxBg, personal, user)
	noError(t, err)
	references, err := s.References(ctxBg, owner, ActivityTarget(personal))
	noError(t, err)
	equal(t, "owner references to the deleted activity", len(references), 1)
	equal(t, "state", references[0].State, LinkSourceDeleted)
	for _, engine := range daEngines {
		references, err := s.References(ctxBg, engine, ActivityTarget(personal))
		noError(t, err)
		equal(t, engine.Identifier()+" references to the deleted activity", len(references), 1)
	}
	references, err = s.References(ctxBg, downstream, ActivityTarget(personal))
	noError(t, err)
	equal(t, "downstream references to the deleted activity", len(references), 0)
}

// 运行记录与删除预览只有用户本人可读。
func TestEvidenceAccess_RunRecordsAndErasePreviewAreOwnerOnly(t *testing.T) {
	s := openStore(t)
	daAuthorizeEngine(t, s)
	noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: "run-1", Mode: "incremental", Executor: "native"}, at(0)))
	for _, principal := range append(append([]domain.Principal{}, daEngines...), downstream) {
		_, err := s.AgentRun(ctxBg, principal, "run-1")
		daDenied(t, "agent_run", principal, err)
		_, err = s.RunWrites(ctxBg, principal, "run-1")
		daDenied(t, "agent_run", principal, err)
		_, err = s.PreviewErase(ctxBg, principal, at(0), at(1))
		daDenied(t, "erase_preview", principal, err)
	}
	run, err := s.AgentRun(ctxBg, owner, "run-1")
	noError(t, err)
	if run == nil {
		t.Fatal("the owner cannot read the run")
	}
}

// MARK: AccessibilityDerivedTests
// 辅助功能内容与文字识别内容同样参与派生数据的等级、证据的可见性与反向查询。

// daSeededAccessibility：一条窗口感知数据，文字识别的一块是 L1，辅助功能的一块是 L2。返回两块的标识。
func daSeededAccessibility(t *testing.T) (s *Store, ocr, ax int64) {
	t.Helper()
	s = openStore(t)
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c1", WallTime: at(0), MonoTime: 1, TriggerKind: "click", Origin: "test",
		Observations: []ObservationWrite{{
			ID: "obs", Scope: "window", WindowID: u32(3),
			Context: ContextWrite{
				AppName: Str("Mail"), BundleID: Str("com.apple.mail"), WindowTitle: Str("收件箱"),
				AppPrivacy: verdict(l1), TitlePrivacy: verdict(l1), CloudCheck: "test",
			},
			Blocks:   []BlockWrite{{Text: "会议改到周五", Privacy: verdict(l1), CloudCheck: "test"}},
			OCRState: "fresh", RedactionVersion: 1,
			AXBlocks: []BlockWrite{{Text: "工资条附件 预览", Privacy: verdict(l2), CloudCheck: "test"}}, AXState: "fresh",
		}},
	}})
	detail := requireObservation(t, s, owner, "obs")
	if len(detail.Blocks) == 0 || len(detail.AXBlocks) == 0 {
		t.Fatalf("blocks = %d, ax blocks = %d, want both present", len(detail.Blocks), len(detail.AXBlocks))
	}
	return s, detail.Blocks[0].ID, detail.AXBlocks[0].ID
}

// daMailActivity 对应两条测试里相同的那条活动：继承、声明 L1，由一次 Agent 运行写入。
func daMailActivity(t *testing.T, s *Store, links []LinkWrite) string {
	t.Helper()
	outcome, err := s.UpsertActivity(ctxBg, ActivityWrite{
		Day: "2026-10-19", Start: at(-100), End: at(100), Title: "处理邮件", Summary: "", Category: "work", Privacy: inherited(l1),
	}, links, domain.AuthorAgent("r1"), at(0))
	noError(t, err)
	if outcome.ID == "" {
		t.Fatalf("activity was not written: %+v", outcome)
	}
	return outcome.ID
}

func TestAccessibilityDerived_CitingTheWholeObservationTakesTheAccessibilityLevel(t *testing.T) {
	s, _, ax := daSeededAccessibility(t)
	id := daMailActivity(t, s, []LinkWrite{KeyLink(ObservationTarget("obs"))})
	equal(t, "level", levelOfActivity(t, s, id), 2)
	// 调高辅助功能内容块的等级：传播到引用整条感知数据的活动。
	_, err := s.SetBlockPrivacy(ctxBg, []int64{ax}, l3, domain.BasisUser, noOpts)
	noError(t, err)
	equal(t, "level after raising the accessibility block", levelOfActivity(t, s, id), 3)
}

func TestAccessibilityDerived_ReferencesAndEvidenceSeeAccessibilityBlocks(t *testing.T) {
	s, _, ax := daSeededAccessibility(t)
	id := daMailActivity(t, s, []LinkWrite{KeyLink(BlockTarget(ax))})
	// 查询整条感知数据被谁引用时，指向其中辅助功能内容块的关联也算。
	references, err := s.References(ctxBg, owner, ObservationTarget("obs"))
	noError(t, err)
	equal(t, "references", len(references), 1)
	equal(t, "source", references[0].Source, ActivityRef(id))
	// 下游 Agent 只有 L1 的授权：辅助功能内容块（L2）不在证据里，文字识别的那块从来没被引用。
	reader := domain.External("t")
	grantFully(t, s, reader, domain.ScopeActivity, domain.Personal, GrantOptions{})
	grantFully(t, s, reader, domain.ScopeObservation, domain.Personal, GrantOptions{})
	if daActivity(t, s, reader, id) != nil {
		t.Fatal("the downstream agent read an activity whose level comes from an L2 accessibility block")
	}
}

// MARK: AssistantAccessTests 里用记忆验证的那一条（感知数据的版本在 access_test.go）

// 助手按下游规则读取：没有授权被拒绝；未分类读不到；上限之上读不到。
func TestAssistantAccess_TheAssistantFollowsDownstreamRulesForMemories(t *testing.T) {
	s := openStore(t)
	assistant := domain.Assistant()
	memory := func(text string, level *domain.PrivacyLevel) string {
		t.Helper()
		return addMemory(t, s, MemoryWrite{Category: "work", Text: text, Privacy: fixed(level)}, nil, importer)
	}
	open := memory("公开的论文", l0)
	ordinary := memory("普通的工作内容", l1)
	confidential := memory("机密报价", l2)
	unclassified := memory("还没有分类", nil)
	_, err := s.SearchMemories(ctxBg, assistant, NewMemoryQuery())
	daExpectStoreError(t, err)
	noError(t, s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{
		domain.ScopeMemory("work"): domain.Personal,
	}), at(0)))
	visible := memoryIDs(searchMemories(t, s, assistant, nil))
	sameSet(t, "visible", visible, []string{open, ordinary})
	for _, id := range visible {
		if id == confidential || id == unclassified {
			t.Fatalf("the assistant read %s", id)
		}
	}
	if daMemory(t, s, assistant, unclassified) != nil {
		t.Fatal("the assistant read an unclassified memory")
	}
}
