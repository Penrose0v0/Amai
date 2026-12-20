package store

import (
	"errors"
	"sort"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据各测试文件共用的夹具，与 Tests/AmaiStoreTests/DerivedDataTests.swift 开头的辅助函数一一对应。
// 时间与感知数据的构造（at、capture、verdict）在 helpers_test.go。

var (
	// downstream：下游 Agent（MCP 客户端等）：按范围授权，只读得到已分类、不超过上限的内容。与 helpers_test.go 的 cloud 是同一个主体。
	downstream = domain.External("claude")
	// cloudEngine：用户选定的云端模型，作为 Amai 自己的引擎；要先有引擎授权。本机引擎是 helpers_test.go 的 local。
	cloudEngine = domain.CloudEngine("claude")
	// agent：一次 Agent 运行。
	agent    = domain.AuthorAgent("run-1")
	user     = domain.AuthorUser()
	importer = domain.AuthorImporter()
)

// fixed：规则给定的等级（导入、兜底时间线）：不随来源变化。Agent 的写入不能用它；L4 也不能这样给。
func fixed(level *domain.PrivacyLevel) DerivedPrivacy {
	return FixedPrivacy(domain.PrivacyVerdict{Level: level, Basis: domain.BasisRule("test")})
}

// inherited：写入方（模型）声明的等级，L0–L3；nil 表示没有声明。实际的等级还要与关键证据里已有的等级取高。
func inherited(level *domain.PrivacyLevel) DerivedPrivacy {
	return InheritedPrivacy(PrivacyFloor{Level: level})
}

type activityOption func(*ActivityWrite)

func actID(id string) activityOption        { return func(a *ActivityWrite) { a.ID = &id } }
func actTitle(s string) activityOption      { return func(a *ActivityWrite) { a.Title = s } }
func actSummary(s string) activityOption    { return func(a *ActivityWrite) { a.Summary = s } }
func actCategory(s string) activityOption   { return func(a *ActivityWrite) { a.Category = s } }
func actApps(apps ...string) activityOption { return func(a *ActivityWrite) { a.Apps = apps } }
func actStatus(s ActivityStatus) activityOption {
	return func(a *ActivityWrite) { a.Status = s }
}
func actPrivacy(p DerivedPrivacy) activityOption { return func(a *ActivityWrite) { a.Privacy = p } }
func actDuration(seconds float64) activityOption {
	return func(a *ActivityWrite) { a.End = a.Start.Add(at(seconds).Sub(at(0))) }
}

// activityWrite 对应 Swift 的 activityWrite(_:duration:…)：默认 600 秒、标题"编写存储层"、继承 L1。
// actDuration 要放在其他选项之前或之后都可以：它按 Start 重新算 End。
func activityWrite(start float64, opts ...activityOption) ActivityWrite {
	confidence := 0.8
	a := ActivityWrite{
		Day: "2026-10-19", Start: at(start), End: at(start + 600), Title: "编写存储层", Summary: "实现 activity 与 memory 的表结构",
		Category: "work", Apps: []string{"com.apple.dt.Xcode"}, Confidence: &confidence, Status: ActivityClosed, Privacy: inherited(l1),
	}
	for _, o := range opts {
		o(&a)
	}
	return a
}

type memoryOption func(*MemoryWrite)

func memCategory(s string) memoryOption { return func(m *MemoryWrite) { m.Category = s } }
func memSection(s string) memoryOption  { return func(m *MemoryWrite) { m.Section = &s } }
func memAttributes(a map[string]string) memoryOption {
	return func(m *MemoryWrite) { m.Attributes = a }
}
func memSourceDays(days ...string) memoryOption { return func(m *MemoryWrite) { m.SourceDays = days } }
func memPrivacy(p DerivedPrivacy) memoryOption  { return func(m *MemoryWrite) { m.Privacy = p } }

// memoryWrite 对应 Swift 的 memoryWrite(_:category:…)：默认 work 分区、继承 L1。
func memoryWrite(text string, opts ...memoryOption) MemoryWrite {
	m := MemoryWrite{Category: "work", Text: text, Privacy: inherited(l1)}
	for _, o := range opts {
		o(&m)
	}
	return m
}

// addActivity 新建一条活动并返回标识（默认由 agent 写入，时间取 at(0)）。
func addActivity(t *testing.T, s *Store, write ActivityWrite, links []LinkWrite, author domain.WriteAuthor) string {
	t.Helper()
	outcome, err := s.UpsertActivity(ctxBg, write, links, author, at(0))
	noError(t, err)
	if outcome.ID == "" {
		t.Fatalf("activity was not written: %+v", outcome)
	}
	return outcome.ID
}

// addMemory 新建一条记忆并返回标识。
func addMemory(t *testing.T, s *Store, write MemoryWrite, links []LinkWrite, author domain.WriteAuthor) string {
	t.Helper()
	creation, err := s.CreateMemory(ctxBg, write, links, author, at(0))
	noError(t, err)
	return creation.ID
}

// blockIDsOf 返回一条感知数据的内容块标识（以用户本人读取）。
func blockIDsOf(t *testing.T, s *Store, observationID string) []int64 {
	t.Helper()
	return blockIDs(requireObservation(t, s, owner, observationID).Blocks)
}

// linksOf 返回一条派生数据的全部来源关联（以用户本人读取）。
func linksOf(t *testing.T, s *Store, source DerivedRef) []EvidenceLink {
	t.Helper()
	list, err := s.Evidence(ctxBg, owner, source)
	noError(t, err)
	if list == nil {
		t.Fatalf("%s %s has no evidence list", source.Kind(), source.ID())
	}
	return list.Links
}

// rowCount 直接数表里的行，用来确认失败的写入没有留下半截数据。
func rowCount(t *testing.T, s *Store, table string) int {
	t.Helper()
	return count(t, s, "SELECT COUNT(*) FROM "+table)
}

func searchMemories(t *testing.T, s *Store, principal domain.Principal, configure func(q *MemoryQuery)) []MemoryRecord {
	t.Helper()
	q := NewMemoryQuery()
	if configure != nil {
		configure(&q)
	}
	out, err := s.SearchMemories(ctxBg, principal, q)
	noError(t, err)
	return out
}

func searchActivities(t *testing.T, s *Store, principal domain.Principal, configure func(q *ActivityQuery)) []ActivityRecord {
	t.Helper()
	q := NewActivityQuery()
	if configure != nil {
		configure(&q)
	}
	out, err := s.SearchActivities(ctxBg, principal, q)
	noError(t, err)
	return out
}

// requireMemory、requireActivity 以给定主体读取；读不到时测试失败。
func requireMemory(t *testing.T, s *Store, principal domain.Principal, id string) MemoryRecord {
	t.Helper()
	record, err := s.Memory(ctxBg, principal, id)
	noError(t, err)
	if record == nil {
		t.Fatalf("memory %s is missing for %s", id, principal.Identifier())
	}
	return *record
}

func requireActivity(t *testing.T, s *Store, principal domain.Principal, id string) ActivityRecord {
	t.Helper()
	record, err := s.Activity(ctxBg, principal, id)
	noError(t, err)
	if record == nil {
		t.Fatalf("activity %s is missing for %s", id, principal.Identifier())
	}
	return *record
}

// levelOfActivity、levelOfMemory 返回等级的整数写法；未分类是 -1。
func levelOfActivity(t *testing.T, s *Store, id string) int {
	t.Helper()
	return levelInt(requireActivity(t, s, owner, id).PrivacyLevel)
}

func levelOfMemory(t *testing.T, s *Store, id string) int {
	t.Helper()
	return levelInt(requireMemory(t, s, owner, id).PrivacyLevel)
}

// expectProtected 断言一次写入因为用户修改保护被拒绝，核对标识并返回原因。
func expectProtected(t *testing.T, id string, err error) string {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) || se.Kind != domain.KindUserProtected {
		t.Fatalf("error = %v, want user-protected", err)
	}
	if se.ID != id {
		t.Fatalf("protected id = %q, want %q", se.ID, id)
	}
	return se.Reason
}

// expectInvalidWrite 断言一次写入因为不合法被拒绝。
func expectInvalidWrite(t *testing.T, err error) {
	t.Helper()
	expectError(t, err, domain.ErrInvalidWrite)
}

func memoryIDs(records []MemoryRecord) []string {
	out := make([]string, len(records))
	for i, r := range records {
		out[i] = r.ID
	}
	return out
}

func activityIDs(records []ActivityRecord) []string {
	out := make([]string, len(records))
	for i, r := range records {
		out[i] = r.ID
	}
	return out
}

func sortedStrings(values []string) []string {
	out := append([]string{}, values...)
	sort.Strings(out)
	return out
}

// sameSet 核对两组字符串作为集合相同。
func sameSet(t *testing.T, what string, got, want []string) {
	t.Helper()
	equalSlices(t, what, sortedStrings(got), sortedStrings(want))
}
