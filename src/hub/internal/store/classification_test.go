package store

import (
	"fmt"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: ModelClassificationTests（ModelClassificationTests.swift）
// 模型给出的等级只能是首次分类或升级（2026-11-27 确认），由存储层执行，不依赖调用方（不变式 9、10）。

var testModel = domain.BasisModel("test-model")

func seededClassificationStore(t *testing.T) (*Store, []int64) {
	t.Helper()
	s := openStore(t)
	var bs []BlockWrite
	for _, text := range []string{"one", "two", "three", "four"} {
		bs = append(bs, BlockWrite{Text: text, CloudCheck: "test"})
	}
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c1", WallTime: base, MonoTime: 1, TriggerKind: "click", Origin: "test",
		Observations: []ObservationWrite{{
			ID: "obs", Scope: "window",
			Context: ContextWrite{AppName: Str("Notes"), BundleID: Str("com.apple.Notes"), WindowTitle: Str("plan"), CloudCheck: "test"},
			Blocks:  bs, OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	return s, blockIDs(requireObservation(t, s, owner, "obs").Blocks)
}

func setBlock(t *testing.T, s *Store, id int64, level *domain.PrivacyLevel, basis domain.PrivacyBasis) int {
	t.Helper()
	n, err := s.SetBlockPrivacy(ctxBg, []int64{id}, level, basis, noOpts)
	noError(t, err)
	return n
}

func blockLevel(t *testing.T, s *Store, id int64) int {
	t.Helper()
	for _, b := range requireObservation(t, s, owner, "obs").Blocks {
		if b.ID == id {
			return levelInt(b.PrivacyLevel)
		}
	}
	t.Fatalf("block %d not found", id)
	return 0
}

func TestModelClassification_AModelFillsAndRaisesButNeverLowers(t *testing.T) {
	s, ids := seededClassificationStore(t)
	// 首次分类。
	equal(t, "first", setBlock(t, s, ids[0], l2, testModel), 1)
	// 调低、相同：不改。
	equal(t, "lower", setBlock(t, s, ids[0], l0, testModel), 0)
	equal(t, "same from another model", setBlock(t, s, ids[0], l2, domain.BasisModel("another")), 0)
	equal(t, "level", blockLevel(t, s, ids[0]), 2)
	// 调高。
	equal(t, "raise", setBlock(t, s, ids[0], l3, testModel), 1)
	equal(t, "raised level", blockLevel(t, s, ids[0]), 3)
	// 用户可以调低；之后模型也不能覆盖用户的选择（哪怕是调高）。
	equal(t, "user lowers", setBlock(t, s, ids[0], l0, domain.BasisUser), 1)
	equal(t, "model after user", setBlock(t, s, ids[0], l2, testModel), 0)
	equal(t, "final level", blockLevel(t, s, ids[0]), 0)
}

func TestModelClassification_AModelNeverTouchesL4OrClearsALevel(t *testing.T) {
	s, ids := seededClassificationStore(t)
	setBlock(t, s, ids[1], l4, domain.BasisCloudCheck("rules-2"))
	equal(t, "model over L4", setBlock(t, s, ids[1], l3, testModel), 0)
	equal(t, "level", blockLevel(t, s, ids[1]), 4)
	// 模型不能给 L4，也不能清空等级。
	_, err := s.SetBlockPrivacy(ctxBg, []int64{ids[2]}, l4, testModel, noOpts)
	expectError(t, err, domain.ErrInvalidWrite)
	_, err = s.SetBlockPrivacy(ctxBg, []int64{ids[2]}, nil, testModel, noOpts)
	expectError(t, err, domain.ErrInvalidWrite)
	// 其他依据（规则、旧版自动分类）不受这条限制：它们由各自的流程管理。
	setBlock(t, s, ids[3], l2, domain.BasisRule("migration"))
	equal(t, "rule lowers", setBlock(t, s, ids[3], l1, domain.BasisRule("migration")), 1)
}

func TestModelClassification_TheSameRuleHoldsForAppAndTitle(t *testing.T) {
	s, _ := seededClassificationStore(t)
	set := func(field ContextField, level *domain.PrivacyLevel) bool {
		t.Helper()
		changed, err := s.SetContextPrivacy(ctxBg, "obs", field, level, testModel, noOpts)
		noError(t, err)
		return changed
	}
	equal(t, "title first", set(ContextTitle, l2), true)
	equal(t, "title lower", set(ContextTitle, l1), false)
	equal(t, "app first", set(ContextApp, l1), true)
	detail := requireObservation(t, s, owner, "obs")
	equal(t, "title level", levelInt(detail.TitlePrivacyLevel), 2)
	equal(t, "app level", levelInt(detail.AppPrivacyLevel), 1)
	// 模型的等级必须是 L0–L3；未知的字段与依据被拒绝。
	_, err := s.SetContextPrivacy(ctxBg, "obs", ContextTitle, l4, testModel, noOpts)
	expectError(t, err, domain.ErrInvalidWrite)
	_, err = s.SetContextPrivacy(ctxBg, "obs", ContextField("bundle"), l1, domain.BasisUser, noOpts)
	expectError(t, err, domain.ErrInvalidWrite)
	_, err = s.SetContextPrivacy(ctxBg, "obs", ContextTitle, l1, domain.PrivacyBasis("whatever"), noOpts)
	expectError(t, err, domain.ErrInvalidWrite)
}

// MARK: 分类队列、复用与按需分类（Go 新增；对应 AmaiDatabase+PrivacyClassification.swift 与 +OnDemandPrivacy.swift）

func TestClassificationQueue_ListsContextsWithUnclassifiedContentAndBacksOff(t *testing.T) {
	s, ids := seededClassificationStore(t)
	mustWrite(t, s, capture(100, withText("第二个上下文的内容"), withApp("Xcode", "com.apple.dt.Xcode")))
	pending, err := s.PendingPrivacyContexts(ctxBg, at(200), 10)
	noError(t, err)
	// 最近出现过的优先。
	equal(t, "pending", len(pending), 2)
	newest := pending[0].ContextID
	older := pending[1].ContextID

	status, err := s.PrivacyClassificationStatus(ctxBg, at(200), 3)
	noError(t, err)
	equal(t, "status", status, PrivacyClassificationStatus{PendingContexts: 2, PendingBlocks: 5, PendingFields: 3})

	// 失败一次：退避期内不再取出；到期之后带着失败次数回来。
	retry := func(attempts int) time.Time { return at(200 + float64(attempts)*60) }
	noError(t, s.RecordPrivacyClassificationFailure(ctxBg, []int64{older, 999_999}, "timeout", "model-a", retry, at(200)))
	pending, err = s.PendingPrivacyContexts(ctxBg, at(210), 10)
	noError(t, err)
	equal(t, "pending during backoff", len(pending), 1)
	equal(t, "pending context", pending[0].ContextID, newest)
	status, err = s.PrivacyClassificationStatus(ctxBg, at(210), 3)
	noError(t, err)
	equal(t, "backing off", status.BackingOff, 1)
	pending, err = s.PendingPrivacyContexts(ctxBg, at(260), 10)
	noError(t, err)
	equal(t, "pending after backoff", len(pending), 2)
	equal(t, "attempts", pending[1].Attempts, 1)
	// 换了分类器：别的分类器记下的重试状态清掉。
	noError(t, s.ResetPrivacyClassificationRetries(ctxBg, "model-b"))
	equal(t, "retries", count(t, s, "SELECT COUNT(*) FROM privacy_class_retry"), 0)
	noError(t, s.RecordPrivacyClassificationFailure(ctxBg, []int64{older}, "timeout", "model-b", retry, at(200)))
	noError(t, s.ClearPrivacyClassificationFailures(ctxBg, []int64{older}))
	equal(t, "retries after clear", count(t, s, "SELECT COUNT(*) FROM privacy_class_retry"), 0)

	// 全部分好（块、应用、标题）之后不再出现在队列里。
	for _, id := range ids {
		setBlock(t, s, id, l1, testModel)
	}
	for _, field := range []ContextField{ContextApp, ContextTitle} {
		_, err := s.SetContextPrivacy(ctxBg, "obs", field, l1, testModel, noOpts)
		noError(t, err)
	}
	pending, err = s.PendingPrivacyContexts(ctxBg, at(300), 10)
	noError(t, err)
	equal(t, "pending after classifying", len(pending), 1)
	equal(t, "remaining context", pending[0].ContextID, newest)
}

// 交给分类器的窗口：待分类的块、作为上下文的已分类块；L4 的块与 L4 的标题不返回；只给能读未分类内容的主体。
func TestClassificationWindow_ContainsNoL4AndIsOnlyForEnginesAndTheOwner(t *testing.T) {
	s, ids := seededClassificationStore(t)
	setBlock(t, s, ids[0], l1, testModel)
	setBlock(t, s, ids[1], l4, domain.BasisCloudCheck("rules-2"))
	var contextID int64
	noError(t, s.readDB.QueryRow("SELECT context_id FROM observation WHERE id = 'obs'").Scan(&contextID))

	_, err := s.PrivacyClassificationWindow(ctxBg, domain.Principal{}, contextID, 10, 10, PrivacyBlockRestriction{})
	expectError(t, err, domain.ErrAccessDenied)
	_, err = s.PrivacyClassificationWindow(ctxBg, domain.CloudEngine("claude"), contextID, 10, 10, PrivacyBlockRestriction{})
	expectError(t, err, domain.ErrAccessDenied)
	// 下游 Agent 即使有感知数据的授权也拿不到：它们读不到未分类的内容。
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	_, err = s.PrivacyClassificationWindow(ctxBg, cloud, contextID, 10, 10, PrivacyBlockRestriction{})
	expectError(t, err, domain.ErrAccessDenied)

	window, err := s.PrivacyClassificationWindow(ctxBg, local, contextID, 1, 10, PrivacyBlockRestriction{})
	noError(t, err)
	equal(t, "observation", window.ObservationID, "obs")
	equal(t, "needs", [2]bool{window.NeedsApp, window.NeedsTitle}, [2]bool{true, true})
	equal(t, "belongs to app", window.ContentBelongsToApp, true)
	equal(t, "title", str(window.WindowTitle), "plan")
	// 一个待分类的块（上限 1），一个已分类的块作上下文；L4 的那块不在里面。按标识排序。
	equal(t, "blocks", len(window.Blocks), 2)
	equal(t, "context block", fmt.Sprintf("%+v", window.Blocks[0]), fmt.Sprintf("%+v", PrivacyClassificationBlock{ID: ids[0], Kind: "ocr_line", Text: "one", Pending: false}))
	equal(t, "pending block", fmt.Sprintf("%+v", window.Blocks[1]), fmt.Sprintf("%+v", PrivacyClassificationBlock{ID: ids[2], Kind: "ocr_line", Text: "three", Pending: true}))
	equal(t, "remaining", window.RemainingPending, 1)
	equal(t, "pending count", window.PendingCount(), 3)
	equalSlices(t, "pending ids", window.PendingBlockIDs(), []int64{ids[2]})

	// 限定到指定的块。
	restricted, err := s.PrivacyClassificationWindow(ctxBg, owner, contextID, 10, 0, RestrictToBlocks([]int64{ids[3]}))
	noError(t, err)
	equalSlices(t, "restricted", restricted.PendingBlockIDs(), []int64{ids[3]})
	byObservation, err := s.PrivacyClassificationWindow(ctxBg, owner, contextID, 10, 0, RestrictToObservations([]string{"obs"}))
	noError(t, err)
	equalSlices(t, "by observation", byObservation.PendingBlockIDs(), []int64{ids[2], ids[3]})

	// L4 的标题不给模型。
	_, err = s.SetContextPrivacy(ctxBg, "obs", ContextTitle, l4, domain.BasisUser, noOpts)
	noError(t, err)
	window, err = s.PrivacyClassificationWindow(ctxBg, local, contextID, 10, 10, PrivacyBlockRestriction{})
	noError(t, err)
	if window.WindowTitle != nil || window.NeedsTitle {
		t.Fatalf("an L4 title reached the classifier: %+v", window)
	}
	// 不存在的上下文。
	missing, err := s.PrivacyClassificationWindow(ctxBg, local, 999_999, 10, 10, PrivacyBlockRestriction{})
	noError(t, err)
	if missing != nil {
		t.Fatal("a window was returned for a missing context")
	}
}

// 不变式 18：复用分类只在同一上下文的相同文字、或相同应用之间；不跨上下文复用内容块的等级。
func TestReuseClassification_OnlyWithinTheSameContextTextOrTheSameApp(t *testing.T) {
	s := openStore(t)
	// 同一个上下文里，同一行文字先后出现在两个位置：两个块。
	mustWrite(t, s, capture(0, withText("余额 12,000\n别的内容"), withApp("Bank", "com.example.bank"), withTitle("账户")))
	mustWrite(t, s, capture(10, withText("别的内容\n余额 12,000"), withApp("Bank", "com.example.bank"), withTitle("账户")))
	// 同一个应用的另一个上下文（标题不同），以及另一个应用里的同一行文字。
	mustWrite(t, s, capture(20, withText("余额 12,000"), withApp("Bank", "com.example.bank"), withTitle("转账")))
	mustWrite(t, s, capture(30, withText("余额 12,000"), withApp("Notes", "com.apple.Notes")))

	first := requireObservation(t, s, owner, "o-c-0.0")
	setBlock(t, s, first.Blocks[0].ID, l2, testModel)
	_, err := s.SetContextPrivacy(ctxBg, "o-c-0.0", ContextApp, l1, domain.BasisUser, noOpts)
	noError(t, err)

	contextOf := func(observationID string) int64 {
		var id int64
		noError(t, s.readDB.QueryRow("SELECT context_id FROM observation WHERE id = ?", observationID).Scan(&id))
		return id
	}
	reused, err := s.ReusePrivacyClassifications(ctxBg, []int64{contextOf("o-c-0.0"), contextOf("o-c-20.0"), contextOf("o-c-30.0")})
	noError(t, err)
	// 另一个上下文沿用了应用的等级。同一上下文里换了位置的那一块是同一信息，定级时已经一起有了等级。
	equal(t, "reused", reused, 1)
	second := requireObservation(t, s, owner, "o-c-10.0")
	equalSlices(t, "same context", levelsOf(second.Blocks), []int{-1, 2})
	equal(t, "reused basis", *second.Blocks[1].PrivacyBasis, testModel)
	otherTitle := requireObservation(t, s, owner, "o-c-20.0")
	equalSlices(t, "other context, same app", levelsOf(otherTitle.Blocks), []int{-1})
	equal(t, "app level reused", levelInt(otherTitle.AppPrivacyLevel), 1)
	// 从用户设定复用来的等级，依据记为 auto:llm:reuse-user。
	var basis string
	noError(t, s.readDB.QueryRow("SELECT app_basis FROM context WHERE id = ?", contextOf("o-c-20.0")).Scan(&basis))
	equal(t, "reuse basis", basis, "auto:llm:reuse-user")
	otherApp := requireObservation(t, s, owner, "o-c-30.0")
	equalSlices(t, "other app", levelsOf(otherApp.Blocks), []int{-1})
	if otherApp.AppPrivacyLevel != nil {
		t.Fatal("an app level was reused across apps")
	}
}

// 按需分类的取数：哪些上下文还有未分类的内容、哪些未分类的块命中关键词。只返回标识。
// （P6RecheckMigrationTests 末尾对 unclassifiedContextIds(observations:) 的断言在这里覆盖。）
func TestOnDemandClassification_FindsUnclassifiedContextsAndMatchingBlocks(t *testing.T) {
	s, ids := seededClassificationStore(t)
	contexts, err := s.UnclassifiedContextIDsForObservations(ctxBg, []string{"obs"})
	noError(t, err)
	equal(t, "contexts", len(contexts), 1)
	matching, err := s.PendingBlocksMatching(ctxBg, domain.Owner(), "three", []string{"obs"}, 0, 10)
	noError(t, err)
	equalSlices(t, "matching", matching, []int64{ids[2]})
	withNeighbors, err := s.PendingBlocksMatching(ctxBg, domain.Owner(), "three", []string{"obs"}, 1, 10)
	noError(t, err)
	equalSlices(t, "with neighbors", withNeighbors, []int64{ids[1], ids[2], ids[3]})
	nothing, err := s.PendingBlocksMatching(ctxBg, domain.Owner(), "the of", []string{"obs"}, 0, 10)
	noError(t, err)
	equal(t, "stop words", len(nothing), 0)

	for _, id := range ids {
		setBlock(t, s, id, l1, testModel)
	}
	// 块都分好了，应用与标题还没有：上下文仍算未分类。
	byBlocks, err := s.UnclassifiedContextIDsForBlocks(ctxBg, ids)
	noError(t, err)
	equal(t, "by blocks", len(byBlocks), 1)
	for _, field := range []ContextField{ContextApp, ContextTitle} {
		_, err := s.SetContextPrivacy(ctxBg, "obs", field, l0, testModel, noOpts)
		noError(t, err)
	}
	contexts, err = s.UnclassifiedContextIDsForObservations(ctxBg, []string{"obs"})
	noError(t, err)
	equal(t, "contexts after classifying", len(contexts), 0)
	matching, err = s.PendingBlocksMatching(ctxBg, domain.Owner(), "three", []string{"obs"}, 0, 10)
	noError(t, err)
	equal(t, "matching after classifying", len(matching), 0)
}

func TestOnDemandClassification_EventsAreAggregatedByTrigger(t *testing.T) {
	s := openStore(t)
	record := func(trigger, outcome string, latency int, when float64) {
		t.Helper()
		noError(t, s.RecordPrivacyClassificationEvent(ctxBg, PrivacyClassificationEvent{
			At: at(when), Trigger: trigger, Classifier: "model-a", Contexts: 1, Requested: 10, Classified: 8,
			Outcome: outcome, LatencyMilliseconds: latency, InputTokens: 100, OutputTokens: 20, CachedInputTokens: 50,
		}))
	}
	record("memory-generation", "ok", 300, 10)
	record("downstream:search", "partial", 100, 20)
	record("downstream:get", "failed", 500, 30)
	record("downstream:get", "unauthorized", 200, 40)
	record("downstream:get", "ok", 900, 5) // 早于统计的起点
	expectError(t, s.RecordPrivacyClassificationEvent(ctxBg, PrivacyClassificationEvent{Outcome: "great"}), domain.ErrInvalidWrite)

	groups, err := s.PrivacyClassificationStats(ctxBg, at(10))
	noError(t, err)
	equal(t, "groups", len(groups), 2)
	equal(t, "downstream", groups[0], PrivacyClassificationStatsGroup{
		Trigger: "downstream", Events: 3, Failed: 1, Partial: 1, Skipped: 1, Requested: 30, Classified: 24,
		LatencyP50: 200, LatencyP95: 200, InputTokens: 300, OutputTokens: 60, CachedInputTokens: 150,
	})
	equal(t, "memory generation", groups[1].Trigger, "memory-generation")
	equal(t, "memory generation events", groups[1].Events, 1)
}
