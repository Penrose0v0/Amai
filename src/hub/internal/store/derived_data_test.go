package store

import (
	"database/sql"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 活动记录、长期记忆、笔记与来源关联的读写语义，与 Tests/AmaiStoreTests/DerivedDataTests.swift 一一对应。
// 访问控制、生命周期与隐私等级在各自的文件里。公共夹具在 helpers_test.go 与 derived_helpers_test.go；
// 这个文件自己的辅助函数都以 dd 开头。
//
// Swift 的写入默认取 Date() 作为时间；这里一律显式给出 at(n)，原测试依赖时间先后的地方给递增的值。

// ddObs：指向一条感知数据的关键证据。
func ddObs(id string) LinkWrite { return KeyLink(ObservationTarget(id)) }

// ddMem：由 agent 新建一条记忆并返回标识（对应 Swift 的 store.addMemory(text, …)）。
func ddMem(t *testing.T, s *Store, text string, opts ...memoryOption) string {
	t.Helper()
	return addMemory(t, s, memoryWrite(text, opts...), nil, agent)
}

// ddAct：由 agent 新建一条活动并返回标识（对应 Swift 的 store.addActivity(write, links:)）。
func ddAct(t *testing.T, s *Store, write ActivityWrite, links ...LinkWrite) string {
	t.Helper()
	return addActivity(t, s, write, links, agent)
}

func ddTime(t *testing.T, what string, got, want time.Time) {
	t.Helper()
	if !got.Equal(want) {
		t.Fatalf("%s = %v, want %v", what, got, want)
	}
}

func ddTimePtr(t *testing.T, what string, got *time.Time, want time.Time) {
	t.Helper()
	if got == nil {
		t.Fatalf("%s = nil, want %v", what, want)
	}
	ddTime(t, what, *got, want)
}

func ddDeepEqual(t *testing.T, what string, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("%s = %#v, want %#v", what, got, want)
	}
}

func ddTrue(t *testing.T, what string, ok bool) {
	t.Helper()
	if !ok {
		t.Fatalf("%s: expected true", what)
	}
}

// ddStoreError 断言 err 是存储层的错误（Swift 的 #expect(throws: StoreError.self)）并返回它。
func ddStoreError(t *testing.T, err error) *domain.Error {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) {
		t.Fatalf("error = %v, want a store error", err)
	}
	return se
}

// ddInvalidWrite 核对 StoreError.invalidWrite(reason) 的原因逐字相同。
func ddInvalidWrite(t *testing.T, err error, reason string) {
	t.Helper()
	se := ddStoreError(t, err)
	if se.Kind != domain.KindInvalidWrite || se.Reason != reason {
		t.Fatalf("error = %v, want invalid write %q", err, reason)
	}
}

// ddNotFound 核对 StoreError.notFound(kind:id:) 的两个字段。
func ddNotFound(t *testing.T, err error, kind, id string) {
	t.Helper()
	se := ddStoreError(t, err)
	if se.Kind != domain.KindNotFound || se.RecordKind != kind || se.ID != id {
		t.Fatalf("error = %v, want %s %s not found", err, kind, id)
	}
}

// ddTargetMissing 核对 StoreError.linkTargetMissing(kind:id:) 的两个字段。
func ddTargetMissing(t *testing.T, err error, kind, id string) {
	t.Helper()
	se := ddStoreError(t, err)
	if se.Kind != domain.KindLinkTargetMissing || se.RecordKind != kind || se.ID != id {
		t.Fatalf("error = %v, want missing link target %s %s", err, kind, id)
	}
}

func ddTitles(records []ActivityRecord) []string {
	out := make([]string, len(records))
	for i, r := range records {
		out[i] = r.Title
	}
	return out
}

func ddTargets(links []EvidenceLink) []EvidenceTarget {
	out := make([]EvidenceTarget, len(links))
	for i, l := range links {
		out[i] = l.Target
	}
	return out
}

func ddSources(refs []DerivedReference) []DerivedRef {
	out := make([]DerivedRef, len(refs))
	for i, r := range refs {
		out[i] = r.Source
	}
	return out
}

func ddReferences(t *testing.T, s *Store, target EvidenceTarget) []DerivedReference {
	t.Helper()
	refs, err := s.References(ctxBg, owner, target)
	noError(t, err)
	return refs
}

func ddNotes(t *testing.T, s *Store, scope NoteScope) []NoteRecord {
	t.Helper()
	notes, err := s.Notes(ctxBg, owner, scope)
	noError(t, err)
	return notes
}

func ddNoteIDs(notes []NoteRecord) []string {
	out := make([]string, len(notes))
	for i, n := range notes {
		out[i] = n.ID
	}
	return out
}

func ddRevisions(t *testing.T, s *Store, id string) []MemoryRevision {
	t.Helper()
	revisions, err := s.MemoryRevisions(ctxBg, owner, id)
	noError(t, err)
	return revisions
}

// ddMemoryOrNil、ddActivityOrNil 以用户本人读取；不存在时为 nil。
func ddMemoryOrNil(t *testing.T, s *Store, id string) *MemoryRecord {
	t.Helper()
	record, err := s.Memory(ctxBg, owner, id)
	noError(t, err)
	return record
}

func ddActivityOrNil(t *testing.T, s *Store, id string) *ActivityRecord {
	t.Helper()
	record, err := s.Activity(ctxBg, owner, id)
	noError(t, err)
	return record
}

func ddUpsert(t *testing.T, s *Store, write ActivityWrite, links []LinkWrite, author domain.WriteAuthor, now time.Time) ActivityWriteOutcome {
	t.Helper()
	outcome, err := s.UpsertActivity(ctxBg, write, links, author, now)
	noError(t, err)
	return outcome
}

func ddOutcome(t *testing.T, what string, got ActivityWriteOutcome, kind ActivityOutcomeKind, id string) {
	t.Helper()
	if got.Kind != kind || got.ID != id {
		t.Fatalf("%s = %+v, want kind %d for %s", what, got, kind, id)
	}
}

func ddUpdate(t *testing.T, s *Store, id string, change MemoryChange, links []LinkWrite, author domain.WriteAuthor, now time.Time) bool {
	t.Helper()
	changed, err := s.UpdateMemory(ctxBg, id, change, links, author, now)
	noError(t, err)
	return changed
}

func ddRetire(t *testing.T, s *Store, id string, author domain.WriteAuthor, now time.Time) bool {
	t.Helper()
	changed, err := s.RetireMemory(ctxBg, id, author, now)
	noError(t, err)
	return changed
}

func ddDeleteMemory(t *testing.T, s *Store, id string, author domain.WriteAuthor) bool {
	t.Helper()
	deleted, err := s.DeleteMemory(ctxBg, id, author)
	noError(t, err)
	return deleted
}

func ddDeleteActivity(t *testing.T, s *Store, id string, author domain.WriteAuthor) bool {
	t.Helper()
	deleted, err := s.DeleteActivity(ctxBg, id, author)
	noError(t, err)
	return deleted
}

func ddAddLinks(t *testing.T, s *Store, source DerivedRef, links []LinkWrite, author domain.WriteAuthor, now time.Time) int {
	t.Helper()
	n, err := s.AddLinks(ctxBg, source, links, author, now)
	noError(t, err)
	return n
}

// 检索条件的简写。
func ddActKeywords(k string) func(*ActivityQuery) { return func(q *ActivityQuery) { q.Keywords = k } }
func ddMemKeywords(k string) func(*MemoryQuery)   { return func(q *MemoryQuery) { q.Keywords = k } }
func ddSection(name string) func(*MemoryQuery) {
	return func(q *MemoryQuery) { q.Section = &name }
}
func ddStatuses(statuses ...MemoryStatus) func(*MemoryQuery) {
	return func(q *MemoryQuery) { q.Statuses = statuses }
}

// MARK: ActivityTests

func TestActivity_CreatesReadsAndSearches(t *testing.T) {
	s := openStore(t)
	first := ddUpsert(t, s, activityWrite(0), nil, agent, at(0))
	if first.Kind != ActivityCreated {
		t.Fatalf("expected a new activity, got %+v", first)
	}
	id := first.ID
	// 标识是 UUID，写法与 Swift 的 uuidString 相同（大写）。
	canonical, isUUID := canonicalActivityID(id)
	ddTrue(t, "id is a uuid", isUUID)
	equal(t, "id is canonical", id, canonical)
	ddAct(t, s, activityWrite(3600,
		actTitle("阅读 refactor plan"), actSummary("读了 SQLite 主存储的决策记录"), actCategory("reading"), actApps("com.apple.Safari")))

	record := requireActivity(t, s, owner, id)
	equal(t, "title", record.Title, "编写存储层")
	equal(t, "day", record.Day, "2026-10-19")
	ddTime(t, "start", record.Start, at(0))
	ddTime(t, "end", record.End, at(600))
	equalSlices(t, "apps", record.Apps, []string{"com.apple.dt.Xcode"})
	equal(t, "origin", record.Origin, "agent:run-1")
	equal(t, "status", record.Status, ActivityClosed)
	ddTrue(t, "not user edited", record.UserEditedAt == nil)
	equal(t, "level", levelInt(record.PrivacyLevel), 1)
	ddTrue(t, "basis is inherited", record.PrivacyBasis != nil && *record.PrivacyBasis == domain.BasisInherited)
	// 标识的大小写不同写法是同一条。
	equal(t, "lowercased id", requireActivity(t, s, owner, strings.ToLower(id)).ID, id)
	ddTrue(t, "not a uuid", ddActivityOrNil(t, s, "not-a-uuid") == nil)
	ghost, err := newUUID()
	noError(t, err)
	ddTrue(t, "unknown uuid", ddActivityOrNil(t, s, ghost) == nil)

	// 结果从新到旧。
	equalSlices(t, "all", ddTitles(searchActivities(t, s, owner, nil)), []string{"阅读 refactor plan", "编写存储层"})
	// 时间范围按重叠计算。
	rng := func(from, to float64) func(*ActivityQuery) {
		return func(q *ActivityQuery) {
			f, u := at(from), at(to)
			q.From, q.To = &f, &u
		}
	}
	equalSlices(t, "overlapping range", activityIDs(searchActivities(t, s, owner, rng(300, 900))), []string{id})
	equal(t, "range between the two", len(searchActivities(t, s, owner, rng(601, 3599))), 0)
	equal(t, "day", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Day = Str("2026-10-19") })), 2)
	equal(t, "other day", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Day = Str("2026-10-20") })), 0)
	equalSlices(t, "category",
		ddTitles(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Categories = []string{"reading"} })), []string{"阅读 refactor plan"})
	// 关键词命中标题或摘要；中英文同一套分词。
	equalSlices(t, "title keyword", activityIDs(searchActivities(t, s, owner, ddActKeywords("存储层"))), []string{id})
	equalSlices(t, "latin keyword", ddTitles(searchActivities(t, s, owner, ddActKeywords("sqlite"))), []string{"阅读 refactor plan"})
	equalSlices(t, "summary keyword", activityIDs(searchActivities(t, s, owner, ddActKeywords("表结构"))), []string{id})
	equal(t, "all of two", len(searchActivities(t, s, owner, ddActKeywords("存储层 sqlite"))), 0)
	equal(t, "any of two", len(searchActivities(t, s, owner, func(q *ActivityQuery) {
		q.Keywords = "存储层 sqlite"
		q.Match = MatchAny
	})), 2)
	equal(t, "keyword and category", len(searchActivities(t, s, owner, func(q *ActivityQuery) {
		q.Keywords = "存储层"
		q.Categories = []string{"reading"}
	})), 0)
	equal(t, "limit", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Limit = 1 })), 1)
	equalSlices(t, "offset", activityIDs(searchActivities(t, s, owner, func(q *ActivityQuery) {
		q.Limit = 1
		q.Offset = 1
	})), []string{id})
}

// 标题与摘要分别分词：一段连续的汉字不会跨过两者的边界命中。
func TestActivity_PhrasesDoNotSpanTitleAndSummary(t *testing.T) {
	s := openStore(t)
	ddAct(t, s, activityWrite(0, actTitle("整理报销"), actSummary("单据已经提交")))
	equal(t, "title phrase", len(searchActivities(t, s, owner, ddActKeywords("报销"))), 1)
	equal(t, "two phrases", len(searchActivities(t, s, owner, ddActKeywords("报销 单据"))), 1)
	equal(t, "spanning phrase", len(searchActivities(t, s, owner, ddActKeywords("报销单据"))), 0)
}

func TestActivity_KeywordsWithNothingSearchableReturnNothing(t *testing.T) {
	s := openStore(t)
	ddAct(t, s, activityWrite(0))
	equal(t, "stop words", len(searchActivities(t, s, owner, ddActKeywords("the of ?!"))), 0)
	equal(t, "fts syntax", len(searchActivities(t, s, owner, ddActKeywords("\" OR NEAR( *"))), 0)
	equal(t, "limit 0", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Limit = 0 })), 0)
}

// 重复写入同样的内容不产生新行，也不改动任何东西；open 的记录由后续运行延续，标识不变。
func TestActivity_UpsertIsIdempotentAndContinuesOpenActivities(t *testing.T) {
	s := openStore(t)
	write := activityWrite(0, actStatus(ActivityOpen))
	id := ddAct(t, s, write)
	same := write
	same.ID = &id
	ddOutcome(t, "same content", ddUpsert(t, s, same, nil, agent, at(5000)), ActivityUnchanged, id)
	untouched := requireActivity(t, s, owner, id)
	ddTrue(t, "updatedAt untouched", !untouched.UpdatedAt.Equal(at(5000)))

	continued := activityWrite(0, actDuration(1800), actID(strings.ToLower(id)), actTitle("编写存储层与测试"), actStatus(ActivityClosed))
	continued.Summary = "补上了生命周期的测试"
	ddOutcome(t, "continued", ddUpsert(t, s, continued, nil, domain.AuthorAgent("run-2"), at(6000)), ActivityUpdated, id)
	record := requireActivity(t, s, owner, id)
	equal(t, "title", record.Title, "编写存储层与测试")
	ddTime(t, "end", record.End, at(1800))
	equal(t, "status", record.Status, ActivityClosed)
	ddTime(t, "updatedAt", record.UpdatedAt, at(6000))
	// 来源记的是创建它的那次运行。
	equal(t, "origin", record.Origin, "agent:run-1")
	equal(t, "rows", rowCount(t, s, "activity"), 1)
	// 全文索引跟着更新：旧标题里没有的词能搜到，被改掉的摘要搜不到。
	equal(t, "new summary", len(searchActivities(t, s, owner, ddActKeywords("生命周期"))), 1)
	equal(t, "old summary", len(searchActivities(t, s, owner, ddActKeywords("表结构"))), 0)
}

// 导入旧片段时沿用原来的 UUID。
func TestActivity_ImportedSegmentsKeepTheirUUID(t *testing.T) {
	s := openStore(t)
	legacy := "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
	system := domain.AuthorSystem("legacy:extraction")
	ddOutcome(t, "import", ddUpsert(t, s, activityWrite(0, actID(legacy)), nil, system, at(0)), ActivityCreated, legacy)
	equal(t, "origin", requireActivity(t, s, owner, legacy).Origin, "legacy:extraction")
	// 再导入一次是同一条。
	ddOutcome(t, "re-import", ddUpsert(t, s, activityWrite(0, actID(legacy)), nil, system, at(1)), ActivityUnchanged, legacy)
}

// 用户改过的活动：Agent 只能延长时间范围、补充来源，标题与摘要保持用户的版本。
func TestActivity_UserEditedActivityCanOnlyBeExtendedByAnAgent(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	id := ddAct(t, s, activityWrite(100, actDuration(500)))
	edit := activityWrite(100, actDuration(500), actID(id), actTitle("我改过的标题"))
	edit.Summary = "我写的摘要"
	ddOutcome(t, "user edit", ddUpsert(t, s, edit, nil, user, at(1000)), ActivityUpdated, id)
	ddTimePtr(t, "userEditedAt", requireActivity(t, s, owner, id).UserEditedAt, at(1000))

	// 标题不同、时间更长、带一条新的来源。
	attempt := activityWrite(50, actDuration(900), actID(id), actTitle("Agent 想改的标题"))
	outcome := ddUpsert(t, s, attempt, []LinkWrite{ddObs("o-c-0.0")}, agent, at(1100))
	if outcome.Kind != ActivityUserEditKept {
		t.Fatalf("expected the user's version to be kept, got %+v", outcome)
	}
	equal(t, "kept id", outcome.ID, id)
	ddTrue(t, "reason: "+outcome.Reason, strings.Contains(outcome.Reason, "edited by the user"))
	record := requireActivity(t, s, owner, id)
	equal(t, "title", record.Title, "我改过的标题")
	equal(t, "summary", record.Summary, "我写的摘要")
	ddTime(t, "start", record.Start, at(50))
	ddTime(t, "end", record.End, at(950))
	equalSlices(t, "links", ddTargets(linksOf(t, s, ActivityRef(id))), []EvidenceTarget{ObservationTarget("o-c-0.0")})

	// 更短的范围不会让它缩短。
	ddUpsert(t, s, activityWrite(200, actDuration(100), actID(id), actTitle("又一个标题")), nil, agent, at(1200))
	record = requireActivity(t, s, owner, id)
	ddTime(t, "start after shorter", record.Start, at(50))
	ddTime(t, "end after shorter", record.End, at(950))
	equal(t, "title after shorter", record.Title, "我改过的标题")

	// 内容与用户的版本相同、只是延长：不算被拒绝。
	extend := edit
	extend.End = at(2000)
	ddOutcome(t, "extend", ddUpsert(t, s, extend, nil, agent, at(1300)), ActivityUpdated, id)
	ddOutcome(t, "extend again", ddUpsert(t, s, extend, nil, agent, at(1400)), ActivityUnchanged, id)

	// 也不能由 Agent 或导入删除。
	_, err := s.DeleteActivity(ctxBg, id, agent)
	refusal := expectProtected(t, id, err)
	ddTrue(t, "refusal: "+refusal, strings.Contains(refusal, "edited by the user"))
	_, err = s.DeleteActivity(ctxBg, id, importer)
	expectProtected(t, id, err)
	ddTrue(t, "user deletes", ddDeleteActivity(t, s, id, user))
	ddTrue(t, "gone", ddActivityOrNil(t, s, id) == nil)
}

// 用户自己创建的活动同样受保护。
func TestActivity_UserCreatedActivityIsProtected(t *testing.T) {
	s := openStore(t)
	id := addActivity(t, s, activityWrite(0, actTitle("我手动记的一段")), nil, user)
	outcome := ddUpsert(t, s, activityWrite(0, actID(id), actTitle("改写")), nil, agent, at(1))
	if outcome.Kind != ActivityUserEditKept {
		t.Fatalf("expected the user's version to be kept, got %+v", outcome)
	}
	equal(t, "title", requireActivity(t, s, owner, id).Title, "我手动记的一段")
	_, err := s.DeleteActivity(ctxBg, id, agent)
	refusal := expectProtected(t, id, err)
	ddTrue(t, "refusal: "+refusal, strings.Contains(refusal, "created by the user"))
}

func TestActivity_InvalidActivitiesAreRejected(t *testing.T) {
	s := openStore(t)
	rejected := func(what string, write ActivityWrite, author domain.WriteAuthor) {
		t.Helper()
		_, err := s.UpsertActivity(ctxBg, write, nil, author, at(0))
		if !errors.Is(err, domain.ErrInvalidWrite) {
			t.Fatalf("%s: error = %v, want invalid write", what, err)
		}
	}
	rejected("non-uuid id", activityWrite(0, actID("seg-1")), agent)
	badDay := activityWrite(0)
	badDay.Day = "2026/10/19"
	rejected("bad day", badDay, agent)
	backwards := activityWrite(0)
	backwards.End = at(-1)
	rejected("end before start", backwards, agent)
	// SQLite 的文本在 NUL 处截断：不接受会被悄悄截短的文字。
	rejected("NUL in title", activityWrite(0, actTitle("前半\x00后半")), agent)
	rejected("empty category", activityWrite(0, actCategory("")), agent)
	rejected("empty run", activityWrite(0), domain.AuthorAgent(""))
	rejected("system posing as agent", activityWrite(0), domain.AuthorSystem("agent:fake"))
	equal(t, "rows", rowCount(t, s, "activity"), 0)
}

// 删除活动：它发出的关联一并删除；引用它的记忆保留，那条关联标为来源已删除。
func TestActivity_DeletingAnActivityMarksLinksThatPointAtIt(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	activity := ddAct(t, s, activityWrite(0), ddObs("o-c-0.0"))
	memory := addMemory(t, s, memoryWrite("这周在做存储层"), []LinkWrite{KeyLink(ActivityTarget(activity))}, agent)
	ddTrue(t, "deleted", ddDeleteActivity(t, s, activity, agent))
	ddTrue(t, "second delete is a no-op", !ddDeleteActivity(t, s, activity, agent))
	ddTrue(t, "gone", ddActivityOrNil(t, s, activity) == nil)
	equal(t, "index", len(searchActivities(t, s, owner, ddActKeywords("存储层"))), 0)
	equal(t, "references to the observation", len(ddReferences(t, s, ObservationTarget("o-c-0.0"))), 0)
	remaining := linksOf(t, s, MemoryRef(memory))
	equal(t, "remaining links", len(remaining), 1)
	equal(t, "state", remaining[0].State, LinkSourceDeleted)
	ddTrue(t, "memory kept", ddMemoryOrNil(t, s, memory) != nil)
}

// MARK: MemoryTests

func TestMemory_CreatesWithAStableIDAndKeepsEveryField(t *testing.T) {
	s := openStore(t)
	attributes := map[string]string{"amount": "85000", "cur": "JPY", "txn": "2026-10-20"}
	created, err := s.CreateMemory(ctxBg, MemoryWrite{
		Category: "finance", Section: Str("固定支出"), Text: "11 月房租 85000 日元",
		Attributes: attributes, SourceDays: []string{"2026-10-20"}, Privacy: fixed(l2),
	}, nil, importer, at(10))
	noError(t, err)
	ddTrue(t, "new", !created.AlreadyExisted)
	ddTrue(t, "prefix", strings.HasPrefix(created.ID, "m-"))
	equal(t, "id length", len(created.ID), 10)
	record := requireMemory(t, s, owner, created.ID)
	equal(t, "category", record.Category, "finance")
	equal(t, "section", str(record.Section), "固定支出")
	equal(t, "text", record.Text, "11 月房租 85000 日元")
	ddDeepEqual(t, "attributes", record.Attributes, attributes)
	equalSlices(t, "sourceDays", record.SourceDays, []string{"2026-10-20"})
	equal(t, "status", record.Status, MemoryActive)
	equal(t, "origin", record.Origin, "import")
	equal(t, "level", levelInt(record.PrivacyLevel), 2)
	ddTime(t, "createdAt", record.CreatedAt, at(10))
	ddTrue(t, "not protected", !record.IsUserProtected())
	ddTrue(t, "unknown id", ddMemoryOrNil(t, s, "m-00000000") == nil)
}

// 新的条目排在所在小节的末尾；可以调整顺序。
func TestMemory_PositionsFollowCreationOrderAndCanBeRearranged(t *testing.T) {
	s := openStore(t)
	a := ddMem(t, s, "甲", memSection("Amai"))
	b := ddMem(t, s, "乙", memSection("Amai"))
	c := ddMem(t, s, "丙", memSection("Amai"))
	other := ddMem(t, s, "别的项目", memSection("MAWS-Eval"))
	equalSlices(t, "creation order", memoryIDs(searchMemories(t, s, owner, ddSection("Amai"))), []string{a, b, c})
	equal(t, "first in its section", requireMemory(t, s, owner, other).Position, 0)

	noError(t, s.ReorderMemories(ctxBg, "work", Str("Amai"), []string{c, a}, user))
	equalSlices(t, "reordered", memoryIDs(searchMemories(t, s, owner, ddSection("Amai"))), []string{c, a, b})
	ddStoreError(t, s.ReorderMemories(ctxBg, "work", Str("Amai"), []string{other}, user))
	ddStoreError(t, s.ReorderMemories(ctxBg, "work", Str("Amai"), []string{a, a}, user))
	// 移到另一个小节：排在那里的末尾。
	ddUpdate(t, s, a, MemoryChange{MoveSection: true, Section: Str("MAWS-Eval")}, nil, user, at(1))
	equalSlices(t, "moved", memoryIDs(searchMemories(t, s, owner, ddSection("MAWS-Eval"))), []string{other, a})
}

// 同一分区里文字完全相同的有效记忆不重复创建：返回已有的，并把新的来源并入。
func TestMemory_IdenticalTextInTheSameCategoryIsNotDuplicated(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	mustWrite(t, s, capture(100, withText("另一个画面")))
	first, err := s.CreateMemory(ctxBg, memoryWrite("主存储选用 SQLite", memSourceDays("2026-10-19")), []LinkWrite{ddObs("o-c-0.0")}, agent, at(0))
	noError(t, err)
	second, err := s.CreateMemory(ctxBg,
		memoryWrite("主存储选用 SQLite", memSection("别的小节"), memSourceDays("2026-10-20", "2026-10-19")),
		[]LinkWrite{ddObs("o-c-0.0"), CoverageLink(ObservationTarget("o-c-100.0"))}, domain.AuthorAgent("run-2"), at(1))
	noError(t, err)
	equal(t, "second creation", second, MemoryCreation{ID: first.ID, AlreadyExisted: true})
	equal(t, "rows", rowCount(t, s, "memory"), 1)
	record := requireMemory(t, s, owner, first.ID)
	equalSlices(t, "sourceDays", record.SourceDays, []string{"2026-10-19", "2026-10-20"})
	ddTrue(t, "section unchanged", record.Section == nil)
	equalSlices(t, "links", ddTargets(linksOf(t, s, MemoryRef(first.ID))),
		[]EvidenceTarget{ObservationTarget("o-c-0.0"), ObservationTarget("o-c-100.0")})

	// 另一个分区、差一个字、已经撤下的：都是新的一条。
	create := func(write MemoryWrite, now float64) MemoryCreation {
		t.Helper()
		creation, err := s.CreateMemory(ctxBg, write, nil, agent, at(now))
		noError(t, err)
		return creation
	}
	ddTrue(t, "other category", !create(memoryWrite("主存储选用 SQLite", memCategory("goals")), 2).AlreadyExisted)
	ddTrue(t, "one more character", !create(memoryWrite("主存储选用 SQLite。"), 3).AlreadyExisted)
	ddRetire(t, s, first.ID, agent, at(4))
	again := create(memoryWrite("主存储选用 SQLite"), 5)
	ddTrue(t, "after retiring", !again.AlreadyExisted)
	ddTrue(t, "a new id", again.ID != first.ID)
}

// "完全相同"是逐字节的：只差 Unicode 规范化形式的两段文字是两条。
func TestMemory_DeduplicationComparesBytes(t *testing.T) {
	s := openStore(t)
	composed := "caf\u00E9 的地址"
	decomposed := "cafe\u0301 的地址"
	// Swift 在这里断言两者作为 String 相等（按规范等价比较）；Go 的字符串本来就按字节比较，这一条无法对应，
	// 只确认两段文字的字节确实不同。
	ddTrue(t, "bytes differ", composed != decomposed)
	a, err := s.CreateMemory(ctxBg, memoryWrite(composed), nil, agent, at(0))
	noError(t, err)
	b, err := s.CreateMemory(ctxBg, memoryWrite(decomposed), nil, agent, at(1))
	noError(t, err)
	ddTrue(t, "two memories", a.ID != b.ID)
	// 修改也按字节判断有没有变化。
	ddTrue(t, "same bytes is no change", !ddUpdate(t, s, a.ID, MemoryChange{Text: &composed}, nil, agent, at(2)))
}

func TestMemory_EveryChangeKeepsThePreviousVersion(t *testing.T) {
	s := openStore(t)
	creation, err := s.CreateMemory(ctxBg,
		memoryWrite("计划十一月完成 P4", memSection("计划"), memAttributes(map[string]string{"due": "2026-11-30"})), nil, agent, at(0))
	noError(t, err)
	id := creation.ID
	ddTrue(t, "text change", ddUpdate(t, s, id, MemoryChange{Text: Str("计划十二月完成 P4")}, nil, domain.AuthorAgent("run-2"), at(10)))
	ddTrue(t, "section and attributes change", ddUpdate(t, s, id,
		MemoryChange{MoveSection: true, Section: nil, Attributes: map[string]string{"due": "2026-12-31"}}, nil, user, at(20)))
	// 没有变化的修改不留版本。
	ddTrue(t, "no change", !ddUpdate(t, s, id, MemoryChange{Text: Str("计划十二月完成 P4")}, nil, user, at(30)))
	ddTrue(t, "retire", ddRetire(t, s, id, user, at(40)))
	ddTrue(t, "retire again", !ddRetire(t, s, id, user, at(50)))

	record := requireMemory(t, s, owner, id)
	equal(t, "text", record.Text, "计划十二月完成 P4")
	ddTrue(t, "section", record.Section == nil)
	ddDeepEqual(t, "attributes", record.Attributes, map[string]string{"due": "2026-12-31"})
	equal(t, "status", record.Status, MemoryRetired)
	ddTimePtr(t, "userEditedAt", record.UserEditedAt, at(40))
	ddTime(t, "updatedAt", record.UpdatedAt, at(40))

	revisions := ddRevisions(t, s, id)
	equal(t, "revisions", len(revisions), 3)
	var texts, sections, changedBy []string
	var attributes []map[string]string
	var statuses []MemoryStatus
	for _, r := range revisions {
		texts = append(texts, r.Text)
		sections = append(sections, str(r.Section))
		attributes = append(attributes, r.Attributes)
		statuses = append(statuses, r.Status)
		changedBy = append(changedBy, r.ChangedBy)
	}
	equalSlices(t, "revision texts", texts, []string{"计划十一月完成 P4", "计划十二月完成 P4", "计划十二月完成 P4"})
	equalSlices(t, "revision sections", sections, []string{"计划", "计划", "<nil>"})
	ddDeepEqual(t, "revision attributes", attributes,
		[]map[string]string{{"due": "2026-11-30"}, {"due": "2026-11-30"}, {"due": "2026-12-31"}})
	equalSlices(t, "revision statuses", statuses, []MemoryStatus{MemoryActive, MemoryActive, MemoryActive})
	equalSlices(t, "revision authors", changedBy, []string{"agent:run-2", "user", "user"})
	for i, want := range []float64{10, 20, 40} {
		ddTime(t, "revision changedAt", revisions[i].ChangedAt, at(want))
	}

	// 全文索引跟着文字走。
	retired := func(k string) func(*MemoryQuery) {
		return func(q *MemoryQuery) {
			q.Keywords = k
			q.Statuses = []MemoryStatus{MemoryRetired}
		}
	}
	equal(t, "new text", len(searchMemories(t, s, owner, retired("十二月"))), 1)
	equal(t, "old text", len(searchMemories(t, s, owner, retired("十一月"))), 0)
}

// 撤下的记忆保留行，默认的检索不返回它。
func TestMemory_RetiredMemoriesAreKeptButNotReturnedByDefault(t *testing.T) {
	s := openStore(t)
	kept := ddMem(t, s, "仍然有效的一条")
	retired := ddMem(t, s, "已经过时的一条")
	ddRetire(t, s, retired, agent, at(1))
	equalSlices(t, "default", memoryIDs(searchMemories(t, s, owner, nil)), []string{kept})
	equalSlices(t, "retired", memoryIDs(searchMemories(t, s, owner, ddStatuses(MemoryRetired))), []string{retired})
	equal(t, "both", len(searchMemories(t, s, owner, ddStatuses(MemoryActive, MemoryRetired))), 2)
	equal(t, "no statuses", len(searchMemories(t, s, owner, ddStatuses())), 0)
	equal(t, "status", requireMemory(t, s, owner, retired).Status, MemoryRetired)
}

func TestMemory_SearchesByKeywordCategorySectionAndStatus(t *testing.T) {
	s := openStore(t)
	plan := ddMem(t, s, "重构计划分六个阶段，P4 做记忆入库", memSection("Amai"))
	eval := ddMem(t, s, "The benchmark reports recall and precision", memSection("MAWS-Eval"))
	dentist := ddMem(t, s, "来週は歯医者に行く", memCategory("health"))
	goal := ddMem(t, s, "年内发布 Amai 的第一个公开版本", memCategory("goals"))
	ids := func(configure func(*MemoryQuery)) []string {
		t.Helper()
		return memoryIDs(searchMemories(t, s, owner, configure))
	}

	equalSlices(t, "chinese", ids(ddMemKeywords("记忆入库")), []string{plan})
	equalSlices(t, "latin", ids(ddMemKeywords("benchmark")), []string{eval})
	equalSlices(t, "japanese", ids(ddMemKeywords("歯医者")), []string{dentist})
	// 汉字按相邻两字索引：查询是连续的一段时要求原文里连续出现。
	equal(t, "non-contiguous phrase", len(ids(ddMemKeywords("重构阶段"))), 0)
	equalSlices(t, "two phrases", ids(ddMemKeywords("重构 阶段")), []string{plan})
	// 小节名也能搜到它下面的条目。
	sameSet(t, "section name", ids(ddMemKeywords("amai")), []string{plan, goal})
	equalSlices(t, "section name in a category", ids(func(q *MemoryQuery) {
		q.Keywords = "amai"
		q.Categories = []string{"work"}
	}), []string{plan})
	equal(t, "any", len(ids(func(q *MemoryQuery) {
		q.Keywords = "recall 记忆入库"
		q.Match = MatchAny
	})), 2)
	equal(t, "all", len(ids(ddMemKeywords("recall 记忆入库"))), 0)
	equal(t, "nothing searchable", len(ids(ddMemKeywords("the of ?!"))), 0)

	equalSlices(t, "categories", ids(func(q *MemoryQuery) { q.Categories = []string{"health", "goals"} }), []string{goal, dentist})
	equalSlices(t, "section", ids(ddSection("MAWS-Eval")), []string{eval})
	equal(t, "everything", len(ids(nil)), 4)
	equal(t, "limit and offset", len(ids(func(q *MemoryQuery) {
		q.Limit = 2
		q.Offset = 3
	})), 1)
}

// 界面上"最近的变化"：按最近一次内容变化的时间，新的在前；带关键词时仍按相关度。
func TestMemory_CanBeOrderedByMostRecentChange(t *testing.T) {
	s := openStore(t)
	origin := time.Unix(1_790_000_000, 0).UTC()
	when := func(offset int) time.Time { return origin.Add(time.Duration(offset) * time.Second) }
	add := func(text, category string, offset int) string {
		t.Helper()
		creation, err := s.CreateMemory(ctxBg,
			MemoryWrite{Category: category, Section: Str("s"), Text: text, Privacy: inherited(l1)}, nil, agent, when(offset))
		noError(t, err)
		return creation.ID
	}
	first := add("最早写下的一条", "work", 0)
	second := add("第二条", "general", 10)
	third := add("第三条", "work", 20)
	recent := func(more func(*MemoryQuery)) []string {
		t.Helper()
		return memoryIDs(searchMemories(t, s, owner, func(q *MemoryQuery) {
			q.Order = MemoryOrderRecentlyUpdated
			if more != nil {
				more(q)
			}
		}))
	}
	// 默认仍是分区、小节与小节内的顺序。
	equalSlices(t, "default order", memoryIDs(searchMemories(t, s, owner, nil)), []string{second, first, third})
	equalSlices(t, "recent order", recent(nil), []string{third, second, first})

	// 改写与撤下都算变化；确认不算。
	ddUpdate(t, s, first, MemoryChange{Text: Str("最早写下的一条，后来改过")}, nil, agent, when(30))
	noError(t, s.ConfirmMemory(ctxBg, second, when(40)))
	ddRetire(t, s, second, user, when(50))
	equalSlices(t, "after changes", recent(nil), []string{first, third})
	equalSlices(t, "with retired", recent(ddStatuses(MemoryActive, MemoryRetired)), []string{second, first, third})
	equalSlices(t, "paged", recent(func(q *MemoryQuery) {
		q.Limit = 1
		q.Offset = 1
	}), []string{third})
	equalSlices(t, "with keywords", recent(ddMemKeywords("第三条")), []string{third})
}

func TestMemory_InvalidMemoriesAreRejected(t *testing.T) {
	s := openStore(t)
	rejected := func(what string, write MemoryWrite, author domain.WriteAuthor) {
		t.Helper()
		_, err := s.CreateMemory(ctxBg, write, nil, author, at(0))
		if !errors.Is(err, domain.ErrInvalidWrite) {
			t.Fatalf("%s: error = %v, want invalid write", what, err)
		}
	}
	rejected("daily is not a category", memoryWrite("内容", memCategory("daily")), agent)
	rejected("blank text", memoryWrite("   \n"), agent)
	rejected("NUL in text", memoryWrite("前半\x00后半"), agent)
	rejected("empty section", memoryWrite("内容", memSection("")), agent)
	// 长期记忆的来源只有用户、Agent 与导入。
	rejected("system author", memoryWrite("内容"), domain.AuthorSystem("rule:idle"))
	equal(t, "rows", rowCount(t, s, "memory"), 0)

	a := ddMem(t, s, "第一条")
	b := ddMem(t, s, "第二条")
	// 把文字改成与另一条有效记忆完全相同：应当合并，不允许出现两条同文。
	_, err := s.UpdateMemory(ctxBg, b, MemoryChange{Text: Str("第一条")}, nil, agent, at(1))
	ddInvalidWrite(t, err, "memory "+a+" in the same category already has exactly this text; merge the two instead")
	_, err = s.UpdateMemory(ctxBg, "m-missing", MemoryChange{Text: Str("x")}, nil, agent, at(2))
	ddNotFound(t, err, "memory", "m-missing")
	equal(t, "revisions", rowCount(t, s, "memory_revision"), 0)
}

// 删除记忆：历史版本与它发出的关联一起删除。
func TestMemory_DeletingAMemoryRemovesItsHistoryAndLinks(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	id := addMemory(t, s, memoryWrite("要删除的一条"), []LinkWrite{ddObs("o-c-0.0")}, agent)
	ddUpdate(t, s, id, MemoryChange{Text: Str("改过一次")}, nil, agent, at(1))
	other := addMemory(t, s, memoryWrite("留下的一条"), []LinkWrite{ddObs("o-c-0.0")}, agent)
	ddTrue(t, "deleted", ddDeleteMemory(t, s, id, agent))
	ddTrue(t, "second delete is a no-op", !ddDeleteMemory(t, s, id, agent))
	ddTrue(t, "gone", ddMemoryOrNil(t, s, id) == nil)
	equal(t, "revisions of it", len(ddRevisions(t, s, id)), 0)
	equal(t, "revision rows", rowCount(t, s, "memory_revision"), 0)
	equal(t, "index", len(searchMemories(t, s, owner, ddMemKeywords("改过"))), 0)
	equalSlices(t, "references", ddSources(ddReferences(t, s, ObservationTarget("o-c-0.0"))), []DerivedRef{MemoryRef(other)})
}

// MARK: UserProtectionTests

// ddCondition 是一种用户修改保护的条件（Swift 的 UserProtectionTests.Condition）。
type ddCondition struct {
	name   string
	reason string
}

var ddConditions = []ddCondition{
	{"createdByUser", "created by the user"},
	{"editedByUser", "edited by the user"},
	{"confirmedByUser", "confirmed by the user"},
}

// ddProtected 造一条满足某个保护条件的记忆。
func ddProtected(t *testing.T, s *Store, condition ddCondition, text string) string {
	t.Helper()
	switch condition.name {
	case "createdByUser":
		return addMemory(t, s, memoryWrite(text), nil, user)
	case "editedByUser":
		id := ddMem(t, s, text+"（Agent 写的初稿）")
		ddUpdate(t, s, id, MemoryChange{Text: &text}, nil, user, at(3))
		return id
	case "confirmedByUser":
		id := ddMem(t, s, text)
		noError(t, s.ConfirmMemory(ctxBg, id, at(5)))
		return id
	}
	t.Fatalf("unknown condition %s", condition.name)
	return ""
}

// 每一种保护条件 × 每一种入口（改写、撤下、删除、作为被合并的一方、作为保留的一方）。
func TestUserProtection_AgentCannotChangeAProtectedMemory(t *testing.T) {
	for _, condition := range ddConditions {
		t.Run(condition.name, func(t *testing.T) {
			s := openStore(t)
			mustWrite(t, s, capture(0))
			id := ddProtected(t, s, condition, "用户认可的说法")
			plain := ddMem(t, s, "Agent 自己写的一条")
			before := requireMemory(t, s, owner, id)
			ddTrue(t, "protected", before.IsUserProtected())
			revisions := rowCount(t, s, "memory_revision")

			var reasons []string
			update := func(change MemoryChange, author domain.WriteAuthor) {
				t.Helper()
				_, err := s.UpdateMemory(ctxBg, id, change, nil, author, at(10))
				reasons = append(reasons, expectProtected(t, id, err))
			}
			update(MemoryChange{Text: Str("Agent 的改写")}, agent)
			update(MemoryChange{MoveSection: true, Section: Str("别处")}, agent)
			update(MemoryChange{Attributes: map[string]string{"k": "v"}}, agent)
			_, err := s.RetireMemory(ctxBg, id, agent, at(11))
			reasons = append(reasons, expectProtected(t, id, err))
			_, err = s.DeleteMemory(ctxBg, id, agent)
			reasons = append(reasons, expectProtected(t, id, err))
			reasons = append(reasons, expectProtected(t, id, s.MergeMemories(ctxBg, plain, []string{id}, agent, at(12))))
			reasons = append(reasons, expectProtected(t, id, s.MergeMemories(ctxBg, id, []string{plain}, agent, at(13))))
			// 导入同样不是用户本人。
			update(MemoryChange{Text: Str("导入的版本")}, importer)
			equal(t, "refusals", len(reasons), 8)
			for _, reason := range reasons {
				ddTrue(t, "names the memory: "+reason, strings.Contains(reason, id))
				ddTrue(t, "names the condition: "+reason, strings.Contains(reason, condition.reason))
			}
			ddTrue(t, reasons[0], strings.HasSuffix(reasons[0], "cannot be rewritten"))
			ddTrue(t, reasons[3], strings.HasSuffix(reasons[3], "cannot be retired"))
			ddTrue(t, reasons[4], strings.HasSuffix(reasons[4], "cannot be deleted"))
			ddTrue(t, reasons[5], strings.HasSuffix(reasons[5], "cannot be merged"))

			// 什么都没有变：文字、状态、历史版本，另一条也没有被合并掉。
			ddDeepEqual(t, "record", requireMemory(t, s, owner, id), before)
			equal(t, "the other one", requireMemory(t, s, owner, plain).Status, MemoryActive)
			equal(t, "revisions", rowCount(t, s, "memory_revision"), revisions)

			// Agent 可以给它补充来源关联——单独补，或在不带任何内容修改的更新里补。
			equal(t, "added links", ddAddLinks(t, s, MemoryRef(id), []LinkWrite{ddObs("o-c-0.0")}, agent, at(20)), 1)
			blocks := blockIDsOf(t, s, "o-c-0.0")
			ddTrue(t, "has a block", len(blocks) > 0)
			ddTrue(t, "links only is no content change",
				!ddUpdate(t, s, id, MemoryChange{}, []LinkWrite{KeyLink(BlockTarget(blocks[0]))}, agent, at(21)))
			equal(t, "links", len(linksOf(t, s, MemoryRef(id))), 2)
			equal(t, "text", requireMemory(t, s, owner, id).Text, "用户认可的说法")
		})
	}
}

// 用户本人不受限。
func TestUserProtection_UserCanStillChangeAProtectedMemory(t *testing.T) {
	for _, condition := range ddConditions {
		t.Run(condition.name, func(t *testing.T) {
			s := openStore(t)
			id := ddProtected(t, s, condition, "用户认可的说法")
			other := ddProtected(t, s, condition, "另一条受保护的")
			ddTrue(t, "update", ddUpdate(t, s, id, MemoryChange{Text: Str("用户自己又改了")}, nil, user, at(10)))
			noError(t, s.MergeMemories(ctxBg, id, []string{other}, user, at(11)))
			equal(t, "old id resolves", requireMemory(t, s, owner, other).ID, id)
			ddTrue(t, "retire", ddRetire(t, s, id, user, at(12)))
			ddTrue(t, "delete", ddDeleteMemory(t, s, id, user))
			equal(t, "rows", rowCount(t, s, "memory"), 0)
		})
	}
}

// 没有被用户碰过的记忆，Agent 可以自由处理。
func TestUserProtection_UnprotectedMemoriesAreOpenToAgents(t *testing.T) {
	s := openStore(t)
	a := ddMem(t, s, "甲")
	b := ddMem(t, s, "乙")
	run2 := domain.AuthorAgent("run-2")
	ddTrue(t, "update", ddUpdate(t, s, a, MemoryChange{Text: Str("甲（改）")}, nil, run2, at(1)))
	noError(t, s.MergeMemories(ctxBg, a, []string{b}, run2, at(2)))
	ddTrue(t, "retire", ddRetire(t, s, a, run2, at(3)))
	ddTrue(t, "delete", ddDeleteMemory(t, s, a, run2))
}

// MARK: MemoryMergeTests

func TestMemoryMerge_MergeMovesLinksWithoutDuplicatesAndRedirectsOldIDs(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一屏")))
	mustWrite(t, s, capture(100, withText("第二屏")))
	mustWrite(t, s, capture(200, withText("第三屏")))
	activity := ddAct(t, s, activityWrite(0))
	kept := addMemory(t, s, memoryWrite("主存储是 SQLite", memSourceDays("2026-10-19")),
		[]LinkWrite{ddObs("o-c-0.0"), CoverageLink(ObservationTarget("o-c-100.0"))}, agent)
	duplicate := addMemory(t, s, memoryWrite("三层数据都存进 SQLite", memSourceDays("2026-10-20", "2026-10-19")),
		[]LinkWrite{
			CoverageLink(ObservationTarget("o-c-0.0")), // 保留的那条已有，且是关键证据：不变
			ddObs("o-c-100.0"),                         // 保留的那条只有覆盖：升为关键证据
			ddObs("o-c-200.0"),                         // 新的
			KeyLink(ActivityTarget(activity)),          // 新的
		}, agent)

	noError(t, s.MergeMemories(ctxBg, kept, []string{duplicate}, domain.AuthorAgent("run-2"), at(900)))

	links := linksOf(t, s, MemoryRef(kept))
	want := map[EvidenceTarget]bool{
		ObservationTarget("o-c-0.0"): true, ObservationTarget("o-c-100.0"): true, ObservationTarget("o-c-200.0"): true,
		ActivityTarget(activity): true,
	}
	got := map[EvidenceTarget]bool{}
	for _, link := range links {
		got[link.Target] = true
		equal(t, "role of "+link.Target.StorageID(), link.Role, LinkKey)
	}
	ddDeepEqual(t, "targets", got, want)
	equal(t, "links", len(links), 4)
	equal(t, "link rows", rowCount(t, s, "link"), 4)
	equalSlices(t, "references to the activity", ddSources(ddReferences(t, s, ActivityTarget(activity))), []DerivedRef{MemoryRef(kept)})

	// 按旧标识读取：得到保留的那条。
	survivor := requireMemory(t, s, owner, duplicate)
	equal(t, "survivor id", survivor.ID, kept)
	equal(t, "survivor text", survivor.Text, "主存储是 SQLite")
	equalSlices(t, "survivor sourceDays", survivor.SourceDays, []string{"2026-10-19", "2026-10-20"})
	ddTime(t, "survivor updatedAt", survivor.UpdatedAt, at(900))
	// 旧标识的证据查询也落到保留的那条上。
	viaOld, err := s.Evidence(ctxBg, owner, MemoryRef(duplicate))
	noError(t, err)
	ddTrue(t, "evidence via the old id", viaOld != nil && len(viaOld.Links) == 4)

	// 被合并的行还在，标着去向；默认的检索不返回它。
	equalSlices(t, "default search", memoryIDs(searchMemories(t, s, owner, nil)), []string{kept})
	mergedRows := searchMemories(t, s, owner, ddStatuses(MemoryMerged))
	ddTrue(t, "merged row is kept", len(mergedRows) > 0)
	merged := mergedRows[0]
	equal(t, "merged id", merged.ID, duplicate)
	equal(t, "mergedInto", str(merged.MergedInto), kept)
	equal(t, "merged text", merged.Text, "三层数据都存进 SQLite")
	revisions := ddRevisions(t, s, duplicate)
	equal(t, "revisions", len(revisions), 1)
	equal(t, "revision status", revisions[0].Status, MemoryActive)
	equal(t, "revision author", revisions[0].ChangedBy, "agent:run-2")

	// 对旧标识的写入被拒绝，并说明去向。
	redirect := "memory " + duplicate + " was merged into " + kept
	_, err = s.UpdateMemory(ctxBg, duplicate, MemoryChange{Text: Str("改写")}, nil, agent, at(901))
	ddInvalidWrite(t, err, redirect)
	_, err = s.AddLinks(ctxBg, MemoryRef(duplicate), []LinkWrite{ddObs("o-c-0.0")}, agent, at(902))
	ddInvalidWrite(t, err, redirect)
	_, err = s.RetireMemory(ctxBg, duplicate, agent, at(903))
	ddStoreError(t, err)
	ddStoreError(t, s.ConfirmMemory(ctxBg, duplicate, at(904)))
}

// 连续合并：最早被合并的也直接指向最后保留的那条。
func TestMemoryMerge_MergeChainsAreFlattened(t *testing.T) {
	s := openStore(t)
	a := ddMem(t, s, "甲")
	b := ddMem(t, s, "乙")
	c := ddMem(t, s, "丙")
	noError(t, s.MergeMemories(ctxBg, b, []string{a}, agent, at(1)))
	noError(t, s.MergeMemories(ctxBg, c, []string{b}, agent, at(2)))
	equal(t, "oldest id resolves", requireMemory(t, s, owner, a).ID, c)
	merged := searchMemories(t, s, owner, ddStatuses(MemoryMerged))
	equal(t, "merged rows", len(merged), 2)
	for _, m := range merged {
		equal(t, "mergedInto of "+m.ID, str(m.MergedInto), c)
	}
	// 删除保留的那条：并进它的旧版本一起删除。
	ddTrue(t, "delete", ddDeleteMemory(t, s, c, agent))
	equal(t, "memory rows", rowCount(t, s, "memory"), 0)
	equal(t, "revision rows", rowCount(t, s, "memory_revision"), 0)
}

// 合并要么全部完成，要么什么都不变。
func TestMemoryMerge_FailedMergeChangesNothing(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	kept := ddMem(t, s, "保留的")
	first := addMemory(t, s, memoryWrite("第一条"), []LinkWrite{ddObs("o-c-0.0")}, agent)
	ddNotFound(t, s.MergeMemories(ctxBg, kept, []string{first, "m-missing"}, agent, at(1)), "memory", "m-missing")
	equal(t, "status", requireMemory(t, s, owner, first).Status, MemoryActive)
	equal(t, "links of the merged one", len(linksOf(t, s, MemoryRef(first))), 1)
	equal(t, "links of the kept one", len(linksOf(t, s, MemoryRef(kept))), 0)
	equal(t, "revisions", rowCount(t, s, "memory_revision"), 0)

	// 不合法的参数。
	ddStoreError(t, s.MergeMemories(ctxBg, kept, nil, agent, at(2)))
	ddStoreError(t, s.MergeMemories(ctxBg, kept, []string{kept}, agent, at(3)))
	ddStoreError(t, s.MergeMemories(ctxBg, kept, []string{first, first}, agent, at(4)))
	// 撤下的记忆不能作为保留的一方。
	ddRetire(t, s, kept, agent, at(5))
	ddStoreError(t, s.MergeMemories(ctxBg, kept, []string{first}, agent, at(6)))
}

// 用户发起的合并之后，保留的那条算作用户修改过。
func TestMemoryMerge_UserMergeProtectsTheSurvivor(t *testing.T) {
	s := openStore(t)
	kept := ddMem(t, s, "保留的")
	other := ddMem(t, s, "并进来的")
	noError(t, s.MergeMemories(ctxBg, kept, []string{other}, user, at(77)))
	ddTimePtr(t, "userEditedAt", requireMemory(t, s, owner, kept).UserEditedAt, at(77))
	_, err := s.RetireMemory(ctxBg, kept, agent, at(78))
	expectProtected(t, kept, err)
}

// MARK: NoteTests

// 用户手写的内容逐字节保存：换行方式、行尾空白、未规范化的字符、BOM、甚至 NUL，都原样读回。
func TestNote_BodyIsStoredByteForByte(t *testing.T) {
	dir := t.TempDir()
	body := "\uFEFF# 我的笔记\r\n\r\n- 行尾有空格   \r\n\t缩进用的是 tab\n" +
		"cafe\u0301 ｆｕｌｌｗｉｄｔｈ ㌀ 👩‍👩‍👧‍👦\n" +
		"<!-- src:2026-10-19 -->\n前半\x00后半\n\n\n"
	first, err := Open(ctxBg, dir, testOptions())
	noError(t, err)
	id, err := first.CreateNote(ctxBg, CategoryNotes("work"), body, nil, NoteAuthorImporter, at(0))
	if err != nil {
		_ = first.Close()
		t.Fatalf("create note: %v", err)
	}
	noError(t, first.Close())

	reopened := openStoreAt(t, dir)
	notes := ddNotes(t, reopened, CategoryNotes("work"))
	ddTrue(t, "note survives reopening", len(notes) > 0)
	equal(t, "id", notes[0].ID, id)
	equal(t, "body bytes", notes[0].Body, body)
	equal(t, "origin", notes[0].Origin, "import")

	// 修改同样逐字节。
	edited := body + "  \r"
	noError(t, reopened.UpdateNote(ctxBg, id, edited, NoteAuthorUser, at(1)))
	notes = ddNotes(t, reopened, CategoryNotes("work"))
	ddTrue(t, "note after edit", len(notes) > 0)
	equal(t, "edited bytes", notes[0].Body, edited)
	// 空的正文也是合法的原文。
	noError(t, reopened.UpdateNote(ctxBg, id, "", NoteAuthorUser, at(2)))
	notes = ddNotes(t, reopened, CategoryNotes("work"))
	ddTrue(t, "note after emptying", len(notes) > 0)
	equal(t, "empty body", notes[0].Body, "")
}

func TestNote_NotesAreKeptPerScopeInOrder(t *testing.T) {
	s := openStore(t)
	create := func(scope NoteScope, body string, now float64) string {
		t.Helper()
		id, err := s.CreateNote(ctxBg, scope, body, nil, NoteAuthorUser, at(now))
		noError(t, err)
		return id
	}
	first := create(CategoryNotes("work"), "第一段", 1)
	second := create(CategoryNotes("work"), "第二段", 2)
	daily := create(DayNotes("2026-10-19"), "今天的随笔", 3)
	ddTrue(t, "prefix", strings.HasPrefix(first, "n-"))
	equalSlices(t, "work notes", ddNoteIDs(ddNotes(t, s, CategoryNotes("work"))), []string{first, second})
	equalSlices(t, "day notes", ddNoteIDs(ddNotes(t, s, DayNotes("2026-10-19"))), []string{daily})
	equal(t, "other day", len(ddNotes(t, s, DayNotes("2026-10-20"))), 0)
	equal(t, "other category", len(ddNotes(t, s, CategoryNotes("goals"))), 0)
	equal(t, "scope", ddNotes(t, s, DayNotes("2026-10-19"))[0].Scope, DayNotes("2026-10-19"))

	noError(t, s.UpdateNote(ctxBg, first, "第一段（改）", NoteAuthorUser, at(9)))
	updated := ddNotes(t, s, CategoryNotes("work"))[0]
	equal(t, "body", updated.Body, "第一段（改）")
	ddTime(t, "updatedAt", updated.UpdatedAt, at(9))
	ddTime(t, "createdAt", updated.CreatedAt, at(1))

	deleted, err := s.DeleteNote(ctxBg, first, NoteAuthorUser)
	noError(t, err)
	ddTrue(t, "deleted", deleted)
	deleted, err = s.DeleteNote(ctxBg, first, NoteAuthorUser)
	noError(t, err)
	ddTrue(t, "second delete is a no-op", !deleted)
	equalSlices(t, "remaining", ddNoteIDs(ddNotes(t, s, CategoryNotes("work"))), []string{second})
	ddNotFound(t, s.UpdateNote(ctxBg, first, "x", NoteAuthorUser, at(10)), "note", first)
}

func TestNote_InvalidNoteScopesAreRejected(t *testing.T) {
	s := openStore(t)
	_, err := s.CreateNote(ctxBg, CategoryNotes("daily"), "x", nil, NoteAuthorUser, at(0))
	ddStoreError(t, err)
	_, err = s.CreateNote(ctxBg, DayNotes("yesterday"), "x", nil, NoteAuthorUser, at(0))
	ddStoreError(t, err)
	// 导入不能冒用"用户设定"的等级依据。
	_, err = s.CreateNote(ctxBg, CategoryNotes("work"), "x", &domain.PrivacyVerdict{Level: l0, Basis: domain.BasisUser}, NoteAuthorImporter, at(0))
	ddStoreError(t, err)
	equal(t, "rows", rowCount(t, s, "note"), 0)
}

// MARK: LinkTests

// 允许的方向只有 记忆 → 活动、记忆 → 感知数据 / 内容块、活动 → 感知数据 / 内容块。
func TestLink_OnlyAllowedDirectionsAreAccepted(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	ddTrue(t, "has a block", len(blocks) > 0)
	block := blocks[0]
	a := ddAct(t, s, activityWrite(0))
	b := ddAct(t, s, activityWrite(1000))
	memory := ddMem(t, s, "一条记忆")

	equal(t, "activity links", ddAddLinks(t, s, ActivityRef(a), []LinkWrite{ddObs("o-c-0.0"), KeyLink(BlockTarget(block))}, agent, at(1)), 2)
	equal(t, "memory links", ddAddLinks(t, s, MemoryRef(memory),
		[]LinkWrite{KeyLink(ActivityTarget(a)), ddObs("o-c-0.0"), KeyLink(BlockTarget(block))}, agent, at(2)), 3)
	// 活动不能引用另一条活动。
	_, err := s.AddLinks(ctxBg, ActivityRef(a), []LinkWrite{KeyLink(ActivityTarget(b))}, agent, at(3))
	se := ddStoreError(t, err)
	equal(t, "kind", se.Kind, domain.KindInvalidWrite)
	ddTrue(t, "reason: "+se.Reason, strings.Contains(se.Reason, "activity cannot cite another activity"))
	equal(t, "link rows", rowCount(t, s, "link"), 5)
	// 表上的 CHECK 是第二道防线：绕过接口直接写也写不进去。
	insert := func(query string, args ...any) error {
		return s.write(ctxBg, func(tx *sql.Tx) error {
			_, err := tx.Exec(query, args...)
			return err
		})
	}
	if err := insert(`
		INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
		VALUES ('activity', ?, 'activity', ?, 'key', 'valid', 'test', 0)`, a, b); err == nil {
		t.Fatal("an activity → activity link was written past the CHECK")
	}
	if err := insert(`
		INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at)
		VALUES ('observation', 'o-c-0.0', 'memory', ?, 'key', 'valid', 'test', 0)`, memory); err == nil {
		t.Fatal("an observation → memory link was written past the CHECK")
	}
}

// 指向不存在的东西时拒绝，并说明是哪一个；同一批里的其他关联也不写。
func TestLink_MissingTargetsAreNamedAndNothingIsWritten(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	activity := ddAct(t, s, activityWrite(0))
	memory := ddMem(t, s, "一条记忆")
	ghost, err := newUUID()
	noError(t, err)

	_, err = s.AddLinks(ctxBg, ActivityRef(activity), []LinkWrite{ddObs("o-c-0.0"), ddObs("o-missing")}, agent, at(1))
	ddTargetMissing(t, err, "observation", "o-missing")
	_, err = s.AddLinks(ctxBg, MemoryRef(memory), []LinkWrite{KeyLink(BlockTarget(987_654))}, agent, at(2))
	ddTargetMissing(t, err, "block", "987654")
	_, err = s.AddLinks(ctxBg, MemoryRef(memory), []LinkWrite{ddObs("o-c-0.0"), KeyLink(ActivityTarget(ghost))}, agent, at(3))
	ddTargetMissing(t, err, "activity", ghost)
	_, err = s.AddLinks(ctxBg, ActivityRef(ghost), []LinkWrite{ddObs("o-c-0.0")}, agent, at(4))
	ddNotFound(t, err, "activity", ghost)
	_, err = s.AddLinks(ctxBg, MemoryRef("m-missing"), []LinkWrite{ddObs("o-c-0.0")}, agent, at(5))
	ddNotFound(t, err, "memory", "m-missing")
	equal(t, "link rows", rowCount(t, s, "link"), 0)
}

// 带着不合法关联的创建与更新：整个写入不发生，不留下没有来源的半截数据。
func TestLink_WritesWithABadLinkLeaveNothingBehind(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	bad := []LinkWrite{ddObs("o-c-0.0"), ddObs("o-missing")}

	_, err := s.CreateMemory(ctxBg, memoryWrite("不应该出现的记忆"), bad, agent, at(0))
	ddTargetMissing(t, err, "observation", "o-missing")
	_, err = s.UpsertActivity(ctxBg, activityWrite(0, actTitle("不应该出现的活动")), bad, agent, at(0))
	ddTargetMissing(t, err, "observation", "o-missing")
	for _, table := range []string{"memory", "activity", "link"} {
		equal(t, table+" rows", rowCount(t, s, table), 0)
	}
	equal(t, "memory index", len(searchMemories(t, s, owner, ddMemKeywords("不应该出现"))), 0)
	equal(t, "activity index", len(searchActivities(t, s, owner, ddActKeywords("不应该出现"))), 0)

	// 更新也一样：文字、历史版本、已有的关联都保持原样。
	memory := addMemory(t, s, memoryWrite("原来的文字"), []LinkWrite{ddObs("o-c-0.0")}, agent)
	activity := ddAct(t, s, activityWrite(0, actTitle("原来的标题")))
	_, err = s.UpdateMemory(ctxBg, memory, MemoryChange{Text: Str("新的文字")}, bad, agent, at(1))
	ddStoreError(t, err)
	_, err = s.UpsertActivity(ctxBg, activityWrite(0, actID(activity), actTitle("新的标题")), bad, agent, at(2))
	ddStoreError(t, err)
	equal(t, "text", requireMemory(t, s, owner, memory).Text, "原来的文字")
	equal(t, "revisions", rowCount(t, s, "memory_revision"), 0)
	equal(t, "title", requireActivity(t, s, owner, activity).Title, "原来的标题")
	equal(t, "activity index", len(searchActivities(t, s, owner, ddActKeywords("原来"))), 1)
	equal(t, "link rows", rowCount(t, s, "link"), 1)
}

// 同一对起点与终点只有一行；覆盖范围可以升为关键证据，反过来不会降。
func TestLink_LinksAreIdempotentAndOnlyUpgrade(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0))
	activity := ddAct(t, s, activityWrite(0))
	source := ActivityRef(activity)
	target := []LinkWrite{CoverageLink(ObservationTarget("o-c-0.0"))}
	equal(t, "first write", ddAddLinks(t, s, source, target, domain.AuthorSystem("fallback:overview"), at(1)), 1)
	equal(t, "same again", ddAddLinks(t, s, source, target, agent, at(2)), 0)
	equal(t, "upgrade", ddAddLinks(t, s, source, []LinkWrite{ddObs("o-c-0.0")}, agent, at(3)), 1)
	equal(t, "no downgrade", ddAddLinks(t, s, source, target, agent, at(4)), 0)
	links := linksOf(t, s, source)
	equal(t, "links", len(links), 1)
	equal(t, "role", links[0].Role, LinkKey)
	equal(t, "state", links[0].State, LinkValid)
	// 记的是第一次写入它的人与时间。
	equal(t, "createdBy", links[0].CreatedBy, "fallback:overview")
	ddTime(t, "createdAt", links[0].CreatedAt, at(1))
	equal(t, "empty batch", ddAddLinks(t, s, source, nil, agent, at(5)), 0)
}

// 反向查询：一条感知数据、一个内容块、一条活动各被谁引用。
func TestLink_ReverseLookupFindsEverySource(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行")))
	mustWrite(t, s, capture(100, withText("别的画面")))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	equal(t, "blocks", len(blocks), 2)
	activity := ddAct(t, s, activityWrite(0), CoverageLink(ObservationTarget("o-c-0.0")))
	viaActivity := addMemory(t, s, memoryWrite("引用活动的记忆"), []LinkWrite{KeyLink(ActivityTarget(activity))}, agent)
	viaBlock := addMemory(t, s, memoryWrite("引用某一行的记忆"), []LinkWrite{KeyLink(BlockTarget(blocks[1]))}, agent)

	// 指向这条感知数据的，以及指向它某个内容块的，都算。
	equalSlices(t, "on the observation", ddReferences(t, s, ObservationTarget("o-c-0.0")), []DerivedReference{
		{Source: ActivityRef(activity), Target: ObservationTarget("o-c-0.0"), Role: LinkCoverage, State: LinkValid},
		{Source: MemoryRef(viaBlock), Target: BlockTarget(blocks[1]), Role: LinkKey, State: LinkValid},
	})
	equalSlices(t, "on the cited block", ddSources(ddReferences(t, s, BlockTarget(blocks[1]))), []DerivedRef{MemoryRef(viaBlock)})
	equal(t, "on the other block", len(ddReferences(t, s, BlockTarget(blocks[0]))), 0)
	equalSlices(t, "on the activity, lowercased",
		ddSources(ddReferences(t, s, ActivityTarget(strings.ToLower(activity)))), []DerivedRef{MemoryRef(viaActivity)})
	equal(t, "on the other observation", len(ddReferences(t, s, ObservationTarget("o-c-100.0"))), 0)
}
