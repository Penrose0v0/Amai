package memorygen

import (
	"context"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 访问主体与隐私等级。对应 Tests/AmaiMemoryAgentTests/AccessAndPrivacyTests.swift（各测试标注 Swift 的测试名）。
//
// 记忆生成 Agent 只以 Amai 自己的引擎运行：本机模型（OnDevice）或用户选定的云端模型（CloudEngine）。
// 两者读得到的范围相同——L4 之外的全部，包括尚未分类的——区别是云端引擎要有用户选定它时写下的授权。
// 下游 Agent（External）不运行这个任务，它的可见范围由存储层与对外 MCP 的测试覆盖。
// 所以这里"读不到的内容"一律是 L4，"没有授权的主体"是还没有被用户选定的云端引擎。

// MARK: 公共部分

// wtCallsWithBudget 同 wtSession.calls，但工具结果的字数上限由调用方给出（对应 Session.calls 的 resultBudget）。
func wtCallsWithBudget(s *wtSession, budget int, calls ...toolloop.ScriptedCall) []toolloop.Invocation {
	s.t.Helper()
	var collected []toolloop.Invocation
	executor := toolloop.NewScriptedExecutor(s.executorConfig(), func(_ context.Context, round int, previous []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(calls...)
		}
		collected = previous
		return toolloop.FinishWith("done")
	})
	budgets := wtBudgets()
	budgets.MaxToolResultCharacters = budget
	result := executor.Run(wtCtx, toolloop.RunRequest{
		Tools: s.catalog, Budgets: budgets, Hooks: toolloop.RunHooks{Logger: wtQuietLogger()},
	}, nil)
	if result.Status() != toolloop.StatusCompleted {
		s.t.Fatalf("scripted run status = %v", result.Status())
	}
	if len(collected) != len(calls) {
		s.t.Fatalf("got %d invocations for %d calls", len(collected), len(calls))
	}
	return collected
}

// wtDisclosureIs 断言读取记录（Swift 的 Disclosure 相等比较）。level 为 nil 表示没有读到过已分级的内容。
func wtDisclosureIs(t *testing.T, ledger *RunReadLedger, level *domain.PrivacyLevel, unclassified bool) {
	t.Helper()
	got := ledger.Disclosure()
	same := (got.MaxLevel == nil) == (level == nil) && (level == nil || *got.MaxLevel == *level)
	if !same || got.IncludesUnclassified != unclassified {
		t.Errorf("disclosure = %v / %v, want %v / %v", wtLevelText(got.MaxLevel), got.IncludesUnclassified, wtLevelText(level), unclassified)
	}
}

func wtLevelText(level *domain.PrivacyLevel) string {
	if level == nil {
		return "<nil>"
	}
	return "L" + strconv.Itoa(int(*level))
}

func wtFixed(level domain.PrivacyLevel, basis domain.PrivacyBasis) store.DerivedPrivacy {
	return store.FixedPrivacy(*domain.Verdict(level, basis))
}

func wtSection(name string) *string { return &name }

// wtUpsertActivity / wtCreateMemory 直接用存储层的写接口建测试数据（写入时刻是运行开始之前）。
func wtUpsertActivity(t *testing.T, database *store.Store, write store.ActivityWrite, links []store.LinkWrite, author domain.WriteAuthor) string {
	t.Helper()
	outcome, err := database.UpsertActivity(wtCtx, write, links, author, wtAt(125))
	if err != nil || outcome.ID == "" {
		t.Fatalf("upsert activity: %v / %+v", err, outcome)
	}
	return outcome.ID
}

func wtCreateMemory(t *testing.T, database *store.Store, write store.MemoryWrite, author domain.WriteAuthor) string {
	t.Helper()
	creation, err := database.CreateMemory(wtCtx, write, nil, author, wtAt(125))
	if err != nil {
		t.Fatalf("create memory: %v", err)
	}
	return creation.ID
}

func wtSetBlockPrivacy(t *testing.T, database *store.Store, ids []int64, level domain.PrivacyLevel, basis domain.PrivacyBasis) {
	t.Helper()
	if _, err := database.SetBlockPrivacy(wtCtx, ids, &level, basis, store.PrivacyWriteOptions{}); err != nil {
		t.Fatalf("set block privacy: %v", err)
	}
}

// wtObservationDetail 是用户本人视角的一条感知数据。
func wtObservationDetail(t *testing.T, database *store.Store, id string) *store.ObservationDetail {
	t.Helper()
	detail, err := database.Observation(wtCtx, wtOwner, id)
	if err != nil || detail == nil {
		t.Fatalf("observation %s: %v", id, err)
	}
	return detail
}

// wtBlock 是一条感知数据里的一个内容块（用户本人的视角）。
func wtBlock(t *testing.T, database *store.Store, observation string, id int64) store.ObservationBlock {
	t.Helper()
	for _, block := range wtObservationDetail(t, database, observation).Blocks {
		if block.ID == id {
			return block
		}
	}
	t.Fatalf("block %d not found in %s", id, observation)
	return store.ObservationBlock{}
}

func wtLevelNil(level *domain.PrivacyLevel) bool { return level == nil }

// MARK: 读取（ReadAccessTests）

type wtReadSeed struct {
	store      *store.Store
	activities map[string]string
	memories   map[string]string
}

// wtReadAccessSeed：五条活动、五条记忆，等级各不相同（其中一条是用户设定的 L4）；另有一条未分级的。
func wtReadAccessSeed(t *testing.T) wtReadSeed {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-open", []wtLine{{"公开的发布说明", wtL0}, {"工资条 实发一万二", wtL2}})
	blocks := wtBlocks(t, database, "obs-open")
	seed := wtReadSeed{store: database, activities: map[string]string{}, memories: map[string]string{}}
	level := func(level *domain.PrivacyLevel) store.DerivedPrivacy {
		if level == nil {
			return store.InheritedPrivacy(store.PrivacyFloor{})
		}
		basis := domain.BasisRule("test")
		if *level == domain.CloudProhibited {
			basis = domain.BasisUser
		}
		return wtFixed(*level, basis)
	}
	levels := []struct {
		name  string
		value domain.PrivacyLevel
	}{
		{"public", domain.Shareable}, {"personal", domain.Personal}, {"sensitive", domain.Sensitive},
		{"restricted", domain.Restricted}, {"prohibited", domain.CloudProhibited},
	}
	for index, entry := range levels {
		// L4 只有用户本人能给。
		author := domain.AuthorImporter()
		if entry.value == domain.CloudProhibited {
			author = domain.AuthorUser()
		}
		var links []store.LinkWrite
		if entry.name == "personal" {
			links = []store.LinkWrite{store.KeyLink(store.BlockTarget(blocks[0])), store.KeyLink(store.BlockTarget(blocks[1]))}
		}
		value := entry.value
		seed.activities[entry.name] = wtUpsertActivity(t, database, store.ActivityWrite{
			Day: "2026-10-19", Start: wtAt(float64(index) * 20), End: wtAt(float64(index)*20 + 15),
			Title: "活动 " + entry.name, Summary: "摘要 " + entry.name, Category: "work", Privacy: level(&value),
		}, links, author)
		seed.memories[entry.name] = wtCreateMemory(t, database, store.MemoryWrite{
			Category: "work", Section: wtSection("Amai"), Text: "记忆 " + entry.name + " 的内容", Privacy: level(&value),
		}, author)
	}
	seed.activities["unclassified"] = wtUpsertActivity(t, database, store.ActivityWrite{
		Day: "2026-10-19", Start: wtAt(110), End: wtAt(118), Title: "活动 unclassified", Summary: "", Category: "work", Privacy: level(nil),
	}, nil, domain.AuthorImporter())
	seed.memories["unclassified"] = wtCreateMemory(t, database, store.MemoryWrite{
		Category: "work", Section: wtSection("Amai"), Text: "记忆 unclassified 的内容", Privacy: level(nil),
	}, domain.AuthorImporter())
	seed.memories["health"] = wtCreateMemory(t, database, store.MemoryWrite{
		Category: "health", Section: wtSection("健康关注"), Text: "记忆 health 的内容", Privacy: level(wtL1),
	}, domain.AuthorImporter())
	return seed
}

// 还没有被用户选定的云端模型：每个读取工具都给出明确的拒绝，而不是空结果。
// Swift: AccessAndPrivacyTests.swift:anUnselectedCloudEngineIsRefusedByEveryReadTool
func TestAccessAndPrivacy_anUnselectedCloudEngineIsRefusedByEveryReadTool(t *testing.T) {
	seed := wtReadAccessSeed(t)
	session := wtNewSession(t, seed.store, wtCloud(), wtUnauthorized())
	results := session.calls(
		toolloop.Call("search_activities", "{}"),
		toolloop.Call("get_activity", wtJSON(t, map[string]any{"id": seed.activities["public"]})),
		toolloop.Call("search_memories", "{}"),
		toolloop.Call("get_memory", wtJSON(t, map[string]any{"id": seed.memories["public"]})),
		toolloop.Call("get_memory_evidence", wtJSON(t, map[string]any{"id": seed.memories["public"]})),
		toolloop.Call("get_memory_evidence", wtJSON(t, map[string]any{"id": "a:" + seed.activities["public"]})),
	)
	for _, result := range results {
		if result.Outcome != toolloop.OutcomeToolError {
			t.Errorf("outcome = %v: %s", result.Outcome, result.Text)
		}
		if !wtContains(result.Text, "授权") {
			t.Errorf("no 授权 in %s", result.Text)
		}
		if wtContains(result.Text, "public") {
			t.Errorf("leaked: %s", result.Text)
		}
	}
	wtDisclosureIs(t, session.ledger, nil, false)
}

// 引擎（本机或已选定的云端模型）读得到 L4 之外的全部，包括 L3、未分级的与各个分区；读不到 L4，
// 读不到与不存在得到同一句话；读取记录跟着升高。
// Swift: AccessAndPrivacyTests.swift:theEngineReadsEverythingButL4AndTheLedgerFollows
func TestAccessAndPrivacy_theEngineReadsEverythingButL4AndTheLedgerFollows(t *testing.T) {
	for _, cloud := range []bool{false, true} {
		t.Run(fmt.Sprintf("cloud=%v", cloud), func(t *testing.T) {
			seed := wtReadAccessSeed(t)
			database := seed.store
			var options []wtSessionOption
			if cloud {
				options = append(options, wtCloud())
			}
			session := wtNewSession(t, database, options...)
			listed := session.call("search_activities", map[string]any{})
			for _, visible := range []string{"public", "personal", "sensitive", "restricted", "unclassified"} {
				if !wtContains(listed.Text, "活动 "+visible) {
					t.Errorf("activity %s is not listed: %s", visible, listed.Text)
				}
			}
			if wtContains(listed.Text, "活动 prohibited") || wtContains(listed.Text, "摘要 prohibited") {
				t.Errorf("L4 activity listed: %s", listed.Text)
			}
			if !wtContains(listed.Text, "未分级") || !wtContains(listed.Text, "L3") {
				t.Errorf("levels not shown: %s", listed.Text)
			}
			wtDisclosureIs(t, session.ledger, wtL3, true)
			found := session.call("search_memories", map[string]any{})
			for _, visible := range []string{"public", "personal", "sensitive", "restricted", "unclassified", "health"} {
				if !wtContains(found.Text, "记忆 "+visible) {
					t.Errorf("memory %s is not listed: %s", visible, found.Text)
				}
			}
			if wtContains(found.Text, "记忆 prohibited") {
				t.Errorf("L4 memory listed: %s", found.Text)
			}

			other := wtNewSession(t, database, options...)
			if got := other.call("get_memory", map[string]any{"id": seed.memories["personal"]}); !wtContains(got.Text, "记忆 personal 的内容") {
				t.Errorf("get_memory = %s", got.Text)
			}
			wtDisclosureIs(t, other.ledger, wtL1, false)
			missingActivity := other.call("get_activity", map[string]any{"id": "1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"})
			missingMemory := other.call("get_memory", map[string]any{"id": "m-00000000"})
			if got := other.call("get_activity", map[string]any{"id": seed.activities["prohibited"]}); got.Text != missingActivity.Text {
				t.Errorf("hidden activity = %s, missing = %s", got.Text, missingActivity.Text)
			}
			if got := other.call("get_memory", map[string]any{"id": seed.memories["prohibited"]}); got.Text != missingMemory.Text {
				t.Errorf("hidden memory = %s, missing = %s", got.Text, missingMemory.Text)
			}
			if got := other.call("get_memory_evidence", map[string]any{"id": seed.memories["prohibited"]}); got.Outcome != toolloop.OutcomeToolError {
				t.Errorf("evidence of a hidden memory = %v: %s", got.Outcome, got.Text)
			}
			wtDisclosureIs(t, other.ledger, wtL1, false)

			// 证据：两块都读得到。
			evidence := other.call("get_memory_evidence", map[string]any{"id": "a:" + seed.activities["personal"]})
			blocks := wtBlocks(t, database, "obs-open")
			if !wtContains(evidence.Text, "[b:"+strconv.FormatInt(blocks[0], 10)+"]") || !wtContains(evidence.Text, "[b:"+strconv.FormatInt(blocks[1], 10)+"]") {
				t.Errorf("evidence = %s", evidence.Text)
			}
			// 内容块的原文只有在这次运行确认过它的位置之后才显示。
			if wtContains(evidence.Text, "工资条") {
				t.Errorf("block text shown before it was located: %s", evidence.Text)
			}
			other.call("get_observation", map[string]any{"id": "obs-open"})
			located := other.call("get_memory_evidence", map[string]any{"id": "a:" + seed.activities["personal"]})
			if !wtContains(located.Text, "工资条") || !wtContains(located.Text, "公开的发布说明") {
				t.Errorf("located evidence = %s", located.Text)
			}
			if got := other.ledger.Disclosure().MaxLevel; got == nil || *got != domain.Sensitive {
				t.Errorf("ledger max level = %s, want L2", wtLevelText(got))
			}
		})
	}
}

var wtOffsetPattern = regexp.MustCompile(`offset=(\d+)`)

// Swift: AccessAndPrivacyTests.swift:searchFiltersAndPages
func TestAccessAndPrivacy_searchFiltersAndPages(t *testing.T) {
	seed := wtReadAccessSeed(t)
	session := wtNewSession(t, seed.store)
	if got := session.call("search_activities", map[string]any{"keywords": "personal"}); !wtContains(got.Text, "活动 personal") {
		t.Errorf("keywords = %s", got.Text)
	}
	if got := session.call("search_activities", map[string]any{"keywords": "personal"}); wtContains(got.Text, "活动 public") {
		t.Errorf("keywords = %s", got.Text)
	}
	ranged := session.call("search_activities", map[string]any{"from": wtTime(18), "to": wtTime(36)})
	if !wtContains(ranged.Text, "活动 personal") || wtContains(ranged.Text, "活动 sensitive") || wtContains(ranged.Text, "活动 public") {
		t.Errorf("ranged = %s", ranged.Text)
	}
	if got := session.call("search_activities", map[string]any{"from": "明天"}); got.Outcome != toolloop.OutcomeToolError {
		t.Errorf("from 明天 = %v: %s", got.Outcome, got.Text)
	}
	if got := session.call("search_memories", map[string]any{"categories": []string{"health"}}); !wtContains(got.Text, "记忆 health") {
		t.Errorf("categories = %s", got.Text)
	}
	if got := session.call("search_memories", map[string]any{"section": "不存在的小节"}); !wtContains(got.Text, "没有符合条件") {
		t.Errorf("section = %s", got.Text)
	}

	// 结果太长时在条目的边界上停，并告诉模型怎么继续。
	first := wtCallsWithBudget(session, 220, toolloop.Call("search_memories", "{}"))[0]
	marker := wtOffsetPattern.FindStringSubmatch(first.Text)
	if marker == nil {
		t.Fatalf("no offset marker: %s", first.Text)
	}
	offset, err := strconv.Atoi(marker[1])
	if err != nil {
		t.Fatal(err)
	}
	if offset <= 0 || offset >= 5 {
		t.Errorf("offset = %d", offset)
	}
	rest := session.call("search_memories", map[string]any{"offset": offset})
	all := session.call("search_memories", map[string]any{})
	for _, line := range strings.Split(all.Text, "\n") {
		if !strings.HasPrefix(line, "[m-") {
			continue
		}
		if wtContains(first.Text, line) == wtContains(rest.Text, line) {
			t.Errorf("line in both or neither page: %s", line)
		}
	}
}

// MARK: 写入（WriteAccessTests）

func wtWriteAccessSeed(t *testing.T) (*store.Store, []int64) {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-mixed", []wtLine{{"评审会议纪要 第二版", wtL1}, {"密码 不发给云端的一行", wtL4}})
	// 换一个应用：窗口元数据按"应用 + 标题"共用，同一个应用的等级会跟着第一条走。
	wtObserve(t, database, 12, "obs-secret", []wtLine{{"只有不能外发的内容", wtL4}},
		wtApp("Vault", "com.example.vault"), wtAppLevel(wtL4))
	return database, wtBlocks(t, database, "obs-mixed")
}

func wtCloudOptions(cloud bool) []wtSessionOption {
	if cloud {
		return []wtSessionOption{wtCloud()}
	}
	return nil
}

// 引擎不能引用它读不到的证据（L4）——存在与否对它不可区分。
// Swift: AccessAndPrivacyTests.swift:theEngineCannotCiteWhatItCannotRead
func TestAccessAndPrivacy_theEngineCannotCiteWhatItCannotRead(t *testing.T) {
	for _, cloud := range []bool{false, true} {
		t.Run(fmt.Sprintf("cloud=%v", cloud), func(t *testing.T) {
			database, blocks := wtWriteAccessSeed(t)
			session := wtNewSession(t, database, wtCloudOptions(cloud)...)
			activity := func(evidence ...string) map[string]any {
				return map[string]any{"start": wtTime(5), "end": wtTime(30), "title": "整理评审会议纪要", "privacy_level": 1, "evidence": evidence}
			}
			before := wtCount(t, database)
			// 整条感知数据都读不到。
			hidden := session.call("upsert_activity", activity("o:obs-secret"))
			session.expectRejected(hidden, "evidence_not_found")
			absent := session.call("upsert_activity", activity("o:no-such-observation"))
			if a, b := strings.ReplaceAll(hidden.Text, "obs-secret", "X"), strings.ReplaceAll(absent.Text, "no-such-observation", "X"); a != b {
				t.Errorf("hidden = %s\nabsent = %s", a, b)
			}
			// 感知数据读得到，但这个内容块是 L4。
			session.expectRejected(session.call("upsert_activity", activity("o:obs-mixed", wtBlockRef(blocks[1]))), "evidence_unverified")
			// 整条引用也不行：里面有它读不到的内容。
			session.expectRejected(session.call("upsert_activity", activity("o:obs-mixed")), "evidence_partially_hidden")
			if after := wtCount(t, database); after != before {
				t.Errorf("counts = %+v, want %+v", after, before)
			}

			visible := session.call("upsert_activity", activity("o:obs-mixed", wtBlockRef(blocks[0])))
			session.expectAccepted(visible)
			if record := wtActivity(t, database, wtActivityID(t, visible)); !wtLevelIs(record.PrivacyLevel, domain.Personal) {
				t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
			}
		})
	}
}

// 内容块在这次运行里确认过位置之后被用户调成 L4：下一次引用时会被发现。
// Swift: AccessAndPrivacyTests.swift:evidenceIsRecheckedAtEveryWrite
func TestAccessAndPrivacy_evidenceIsRecheckedAtEveryWrite(t *testing.T) {
	database, blocks := wtWriteAccessSeed(t)
	session := wtNewSession(t, database)
	activity := func(start float64, evidence ...string) map[string]any {
		return map[string]any{"start": wtTime(start), "end": wtTime(start + 10), "title": "整理评审会议纪要", "privacy_level": 1, "evidence": evidence}
	}
	session.expectAccepted(session.call("upsert_activity", activity(5, "o:obs-mixed", wtBlockRef(blocks[0]))))
	wtSetBlockPrivacy(t, database, []int64{blocks[0]}, domain.CloudProhibited, domain.BasisUser)
	session.expectRejected(session.call("upsert_activity", activity(40, wtBlockRef(blocks[0]))), "evidence_not_found")
}

// 存储层的写入接口不带访问主体：引擎读不到的记忆与活动（L4）不能被修改。
// Swift: AccessAndPrivacyTests.swift:theEngineCannotModifyWhatItCannotRead
func TestAccessAndPrivacy_theEngineCannotModifyWhatItCannotRead(t *testing.T) {
	for _, cloud := range []bool{false, true} {
		t.Run(fmt.Sprintf("cloud=%v", cloud), func(t *testing.T) {
			database, blocks := wtWriteAccessSeed(t)
			prohibited := wtFixed(domain.CloudProhibited, domain.BasisUser)
			hidden := wtCreateMemory(t, database, store.MemoryWrite{
				Category: "work", Section: wtSection("Amai"), Text: "一条 L4 的记忆", Privacy: prohibited,
			}, domain.AuthorUser())
			other := wtCreateMemory(t, database, store.MemoryWrite{
				Category: "work", Section: wtSection("Amai"), Text: "一条 L1 的记忆", Privacy: wtFixed(domain.Personal, domain.BasisRule("test")),
			}, domain.AuthorImporter())
			hiddenActivity := wtUpsertActivity(t, database, store.ActivityWrite{
				Day: "2026-10-19", Start: wtAt(40), End: wtAt(50), Title: "一条 L4 的活动", Summary: "", Category: "work", Privacy: prohibited,
			}, nil, domain.AuthorUser())
			session := wtNewSession(t, database, wtCloudOptions(cloud)...)
			evidence := []string{"o:obs-mixed", wtBlockRef(blocks[0])}

			session.expectRejected(session.call("update_memory", map[string]any{"id": hidden, "privacy_level": 1, "text": "改写读不到的记忆", "evidence": evidence}), "not_found")
			session.expectRejected(session.call("retire_memory", map[string]any{"id": hidden, "evidence": evidence}), "not_found")
			session.expectRejected(session.call("merge_memories", map[string]any{"keep": other, "merge": []string{hidden}}), "not_found")
			session.expectRejected(session.call("merge_memories", map[string]any{"keep": hidden, "merge": []string{other}}), "not_found")
			session.expectRejected(session.call("upsert_activity", map[string]any{
				"id": hiddenActivity, "start": wtTime(40), "end": wtTime(50), "title": "改写读不到的活动", "privacy_level": 1,
			}), "not_found")
			if got := wtMemory(t, database, hidden).Text; got != "一条 L4 的记忆" {
				t.Errorf("hidden memory = %s", got)
			}
			if got := wtActivity(t, database, hiddenActivity).Title; got != "一条 L4 的活动" {
				t.Errorf("hidden activity = %s", got)
			}
			if got := wtCount(t, database).memories; got != 2 {
				t.Errorf("memories = %d", got)
			}

			// 读得到的证据：照常写入，任何分区都可以。
			session.expectAccepted(session.call("create_memory", map[string]any{
				"category": "goals", "section": "计划", "text": "评审会议纪要定稿后进入第二阶段", "privacy_level": 1, "evidence": evidence,
			}))
		})
	}
}

// MARK: 隐私等级（PrivacyLevelTests）

func wtPrivacyLevelSeed(t *testing.T) (*store.Store, []int64) {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-levels", []wtLine{
		{"发布说明 第一版", wtL0}, {"项目排期 十二月上线", wtL1}, {"体检报告 预约", wtL2}, {"刚入库还没有等级的一行", nil},
	}, wtTitle("notes"), wtAppLevel(nil), wtTitleLevel(nil))
	return database, wtBlocks(t, database, "obs-levels")
}

func wtLevelActivity(level any, block int64, start float64) map[string]any {
	return map[string]any{
		"start": wtTime(start), "end": wtTime(start + 10), "title": "整理项目资料",
		"privacy_level": level, "evidence": []string{"o:obs-levels", wtBlockRef(block)},
	}
}

// 模型声明的等级生效；证据还没有等级时同样生效（未分类的证据不参与派生数据的等级）。
// Swift: AccessAndPrivacyTests.swift:theDeclaredLevelTakesEffect
func TestAccessAndPrivacy_theDeclaredLevelTakesEffect(t *testing.T) {
	for _, cloud := range []bool{false, true} {
		t.Run(fmt.Sprintf("cloud=%v", cloud), func(t *testing.T) {
			database, blocks := wtPrivacyLevelSeed(t)
			session := wtNewSession(t, database, wtCloudOptions(cloud)...)
			onUnclassified := session.call("upsert_activity", wtLevelActivity(2, blocks[3], 70))
			session.expectAccepted(onUnclassified)
			if record := wtActivity(t, database, wtActivityID(t, onUnclassified)); !wtLevelIs(record.PrivacyLevel, domain.Sensitive) {
				t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
			}
			for index, level := range []int{0, 1, 2} {
				result := session.call("upsert_activity", wtLevelActivity(level, blocks[0], float64(5+index*20)))
				session.expectAccepted(result)
				if want := "等级 L" + strconv.Itoa(level) + "。"; !wtContains(result.Text, want) {
					t.Errorf("result = %s, want %s", result.Text, want)
				}
				record := wtActivity(t, database, wtActivityID(t, result))
				if record.PrivacyLevel == nil || int(*record.PrivacyLevel) != level || record.PrivacyBasis == nil || *record.PrivacyBasis != domain.BasisInherited {
					t.Errorf("privacy = %s / %v", wtLevelText(record.PrivacyLevel), record.PrivacyBasis)
				}
			}
			memory := session.call("create_memory", map[string]any{
				"category": "work", "section": "Amai", "text": "第一版发布说明已经写好", "privacy_level": 2, "evidence": []string{wtBlockRef(blocks[0])},
			})
			session.expectAccepted(memory)
			if record := wtMemory(t, database, wtMemoryID(t, memory)); !wtLevelIs(record.PrivacyLevel, domain.Sensitive) {
				t.Errorf("memory level = %s", wtLevelText(record.PrivacyLevel))
			}
		})
	}
}

// 引用了已经分级为更高等级的证据：等级被抬高，并把实际生效的等级告诉模型。
// Swift: AccessAndPrivacyTests.swift:higherEvidenceRaisesTheLevel
func TestAccessAndPrivacy_higherEvidenceRaisesTheLevel(t *testing.T) {
	database, blocks := wtPrivacyLevelSeed(t)
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtLevelActivity(0, blocks[2], 5))
	session.expectAccepted(result)
	if !wtContains(result.Text, "实际生效的等级是 L2") || !wtContains(result.Text, "L0") {
		t.Errorf("result = %s", result.Text)
	}
	if record := wtActivity(t, database, wtActivityID(t, result)); !wtLevelIs(record.PrivacyLevel, domain.Sensitive) {
		t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
	}

	memory := session.call("create_memory", map[string]any{
		"category": "work", "section": "Amai", "text": "项目计划在十二月上线", "privacy_level": 0, "evidence": []string{wtBlockRef(blocks[1])},
	})
	if !wtContains(memory.Text, "实际生效的等级是 L1") {
		t.Errorf("memory = %s", memory.Text)
	}
	if record := wtMemory(t, database, wtMemoryID(t, memory)); !wtLevelIs(record.PrivacyLevel, domain.Personal) {
		t.Errorf("memory level = %s", wtLevelText(record.PrivacyLevel))
	}
}

// 等级只能在 0–3 里声明，不能不给，也没有别的途径指定等级、依据或写入者。
// Swift: AccessAndPrivacyTests.swift:theLevelCannotBeOmittedForgedOrSetAnyOtherWay
func TestAccessAndPrivacy_theLevelCannotBeOmittedForgedOrSetAnyOtherWay(t *testing.T) {
	database, blocks := wtPrivacyLevelSeed(t)
	session := wtNewSession(t, database)
	arguments := wtLevelActivity(1, blocks[0], 5)
	// nil 对应 Swift 的 NSNull()：序列化为 null。
	for _, bad := range []any{4, -1, 99, "1", 1.5, nil} {
		arguments["privacy_level"] = bad
		if got := session.call("upsert_activity", arguments); got.Outcome != toolloop.OutcomeInvalidArguments {
			t.Errorf("privacy_level %v: outcome = %v: %s", bad, got.Outcome, got.Text)
		}
	}
	delete(arguments, "privacy_level")
	if got := session.call("upsert_activity", arguments); got.Outcome != toolloop.OutcomeInvalidArguments {
		t.Errorf("no privacy_level: outcome = %v: %s", got.Outcome, got.Text)
	}
	for _, field := range []string{"privacy_basis", "origin", "author", "principal", "user_edited_at", "confirmed"} {
		forged := wtLevelActivity(1, blocks[0], 5)
		forged[field] = "user"
		if got := session.call("upsert_activity", forged); got.Outcome != toolloop.OutcomeInvalidArguments {
			t.Errorf("activity %s: outcome = %v: %s", field, got.Outcome, got.Text)
		}
		if got := session.call("create_memory", map[string]any{
			"category": "work", "section": "Amai", "text": "第一版发布说明已经写好", "privacy_level": 1, "evidence": []string{"o:obs-levels"}, field: "user",
		}); got.Outcome != toolloop.OutcomeInvalidArguments {
			t.Errorf("memory %s: outcome = %v: %s", field, got.Outcome, got.Text)
		}
	}
	if counts := wtCount(t, database); counts.activities != 0 || counts.memories != 0 {
		t.Errorf("counts = %+v", counts)
	}
	// 绕过参数定义直接调用 Writer：同样被拒绝（L4 不由模型声明）。
	start, end, category := wtAt(5), wtAt(15), "work"
	direct, err := session.writer.UpsertActivity(wtCtx, ActivityDraft{
		Start: &start, End: &end, Title: "整理项目资料", Category: &category, PrivacyLevel: 4,
		Evidence: []string{"o:obs-levels", wtBlockRef(blocks[0])},
	}, session.principal())
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	if direct.Rejection == nil {
		t.Fatalf("level 4 was accepted")
	}
	if direct.Rejection.Code != "invalid_privacy_level" {
		t.Errorf("code = %s", direct.Rejection.Code)
	}
}

// 写入之后提醒模型给还没有等级的证据定级。
// Swift: AccessAndPrivacyTests.swift:unclassifiedEvidenceIsPointedOut
func TestAccessAndPrivacy_unclassifiedEvidenceIsPointedOut(t *testing.T) {
	database, blocks := wtPrivacyLevelSeed(t)
	session := wtNewSession(t, database)
	result := session.call("upsert_activity", wtLevelActivity(1, blocks[3], 5))
	session.expectAccepted(result)
	if !wtContains(result.Text, wtBlockRef(blocks[3])) || !wtContains(result.Text, "classify_content") {
		t.Errorf("result = %s", result.Text)
	}
	// 证据定级之后，这条活动的等级 = max(声明的等级, 证据的等级)。
	session.expectAccepted(session.call("classify_content", map[string]any{"items": []any{map[string]any{"ref": wtBlockRef(blocks[3]), "level": 0}}}))
	if record := wtActivity(t, database, wtActivityID(t, result)); !wtLevelIs(record.PrivacyLevel, domain.Personal) {
		t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
	}
}

// MARK: 定级（ClassifyContentTests）

func wtClassifySeed(t *testing.T) (*store.Store, []int64) {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-new", []wtLine{
		{"周会纪要 十月第三周", nil}, {"工资条 实发一万二", nil}, {"用户自己定过等级的一行", nil}, {"不发给云端的一行", wtL4},
	}, wtTitle("周会纪要.md"), wtAppLevel(nil), wtTitleLevel(nil))
	return database, wtBlocks(t, database, "obs-new")
}

func wtItem(ref string, level int) map[string]any { return map[string]any{"ref": ref, "level": level} }

func wtItems(items ...map[string]any) map[string]any {
	list := make([]any, len(items))
	for i, item := range items {
		list[i] = item
	}
	return map[string]any{"items": list}
}

// Swift: AccessAndPrivacyTests.swift:writesLevelsBackToBlocksAndWindowMetadata
func TestAccessAndPrivacy_writesLevelsBackToBlocksAndWindowMetadata(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	session := wtNewSession(t, database)
	result := session.call("classify_content", wtItems(
		wtItem("o:obs-new", 1), wtItem(wtBlockRef(blocks[0]), 1), wtItem("["+wtBlockRef(blocks[1])+"]", 2),
	))
	session.expectAccepted(result)
	if !wtContains(result.Text, "2 个内容块") || !wtContains(result.Text, "1 条感知数据") {
		t.Errorf("result = %s", result.Text)
	}
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Personal) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
	if got := wtBlock(t, database, "obs-new", blocks[1]); !wtLevelIs(got.PrivacyLevel, domain.Sensitive) {
		t.Errorf("block 1 = %s", wtLevelText(got.PrivacyLevel))
	}
	// 依据里带着模型的标识，之后可以按模型重新分级。
	if got := wtBlock(t, database, "obs-new", blocks[0]); got.PrivacyBasis == nil || *got.PrivacyBasis != domain.BasisModel("scripted") {
		t.Errorf("block 0 basis = %v", got.PrivacyBasis)
	}
	// 没有点到的内容块保持未分级。
	if got := wtBlock(t, database, "obs-new", blocks[2]); !wtLevelNil(got.PrivacyLevel) {
		t.Errorf("block 2 = %s", wtLevelText(got.PrivacyLevel))
	}
	detail := wtObservationDetail(t, database, "obs-new")
	if !wtLevelIs(detail.AppPrivacyLevel, domain.Personal) || !wtLevelIs(detail.TitlePrivacyLevel, domain.Personal) {
		t.Errorf("app / title = %s / %s", wtLevelText(detail.AppPrivacyLevel), wtLevelText(detail.TitlePrivacyLevel))
	}
	session.expectAudit(wtWrite("classification", "", "classify", true, ""))
}

// 用户设定过的等级不被覆盖，并告诉模型有几项保持原样。
// Swift: AccessAndPrivacyTests.swift:userChoicesArePreserved
func TestAccessAndPrivacy_userChoicesArePreserved(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	wtSetBlockPrivacy(t, database, []int64{blocks[2]}, domain.Sensitive, domain.BasisUser)
	if _, err := database.SetContextPrivacy(wtCtx, "obs-new", store.ContextTitle, wtL2, domain.BasisUser, store.PrivacyWriteOptions{}); err != nil {
		t.Fatalf("set context privacy: %v", err)
	}
	session := wtNewSession(t, database)
	result := session.call("classify_content", wtItems(
		wtItem("o:obs-new", 0), wtItem(wtBlockRef(blocks[2]), 0), wtItem(wtBlockRef(blocks[0]), 0),
	))
	session.expectAccepted(result)
	if !wtContains(result.Text, "2 项保持原样") {
		t.Errorf("result = %s", result.Text)
	}
	kept := wtBlock(t, database, "obs-new", blocks[2])
	if !wtLevelIs(kept.PrivacyLevel, domain.Sensitive) || kept.PrivacyBasis == nil || *kept.PrivacyBasis != domain.BasisUser {
		t.Errorf("block 2 = %s / %v", wtLevelText(kept.PrivacyLevel), kept.PrivacyBasis)
	}
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Shareable) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
	detail := wtObservationDetail(t, database, "obs-new")
	if !wtLevelIs(detail.TitlePrivacyLevel, domain.Sensitive) || !wtLevelIs(detail.AppPrivacyLevel, domain.Shareable) {
		t.Errorf("app / title = %s / %s", wtLevelText(detail.AppPrivacyLevel), wtLevelText(detail.TitlePrivacyLevel))
	}
}

// 只能给这次运行的主体读得到的内容定级。
// Swift: AccessAndPrivacyTests.swift:onlyReadableContentCanBeClassified
func TestAccessAndPrivacy_onlyReadableContentCanBeClassified(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	session := wtNewSession(t, database)
	// 没有确认过位置的内容块。
	session.expectRejected(session.call("classify_content", wtItems(wtItem(wtBlockRef(blocks[0]), 1))), "evidence_unverified")
	// 读不到的内容块（L4）与不存在的感知数据：个别条目失败，其余照常生效，并逐条说明。
	mixed := session.call("classify_content", wtItems(
		wtItem("o:obs-new", 1), wtItem(wtBlockRef(blocks[3]), 0), wtItem("o:no-such", 1), wtItem(wtBlockRef(blocks[0]), 1),
	))
	session.expectAccepted(mixed)
	if !wtContains(mixed.Text, "没有处理的") || !wtContains(mixed.Text, wtBlockRef(blocks[3])) || !wtContains(mixed.Text, "o:no-such") {
		t.Errorf("mixed = %s", mixed.Text)
	}
	if got := wtBlock(t, database, "obs-new", blocks[3]); !wtLevelIs(got.PrivacyLevel, domain.CloudProhibited) {
		t.Errorf("block 3 = %s", wtLevelText(got.PrivacyLevel))
	}
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Personal) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
	// 全部读不到：整次调用被拒绝。
	session.expectRejected(session.call("classify_content", wtItems(wtItem("o:no-such", 1))), "evidence_not_found")

	// 还没有被用户选定的云端模型：什么都不能定级。
	unselected := wtNewSession(t, database, wtCloud(), wtUnauthorized())
	refused := unselected.call("classify_content", wtItems(wtItem("o:obs-new", 0), wtItem(wtBlockRef(blocks[2]), 0)))
	if refused.Outcome != toolloop.OutcomeToolError {
		t.Errorf("refused = %v: %s", refused.Outcome, refused.Text)
	}
	if got := wtBlock(t, database, "obs-new", blocks[2]); !wtLevelNil(got.PrivacyLevel) {
		t.Errorf("block 2 = %s", wtLevelText(got.PrivacyLevel))
	}
}

// 模型只能首次定级与调高，不能调低（2026-11-27 确认）：调低只能由用户操作。
// Swift: AccessAndPrivacyTests.swift:theModelCannotLowerALevel
func TestAccessAndPrivacy_theModelCannotLowerALevel(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	session := wtNewSession(t, database)
	session.call("get_observation", map[string]any{"id": "obs-new"})
	session.expectAccepted(session.call("classify_content", wtItems(wtItem(wtBlockRef(blocks[0]), 2), wtItem("o:obs-new", 2))))
	// 第二次（同一个或另一个模型）给出更低的等级：保持原样，并告诉模型。
	lower := session.call("classify_content", wtItems(wtItem(wtBlockRef(blocks[0]), 0), wtItem("o:obs-new", 1)))
	session.expectAccepted(lower)
	if !wtContains(lower.Text, "项保持原样") || !wtContains(lower.Text, "调低由用户操作") {
		t.Errorf("lower = %s", lower.Text)
	}
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Sensitive) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
	detail := wtObservationDetail(t, database, "obs-new")
	if !wtLevelIs(detail.AppPrivacyLevel, domain.Sensitive) || !wtLevelIs(detail.TitlePrivacyLevel, domain.Sensitive) {
		t.Errorf("app / title = %s / %s", wtLevelText(detail.AppPrivacyLevel), wtLevelText(detail.TitlePrivacyLevel))
	}
	// 同样的等级也不改写（依据保持第一次的）；更高的等级照常生效。
	session.expectAccepted(session.call("classify_content", wtItems(wtItem(wtBlockRef(blocks[0]), 3))))
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Restricted) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
	// 用户可以调低。
	wtSetBlockPrivacy(t, database, []int64{blocks[0]}, domain.Shareable, domain.BasisUser)
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelIs(got.PrivacyLevel, domain.Shareable) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
}

// Swift: AccessAndPrivacyTests.swift:malformedItemsRejectTheWholeCall
func TestAccessAndPrivacy_malformedItemsRejectTheWholeCall(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	session := wtNewSession(t, database)
	valid := wtItem("o:obs-new", 1)
	tooMany := make([]map[string]any, 51)
	for i := range tooMany {
		tooMany[i] = valid
	}
	// 等级不在 0–3、条数超限、缺字段：参数校验时就被拒绝。
	for index, items := range [][]map[string]any{
		{wtItem("o:obs-new", 4)}, {{"ref": "o:obs-new"}}, {}, tooMany,
	} {
		if got := session.call("classify_content", wtItems(items...)); got.Outcome != toolloop.OutcomeInvalidArguments {
			t.Errorf("case %d: outcome = %v: %s", index, got.Outcome, got.Text)
		}
	}
	session.expectRejected(session.call("classify_content", wtItems(valid, wtItem("b:1; DROP TABLE block", 1))), "invalid_evidence_ref")
	session.expectRejected(session.call("classify_content", wtItems(valid, wtItem("a:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071", 1))), "evidence_kind_not_allowed")
	// 整次调用被拒绝时，合格的那一项也没有生效。
	if detail := wtObservationDetail(t, database, "obs-new"); !wtLevelNil(detail.AppPrivacyLevel) {
		t.Errorf("app level = %s", wtLevelText(detail.AppPrivacyLevel))
	}
	if got := wtBlock(t, database, "obs-new", blocks[0]); !wtLevelNil(got.PrivacyLevel) {
		t.Errorf("block 0 = %s", wtLevelText(got.PrivacyLevel))
	}
}

// 给证据定级之后，引用它的活动与记忆的等级随之升高。
// Swift: AccessAndPrivacyTests.swift:classificationPropagatesToDerivedData
func TestAccessAndPrivacy_classificationPropagatesToDerivedData(t *testing.T) {
	database, blocks := wtClassifySeed(t)
	wtSetBlockPrivacy(t, database, []int64{blocks[0]}, domain.Shareable, domain.BasisAuto("test"))
	session := wtNewSession(t, database)
	activity := wtActivityID(t, session.call("upsert_activity", map[string]any{
		"start": wtTime(5), "end": wtTime(30), "title": "整理周会纪要", "privacy_level": 0,
		"evidence": []string{"o:obs-new", wtBlockRef(blocks[0])},
	}))
	if record := wtActivity(t, database, activity); !wtLevelIs(record.PrivacyLevel, domain.Shareable) {
		t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
	}
	session.expectAccepted(session.call("classify_content", wtItems(wtItem(wtBlockRef(blocks[0]), 2))))
	if record := wtActivity(t, database, activity); !wtLevelIs(record.PrivacyLevel, domain.Sensitive) {
		t.Errorf("level = %s", wtLevelText(record.PrivacyLevel))
	}
}
