package store

import (
	"database/sql"
	"errors"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/host/internal/domain"
)

// 派生数据的生命周期（方案 §4.7）：自动过期、用户主动删除与随之而来的清理、预览、墓碑、文件里的残留；
// 以及迁移、运行记录与统计。与 Tests/AmaiStoreTests/DerivedLifecycleTests.swift 一一对应。
//
// Swift 的写入默认取真实时间；这里全部显式给出：写入用 at(0)，用户删除的 now 用 at(100_000)（晚于所有被删的时间段，
// 所以墓碑不会被"只覆盖过去"的规则截短）。

// dlEraseNow 是各测试里用户删除的时刻。
const dlEraseNow = 100_000

// MARK: 本文件的辅助函数（前缀 dl）

func dlKeyObs(id string) LinkWrite      { return KeyLink(ObservationTarget(id)) }
func dlCoverageObs(id string) LinkWrite { return CoverageLink(ObservationTarget(id)) }
func dlKeyBlock(id int64) LinkWrite     { return KeyLink(BlockTarget(id)) }
func dlKeyActivity(id string) LinkWrite { return KeyLink(ActivityTarget(id)) }

// dlLinkState 返回指向 target 的那条关联的状态；没有这条关联时测试失败。
func dlLinkState(t *testing.T, links []EvidenceLink, target EvidenceTarget) LinkState {
	t.Helper()
	for _, l := range links {
		if l.Target == target {
			return l.State
		}
	}
	t.Fatalf("no link to %s %s", target.Kind(), target.StorageID())
	return ""
}

func dlStates(links []EvidenceLink) []LinkState {
	out := make([]LinkState, len(links))
	for i, l := range links {
		out[i] = l.State
	}
	return out
}

func dlPurge(t *testing.T, s *Store, before float64) EraseOutcome {
	t.Helper()
	outcome, err := s.PurgeObservations(ctxBg, at(before))
	noError(t, err)
	return outcome
}

func dlRecalculate(t *testing.T, s *Store) int {
	t.Helper()
	changed, err := s.RecalculateInheritedPrivacy(ctxBg)
	noError(t, err)
	return changed
}

func dlDerivedStats(t *testing.T, s *Store) DerivedStatistics {
	t.Helper()
	st, err := s.DerivedStatistics(ctxBg)
	noError(t, err)
	return st
}

// dlEmptyDerivedStats 是空库的派生数据统计（Swift 的 DerivedStatistics()）。
func dlEmptyDerivedStats() DerivedStatistics {
	return DerivedStatistics{ActiveMemoriesByCategory: map[string]int{}}
}

func dlNoIntegrityProblems(t *testing.T, s *Store) {
	t.Helper()
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	if len(problems) != 0 {
		t.Fatalf("integrity problems: %v", problems)
	}
}

// dlMemory、dlActivity 以给定主体读取；读不到（不存在或不可见）时为 nil。
func dlMemory(t *testing.T, s *Store, principal domain.Principal, id string) *MemoryRecord {
	t.Helper()
	record, err := s.Memory(ctxBg, principal, id)
	noError(t, err)
	return record
}

func dlActivity(t *testing.T, s *Store, principal domain.Principal, id string) *ActivityRecord {
	t.Helper()
	record, err := s.Activity(ctxBg, principal, id)
	noError(t, err)
	return record
}

func dlPresent[T any](t *testing.T, what string, record *T, want bool) {
	t.Helper()
	if (record != nil) != want {
		t.Fatalf("%s present = %v, want %v", what, record != nil, want)
	}
}

func dlRevisions(t *testing.T, s *Store, id string) []MemoryRevision {
	t.Helper()
	revisions, err := s.MemoryRevisions(ctxBg, owner, id)
	noError(t, err)
	return revisions
}

func dlUpsert(t *testing.T, s *Store, write ActivityWrite, author domain.WriteAuthor) ActivityWriteOutcome {
	t.Helper()
	outcome, err := s.UpsertActivity(ctxBg, write, nil, author, at(0))
	noError(t, err)
	return outcome
}

func dlUpdateMemoryText(t *testing.T, s *Store, id, text string, author domain.WriteAuthor) {
	t.Helper()
	_, err := s.UpdateMemory(ctxBg, id, MemoryChange{Text: Str(text)}, nil, author, at(0))
	noError(t, err)
}

func dlPreview(t *testing.T, s *Store, from, to float64) ErasePreview {
	t.Helper()
	preview, err := s.PreviewErase(ctxBg, owner, at(from), at(to))
	noError(t, err)
	return preview
}

// dlItems 把预览条目写成 "标识|文字"，便于按集合比较。
func dlItems(items []ErasePreviewItem) []string {
	out := make([]string, len(items))
	for i, item := range items {
		out[i] = item.ID + "|" + item.Text
	}
	return out
}

// dlRejected 绕过接口直接执行一条 SQL，报告它是否被表上的约束拒绝。
func dlRejected(s *Store, query string, args ...any) bool {
	return s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := tx.Exec(query, args...)
		return err
	}) != nil
}

// dlExpectGone 核对原文与索引里的词（小写，中间那段足以识别）都不在目录的任何文件里了。
func dlExpectGone(t *testing.T, dir string, canaries ...string) {
	t.Helper()
	for _, canary := range canaries {
		if filesContain(t, dir, canary) {
			t.Fatalf("%s is still on disk", canary)
		}
		if token := strings.Split(canary, "-")[1]; filesContain(t, dir, token) {
			t.Fatalf("%s is still in an index (%s)", canary, token)
		}
	}
}

func dlExpectStoreError(t *testing.T, err, target error, kind, id string) {
	t.Helper()
	expectError(t, err, target)
	var se *domain.Error
	if !errors.As(err, &se) || se.RecordKind != kind || se.ID != id {
		t.Fatalf("error = %v, want %v for %s %s", err, target, kind, id)
	}
}

// MARK: ExpiryTests

// 自动过期只改关联的状态：活动与记忆都保留，等级保持失效前的值。
func TestExpiry_MarksLinksAndKeepsDerivedData(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("旧的一屏"), withLevels(l2), withAppLevel(l1)))
	mustWrite(t, s, capture(100, withText("新的一屏"), withLevels(l1), withAppLevel(l1)))
	oldBlock := blockIDsOf(t, s, "o-c-0.0")[0]
	activity := addActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))),
		[]LinkWrite{dlKeyObs("o-c-0.0"), dlCoverageObs("o-c-100.0")}, agent)
	memory := addMemory(t, s, memoryWrite("由那段时间得出的记忆", memPrivacy(inherited(nil))),
		[]LinkWrite{dlKeyActivity(activity), dlKeyBlock(oldBlock)}, agent)
	onlyOld := addMemory(t, s, memoryWrite("只有旧证据的记忆", memPrivacy(inherited(nil))), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	equal(t, "activity level", levelOfActivity(t, s, activity), 2)
	equal(t, "memory level", levelOfMemory(t, s, memory), 2)

	outcome := dlPurge(t, s, 50)
	equal(t, "captures", outcome.Report.Captures, 1)
	equal(t, "blocks", outcome.Report.Blocks, 1)
	// 活动 → 旧感知数据、记忆 → 旧内容块、记忆 → 旧感知数据。
	equal(t, "links", outcome.Derived.Links, 3)
	equal(t, "retained activities", outcome.Derived.RetainedActivities, 1)
	equal(t, "retained memories", outcome.Derived.RetainedMemories, 2)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, 0)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 0)

	// 派生数据都在，关联标着"来源已过期"；没过期的那条仍然有效。
	activityLinks := linksOf(t, s, ActivityRef(activity))
	equal(t, "activity → old observation", dlLinkState(t, activityLinks, ObservationTarget("o-c-0.0")), LinkSourceExpired)
	equal(t, "activity → new observation", dlLinkState(t, activityLinks, ObservationTarget("o-c-100.0")), LinkValid)
	memoryLinks := linksOf(t, s, MemoryRef(memory))
	equal(t, "memory → old block", dlLinkState(t, memoryLinks, BlockTarget(oldBlock)), LinkSourceExpired)
	equal(t, "memory → activity", dlLinkState(t, memoryLinks, ActivityTarget(activity)), LinkValid)
	equalSlices(t, "onlyOld links", dlStates(linksOf(t, s, MemoryRef(onlyOld))), []LinkState{LinkSourceExpired})
	equal(t, "memories", len(searchMemories(t, s, owner, nil)), 2)
	equal(t, "activities", len(searchActivities(t, s, owner, nil)), 1)

	// 等级不因来源消失而降低——之后再怎么重新计算也一样。
	equal(t, "activity level after expiry", levelOfActivity(t, s, activity), 2)
	equal(t, "memory level after expiry", levelOfMemory(t, s, memory), 2)
	equal(t, "onlyOld level after expiry", levelOfMemory(t, s, onlyOld), 2)
	equal(t, "recalculated", dlRecalculate(t, s), 0)
	noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := propagatePrivacy(tx, []privacyChange{{kind: changedActivity, id: activity}, {kind: changedObservation, id: "o-c-100.0"}})
		return err
	}))
	equal(t, "activity level after propagation", levelOfActivity(t, s, activity), 2)
	equal(t, "onlyOld level after propagation", levelOfMemory(t, s, onlyOld), 2)

	// 过期不留墓碑，也不挡后续的写入。
	equal(t, "tombstones", rowCount(t, s, "tombstone"), 0)
	st := dlDerivedStats(t, s)
	equal(t, "expired links", st.SourceExpiredLinks, 3)
	equal(t, "deleted links", st.SourceDeletedLinks, 0)
	// 已经失效的关联不会再被第二次清理改动。
	equal(t, "links on the second purge", dlPurge(t, s, 50).Derived.Links, 0)
}

// 过期的证据一直没有等级：它从来没有参与过派生数据的等级，失去它不改变任何东西——
// 模型声明了等级的照旧（不会被拖成未分类并粘住），没有声明的仍然是未分类（不会凭空得到一个等级）。
func TestExpiry_ExpiredUnclassifiedEvidenceChangesNothing(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("没分类的一屏")))
	link := []LinkWrite{dlKeyObs("o-c-0.0")}
	declared := addActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))), link, agent)
	undeclared := addActivity(t, s, activityWrite(1000, actPrivacy(inherited(nil))), link, agent)
	equal(t, "declared", levelOfActivity(t, s, declared), 1)
	equal(t, "undeclared", levelOfActivity(t, s, undeclared), -1)
	equal(t, "links", dlPurge(t, s, 50).Derived.Links, 2)
	equal(t, "recalculated", dlRecalculate(t, s), 0)
	equal(t, "declared after expiry", levelOfActivity(t, s, declared), 1)
	equal(t, "undeclared after expiry", levelOfActivity(t, s, undeclared), -1)
	// 可见范围也照旧：有等级的那条按授权开放给下游 Agent，没有等级的那条只有引擎与用户读得到。
	noError(t, s.SetGrant(ctxBg, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{}, at(0)))
	dlPresent(t, "declared for downstream", dlActivity(t, s, downstream, declared), true)
	dlPresent(t, "undeclared for downstream", dlActivity(t, s, downstream, undeclared), false)
	dlPresent(t, "undeclared for the local engine", dlActivity(t, s, local, undeclared), true)
}

// 被标成 L4 的证据过期之后，由它派生的内容仍然是 L4：证据没了，不等于这些内容可以发给云端了。
func TestExpiry_ExpiredCloudProhibitedEvidenceKeepsDerivedDataOwnerOnly(t *testing.T) {
	s := openStore(t)
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	mustWrite(t, s, capture(0, withText("一行口令"), withLevels(l4), withAppLevel(l0)))
	activity := addActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	memory := addMemory(t, s, memoryWrite("由它得出的记忆", memPrivacy(inherited(l0))), []LinkWrite{dlKeyActivity(activity)}, agent)
	equal(t, "activity level", levelOfActivity(t, s, activity), 4)
	equal(t, "memory level", levelOfMemory(t, s, memory), 4)

	dlPurge(t, s, 50)
	equal(t, "recalculated", dlRecalculate(t, s), 0)
	equal(t, "activity level after expiry", levelOfActivity(t, s, activity), 4)
	equal(t, "memory level after expiry", levelOfMemory(t, s, memory), 4)
	for _, engine := range []domain.Principal{local, cloudEngine} {
		dlPresent(t, "activity for "+engine.Identifier(), dlActivity(t, s, engine, activity), false)
		dlPresent(t, "memory for "+engine.Identifier(), dlMemory(t, s, engine, memory), false)
	}
	// 之后的改写也降不下来；只有用户能调低。
	dlUpsert(t, s, activityWrite(0, actID(activity), actTitle("改稿"), actPrivacy(inherited(l0))), agent)
	equal(t, "activity level after a rewrite", levelOfActivity(t, s, activity), 4)
	noError(t, s.SetActivityPrivacy(ctxBg, activity, domain.Personal))
	equal(t, "activity level set by the user", levelOfActivity(t, s, activity), 1)
	equal(t, "memory level follows", levelOfMemory(t, s, memory), 1)
	dlPresent(t, "activity for the cloud engine", dlActivity(t, s, cloudEngine, activity), true)
}

// MARK: EraseCascadeTests

type dlScene struct {
	s *Store
	// doomedActivity：关键证据只有被删的那一屏。
	doomedActivity string
	// otherActivity：关键证据在时间段之外。
	otherActivity string
	// dependentMemory：只依赖被删活动的记忆。
	dependentMemory string
	// supportedMemory：既引用被删的活动，也有时间段外的独立证据。
	supportedMemory string
	// blockMemory：关键证据是只在被删那一屏里出现的内容块。
	blockMemory string
	// handwritten：用户手写、没有任何关联。
	handwritten string
	// legacy：只有来源日期的旧数据。
	legacy string
	// coverageOnly：对被删那一屏只有覆盖范围的关联，没有关键证据。
	coverageOnly string
}

// dlSeedScene：三屏画面（t = 0、100、300），删除的是第一屏所在的时间段。
func dlSeedScene(t *testing.T, s *Store) dlScene {
	t.Helper()
	mustWrite(t, s, capture(0, withText("第一屏独有的内容"), withApp("Notes", "com.apple.Notes")))
	mustWrite(t, s, capture(100, withText("第二屏的内容")))
	mustWrite(t, s, capture(300, withText("第三屏的内容")))
	firstBlock := blockIDsOf(t, s, "o-c-0.0")[0]
	doomed := addActivity(t, s, activityWrite(0, actDuration(50), actTitle("只在第一屏里做的事")),
		[]LinkWrite{dlKeyObs("o-c-0.0"), dlCoverageObs("o-c-100.0")}, agent)
	other := addActivity(t, s, activityWrite(100, actDuration(250), actTitle("后来做的事")),
		[]LinkWrite{dlKeyObs("o-c-100.0"), dlKeyObs("o-c-300.0")}, agent)
	dependent := addMemory(t, s, memoryWrite("只依赖被删活动的记忆"), []LinkWrite{dlKeyActivity(doomed)}, agent)
	dlUpdateMemoryText(t, s, dependent, "只依赖被删活动的记忆（改过一次）", agent)
	supported := addMemory(t, s, memoryWrite("有独立证据的记忆"), []LinkWrite{dlKeyActivity(doomed), dlKeyObs("o-c-300.0")}, agent)
	blockMemory := addMemory(t, s, memoryWrite("引用第一屏某一行的记忆"), []LinkWrite{dlKeyBlock(firstBlock)}, agent)
	handwritten := addMemory(t, s, memoryWrite("用户手写的记忆"), nil, user)
	legacy := addMemory(t, s, memoryWrite("只有来源日期的旧记忆", memSourceDays("2026-10-19"), memPrivacy(fixed(l1))), nil, importer)
	coverageOnly := addMemory(t, s, memoryWrite("只有覆盖范围的记忆"), []LinkWrite{dlCoverageObs("o-c-0.0")}, agent)
	return dlScene{
		s: s, doomedActivity: doomed, otherActivity: other, dependentMemory: dependent, supportedMemory: supported,
		blockMemory: blockMemory, handwritten: handwritten, legacy: legacy, coverageOnly: coverageOnly,
	}
}

// 用户主动删除：全部关键证据都被删的派生内容一并删除，并且逐层传下去；还有独立证据的保留。
func TestEraseCascade_RemovesDerivedDataLeftWithoutKeyEvidence(t *testing.T) {
	sc := dlSeedScene(t, openStore(t))
	s := sc.s
	outcome := erase(t, s, -10, 50, dlEraseNow)
	equal(t, "captures", outcome.Report.Captures, 1)
	equal(t, "observations", outcome.Report.Observations, 1)
	// 活动 → 第一屏、blockMemory → 内容块、coverageOnly → 第一屏；随后被删的活动又带出两条 记忆 → 活动。
	equal(t, "links", outcome.Derived.Links, 5)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, 1)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 2)
	equal(t, "retained activities", outcome.Derived.RetainedActivities, 0)
	equal(t, "retained memories", outcome.Derived.RetainedMemories, 2)

	// 活动被删 → 只依赖它的记忆被删（连同历史版本）；引用被删内容块的记忆被删。
	dlPresent(t, "doomed activity", dlActivity(t, s, owner, sc.doomedActivity), false)
	dlPresent(t, "dependent memory", dlMemory(t, s, owner, sc.dependentMemory), false)
	equal(t, "revisions of the dependent memory", len(dlRevisions(t, s, sc.dependentMemory)), 0)
	dlPresent(t, "block memory", dlMemory(t, s, owner, sc.blockMemory), false)
	equal(t, "memory hits", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "被删活动" })), 0)
	equal(t, "activity hits", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Keywords = "第一屏" })), 0)

	// 还有独立证据的保留：被删的那部分标为来源已删除，其余仍然有效。
	supported := linksOf(t, s, MemoryRef(sc.supportedMemory))
	equal(t, "supported → doomed activity", dlLinkState(t, supported, ActivityTarget(sc.doomedActivity)), LinkSourceDeleted)
	equal(t, "supported → third screen", dlLinkState(t, supported, ObservationTarget("o-c-300.0")), LinkValid)
	// 没有任何关键证据的不因此删除。
	dlPresent(t, "handwritten", dlMemory(t, s, owner, sc.handwritten), true)
	dlPresent(t, "legacy", dlMemory(t, s, owner, sc.legacy), true)
	equalSlices(t, "coverage-only links", dlStates(linksOf(t, s, MemoryRef(sc.coverageOnly))), []LinkState{LinkSourceDeleted})
	dlPresent(t, "coverage-only", dlMemory(t, s, owner, sc.coverageOnly), true)
	// 时间段外的活动与它的关联原样。
	for _, l := range linksOf(t, s, ActivityRef(sc.otherActivity)) {
		equal(t, "other activity → "+l.Target.StorageID(), l.State, LinkValid)
	}
	dlPresent(t, "other activity", dlActivity(t, s, owner, sc.otherActivity), true)

	st := dlDerivedStats(t, s)
	equal(t, "activities", st.Activities, 1)
	equal(t, "memories", st.Memories, 4)
	// 被删活动与被删记忆发出的关联随它们删除，剩下的失效关联只有保留下来的两条记忆上的。
	equal(t, "deleted links", st.SourceDeletedLinks, 2)
	equal(t, "revisions", rowCount(t, s, "memory_revision"), 0)
	dlNoIntegrityProblems(t, s)
}

// 预览列出的条目与实际删除的结果一致，而且预览本身不改动任何东西。
func TestEraseCascade_PreviewMatchesTheEraseAndChangesNothing(t *testing.T) {
	sc := dlSeedScene(t, openStore(t))
	s := sc.s
	// 文件大小不属于"数据"：回滚的事务可能让 WAL 变长。
	observationStatistics := func() Statistics {
		st := stats(t, s)
		st.FileBytes = 0
		st.IndexBytes = nil
		return st
	}
	observationsBefore := observationStatistics()
	derivedBefore := dlDerivedStats(t, s)
	linksBefore := linksOf(t, s, MemoryRef(sc.supportedMemory))

	preview := dlPreview(t, s, -10, 50)
	equalSlices(t, "deleted activities", dlItems(preview.DeletedActivities), []string{sc.doomedActivity + "|只在第一屏里做的事"})
	sameSet(t, "deleted memories", dlItems(preview.DeletedMemories), []string{
		sc.dependentMemory + "|只依赖被删活动的记忆（改过一次）",
		sc.blockMemory + "|引用第一屏某一行的记忆",
	})
	equal(t, "retained activities", len(preview.RetainedActivities), 0)
	sameSet(t, "retained memories", dlItems(preview.RetainedMemories), []string{
		sc.supportedMemory + "|有独立证据的记忆",
		sc.coverageOnly + "|只有覆盖范围的记忆",
	})
	equal(t, "previewed captures", preview.Report.Captures, 1)

	// 什么都没有变：感知数据、派生数据、关联、全文索引、墓碑。
	if after := observationStatistics(); !reflect.DeepEqual(after, observationsBefore) {
		t.Fatalf("observation statistics changed: %+v, was %+v", after, observationsBefore)
	}
	if after := dlDerivedStats(t, s); !reflect.DeepEqual(after, derivedBefore) {
		t.Fatalf("derived statistics changed: %+v, was %+v", after, derivedBefore)
	}
	if after := linksOf(t, s, MemoryRef(sc.supportedMemory)); !reflect.DeepEqual(after, linksBefore) {
		t.Fatalf("links changed: %+v, was %+v", after, linksBefore)
	}
	equal(t, "tombstones", rowCount(t, s, "tombstone"), 0)
	equal(t, "erased at 0", isErased(t, s, 0), false)
	equal(t, "observation hits", len(search(t, s, owner, keywords("第一屏"))), 1)
	equal(t, "activity hits", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.Keywords = "第一屏" })), 1)
	equal(t, "memory hits", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "被删活动" })), 1)
	equal(t, "revisions of the dependent memory", len(dlRevisions(t, s, sc.dependentMemory)), 1)
	// 预览之后照常可以写入这段时间。
	expectWritten(t, mustWrite(t, s, capture(20, withText("预览之后的写入"))), 1, 1)
	erase(t, s, 15, 25, dlEraseNow)

	// 实际删除与预览一致。
	outcome := erase(t, s, -10, 50, dlEraseNow)
	equal(t, "captures", outcome.Report.Captures, preview.Report.Captures)
	equal(t, "blocks", outcome.Report.Blocks, preview.Report.Blocks)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, len(preview.DeletedActivities))
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, len(preview.DeletedMemories))
	equal(t, "retained memories", outcome.Derived.RetainedMemories, len(preview.RetainedMemories))
	for _, item := range preview.DeletedMemories {
		dlPresent(t, "deleted memory "+item.ID, dlMemory(t, s, owner, item.ID), false)
	}
	for _, item := range preview.RetainedMemories {
		equal(t, "retained memory "+item.ID, requireMemory(t, s, owner, item.ID).Text, item.Text)
	}
	// 没有可删的东西时，预览是空的。
	empty := dlPreview(t, s, 5000, 6000)
	equal(t, "empty report", empty.Report, EraseReport{})
	equal(t, "empty items", len(empty.DeletedActivities)+len(empty.DeletedMemories)+len(empty.RetainedActivities)+
		len(empty.RetainedMemories)+len(empty.DeletedPeople), 0)
}

// 被删的那一屏里与时间段外共用的内容块还在：引用它的记忆仍然有有效的证据，保留。
func TestEraseCascade_EvidenceSharedWithSurvivingObservationsStaysValid(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("共用的一行\n只在这里的一行")))
	mustWrite(t, s, capture(100, withText("共用的一行\n另一行")))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	shared := addMemory(t, s, memoryWrite("引用共用那一行的记忆"), []LinkWrite{dlKeyBlock(blocks[0])}, agent)
	unique := addMemory(t, s, memoryWrite("引用独有那一行的记忆"), []LinkWrite{dlKeyBlock(blocks[1])}, agent)
	outcome := erase(t, s, -1, 50, dlEraseNow)
	equal(t, "blocks", outcome.Report.Blocks, 1)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	equal(t, "retained memories", outcome.Derived.RetainedMemories, 0)
	dlPresent(t, "unique", dlMemory(t, s, owner, unique), false)
	equalSlices(t, "shared links", dlStates(linksOf(t, s, MemoryRef(shared))), []LinkState{LinkValid})
}

// 关键证据一条过期、一条被用户删除：不是"全部被用户删除"，保留。
func TestEraseCascade_ExpiredEvidenceDoesNotCountAsDeleted(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("会过期的一屏")))
	mustWrite(t, s, capture(1000, withText("会被删的一屏")))
	memory := addMemory(t, s, memoryWrite("两种失效都有的记忆"), []LinkWrite{dlKeyObs("o-c-0.0"), dlKeyObs("o-c-1000.0")}, agent)
	dlPurge(t, s, 500)
	outcome := erase(t, s, 900, 1100, dlEraseNow)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 0)
	equal(t, "retained memories", outcome.Derived.RetainedMemories, 1)
	var states []string
	for _, state := range dlStates(linksOf(t, s, MemoryRef(memory))) {
		states = append(states, string(state))
	}
	sameSet(t, "states", states, []string{string(LinkSourceExpired), string(LinkSourceDeleted)})
	dlPresent(t, "memory", dlMemory(t, s, owner, memory), true)
}

// 单独删除一条活动不会连带删除记忆；之后一次不相干的时间段删除也不会把这条记忆顺带清掉。
func TestEraseCascade_EraseOnlyTouchesWhatItAffects(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("不相干的一屏")))
	activity := addActivity(t, s, activityWrite(5000), nil, agent)
	memory := addMemory(t, s, memoryWrite("只引用那条活动的记忆"), []LinkWrite{dlKeyActivity(activity)}, agent)
	_, err := s.DeleteActivity(ctxBg, activity, user)
	noError(t, err)
	equalSlices(t, "links", dlStates(linksOf(t, s, MemoryRef(memory))), []LinkState{LinkSourceDeleted})
	dlPresent(t, "memory", dlMemory(t, s, owner, memory), true)

	outcome := erase(t, s, -10, 10, dlEraseNow)
	equal(t, "captures", outcome.Report.Captures, 1)
	equal(t, "derived", outcome.Derived, DerivedErasure{})
	dlPresent(t, "memory after the erase", dlMemory(t, s, owner, memory), true)
}

// 被删的记忆此前合并过别的条目：那些旧版本一起删除。
func TestEraseCascade_RemovesMemoriesMergedIntoADeletedOne(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("被删的一屏")))
	kept := addMemory(t, s, memoryWrite("保留的说法"), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	old := addMemory(t, s, memoryWrite("更早的说法"), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	noError(t, s.MergeMemories(ctxBg, kept, []string{old}, agent, at(0)))
	outcome := erase(t, s, -1, 1, dlEraseNow)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	equal(t, "memory rows", rowCount(t, s, "memory"), 0)
	equal(t, "revision rows", rowCount(t, s, "memory_revision"), 0)
	equal(t, "link rows", rowCount(t, s, "link"), 0)
}

// 保留下来的派生数据，等级保持删除之前的值。
func TestEraseCascade_RetainedDataKeepsItsLevelAfterErase(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("敏感的一屏"), withLevels(l2), withAppLevel(l1)))
	mustWrite(t, s, capture(1000, withText("普通的一屏"), withLevels(l1), withAppLevel(l1)))
	memory := addMemory(t, s, memoryWrite("两处都引用的记忆", memPrivacy(inherited(nil))),
		[]LinkWrite{dlKeyObs("o-c-0.0"), dlKeyObs("o-c-1000.0")}, agent)
	equal(t, "level", levelOfMemory(t, s, memory), 2)
	erase(t, s, -1, 1, dlEraseNow)
	dlRecalculate(t, s)
	equal(t, "level after the erase", levelOfMemory(t, s, memory), 2)
}

// MARK: TombstoneTests

// 时间范围与墓碑有重叠的活动不能被写入：被删的信息不能由后续的运行或回填重新生成。
func TestTombstone_ActivitiesCannotBeWrittenIntoErasedRanges(t *testing.T) {
	s := openStore(t)
	before := addActivity(t, s, activityWrite(300, actDuration(100), actTitle("删除之前就有的活动"), actStatus(ActivityOpen)), nil, agent)
	erase(t, s, 100, 200, dlEraseNow)

	equal(t, "inside", dlUpsert(t, s, activityWrite(120, actDuration(30)), agent).Kind, ActivityTombstoned)
	// 只有一部分落在里面也不行；整个包住它也不行。
	equal(t, "overlapping the start", dlUpsert(t, s, activityWrite(50, actDuration(60)), agent).Kind, ActivityTombstoned)
	equal(t, "overlapping the end", dlUpsert(t, s, activityWrite(190, actDuration(60)), agent).Kind, ActivityTombstoned)
	equal(t, "enclosing", dlUpsert(t, s, activityWrite(0, actDuration(1000)), agent).Kind, ActivityTombstoned)
	// 回填与兜底时间线同样被挡住。
	backfill := activityWrite(120, actDuration(30), actPrivacy(fixed(l1)))
	equal(t, "system", dlUpsert(t, s, backfill, domain.AuthorSystem("legacy:extraction")).Kind, ActivityTombstoned)
	equal(t, "importer", dlUpsert(t, s, backfill, importer).Kind, ActivityTombstoned)
	equal(t, "activity rows", rowCount(t, s, "activity"), 1)
	from, to := at(100), at(200)
	equal(t, "activities in the erased range", len(searchActivities(t, s, owner, func(q *ActivityQuery) { q.From, q.To = &from, &to })), 0)

	// 把一条已有的活动延长进被删的时间段：拒绝，原来的记录不变。
	stretched := activityWrite(150, actDuration(250), actID(before), actTitle("想往前延长"), actStatus(ActivityOpen))
	equal(t, "stretched", dlUpsert(t, s, stretched, agent).Kind, ActivityTombstoned)
	record := requireActivity(t, s, owner, before)
	if !record.Start.Equal(at(300)) {
		t.Fatalf("start = %v, want %v", record.Start, at(300))
	}
	equal(t, "title", record.Title, "删除之前就有的活动")

	// 时间段之外照常写入（边界：end < 墓碑起点、start > 墓碑终点）。
	if dlUpsert(t, s, activityWrite(0, actDuration(99)), agent).ID == "" {
		t.Fatal("an activity ending before the tombstone was not written")
	}
	if dlUpsert(t, s, activityWrite(201, actDuration(50)), agent).ID == "" {
		t.Fatal("an activity starting after the tombstone was not written")
	}
	// 用户自己记一段不受墓碑限制：墓碑防的是后台任务把删掉的东西写回来。
	if dlUpsert(t, s, activityWrite(120, actDuration(30), actTitle("我自己补记的")), user).ID == "" {
		t.Fatal("the user's own activity was not written")
	}
}

// 受用户修改保护的活动：Agent 的延长如果会伸进墓碑，同样被拒绝。
func TestTombstone_ProtectedActivitiesAreNotExtendedIntoErasedRanges(t *testing.T) {
	s := openStore(t)
	id := addActivity(t, s, activityWrite(300, actDuration(100)), nil, user)
	erase(t, s, 100, 200, dlEraseNow)
	equal(t, "stretched", dlUpsert(t, s, activityWrite(150, actDuration(250), actID(id)), agent).Kind, ActivityTombstoned)
	if start := requireActivity(t, s, owner, id).Start; !start.Equal(at(300)) {
		t.Fatalf("start = %v, want %v", start, at(300))
	}
}

// 记忆没有时间范围：靠"关联的终点必须存在"保证 Agent 引用不了已被删除的内容。
func TestTombstone_DeletedContentCannotBeCitedAgain(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("被删的一屏")))
	block := blockIDsOf(t, s, "o-c-0.0")[0]
	erase(t, s, -1, 1, dlEraseNow)
	_, err := s.CreateMemory(ctxBg, memoryWrite("想重新写回来的记忆"), []LinkWrite{dlKeyObs("o-c-0.0")}, agent, at(0))
	dlExpectStoreError(t, err, domain.ErrLinkTargetMissing, "observation", "o-c-0.0")
	_, err = s.CreateMemory(ctxBg, memoryWrite("想重新写回来的记忆"), []LinkWrite{dlKeyBlock(block)}, agent, at(0))
	dlExpectStoreError(t, err, domain.ErrLinkTargetMissing, "block", strconv.FormatInt(block, 10))
	equal(t, "memory rows", rowCount(t, s, "memory"), 0)
}

// MARK: DerivedScrubTests

// 用户删除一个时间段之后，随之删除的活动标题、摘要、记忆文字、历史版本、被合并的旧版本，
// 都不应还能从数据库文件（含 WAL）与全文索引里读出来。
func TestDerivedScrub_ErasedDerivedTextIsGoneFromTheFiles(t *testing.T) {
	s := openStore(t)
	dir := s.Directory()
	const (
		title    = "TITLE-4c1d9e77-ACTIVITY"
		summary  = "SUMMARY-0b7f2a15-ACTIVITY"
		text     = "MEMORY-91aa3c5e-CURRENT"
		revision = "MEMORY-6d20f4b8-REVISION"
		merged   = "MEMORY-e3975c01-MERGED"
		section  = "SECTION-58b1c6d2-NAME"
		kept     = "MEMORY-2f6e8a90-KEPT"
	)
	canaries := []string{title, summary, text, revision, merged, section}

	mustWrite(t, s, capture(0, withText("普通内容")))
	mustWrite(t, s, capture(10, withText("要删除的一屏")))
	activity := addActivity(t, s,
		activityWrite(10, actDuration(5), actTitle("做了 "+title+" 这件事"), actSummary("细节是 "+summary)),
		[]LinkWrite{dlKeyObs("o-c-10.0")}, agent)
	memory := addMemory(t, s, memoryWrite("最初写的是 "+revision, memSection("小节 "+section)), []LinkWrite{dlKeyActivity(activity)}, agent)
	dlUpdateMemoryText(t, s, memory, "后来改成 "+text, agent)
	older := addMemory(t, s, memoryWrite("更早的说法 "+merged), []LinkWrite{dlKeyObs("o-c-10.0")}, agent)
	noError(t, s.MergeMemories(ctxBg, memory, []string{older}, agent, at(0)))
	addMemory(t, s, memoryWrite("不相干的记忆 "+kept), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	for _, canary := range append(append([]string{}, canaries...), kept) {
		if !filesContain(t, dir, canary) {
			t.Fatalf("%s should be on disk before the erase", canary)
		}
	}

	outcome := erase(t, s, 5, 20, dlEraseNow)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, 1)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	// 索引里的词是小写的；中间那段足以识别。
	dlExpectGone(t, dir, canaries...)
	// 不相干的记忆原样。
	if !filesContain(t, dir, kept) {
		t.Fatalf("%s is gone from the files", kept)
	}
	equal(t, "kept memory hits", len(searchMemories(t, s, owner, func(q *MemoryQuery) { q.Keywords = "2f6e8a90" })), 1)
	dlNoIntegrityProblems(t, s)
}

// 单独删除活动、记忆、笔记之后同样不留残留。
func TestDerivedScrub_DeletedRowsAreGoneFromTheFiles(t *testing.T) {
	s := openStore(t)
	dir := s.Directory()
	const (
		activityCanary = "ACTIVITY-7a41e0c3-DELETED"
		memoryCanary   = "MEMORY-c85d13f6-DELETED"
		revisionCanary = "REVISION-19be7742-DELETED"
		noteCanary     = "NOTE-a06c59d8-DELETED"
	)
	activity := addActivity(t, s, activityWrite(0, actTitle("标题 "+activityCanary)), nil, agent)
	memory := addMemory(t, s, memoryWrite("初稿 "+revisionCanary), nil, agent)
	dlUpdateMemoryText(t, s, memory, "定稿 "+memoryCanary, user)
	note, err := s.CreateNote(ctxBg, CategoryNotes("work"), "手写 "+noteCanary, nil, NoteAuthorUser, at(0))
	noError(t, err)
	for _, canary := range []string{activityCanary, memoryCanary, revisionCanary, noteCanary} {
		if !filesContain(t, dir, canary) {
			t.Fatalf("%s should be on disk before the delete", canary)
		}
	}

	// 每删一样就检查一次：各自的删除都要自己完成清理，不能指望后面的操作顺带清掉。
	deleted, err := s.DeleteActivity(ctxBg, activity, user)
	noError(t, err)
	equal(t, "activity deleted", deleted, true)
	dlExpectGone(t, dir, activityCanary)
	deleted, err = s.DeleteMemory(ctxBg, memory, user)
	noError(t, err)
	equal(t, "memory deleted", deleted, true)
	dlExpectGone(t, dir, memoryCanary, revisionCanary)
	deleted, err = s.DeleteNote(ctxBg, note, NoteAuthorUser)
	noError(t, err)
	equal(t, "note deleted", deleted, true)
	dlExpectGone(t, dir, noteCanary)
}

// MARK: DerivedMigrationTests

// Swift 时代的迁移名是接管的依据：顺序与名称不得变动。
func TestDerivedMigration_MigrationsAreAppendedInOrder(t *testing.T) {
	equalSlices(t, "GRDB migrations", grdbMigrationNames, []string{
		"v1-observations", "v2-derived", "v3-images", "v4-classification-cache", "v5-run-diagnostics", "v6-people", "v7-p6-recheck-l0",
	})
}

// 表上的约束是接口校验之外的第二道防线：绕过接口也写不出前后矛盾的行。
func TestDerivedMigration_ConstraintsRejectInconsistentRows(t *testing.T) {
	s := openStore(t)
	kept := addMemory(t, s, memoryWrite("保留的"), nil, agent)
	other := addMemory(t, s, memoryWrite("并进去的"), nil, agent)
	noError(t, s.MergeMemories(ctxBg, kept, []string{other}, agent, at(0)))
	activity := addActivity(t, s, activityWrite(0), nil, agent)
	cases := []struct {
		what  string
		query string
		args  []any
	}{
		// 外键：历史版本必须属于一条存在的记忆；合并的去向必须存在；运行的写入记录必须属于一次存在的运行。
		{"revision of a missing memory",
			"INSERT INTO memory_revision (memory_id, text, attributes, status, changed_by, changed_at) VALUES ('m-none', 'x', '{}', 'active', 'user', 0)", nil},
		{"merged into a missing memory", "UPDATE memory SET merged_into = 'm-none' WHERE id = ?", []any{other}},
		{"write of a missing run",
			"INSERT INTO agent_run_write (run_id, target_kind, operation, accepted, created_at) VALUES ('run-none', 'memory', 'create', 1, 0)", nil},
		// 还有别的行并在它名下时，不能只删掉保留的那一条（接口会把整组一起删）。
		{"deleting the kept row alone", "DELETE FROM memory WHERE id = ?", []any{kept}},
		// 状态与去向必须一致。
		{"merged without a target", "UPDATE memory SET status = 'merged' WHERE id = ?", []any{kept}},
		{"active with a target", "UPDATE memory SET status = 'active' WHERE id = ?", []any{other}},
		{"unknown memory status", "UPDATE memory SET status = 'archived' WHERE id = ?", []any{kept}},
		// 活动：状态、时间先后、标识唯一。
		{"unknown activity status", "UPDATE activity SET status = 'paused' WHERE id = ?", []any{activity}},
		{"activity ending before it starts", "UPDATE activity SET end_time = start_time - 1 WHERE id = ?", []any{activity}},
		{"duplicate activity id",
			`INSERT INTO activity (id, day, start_time, end_time, title, summary, category, origin, created_at, updated_at)
			 VALUES (?, '2026-10-19', 0, 1, 't', 's', 'work', 'user', 0, 0)`, []any{activity}},
		// 笔记只有用户与导入两种来源。
		{"note written by an agent",
			"INSERT INTO note (id, scope, body, position, origin, created_at, updated_at) VALUES ('n-1', 'work', x'00', 0, 'agent:run-1', 0, 0)", nil},
		// 关联的角色与状态。
		{"unknown link role",
			"INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at) VALUES ('memory', ?, 'activity', ?, 'hint', 'valid', 'x', 0)",
			[]any{kept, activity}},
		{"unknown link state",
			"INSERT INTO link (from_kind, from_id, to_kind, to_id, role, state, created_by, created_at) VALUES ('memory', ?, 'activity', ?, 'key', 'stale', 'x', 0)",
			[]any{kept, activity}},
	}
	for _, c := range cases {
		if !dlRejected(s, c.query, c.args...) {
			t.Errorf("%s was accepted", c.what)
		}
	}
	// 以上都没有写进去。
	equal(t, "memory rows", rowCount(t, s, "memory"), 2)
	equal(t, "activity rows", rowCount(t, s, "activity"), 1)
	equal(t, "link rows", rowCount(t, s, "link"), 0)
	equal(t, "note rows", rowCount(t, s, "note"), 0)
	dlNoIntegrityProblems(t, s)
}

// Swift 的原测试在只有 v1 的库上执行 v2。Go 没有逐条的旧迁移：它要么新建基线，要么接管一个 v1–v7 的 GRDB 库。
// 这里验证对应的那件事：接管一个 Swift 时代的库之后，原有的感知数据、授权、游标与墓碑都不受影响，派生数据的表可以直接使用。
func TestDerivedMigration_AdoptingAnOlderDatabaseKeepsItsData(t *testing.T) {
	dir := fixtureDir(t, "grdb-attribution-window")
	// 打开之前直接写进文件：一条下游授权、一个游标，以及一段在接管之前就被用户删除的时间。
	raw, err := sql.Open("sqlite", "file:"+filepath.Join(dir, DatabaseFileName))
	noError(t, err)
	rawCount := func(query string) int {
		var n int
		noError(t, raw.QueryRow(query).Scan(&n))
		return n
	}
	for _, statement := range []struct {
		query string
		args  []any
	}{
		{"INSERT INTO access_grant (principal, scope, max_level, updated_at) VALUES (?, ?, ?, ?)",
			[]any{downstream.Identifier(), domain.ScopeObservation.StorageValue(), int(domain.Personal), toUnix(at(0))}},
		{"INSERT INTO cursor (name, position, updated_at) VALUES ('feeder', ?, ?)", []any{toUnix(at(180)), toUnix(at(180))}},
		{"INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)", []any{toUnix(at(110)), toUnix(at(130)), toUnix(at(200))}},
	} {
		_, err := raw.Exec(statement.query, statement.args...)
		noError(t, err)
	}
	capturesBefore, observationsBefore := rawCount("SELECT COUNT(*) FROM capture"), rawCount("SELECT COUNT(*) FROM observation")
	blocksBefore, contextsBefore := rawCount("SELECT COUNT(*) FROM block"), rawCount("SELECT COUNT(*) FROM context")
	derivedBefore := rawCount("SELECT (SELECT COUNT(*) FROM activity) + (SELECT COUNT(*) FROM memory) + (SELECT COUNT(*) FROM link) + (SELECT COUNT(*) FROM note)")
	var observationID string
	noError(t, raw.QueryRow("SELECT id FROM observation ORDER BY wall_time, id LIMIT 1").Scan(&observationID))
	noError(t, raw.Close())
	equal(t, "derived rows in the fixture", derivedBefore, 0)

	s := openStoreAt(t, dir)
	applied, err := s.AppliedMigrations(ctxBg)
	noError(t, err)
	equalSlices(t, "applied", applied, []string{"1:baseline-v7-grdb:adopted", "2:devices-sync", "3:device-keys-content-refs"})
	var grdbNames []string
	noError(t, s.read(ctxBg, func(tx *sql.Tx) error {
		var err error
		grdbNames, err = queryStrings(tx, "SELECT identifier FROM grdb_migrations ORDER BY rowid")
		return err
	}))
	equalSlices(t, "grdb_migrations", grdbNames, grdbMigrationNames)
	dlNoIntegrityProblems(t, s)

	st := stats(t, s)
	equal(t, "captures", st.Captures, capturesBefore)
	equal(t, "observations", st.Observations, observationsBefore)
	equal(t, "blocks", st.Blocks, blocksBefore)
	equal(t, "contexts", st.Contexts, contextsBefore)
	dlPresent(t, "observation written by Swift", observation(t, s, owner, observationID), true)
	grants, err := s.Grants(ctxBg)
	noError(t, err)
	equalSlices(t, "grants", grants, []AccessGrant{{
		Principal: downstream.Identifier(), Scope: domain.ScopeObservation.StorageValue(), MaxLevel: domain.Personal,
	}})
	granted, err := s.HasAccess(ctxBg, downstream, domain.ScopeObservation)
	noError(t, err)
	equal(t, "downstream access", granted, true)
	cursor, err := s.Cursor(ctxBg, "feeder")
	noError(t, err)
	if cursor == nil || !cursor.Equal(at(180)) {
		t.Fatalf("cursor = %v, want %v", cursor, at(180))
	}
	equal(t, "erased at 120", isErased(t, s, 120), true)
	equal(t, "write into the erased range", mustWrite(t, s, capture(120)).Result, Tombstoned)

	// 派生数据的表是空的，并且可以引用接管之前写入的感知数据。
	if got := dlDerivedStats(t, s); !reflect.DeepEqual(got, dlEmptyDerivedStats()) {
		t.Fatalf("derived statistics = %+v, want empty", got)
	}
	activity := addActivity(t, s, activityWrite(1000), []LinkWrite{dlKeyObs(observationID)}, agent)
	memory := addMemory(t, s, memoryWrite("迁移之后写入的记忆"), []LinkWrite{dlKeyActivity(activity)}, agent)
	references, err := s.References(ctxBg, owner, ObservationTarget(observationID))
	noError(t, err)
	equal(t, "references", len(references), 1)
	equal(t, "reference source", references[0].Source, ActivityRef(activity))
	dlPresent(t, "memory", dlMemory(t, s, owner, memory), true)
	// 接管之前留下的墓碑对新的活动同样生效。
	equal(t, "activity in the erased range", dlUpsert(t, s, activityWrite(115, actDuration(10)), agent).Kind, ActivityTombstoned)
	// 已经接管的库再打开一次：不重复迁移，数据都在。
	noError(t, s.Close())
	again := openStoreAt(t, dir)
	equal(t, "observations after reopening", stats(t, again).Observations, observationsBefore)
	equal(t, "activities after reopening", dlDerivedStats(t, again).Activities, 1)
	equal(t, "erased at 120 after reopening", isErased(t, again, 120), true)
}

// MARK: AgentRunTests

// 运行记录：开始、结束、每一次写入类操作的结果（含被拒绝的）。
func TestAgentRun_RecordsARunAndWhatItWrote(t *testing.T) {
	s := openStore(t)
	rangeStart, rangeEnd := at(0), at(900)
	noError(t, s.BeginRun(ctxBg, AgentRunStart{
		ID: "run-1", Mode: "incremental", RangeStart: &rangeStart, RangeEnd: &rangeEnd, Executor: "native",
		Model: Str("claude"), PromptDigest: Str("sha256:aa"), ToolsDigest: Str("sha256:bb"),
	}, at(1000)))
	requireRun := func(id string) AgentRunRecord {
		t.Helper()
		run, err := s.AgentRun(ctxBg, owner, id)
		noError(t, err)
		if run == nil {
			t.Fatalf("run %s is missing", id)
		}
		return *run
	}
	run := requireRun("run-1")
	equal(t, "status", run.Status, RunRunning)
	if !run.StartedAt.Equal(at(1000)) {
		t.Fatalf("started at = %v, want %v", run.StartedAt, at(1000))
	}
	if run.FinishedAt != nil {
		t.Fatalf("finished at = %v, want nil", run.FinishedAt)
	}
	if run.RangeEnd == nil || !run.RangeEnd.Equal(at(900)) {
		t.Fatalf("range end = %v, want %v", run.RangeEnd, at(900))
	}
	equal(t, "read level", levelInt(run.Read.Level), -1)
	equal(t, "read unclassified", run.Read.Unclassified, false)

	noError(t, s.RecordRunWrite(ctxBg, "run-1", AgentRunWrite{TargetKind: "activity", TargetID: Str("A-1"), Operation: "upsert", Accepted: true}, at(1100)))
	noError(t, s.RecordRunWrite(ctxBg, "run-1", AgentRunWrite{
		TargetKind: "memory", TargetID: Str("m-12345678"), Operation: "update", Accepted: false,
		RejectReason: Str("memory m-12345678 was edited by the user and cannot be rewritten"),
	}, at(1100)))
	noError(t, s.RecordRunWrite(ctxBg, "run-1", AgentRunWrite{
		TargetKind: "memory", Operation: "create", Accepted: false, RejectReason: Str("missing evidence"),
	}, at(1100)))
	noError(t, s.FinishRun(ctxBg, "run-1", AgentRunFinish{
		Status: RunMaxSteps, Steps: 24, InputTokens: 12_000, OutputTokens: 900, Read: PrivacyFloor{Level: l2, Unclassified: true},
	}, at(1300)))
	run = requireRun("run-1")
	equal(t, "status", run.Status, RunMaxSteps)
	equal(t, "steps", run.Steps, 24)
	equal(t, "input tokens", run.InputTokens, 12_000)
	equal(t, "output tokens", run.OutputTokens, 900)
	equal(t, "read level", levelInt(run.Read.Level), 2)
	equal(t, "read unclassified", run.Read.Unclassified, true)
	if run.FinishedAt == nil || !run.FinishedAt.Equal(at(1300)) {
		t.Fatalf("finished at = %v, want %v", run.FinishedAt, at(1300))
	}
	equal(t, "prompt digest", str(run.PromptDigest), "sha256:aa")

	writes, err := s.RunWrites(ctxBg, owner, "run-1")
	noError(t, err)
	equal(t, "writes", len(writes), 3)
	var operations []string
	var accepted []bool
	for _, w := range writes {
		operations = append(operations, w.Operation)
		accepted = append(accepted, w.Accepted)
	}
	equalSlices(t, "operations", operations, []string{"upsert", "update", "create"})
	equalSlices(t, "accepted", accepted, []bool{true, false, false})
	if !strings.Contains(str(writes[1].RejectReason), "edited by the user") {
		t.Fatalf("reject reason = %s", str(writes[1].RejectReason))
	}
	if writes[2].TargetID != nil {
		t.Fatalf("target id = %s, want nil", *writes[2].TargetID)
	}
	none, err := s.RunWrites(ctxBg, owner, "run-2")
	noError(t, err)
	equal(t, "writes of an unknown run", len(none), 0)
	missing, err := s.AgentRun(ctxBg, owner, "run-2")
	noError(t, err)
	dlPresent(t, "unknown run", missing, false)

	// 同一个标识不能开始两次；没有开始过的运行不能结束，也不能记写入。
	if err := s.BeginRun(ctxBg, AgentRunStart{ID: "run-1", Mode: "daily", Executor: "native"}, at(1400)); err == nil {
		t.Fatal("a run was begun twice")
	} else {
		var se *domain.Error
		if !errors.As(err, &se) {
			t.Fatalf("error = %v, want a store error", err)
		}
	}
	dlExpectStoreError(t, s.FinishRun(ctxBg, "run-9", AgentRunFinish{Status: RunCompleted}, at(1400)), domain.ErrNotFound, "agent_run", "run-9")
	dlExpectStoreError(t,
		s.RecordRunWrite(ctxBg, "run-9", AgentRunWrite{TargetKind: "memory", Operation: "create", Accepted: true}, at(1400)),
		domain.ErrNotFound, "agent_run", "run-9")
}

// 上一次进程留下的、停在 running 的运行在重新启动时收尾为 failed（interrupted）。
func TestAgentRun_ClosesRunsLeftRunningByAnEarlierProcess(t *testing.T) {
	dir := t.TempDir()
	// 上一次进程：一次运行做完了，另一次在途中退出，只留下开始记录和一条已接受的写入。
	earlier := openStoreAt(t, dir)
	noError(t, earlier.BeginRun(ctxBg, AgentRunStart{ID: "done", Mode: "incremental", Executor: "native"}, at(100)))
	noError(t, earlier.FinishRun(ctxBg, "done", AgentRunFinish{Status: RunCompleted, Steps: 3}, at(200)))
	noError(t, earlier.BeginRun(ctxBg, AgentRunStart{ID: "cut", Mode: "incremental", Executor: "native"}, at(300)))
	noError(t, earlier.RecordRunWrite(ctxBg, "cut",
		AgentRunWrite{TargetKind: "activity", TargetID: Str("A-1"), Operation: "create", Accepted: true}, at(310)))
	noError(t, earlier.Close())

	// 重新启动：打开同一个库，调度器开始之前收尾。
	s := openStoreAt(t, dir)
	requireRun := func(id string) AgentRunRecord {
		t.Helper()
		run, err := s.AgentRun(ctxBg, owner, id)
		noError(t, err)
		if run == nil {
			t.Fatalf("run %s is missing", id)
		}
		return *run
	}
	closeInterrupted := func(startedBefore, now float64) int {
		t.Helper()
		closed, err := s.CloseInterruptedRuns(ctxBg, at(startedBefore), at(now))
		noError(t, err)
		return closed
	}
	equal(t, "closed", closeInterrupted(1000, 1000), 1)
	cut := requireRun("cut")
	equal(t, "cut status", cut.Status, RunFailed)
	equal(t, "cut error", str(cut.Error), InterruptedRunError)
	if cut.FinishedAt == nil || !cut.FinishedAt.Equal(at(1000)) {
		t.Fatalf("cut finished at = %v, want %v", cut.FinishedAt, at(1000))
	}
	// 中断前已经被接受的写入仍在审计里；做完的运行不受影响。
	writes, err := s.RunWrites(ctxBg, owner, "cut")
	noError(t, err)
	equal(t, "cut writes", len(writes), 1)
	equal(t, "cut write accepted", writes[0].Accepted, true)
	done := requireRun("done")
	equal(t, "done status", done.Status, RunCompleted)
	if done.FinishedAt == nil || !done.FinishedAt.Equal(at(200)) {
		t.Fatalf("done finished at = %v, want %v", done.FinishedAt, at(200))
	}
	if done.Error != nil {
		t.Fatalf("done error = %s, want nil", *done.Error)
	}

	// 本进程自己发起的运行（开始时刻不早于启动时刻）不收尾；已经收尾的不会再动。
	noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: "live", Mode: "incremental", Executor: "native"}, at(1000)))
	equal(t, "closed again", closeInterrupted(1000, 1100), 0)
	equal(t, "live status", requireRun("live").Status, RunRunning)
	if finished := requireRun("cut").FinishedAt; finished == nil || !finished.Equal(at(1000)) {
		t.Fatalf("cut finished at = %v, want %v", finished, at(1000))
	}
}

// MARK: DerivedStatisticsTests

// 派生数据的数量统计：条数、各分区的有效记忆、关联的各状态、未分类的条数。
func TestDerivedStatistics_CountsDerivedData(t *testing.T) {
	s := openStore(t)
	if got := dlDerivedStats(t, s); !reflect.DeepEqual(got, dlEmptyDerivedStats()) {
		t.Fatalf("derived statistics = %+v, want empty", got)
	}
	mustWrite(t, s, capture(0, withText("会过期的一屏"), withLevels(l1), withAppLevel(l1)))
	mustWrite(t, s, capture(1000, withText("留下的一屏"), withLevels(l1), withAppLevel(l1)))
	classified := addActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), []LinkWrite{dlKeyObs("o-c-0.0")}, agent)
	doomed := addActivity(t, s, activityWrite(2000, actPrivacy(inherited(nil))), nil, agent)
	addMemory(t, s, memoryWrite("工作一", memPrivacy(inherited(nil))),
		[]LinkWrite{dlKeyActivity(classified), dlCoverageObs("o-c-1000.0")}, agent)
	retired := addMemory(t, s, memoryWrite("工作二"), []LinkWrite{dlKeyActivity(doomed)}, agent)
	addMemory(t, s, memoryWrite("健康一", memCategory("health"), memPrivacy(inherited(nil))), nil, agent)
	_, err := s.RetireMemory(ctxBg, retired, agent, at(0))
	noError(t, err)
	_, err = s.CreateNote(ctxBg, CategoryNotes("work"), "笔记", nil, NoteAuthorUser, at(0))
	noError(t, err)
	dlPurge(t, s, 500)
	_, err = s.DeleteActivity(ctxBg, doomed, user)
	noError(t, err)

	st := dlDerivedStats(t, s)
	equal(t, "activities", st.Activities, 1)
	equal(t, "memories", st.Memories, 3)
	if want := map[string]int{"work": 1, "health": 1}; !reflect.DeepEqual(st.ActiveMemoriesByCategory, want) {
		t.Fatalf("active memories by category = %v, want %v", st.ActiveMemoriesByCategory, want)
	}
	equal(t, "notes", st.Notes, 1)
	equal(t, "links", st.Links, 4)
	equal(t, "valid links", st.ValidLinks, 2)
	equal(t, "expired links", st.SourceExpiredLinks, 1)
	equal(t, "deleted links", st.SourceDeletedLinks, 1)
	// 没有下限也没有证据的那条健康记忆是未分类的；撤下的不计。
	equal(t, "unclassified activities", st.UnclassifiedActivities, 0)
	equal(t, "unclassified memories", st.UnclassifiedMemories, 1)
	// 原有的统计不受影响。
	equal(t, "observations", stats(t, s).Observations, 1)
}

// MARK: DerivedIntegrationTests
// 合并之后补上的两条语义：按时间段删除时活动记录本身也要删；感知数据的等级变化要立即传到派生数据。

// 没有任何关键证据的活动（规则生成的、证据早已过期的）按证据清理轮不到它；但它的时间范围完全在被删的时间段里，
// 标题与摘要不能原样留着。只是部分重叠的活动不在此列。
func TestDerivedIntegration_ActivitiesInsideAnErasedRangeAreDeletedEvenWithoutEvidence(t *testing.T) {
	s := openStore(t)
	rule := domain.AuthorSystem("rule:idle")
	inside := addActivity(t, s, activityWrite(100, actDuration(60), actTitle("范围内的活动"), actPrivacy(fixed(l1))), nil, rule)
	overlapping := addActivity(t, s, activityWrite(150, actDuration(600), actTitle("跨出范围的活动"), actPrivacy(fixed(l1))), nil, rule)
	memory := addMemory(t, s, memoryWrite("只由范围内的活动得出的记忆", memPrivacy(fixed(l1))), []LinkWrite{dlKeyActivity(inside)}, importer)
	preview := dlPreview(t, s, 90, 200)
	equal(t, "previewed activities", len(preview.DeletedActivities), 1)
	equal(t, "previewed activity", preview.DeletedActivities[0].ID, inside)
	equal(t, "previewed memories", len(preview.DeletedMemories), 1)

	outcome := erase(t, s, 90, 200, 10_000)
	equal(t, "deleted activities", outcome.Derived.DeletedActivities, 1)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	dlPresent(t, "inside", dlActivity(t, s, owner, inside), false)
	dlPresent(t, "overlapping", dlActivity(t, s, owner, overlapping), true)
	dlPresent(t, "memory", dlMemory(t, s, owner, memory), false)
}

// 用户把一个内容块调成 L2：由它派生的活动与记忆在同一个事务里跟着变，授权到 L1 的下游 Agent 随即读不到。
func TestDerivedIntegration_RaisingABlockLevelImmediatelyRaisesWhatWasDerivedFromIt(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("项目进展 第一行"), withLevels(l1), withAppLevel(l1)))
	block := requireObservation(t, s, owner, "o-c-0.0").Blocks[0].ID
	activity := addActivity(t, s, activityWrite(0, actDuration(60), actPrivacy(inherited(l0))), []LinkWrite{dlKeyBlock(block)}, agent)
	memory := addMemory(t, s, memoryWrite("由这条活动得出的记忆", memPrivacy(inherited(l0))), []LinkWrite{dlKeyActivity(activity)}, agent)
	equal(t, "memory level", levelOfMemory(t, s, memory), 1)
	work := domain.ScopeMemory("work")
	noError(t, s.SetGrant(ctxBg, downstream, work, domain.Personal, GrantOptions{}, at(0)))
	dlPresent(t, "memory for downstream", dlMemory(t, s, downstream, memory), true)

	_, err := s.SetBlockPrivacy(ctxBg, []int64{block}, l2, domain.BasisUser, noOpts)
	noError(t, err)
	equal(t, "activity level after the block was raised", levelOfActivity(t, s, activity), 2)
	equal(t, "memory level after the block was raised", levelOfMemory(t, s, memory), 2)
	dlPresent(t, "memory for downstream after the block was raised", dlMemory(t, s, downstream, memory), false)

	// 整条调整与只调元数据同样会传播。L3 只限制下游 Agent：授权到最高也读不到，引擎照常读得到。
	noError(t, s.SetGrant(ctxBg, downstream, work, domain.Sensitive, GrantOptions{SensitiveConfirmed: true}, at(0)))
	noError(t, s.SetObservationPrivacy(ctxBg, "o-c-0.0", l3, domain.BasisUser, noOpts))
	equal(t, "memory level at L3", levelOfMemory(t, s, memory), 3)
	dlPresent(t, "memory for downstream at L3", dlMemory(t, s, downstream, memory), false)
	dlPresent(t, "memory for the local engine at L3", dlMemory(t, s, local, memory), true)
	// 整条标成 L4：引擎也读不到。
	noError(t, s.SetObservationPrivacy(ctxBg, "o-c-0.0", l4, domain.BasisUser, noOpts))
	equal(t, "memory level at L4", levelOfMemory(t, s, memory), 4)
	dlPresent(t, "memory for the local engine at L4", dlMemory(t, s, local, memory), false)
}
