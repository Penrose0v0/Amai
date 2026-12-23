package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 对应 Tests/AmaiStoreTests/DerivedPrivacyTests.swift。
//
// 派生数据的隐私等级（方案 §4.9、ADR-0015）：
//   - 等级 = 写入方声明的等级（模型的 L0–L3 分类，存为下限）与有效关键证据里**已有等级**的最高者；两者都没有才是未分类；
//   - 没有等级的证据不参与，证据之后被分类或被标成 L4 时沿来源关联逐层传播；
//   - Agent 的改写只升不降，调低与 L4 只能由用户（L4 还有本地检测）来做；用户设定的不被覆盖。

// unclassified：levelOfMemory / levelOfActivity 对未分类的写法。
const dpUnclassified = -1

// dpSkip：关掉设置等级时的自动传播（Swift 的 propagating: false），单独检查传播本身。
var dpSkip = PrivacyWriteOptions{SkipPropagation: true}

// dpScreen：一屏只有一行文字的感知数据，应用是公开的：这条感知数据的等级就是那一行的等级。
func dpScreen(t float64, text string, level *domain.PrivacyLevel) SealedBatch {
	return capture(t, withText(text), withLevels(level), withAppLevel(l0))
}

// dpActivity 由 agent 新建一条活动。
func dpActivity(t *testing.T, s *Store, write ActivityWrite, links ...LinkWrite) string {
	t.Helper()
	return addActivity(t, s, write, links, agent)
}

// dpMemory 由 agent 在 work 分区新建一条记忆。
func dpMemory(t *testing.T, s *Store, text string, privacy DerivedPrivacy, links ...LinkWrite) string {
	t.Helper()
	return addMemory(t, s, memoryWrite(text, memPrivacy(privacy)), links, agent)
}

func dpFirstBlock(t *testing.T, s *Store, observationID string) int64 {
	t.Helper()
	ids := blockIDsOf(t, s, observationID)
	if len(ids) == 0 {
		t.Fatalf("observation %s has no blocks", observationID)
	}
	return ids[0]
}

func dpSetBlocks(t *testing.T, s *Store, ids []int64, level *domain.PrivacyLevel, basis domain.PrivacyBasis, opts PrivacyWriteOptions) {
	t.Helper()
	_, err := s.SetBlockPrivacy(ctxBg, ids, level, basis, opts)
	noError(t, err)
}

// dpPropagate 对应 Swift 测试里显式调用的 propagatePrivacy(from:)：在一个写事务里传播，返回等级发生变化的条数。
func dpPropagate(t *testing.T, s *Store, changes ...privacyChange) int {
	t.Helper()
	changed := 0
	noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
		n, err := propagatePrivacy(tx, changes)
		changed = n
		return err
	}))
	return changed
}

func dpBlockChange(id int64) privacyChange { return privacyChange{kind: changedBlock, blockID: id} }

func dpRecalculate(t *testing.T, s *Store) int {
	t.Helper()
	n, err := s.RecalculateInheritedPrivacy(ctxBg)
	noError(t, err)
	return n
}

// dpMemoryVisible、dpActivityVisible：这个主体读不读得到（读不到是 nil，不是错误）。
func dpMemoryVisible(t *testing.T, s *Store, principal domain.Principal, id string) bool {
	t.Helper()
	record, err := s.Memory(ctxBg, principal, id)
	noError(t, err)
	return record != nil
}

func dpActivityVisible(t *testing.T, s *Store, principal domain.Principal, id string) bool {
	t.Helper()
	record, err := s.Activity(ctxBg, principal, id)
	noError(t, err)
	return record != nil
}

func dpBasis(basis *domain.PrivacyBasis) string {
	if basis == nil {
		return "<nil>"
	}
	return string(*basis)
}

func dpMemoryBasis(t *testing.T, s *Store, id string) string {
	t.Helper()
	return dpBasis(requireMemory(t, s, owner, id).PrivacyBasis)
}

func dpActivityBasis(t *testing.T, s *Store, id string) string {
	t.Helper()
	return dpBasis(requireActivity(t, s, owner, id).PrivacyBasis)
}

// dpExpectMemoryPrivacy 核对一条记忆的等级与依据。
func dpExpectMemoryPrivacy(t *testing.T, s *Store, what, id string, level domain.PrivacyLevel, basis domain.PrivacyBasis) {
	t.Helper()
	record := requireMemory(t, s, owner, id)
	equal(t, what+" level", levelInt(record.PrivacyLevel), int(level))
	equal(t, what+" basis", dpBasis(record.PrivacyBasis), string(basis))
}

func dpUpsert(t *testing.T, s *Store, write ActivityWrite, links []LinkWrite, author domain.WriteAuthor) {
	t.Helper()
	_, err := s.UpsertActivity(ctxBg, write, links, author, at(10))
	noError(t, err)
}

func dpUpdate(t *testing.T, s *Store, id string, change MemoryChange, links []LinkWrite, author domain.WriteAuthor) {
	t.Helper()
	_, err := s.UpdateMemory(ctxBg, id, change, links, author, at(10))
	noError(t, err)
}

func dpSetMemory(t *testing.T, s *Store, id string, level domain.PrivacyLevel) {
	t.Helper()
	noError(t, s.SetMemoryPrivacy(ctxBg, id, level))
}

func dpSetActivity(t *testing.T, s *Store, id string, level domain.PrivacyLevel) {
	t.Helper()
	noError(t, s.SetActivityPrivacy(ctxBg, id, level))
}

// dpExpectNotFound 核对 StoreError.notFound(kind:id:) 的两个字段。
func dpExpectNotFound(t *testing.T, err error, kind, id string) {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) || se.Kind != domain.KindNotFound || se.RecordKind != kind || se.ID != id {
		t.Fatalf("error = %v, want not found %s %s", err, kind, id)
	}
}

// MARK: LevelMixTests

// 合并取已有等级里最高的那个（L4 最高）；没有等级的内容不参与。
func TestLevelMix_TakesTheHighestClassifiedLevelAndIgnoresUnclassified(t *testing.T) {
	null := sql.NullInt64{}
	lv := func(v int64) sql.NullInt64 { return sql.NullInt64{Int64: v, Valid: true} }
	mix := func(levels ...sql.NullInt64) sql.NullInt64 {
		var result levelMix
		for _, level := range levels {
			result.add(level)
		}
		return result.highest
	}
	equal(t, "mix(0, 1)", mix(lv(0), lv(1)), lv(1))
	equal(t, "mix(2, 0, 1)", mix(lv(2), lv(0), lv(1)), lv(2))
	equal(t, "mix(3, 4, 1)", mix(lv(3), lv(4), lv(1)), lv(4))
	// 没有等级的内容不改变结果：不会把别的内容给出的等级抹成未分类。
	equal(t, "mix(0, nil)", mix(lv(0), null), lv(0))
	equal(t, "mix(nil, 2)", mix(null, lv(2)), lv(2))
	equal(t, "mix(nil, 4, nil)", mix(null, lv(4), null), lv(4))
	// 一个带等级的都没有：没有依据，不给等级。
	equal(t, "mix()", mix().Valid, false)
	equal(t, "mix(nil, nil)", mix(null, null).Valid, false)
	equal(t, "empty mix", levelMix{}.isEmpty(), true)
	var onlyUnclassified levelMix
	onlyUnclassified.add(null)
	equal(t, "only unclassified", onlyUnclassified.isEmpty(), true)
	// 未分类排在最低：任何明确的等级都可以替换它。
	equal(t, "rank(nil) < rank(0)", levelRank(null) < levelRank(lv(0)), true)
	equal(t, "rank(3) < rank(4)", levelRank(lv(3)) < levelRank(lv(4)), true)
}

// MARK: InheritedPrivacyTests

// 等级 = 写入方声明的等级与有效关键证据里已有等级的最高者；覆盖范围的关联不参与；没有等级的证据不参与。
func TestInheritedPrivacy_LevelIsTheHighestOfDeclaredLevelAndClassifiedKeyEvidence(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "个人的一行", l1))
	mustWrite(t, s, dpScreen(100, "敏感的一行", l2))
	mustWrite(t, s, dpScreen(200, "没分类的一行", nil))
	// 内容是公开的，但窗口标题是敏感的。
	mustWrite(t, s, capture(300, withText("公开的一行"), withLevels(l0), withTitle("敏感的标题"), withAppLevel(l0), withTitleLevel(l2)))
	personalBlock := dpFirstBlock(t, s, "o-c-0.0")
	unclassifiedBlock := dpFirstBlock(t, s, "o-c-200.0")
	titledBlock := dpFirstBlock(t, s, "o-c-300.0")
	step := 0
	expect := func(want int, privacy DerivedPrivacy, links ...LinkWrite) {
		t.Helper()
		step++
		id := dpActivity(t, s, activityWrite(0, actPrivacy(privacy)), links...)
		record := requireActivity(t, s, owner, id)
		equal(t, fmt.Sprintf("case %d basis", step), dpBasis(record.PrivacyBasis), string(domain.BasisInherited))
		equal(t, fmt.Sprintf("case %d level", step), levelInt(record.PrivacyLevel), want)
	}
	personal := KeyLink(ObservationTarget("o-c-0.0"))
	unclassified := KeyLink(ObservationTarget("o-c-200.0"))
	sensitive := ObservationTarget("o-c-100.0")

	expect(1, inherited(l0), personal)
	// 声明的等级高于证据：取声明的。引用更少、更低的证据不会让等级变低。
	expect(2, inherited(l2), personal)
	// 覆盖范围不参与。
	expect(1, inherited(nil), personal, CoverageLink(sensitive))
	expect(2, inherited(nil), personal, KeyLink(sensitive))
	// 没有等级的证据不参与：以声明的等级与其余证据为准，不会把派生数据拖成未分类。
	expect(1, inherited(l1), unclassified)
	expect(1, inherited(l0), unclassified, personal)
	// 旧设计里"读到过未分类内容"的标志不再起作用。
	expect(1, InheritedPrivacy(PrivacyFloor{Level: l1, Unclassified: true}), personal)
	// 既没有声明等级、也没有带等级的关键证据：没有依据，才是未分类。
	expect(dpUnclassified, inherited(nil))
	expect(dpUnclassified, inherited(nil), KeyLink(BlockTarget(unclassifiedBlock)))
	// 整条感知数据还带着"用了哪个应用"这个字段（这里是 L0）：内容没有等级时，已有等级的只有它。
	expect(0, inherited(nil), unclassified)
	expect(dpUnclassified, inherited(nil), CoverageLink(sensitive))
	expect(0, inherited(l0))
	// 内容块取它自己的等级；整条感知数据还要算上应用与窗口标题。
	expect(1, inherited(nil), KeyLink(BlockTarget(personalBlock)))
	expect(0, inherited(nil), KeyLink(BlockTarget(titledBlock)))
	expect(2, inherited(nil), KeyLink(ObservationTarget("o-c-300.0")))

	// 记忆：活动取它自己的等级。
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), KeyLink(sensitive))
	memory := dpMemory(t, s, "由活动与一行文字得出的记忆", inherited(nil),
		KeyLink(ActivityTarget(activity)), KeyLink(BlockTarget(personalBlock)))
	equal(t, "memory level", levelOfMemory(t, s, memory), 2)
	equal(t, "memory basis", dpMemoryBasis(t, s, memory), string(domain.BasisInherited))
}

// 感知内容刚入库时都没有 L0–L3 的等级：这时派生数据用的是模型声明的等级。
// 证据之后被分类（模型回写到内容块、用户调整）时，派生数据在同一个事务里跟着变。
func TestInheritedPrivacy_EvidenceClassifiedLaterRaisesWhatWasDerivedFromIt(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行")))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	equal(t, "blocks", len(blocks), 2)
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))), KeyLink(ObservationTarget("o-c-0.0")))
	memory := dpMemory(t, s, "由这段时间得出的记忆", inherited(l0), KeyLink(ActivityTarget(activity)))
	undeclared := dpMemory(t, s, "没有声明等级的记忆", inherited(nil), KeyLink(BlockTarget(blocks[1])))
	equal(t, "activity", levelOfActivity(t, s, activity), 1)
	equal(t, "memory", levelOfMemory(t, s, memory), 1)
	equal(t, "undeclared", levelOfMemory(t, s, undeclared), dpUnclassified)
	// 有了等级就可以按授权开放给下游 Agent；没有等级的那条不开放。
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	equal(t, "downstream reads memory", dpMemoryVisible(t, s, downstream, memory), true)
	equal(t, "downstream reads undeclared", dpMemoryVisible(t, s, downstream, undeclared), false)

	// 模型把第一行判为 L2：引用这条感知数据的活动、引用活动的记忆都升到 L2，下游 Agent 随即读不到。
	dpSetBlocks(t, s, blocks[:1], l2, domain.BasisModel("test-model"), noOpts)
	equal(t, "activity after L2", levelOfActivity(t, s, activity), 2)
	equal(t, "memory after L2", levelOfMemory(t, s, memory), 2)
	equal(t, "undeclared after L2", levelOfMemory(t, s, undeclared), dpUnclassified)
	equal(t, "downstream reads memory after L2", dpMemoryVisible(t, s, downstream, memory), false)

	// 第二行被判为 L0：只引用它的那条记忆从未分类变成 L0，可以开放了；已经更高的不受影响。
	dpSetBlocks(t, s, blocks[1:], l0, domain.BasisModel("test-model"), noOpts)
	equal(t, "undeclared after L0", levelOfMemory(t, s, undeclared), 0)
	equal(t, "downstream reads undeclared after L0", dpMemoryVisible(t, s, downstream, undeclared), true)
	equal(t, "activity after L0", levelOfActivity(t, s, activity), 2)
}

// 关键证据被本地检测或用户标成 L4：派生的活动与记忆跟着变成 L4，只有用户本人读得到——
// Amai 自己的引擎（本机与云端）也读不到。同一条证据里别的内容没有等级，不影响这个结果。
func TestInheritedPrivacy_CloudProhibitedEvidenceMakesDerivedDataOwnerOnly(t *testing.T) {
	s := openStore(t)
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	// 与 Swift 的夹具有一处不同：那一行原文是"一行口令"，含凭据字样；Go 的摄入会复检并在入库时就把它判为 L4
	// （同 access_test.go 的 mixedStore）。这里要的是"入库时没认出、规则升级后才认出"，所以换成不含凭据字样的写法。
	mustWrite(t, s, capture(0, withText("一行暗语\n没分类的一行")))
	secret := dpFirstBlock(t, s, "o-c-0.0")
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))), KeyLink(ObservationTarget("o-c-0.0")))
	memory := dpMemory(t, s, "由它得出的记忆", inherited(l0), KeyLink(ActivityTarget(activity)))
	other := dpMemory(t, s, "不相干的记忆", inherited(l3))
	engines := []domain.Principal{local, cloudEngine}
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads activity", dpActivityVisible(t, s, engine, activity), true)
		equal(t, engine.Identifier()+" reads memory", dpMemoryVisible(t, s, engine, memory), true)
	}

	// 本地的 L4 规则升级后重新检查，认出了这一行。
	dpSetBlocks(t, s, []int64{secret}, l4, domain.BasisCloudCheck("rules-2"), noOpts)
	equal(t, "activity after L4", levelOfActivity(t, s, activity), 4)
	equal(t, "memory after L4", levelOfMemory(t, s, memory), 4)
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads activity after L4", dpActivityVisible(t, s, engine, activity), false)
		equal(t, engine.Identifier()+" reads memory after L4", dpMemoryVisible(t, s, engine, memory), false)
		equalSlices(t, engine.Identifier()+" search", memoryIDs(searchMemories(t, s, engine, nil)), []string{other})
		// L3 只限制下游 Agent：引擎照常读得到。
		equal(t, engine.Identifier()+" reads L3", levelInt(requireMemory(t, s, engine, other).PrivacyLevel), 3)
	}
	equal(t, "owner reads memory", dpMemoryVisible(t, s, owner, memory), true)

	// 用户判断这一行其实可以发给云端，把它调回 L1：派生数据回到模型声明的等级与其余证据。
	dpSetBlocks(t, s, []int64{secret}, l1, domain.BasisUser, noOpts)
	equal(t, "activity after user", levelOfActivity(t, s, activity), 1)
	equal(t, "memory after user", levelOfMemory(t, s, memory), 1)
	equal(t, "cloud engine reads memory again", dpMemoryVisible(t, s, cloudEngine, memory), true)
}

// 之后补充的关键证据同样抬高等级，并继续传到引用它的记忆。
func TestInheritedPrivacy_LinksAddedLaterRaiseTheLevel(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "敏感的一行", l2))
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l0))))
	memory := dpMemory(t, s, "引用活动的记忆", inherited(nil), KeyLink(ActivityTarget(activity)))
	equal(t, "memory", levelOfMemory(t, s, memory), 0)
	_, err := s.AddLinks(ctxBg, ActivityRef(activity), []LinkWrite{CoverageLink(ObservationTarget("o-c-0.0"))}, agent, at(10))
	noError(t, err)
	equal(t, "activity after coverage", levelOfActivity(t, s, activity), 0)
	_, err = s.AddLinks(ctxBg, ActivityRef(activity), []LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent, at(20))
	noError(t, err)
	equal(t, "activity after key", levelOfActivity(t, s, activity), 2)
	equal(t, "memory after key", levelOfMemory(t, s, memory), 2)
}

// 同文去重与合并并入的证据也算数。
func TestInheritedPrivacy_MergedEvidenceRaisesTheSurvivor(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "敏感的一行", l2))
	link := []LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}
	first, err := s.CreateMemory(ctxBg, memoryWrite("同一句话", memPrivacy(inherited(l0))), nil, agent, at(0))
	noError(t, err)
	equal(t, "first", levelOfMemory(t, s, first.ID), 0)
	again, err := s.CreateMemory(ctxBg, memoryWrite("同一句话", memPrivacy(inherited(l0))), link, agent, at(10))
	noError(t, err)
	equal(t, "deduplicated id", again.ID, first.ID)
	equal(t, "first after dedupe", levelOfMemory(t, s, first.ID), 2)

	kept := dpMemory(t, s, "保留的", inherited(l0))
	other := dpMemory(t, s, "并进来的", inherited(l0), link...)
	noError(t, s.MergeMemories(ctxBg, kept, []string{other}, agent, at(20)))
	equal(t, "kept after merge", levelOfMemory(t, s, kept), 2)
}

// MARK: PrivacyPropagationTests

// 内容块的等级变化 → 引用它（或引用含有它的感知数据）的活动 → 引用活动的记忆。
func TestPrivacyPropagation_ChangesPropagateThroughActivitiesToMemories(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "会被调整的一行", l1))
	block := dpFirstBlock(t, s, "o-c-0.0")
	// 活动引用的是整条感知数据，不是这个内容块。
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l0))), KeyLink(ObservationTarget("o-c-0.0")))
	viaActivity := dpMemory(t, s, "引用活动的记忆", inherited(nil), KeyLink(ActivityTarget(activity)))
	viaBlock := dpMemory(t, s, "引用内容块的记忆", inherited(nil), KeyLink(BlockTarget(block)))
	unrelated := dpMemory(t, s, "不相干的记忆", inherited(l1))
	levels := func() []int {
		t.Helper()
		return []int{levelOfActivity(t, s, activity), levelOfMemory(t, s, viaActivity), levelOfMemory(t, s, viaBlock)}
	}
	equalSlices(t, "initial", levels(), []int{1, 1, 1})

	// 这里关掉设置等级时的自动传播，单独检查传播本身。
	dpSetBlocks(t, s, []int64{block}, l2, domain.BasisUser, dpSkip)
	equalSlices(t, "before propagation", levels(), []int{1, 1, 1})
	equal(t, "raised", dpPropagate(t, s, dpBlockChange(block)), 3)
	equalSlices(t, "after raise", levels(), []int{2, 2, 2})
	// 再传播一次没有变化。
	equal(t, "propagated again", dpPropagate(t, s, dpBlockChange(block)), 0)

	// 调低：继承的等级跟着来源走，但不低于各自声明的等级。
	dpSetBlocks(t, s, []int64{block}, l0, domain.BasisUser, dpSkip)
	equal(t, "lowered", dpPropagate(t, s, dpBlockChange(block)), 3)
	equalSlices(t, "after lowering", levels(), []int{0, 0, 0})

	// 来源的等级被取消：它不再参与，而不是把派生数据一路拖成未分类。
	// 活动还有自己声明的 L0，引用活动的记忆跟着活动；只有既没声明等级、唯一的证据又没了等级的那条回到未分类。
	dpSetBlocks(t, s, []int64{block}, nil, domain.BasisUser, dpSkip)
	equal(t, "cleared", dpPropagate(t, s, dpBlockChange(block)), 1)
	equalSlices(t, "after clearing", levels(), []int{0, 0, dpUnclassified})

	// 标成 L4：一路传到记忆。
	dpSetBlocks(t, s, []int64{block}, l4, domain.BasisUser, dpSkip)
	equal(t, "prohibited", dpPropagate(t, s, dpBlockChange(block)), 3)
	equalSlices(t, "after L4", levels(), []int{4, 4, 4})

	equal(t, "unrelated", levelOfMemory(t, s, unrelated), 1)
	equal(t, "no changes", dpPropagate(t, s), 0)
}

// 下限：来源调低之后，派生数据不会低于写入方（模型）为它声明的等级。
func TestPrivacyPropagation_DeclaredLevelIsALowerBound(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "一行", l2))
	block := dpFirstBlock(t, s, "o-c-0.0")
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))), KeyLink(BlockTarget(block)))
	memory := dpMemory(t, s, "记忆", inherited(l2), KeyLink(ActivityTarget(activity)))
	dpSetBlocks(t, s, []int64{block}, l0, domain.BasisUser, dpSkip)
	equal(t, "changed", dpPropagate(t, s, dpBlockChange(block)), 1)
	equal(t, "activity", levelOfActivity(t, s, activity), 1)
	equal(t, "memory", levelOfMemory(t, s, memory), 2)
}

// 用户设定的等级不被传播覆盖；规则给定的初值也不随来源变化。
func TestPrivacyPropagation_UserAndRuleLevelsAreNotOverwritten(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "一行", l1))
	block := dpFirstBlock(t, s, "o-c-0.0")
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), KeyLink(BlockTarget(block)))
	link := []LinkWrite{KeyLink(ActivityTarget(activity))}
	follows := dpMemory(t, s, "跟着来源走的记忆", inherited(nil), link...)
	userSet := dpMemory(t, s, "用户调过等级的记忆", inherited(nil), link...)
	imported := addMemory(t, s, memoryWrite("导入的记忆", memPrivacy(fixed(l1))), link, importer)
	dpSetMemory(t, s, userSet, domain.Shareable)
	equal(t, "user-set basis", dpMemoryBasis(t, s, userSet), string(domain.BasisUser))
	// 调整等级不算修改内容：不触发用户修改保护。
	equal(t, "user-set protected", requireMemory(t, s, owner, userSet).IsUserProtected(), false)

	dpSetBlocks(t, s, []int64{block}, l3, domain.BasisUser, dpSkip)
	equal(t, "changed", dpPropagate(t, s, dpBlockChange(block)), 2)
	equal(t, "activity", levelOfActivity(t, s, activity), 3)
	equal(t, "follows", levelOfMemory(t, s, follows), 3)
	equal(t, "user-set", levelOfMemory(t, s, userSet), 0)
	equal(t, "imported", levelOfMemory(t, s, imported), 1)
	equal(t, "imported basis", dpMemoryBasis(t, s, imported), string(domain.BasisRule("test")))

	// 用户设定活动的等级：引用它的记忆随之重新计算；之后活动不再跟着来源走。
	dpSetActivity(t, s, strings.ToLower(activity), domain.Personal)
	equal(t, "activity basis", dpActivityBasis(t, s, activity), string(domain.BasisUser))
	equal(t, "follows after user", levelOfMemory(t, s, follows), 1)
	equal(t, "user-set after user", levelOfMemory(t, s, userSet), 0)
	dpSetBlocks(t, s, []int64{block}, l2, domain.BasisUser, dpSkip)
	equal(t, "changed after user", dpPropagate(t, s, dpBlockChange(block)), 0)
	equal(t, "recalculated", dpRecalculate(t, s), 0)
	equal(t, "activity kept", levelOfActivity(t, s, activity), 1)
	equal(t, "follows kept", levelOfMemory(t, s, follows), 1)

	dpExpectNotFound(t, s.SetMemoryPrivacy(ctxBg, "m-missing", domain.Personal), "memory", "m-missing")
	ghost := "6F9619FF-8B86-4D11-B42D-00C04FC964FF"
	dpExpectNotFound(t, s.SetActivityPrivacy(ctxBg, ghost, domain.Personal), "activity", ghost)
}

// 应用与窗口标题的等级变化：同一上下文里的所有感知数据都受影响；只引用内容块的不受影响。
func TestPrivacyPropagation_ContextChangesReachEveryObservationInThatContext(t *testing.T) {
	s := openStore(t)
	titled := func(at float64, text string) SealedBatch {
		return capture(at, withText(text), withLevels(l0), withTitle("同一个窗口"), withAppLevel(l0), withTitleLevel(l0))
	}
	mustWrite(t, s, titled(0, "第一屏"))
	mustWrite(t, s, titled(100, "第二屏"))
	block := dpFirstBlock(t, s, "o-c-0.0")
	first := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), KeyLink(ObservationTarget("o-c-0.0")))
	second := dpActivity(t, s, activityWrite(1000, actPrivacy(inherited(nil))), KeyLink(ObservationTarget("o-c-100.0")))
	viaBlock := dpMemory(t, s, "只引用内容块的记忆", inherited(nil), KeyLink(BlockTarget(block)))
	equal(t, "first", levelOfActivity(t, s, first), 0)

	_, err := s.SetContextPrivacy(ctxBg, "o-c-0.0", ContextTitle, l2, domain.BasisUser, dpSkip)
	noError(t, err)
	equal(t, "context change", dpPropagate(t, s, privacyChange{kind: changedObservationContext, id: "o-c-0.0"}), 2)
	equal(t, "first after title", levelOfActivity(t, s, first), 2)
	equal(t, "second after title", levelOfActivity(t, s, second), 2)
	equal(t, "via block after title", levelOfMemory(t, s, viaBlock), 0)

	// 整条调整：内容块与上下文字段一起变。
	noError(t, s.SetObservationPrivacy(ctxBg, "o-c-0.0", l3, domain.BasisUser, dpSkip))
	equal(t, "observation change", dpPropagate(t, s, privacyChange{kind: changedObservation, id: "o-c-0.0"}), 3)
	equal(t, "first after observation", levelOfActivity(t, s, first), 3)
	equal(t, "second after observation", levelOfActivity(t, s, second), 3)
	equal(t, "via block after observation", levelOfMemory(t, s, viaBlock), 3)
}

// 成批改动内容块的等级之后（L4 规则升级后的重新检查、模型成批回写分类）：一次把所有继承的等级重新算一遍。
func TestPrivacyPropagation_RecalculationRefreshesEveryInheritedLevel(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("甲\n乙\n丙"), withLevels(l0, l0, l0), withAppLevel(l0)))
	blocks := blockIDsOf(t, s, "o-c-0.0")
	equal(t, "blocks", len(blocks), 3)
	var activities []string
	for _, block := range blocks {
		activities = append(activities, dpActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), KeyLink(BlockTarget(block))))
	}
	memory := dpMemory(t, s, "引用第一条活动的记忆", inherited(nil), KeyLink(ActivityTarget(activities[0])))
	userSet := dpMemory(t, s, "用户调过的记忆", inherited(nil), KeyLink(ActivityTarget(activities[0])))
	dpSetMemory(t, s, userSet, domain.Shareable)

	dpSetBlocks(t, s, blocks[:2], l2, domain.BasisAuto("v2"), dpSkip)
	equal(t, "recalculated", dpRecalculate(t, s), 3)
	equal(t, "first activity", levelOfActivity(t, s, activities[0]), 2)
	equal(t, "second activity", levelOfActivity(t, s, activities[1]), 2)
	equal(t, "third activity", levelOfActivity(t, s, activities[2]), 0)
	equal(t, "memory", levelOfMemory(t, s, memory), 2)
	equal(t, "user-set", levelOfMemory(t, s, userSet), 0)
	equal(t, "recalculated again", dpRecalculate(t, s), 0)
}

// 等级变了，可见范围跟着变：来源被调高之后，下游 Agent 读不到由它派生的记忆；引擎只在 L4 时读不到。
func TestPrivacyPropagation_VisibilityFollowsPropagation(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "一行", l1))
	block := dpFirstBlock(t, s, "o-c-0.0")
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(nil))), KeyLink(BlockTarget(block)))
	memory := dpMemory(t, s, "派生的记忆 derivedtoken", inherited(nil), KeyLink(ActivityTarget(activity)))
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	grantFully(t, s, downstream, domain.ScopeActivity, domain.Personal, GrantOptions{})
	equal(t, "downstream reads memory", dpMemoryVisible(t, s, downstream, memory), true)
	equal(t, "downstream reads activity", dpActivityVisible(t, s, downstream, activity), true)
	token := func(q *MemoryQuery) { q.Keywords = "derivedtoken" }

	dpSetBlocks(t, s, []int64{block}, l2, domain.BasisUser, dpSkip)
	dpPropagate(t, s, dpBlockChange(block))
	equal(t, "downstream reads memory after L2", dpMemoryVisible(t, s, downstream, memory), false)
	equal(t, "downstream reads activity after L2", dpActivityVisible(t, s, downstream, activity), false)
	equal(t, "downstream search after L2", len(searchMemories(t, s, downstream, token)), 0)
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	engines := []domain.Principal{local, cloudEngine}
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads memory at L2", dpMemoryVisible(t, s, engine, memory), true)
	}

	// 来源调到 L3：下游 Agent 授权到最高（L2）也读不到；引擎照常读得到。
	grant(t, s, downstream, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	dpSetBlocks(t, s, []int64{block}, l3, domain.BasisUser, noOpts)
	equal(t, "downstream reads memory at L3", dpMemoryVisible(t, s, downstream, memory), false)
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads memory at L3", levelInt(requireMemory(t, s, engine, memory).PrivacyLevel), 3)
	}

	// 来源没有等级、派生数据也没有声明等级：未分类。引擎读得到（分类正是它的工作），下游 Agent 读不到。
	dpSetBlocks(t, s, []int64{block}, nil, domain.BasisUser, noOpts)
	equal(t, "memory unclassified", levelOfMemory(t, s, memory), dpUnclassified)
	equal(t, "downstream reads unclassified memory", dpMemoryVisible(t, s, downstream, memory), false)
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads unclassified memory", dpMemoryVisible(t, s, engine, memory), true)
		equal(t, engine.Identifier()+" search unclassified", len(searchMemories(t, s, engine, token)), 1)
	}

	// 来源被标成 L4：引擎也读不到，检索里也不出现。
	dpSetBlocks(t, s, []int64{block}, l4, domain.BasisUser, noOpts)
	for _, engine := range engines {
		equal(t, engine.Identifier()+" reads memory at L4", dpMemoryVisible(t, s, engine, memory), false)
		equal(t, engine.Identifier()+" reads activity at L4", dpActivityVisible(t, s, engine, activity), false)
		equal(t, engine.Identifier()+" search at L4", len(searchMemories(t, s, engine, token)), 0)
	}
	equal(t, "owner reads L4", levelInt(requireMemory(t, s, owner, memory).PrivacyLevel), 4)
}

// MARK: PrivacyWriteRulesTests

// dpRejectedActivity、dpRejectedMemory：写入因为不合法被拒绝（Swift 的 rejected { … }：只认 invalidWrite）。
func dpRejectedActivity(t *testing.T, s *Store, write ActivityWrite, author domain.WriteAuthor) {
	t.Helper()
	_, err := s.UpsertActivity(ctxBg, write, nil, author, at(10))
	expectInvalidWrite(t, err)
}

func dpRejectedMemory(t *testing.T, s *Store, privacy DerivedPrivacy, author domain.WriteAuthor) {
	t.Helper()
	_, err := s.CreateMemory(ctxBg, memoryWrite("x", memPrivacy(privacy)), nil, author, at(10))
	expectInvalidWrite(t, err)
}

func dpFixed(level *domain.PrivacyLevel, basis domain.PrivacyBasis) DerivedPrivacy {
	return FixedPrivacy(domain.PrivacyVerdict{Level: level, Basis: basis})
}

// Agent 不能直接给定等级：它只能把模型的分类作为声明的等级交上来（只升不降）。"用户设定"这个依据也只有用户本人能用。
func TestPrivacyWriteRules_AgentsCannotFixALevel(t *testing.T) {
	s := openStore(t)
	dpRejectedActivity(t, s, activityWrite(0, actPrivacy(fixed(l0))), agent)
	dpRejectedMemory(t, s, fixed(l0), agent)
	asUser := dpFixed(l0, domain.BasisUser)
	dpRejectedMemory(t, s, asUser, importer)
	dpRejectedActivity(t, s, activityWrite(0, actPrivacy(asUser)), domain.AuthorSystem("rule:idle"))
	fakeInherited := dpFixed(l0, domain.BasisInherited)
	dpRejectedMemory(t, s, fakeInherited, importer)
	equal(t, "memory rows", rowCount(t, s, "memory"), 0)
	equal(t, "activity rows", rowCount(t, s, "activity"), 0)

	// 用户新建时可以直接给出自己选的等级。
	id := addMemory(t, s, memoryWrite("我自己写的", memPrivacy(asUser)), nil, user)
	dpExpectMemoryPrivacy(t, s, "own", id, domain.Shareable, domain.BasisUser)
}

// 模型声明的等级只能是 L0–L3：L4 回答的是"能不能发给云端模型"，只来自本地检测与用户，写入方声明不了。
func TestPrivacyWriteRules_CloudProhibitedCannotBeDeclaredByAWriter(t *testing.T) {
	s := openStore(t)
	memory := dpMemory(t, s, "一条记忆", inherited(l1))
	activity := dpActivity(t, s, activityWrite(0, actPrivacy(inherited(l1))))
	for _, author := range []domain.WriteAuthor{agent, importer, domain.AuthorSystem("fallback:overview"), user} {
		dpRejectedActivity(t, s, activityWrite(0, actPrivacy(inherited(l4))), author)
	}
	dpRejectedMemory(t, s, inherited(l4), agent)
	dpRejectedActivity(t, s, activityWrite(0, actID(activity), actTitle("改稿"), actPrivacy(inherited(l4))), agent)
	_, err := s.UpdateMemory(ctxBg, memory, MemoryChange{Text: Str("改写"), Floor: Floor(domain.CloudProhibited)}, nil, agent, at(10))
	expectInvalidWrite(t, err)
	// 规则与导入也给不出 L4；本地 L4 检测的依据可以。
	byRule := dpFixed(l4, domain.BasisRule("migration"))
	rule := domain.AuthorSystem("rule:privacy")
	dpRejectedMemory(t, s, byRule, importer)
	dpRejectedActivity(t, s, activityWrite(0, actPrivacy(byRule)), rule)
	equal(t, "memory rows", rowCount(t, s, "memory"), 1)
	equal(t, "activity rows", rowCount(t, s, "activity"), 1)
	equal(t, "memory level", levelOfMemory(t, s, memory), 1)
	equal(t, "memory text", requireMemory(t, s, owner, memory).Text, "一条记忆")
	equal(t, "activity level", levelOfActivity(t, s, activity), 1)
	byCheck := dpFixed(l4, domain.BasisCloudCheck("rules-1"))
	checked := addActivity(t, s, activityWrite(1000, actTitle("规则生成的活动"), actPrivacy(byCheck)), nil, rule)
	equal(t, "checked", levelOfActivity(t, s, checked), 4)
	// 这样得到的 L4 不会被别的规则给的初值冲掉；本地检测重新检查之后可以撤掉。
	dpUpsert(t, s, activityWrite(1000, actID(checked), actTitle("规则重新生成的活动"), actPrivacy(fixed(l1))), nil, rule)
	equal(t, "checked after rule", levelOfActivity(t, s, checked), 4)
	cleared := dpFixed(nil, domain.BasisCloudCheck("rules-2"))
	dpUpsert(t, s, activityWrite(1000, actID(checked), actTitle("规则重新生成的活动"), actPrivacy(cleared)), nil, rule)
	equal(t, "checked after recheck", levelOfActivity(t, s, checked), dpUnclassified)

	// L0–L3 都可以声明。
	for _, level := range []domain.PrivacyLevel{domain.Shareable, domain.Personal, domain.Sensitive, domain.Restricted} {
		id := dpMemory(t, s, fmt.Sprintf("声明为 L%d 的记忆", int(level)), inherited(domain.Level(level)))
		equal(t, fmt.Sprintf("declared L%d", int(level)), levelOfMemory(t, s, id), int(level))
	}
	// 用户可以把任何一条设成 L4，也可以在新建时直接选 L4。
	dpSetMemory(t, s, memory, domain.CloudProhibited)
	dpSetActivity(t, s, activity, domain.CloudProhibited)
	equal(t, "memory by user", levelOfMemory(t, s, memory), 4)
	equal(t, "activity by user", levelOfActivity(t, s, activity), 4)
	own := addMemory(t, s, memoryWrite("我自己写的、不发给云端", memPrivacy(dpFixed(l4, domain.BasisUser))), nil, user)
	equal(t, "local engine reads own", dpMemoryVisible(t, s, local, own), false)
	equal(t, "owner reads own", levelInt(requireMemory(t, s, owner, own).PrivacyLevel), 4)
}

// Agent 的改写只会让等级升高：之后的运行声明更低的等级不会把它降下来。调低只能由用户来做。
func TestPrivacyWriteRules_AgentRewritesNeverLowerALevel(t *testing.T) {
	s := openStore(t)
	rewrite := func(id, text string, floor PrivacyFloor) {
		t.Helper()
		dpUpdate(t, s, id, MemoryChange{Text: Str(text), Floor: floor}, nil, agent)
	}
	memory := dpMemory(t, s, "模型判为敏感的记忆", inherited(l2))
	rewrite(memory, "换了个说法", Floor(domain.Shareable))
	equal(t, "lower floor", levelOfMemory(t, s, memory), 2)
	// 不声明等级的改写也一样。
	rewrite(memory, "又换了个说法", PrivacyFloor{})
	equal(t, "no floor", levelOfMemory(t, s, memory), 2)
	rewrite(memory, "第三个说法", Floor(domain.Restricted))
	equal(t, "higher floor", levelOfMemory(t, s, memory), 3)
	// 用户可以调低，而且调低是作数的：之后的改写只要声明的等级不高于用户设的，就不会把它顶回去。
	dpSetMemory(t, s, memory, domain.Personal)
	equal(t, "lowered by user", levelOfMemory(t, s, memory), 1)
	rewrite(memory, "第四个说法", Floor(domain.Shareable))
	rewrite(memory, "第五个说法", Floor(domain.Personal))
	dpExpectMemoryPrivacy(t, s, "after rewrites within the user's level", memory, domain.Personal, domain.BasisUser)
	// 模型把新内容判得更高时照样抬上去——抬到它这次声明的等级，不是回到用户调低之前的 L3。
	rewrite(memory, "第六个说法", Floor(domain.Sensitive))
	dpExpectMemoryPrivacy(t, s, "after a higher rewrite", memory, domain.Sensitive, domain.BasisInherited)

	// 活动也一样；升高之后引用它的记忆跟着升高。
	activity := dpActivity(t, s, activityWrite(0, actTitle("初稿"), actStatus(ActivityOpen), actPrivacy(inherited(l0))))
	dependent := dpMemory(t, s, "引用活动的记忆", inherited(nil), KeyLink(ActivityTarget(activity)))
	equal(t, "dependent", levelOfMemory(t, s, dependent), 0)
	dpUpsert(t, s, activityWrite(0, actID(activity), actTitle("模型判为敏感的改稿"), actPrivacy(inherited(l2))), nil, agent)
	equal(t, "activity raised", levelOfActivity(t, s, activity), 2)
	equal(t, "dependent raised", levelOfMemory(t, s, dependent), 2)
	dpUpsert(t, s, activityWrite(0, actID(activity), actTitle("第三稿"), actPrivacy(inherited(l0))), nil, agent)
	equal(t, "activity not lowered", levelOfActivity(t, s, activity), 2)

	// 用户自己的修改不改变等级。
	dpUpdate(t, s, dependent, MemoryChange{Text: Str("用户改过的说法")}, nil, user)
	equal(t, "dependent after user edit", levelOfMemory(t, s, dependent), 2)
	dpUpsert(t, s, activityWrite(0, actID(activity), actTitle("用户改的标题"), actPrivacy(inherited(nil))), nil, user)
	equal(t, "activity after user edit", levelOfActivity(t, s, activity), 2)

	// 用户把另一条活动调低：之后延续它的运行只要声明的等级不高于用户设的，就不会把它顶回调低之前的等级。
	lowered := dpActivity(t, s, activityWrite(1000, actTitle("模型判为敏感"), actStatus(ActivityOpen), actPrivacy(inherited(l2))))
	dpSetActivity(t, s, lowered, domain.Shareable)
	dpUpsert(t, s, activityWrite(1000, actID(lowered), actTitle("延续"), actStatus(ActivityOpen), actPrivacy(inherited(l0))), nil, agent)
	equal(t, "lowered activity", levelOfActivity(t, s, lowered), 0)
	dpUpsert(t, s, activityWrite(1000, actID(lowered), actTitle("再延续"), actPrivacy(inherited(l1))), nil, agent)
	equal(t, "lowered activity raised", levelOfActivity(t, s, lowered), 1)
}

// 明确给定等级的行被 Agent 改写：模型给新内容声明的等级（或关键证据）更高时抬高并转为继承；不更高时保持原样。
func TestPrivacyWriteRules_AgentRewriteRaisesGivenLevelsButNeverLowersThem(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, dpScreen(0, "敏感的一行", l2))
	block := dpFirstBlock(t, s, "o-c-0.0")
	rule := domain.BasisRule("test")

	// 导入时按规则给的 L1，Agent 改写并把新内容判为 L2：L2，转为继承。
	imported := addMemory(t, s, memoryWrite("导入的甲", memPrivacy(fixed(l1))), nil, importer)
	dpUpdate(t, s, imported, MemoryChange{Text: Str("改写的甲"), Floor: Floor(domain.Sensitive)}, nil, agent)
	dpExpectMemoryPrivacy(t, s, "imported", imported, domain.Sensitive, domain.BasisInherited)

	// 导入时给的 L2，Agent 改写时只声明 L0：保持 L2 与原来的依据。
	importedHigh := addMemory(t, s, memoryWrite("导入的乙", memPrivacy(fixed(l2))), nil, importer)
	dpUpdate(t, s, importedHigh, MemoryChange{Text: Str("改写的乙"), Floor: Floor(domain.Shareable)}, nil, agent)
	dpExpectMemoryPrivacy(t, s, "imported high", importedHigh, domain.Sensitive, rule)

	// 用户调到 L0 的记忆，被 Agent 改写并判为 L2：新内容不能沿用给旧内容定的 L0。
	userLow := dpMemory(t, s, "用户调低的", inherited(l1))
	dpSetMemory(t, s, userLow, domain.Shareable)
	dpUpdate(t, s, userLow, MemoryChange{Text: Str("被改写的"), Floor: Floor(domain.Sensitive)}, nil, agent)
	dpExpectMemoryPrivacy(t, s, "user low", userLow, domain.Sensitive, domain.BasisInherited)

	// 用户调到 L3 的记忆：Agent 的改写不会让它降下来。
	userHigh := dpMemory(t, s, "用户调高的", inherited(l1))
	dpSetMemory(t, s, userHigh, domain.Restricted)
	dpUpdate(t, s, userHigh, MemoryChange{Text: Str("被改写的另一条"), Floor: Floor(domain.Personal)}, nil, agent)
	dpExpectMemoryPrivacy(t, s, "user high", userHigh, domain.Restricted, domain.BasisUser)

	// 只补充来源、不改内容：用户设定的等级不动。
	userKept := dpMemory(t, s, "用户调低、内容没变的", inherited(l1))
	dpSetMemory(t, s, userKept, domain.Shareable)
	_, err := s.AddLinks(ctxBg, MemoryRef(userKept), []LinkWrite{KeyLink(BlockTarget(block))}, agent, at(10))
	noError(t, err)
	dpExpectMemoryPrivacy(t, s, "user kept", userKept, domain.Shareable, domain.BasisUser)

	// 没有声明等级，但带来了 L2 的关键证据：同样抬高。之后证据被调低，也不会低于它原来的 L1。
	evidenced := addMemory(t, s, memoryWrite("导入的丙", memPrivacy(fixed(l1))), nil, importer)
	dpUpdate(t, s, evidenced, MemoryChange{Text: Str("改写的丙")}, []LinkWrite{KeyLink(BlockTarget(block))}, agent)
	dpExpectMemoryPrivacy(t, s, "evidenced", evidenced, domain.Sensitive, domain.BasisInherited)
	dpSetBlocks(t, s, []int64{block}, l0, domain.BasisUser, dpSkip)
	dpPropagate(t, s, dpBlockChange(block))
	dpExpectMemoryPrivacy(t, s, "evidenced after lowering", evidenced, domain.Personal, domain.BasisInherited)
}

// 规则给的初值可以被规则重新给定（例如重新导入）；用户设定的不动。
func TestPrivacyWriteRules_RuleLevelsCanBeReassignedByRulesOnly(t *testing.T) {
	s := openStore(t)
	legacy := domain.AuthorSystem("legacy:extraction")
	id := addActivity(t, s, activityWrite(0, actTitle("旧片段"), actPrivacy(fixed(l1))), nil, legacy)
	dpUpsert(t, s, activityWrite(0, actID(id), actTitle("旧片段"), actPrivacy(fixed(l2))), nil, legacy)
	equal(t, "reassigned", levelOfActivity(t, s, id), 2)
	dpSetActivity(t, s, id, domain.Shareable)
	dpUpsert(t, s, activityWrite(0, actID(id), actTitle("旧片段（重新导入）"), actPrivacy(fixed(l2))), nil, legacy)
	record := requireActivity(t, s, owner, id)
	equal(t, "level after re-import", levelInt(record.PrivacyLevel), 0)
	equal(t, "basis after re-import", dpBasis(record.PrivacyBasis), string(domain.BasisUser))
	equal(t, "title after re-import", record.Title, "旧片段（重新导入）")

	// 继承的行不接受规则给的等级：仍然按下限与证据计算，包括这次写入带来的新证据。
	mustWrite(t, s, capture(0, withText("敏感的一行"), withLevels(l2), withAppLevel(l0)))
	inheritedID := dpActivity(t, s, activityWrite(5000, actTitle("Agent 写的"), actPrivacy(inherited(l1))))
	dpUpsert(t, s, activityWrite(5000, actID(inheritedID), actTitle("Agent 写的"), actPrivacy(fixed(l0))),
		[]LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, domain.AuthorSystem("fallback:overview"))
	kept := requireActivity(t, s, owner, inheritedID)
	equal(t, "kept level", levelInt(kept.PrivacyLevel), 2)
	equal(t, "kept basis", dpBasis(kept.PrivacyBasis), string(domain.BasisInherited))
}
