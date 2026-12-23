package mcpserver

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 访问边界：隐私等级 × 授权上限 × 工具、分类授权之间、屏幕历史与派生数据之间。
// 全部经真实的 HTTP MCP 读取；内容用不会互相包含的标记词，泄露与误拦都看得出来。
//
// 权限限制的提示与不可区分见 disclosure_test.go。

var allTools = []string{"search_memory", "get_timeline", "get_memory", "search_observations", "get_observation", "get_evidence"}

var memoryCategories = []string{"general", "work", "goals", "social", "health", "finance"}

// levelCase 是一种隐私等级；level 为 nil 表示未分类。
type levelCase struct {
	name  string
	level *domain.PrivacyLevel
}

func levelCases() []levelCase {
	cases := []levelCase{{"none", nil}}
	for level := domain.Shareable; level <= domain.CloudProhibited; level++ {
		cases = append(cases, levelCase{fmt.Sprintf("lv%d", level), domain.Level(level)})
	}
	return cases
}

func (c levelCase) visibleAt(ceiling domain.PrivacyLevel) bool {
	return c.level != nil && *c.level <= ceiling
}

// word 是某一层某个等级的标记词，例如 obsword-lv2。
func (c levelCase) word(layer string) string { return layer + "word" + c.name + "x" }

// writeObservation 写一条感知数据；label 是应用名与窗口标题的等级。
func writeObservation(t *testing.T, s *store.Store, id string, offset time.Duration, label *domain.PrivacyLevel, blocks, ax []store.BlockWrite) {
	t.Helper()
	at := base.Add(offset)
	observation := store.ObservationWrite{
		ID: id, Scope: "display",
		Context: store.ContextWrite{
			AppName: store.Str("App " + id), BundleID: store.Str("test." + id), WindowTitle: store.Str("titleword" + id),
			AppPrivacy:   &domain.PrivacyVerdict{Level: label, Basis: domain.BasisAuto("test")},
			TitlePrivacy: &domain.PrivacyVerdict{Level: label, Basis: domain.BasisAuto("test")}, CloudCheck: "test",
		},
		Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
	}
	if ax != nil {
		observation.AXBlocks, observation.AXState = ax, "fresh"
	}
	_, err := s.Write(ctxBg, store.SealedBatch{Capture: store.CaptureWrite{
		ID: "cap-" + id, WallTime: at, MonoTime: uint64(offset.Seconds()) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{observation},
	}})
	noError(t, err)
}

func block(text string, level *domain.PrivacyLevel) store.BlockWrite {
	return store.BlockWrite{Text: text, Privacy: &domain.PrivacyVerdict{Level: level, Basis: domain.BasisAuto("test")}, CloudCheck: "test"}
}

func axNode(text string, level *domain.PrivacyLevel) store.BlockWrite {
	b := block(text, level)
	b.Kind = "ax_node"
	return b
}

func writeActivity(t *testing.T, s *store.Store, offset time.Duration, title, summary string, privacy store.DerivedPrivacy, links ...store.LinkWrite) string {
	t.Helper()
	confidence := 0.9
	outcome, err := s.UpsertActivity(ctxBg, store.ActivityWrite{
		Day: testDay, Start: base.Add(offset), End: base.Add(offset + 5*time.Minute),
		Title: title, Summary: summary, Category: "work", Confidence: &confidence, Privacy: privacy,
	}, links, domain.AuthorSystem("legacy:extraction"), base)
	noError(t, err)
	return outcome.ID
}

func writeMemory(t *testing.T, s *store.Store, category, text string, privacy store.DerivedPrivacy, links ...store.LinkWrite) string {
	t.Helper()
	created, err := s.CreateMemory(ctxBg, store.MemoryWrite{
		Category: category, Section: store.Str("Boundary"), Text: text, SourceDays: []string{testDay}, Privacy: privacy,
	}, links, domain.AuthorImporter(), base)
	noError(t, err)
	return created.ID
}

func declared(level domain.PrivacyLevel) store.DerivedPrivacy {
	return store.InheritedPrivacy(store.PrivacyFloor{Level: domain.Level(level)})
}

// ownerBlock 找出一条感知数据里含某段文字的内容块（用户本人的视角）。
func ownerBlock(t *testing.T, s *store.Store, observation, word string) int64 {
	t.Helper()
	detail, err := s.Observation(ctxBg, domain.Owner(), observation)
	noError(t, err)
	for _, b := range append(append([]store.ObservationBlock(nil), detail.Blocks...), detail.AXBlocks...) {
		if strings.Contains(b.Text, word) {
			return b.ID
		}
	}
	t.Fatalf("no block with %q", word)
	return 0
}

type evidenceItem struct{ Kind, ID, Role string }

func evidenceOf(t *testing.T, client *mcp.ClientSession, kind, id string) []evidenceItem {
	t.Helper()
	result := call(t, client, "get_evidence", map[string]any{"kind": kind, "id": id})
	if result.isError {
		t.Fatalf("get_evidence %s: %s", kind, result.text)
	}
	var parsed struct{ Evidence []evidenceItem }
	noError(t, json.Unmarshal([]byte(result.text), &parsed))
	return parsed.Evidence
}

func readable(t *testing.T, client *mcp.ClientSession, word string) bool {
	t.Helper()
	result := call(t, client, "search_memory", map[string]any{"query": word, "limit": 50})
	return !result.isError && strings.Contains(result.text, word)
}

// onBothSearchPaths 把同一组检查在 search_memory 的两条路径上各跑一遍：与助手共用的混合检索（正式运行时的路径，
// 每个客户端一份缓存索引），以及没有它时的关键词检索。
func onBothSearchPaths(t *testing.T, check func(t *testing.T, s *store.Store, options fixtureOptions)) {
	t.Run("recall", func(t *testing.T) {
		s := openTestStore(t)
		check(t, s, fixtureOptions{recall: newTestRecall(t, s).source})
	})
	t.Run("keywords", func(t *testing.T) { check(t, openTestStore(t), fixtureOptions{}) })
}

// 每个等级（含未分类）× 每个上限 × 每个工具：读得到的恰好是"已分类且不超过上限"的那些。
func TestBoundary_EveryLevelThroughEveryTool(t *testing.T) {
	onBothSearchPaths(t, everyLevelThroughEveryTool)
}

func everyLevelThroughEveryTool(t *testing.T, s *store.Store, options fixtureOptions) {
	ids := map[string][3]string{} // 等级 → 感知、活动、记忆的 id
	var mixed []store.BlockWrite
	for i, c := range levelCases() {
		offset := time.Duration(i) * 10 * time.Minute
		obs := "obs-" + c.name
		writeObservation(t, s, obs, offset, c.level, []store.BlockWrite{block(c.word("obs")+" shared", c.level)}, nil)
		mixed = append(mixed, block(c.word("mix")+" shared", c.level))
		unclassified := store.InheritedPrivacy(store.PrivacyFloor{})
		activity := writeActivity(t, s, offset, "Entry "+c.word("act"), "shared "+c.word("act"), unclassified)
		memory := writeMemory(t, s, "work", "shared "+c.word("mem"), unclassified)
		ids[c.name] = [3]string{obs, activity, memory}
		var note *domain.PrivacyVerdict
		if c.level != nil {
			noError(t, s.SetActivityPrivacy(ctxBg, activity, *c.level))
			noError(t, s.SetMemoryPrivacy(ctxBg, memory, *c.level))
			note = domain.Verdict(*c.level, domain.BasisUser)
		}
		must[string](t)(s.CreateNote(ctxBg, store.CategoryNotes("work"), c.word("note"), note, store.NoteAuthorUser, base))
		must[string](t)(s.CreateNote(ctxBg, store.DayNotes(testDay), c.word("daynote"), note, store.NoteAuthorUser, base))
	}
	writeObservation(t, s, "obs-mixed", 3*time.Hour, domain.Level(domain.Shareable), mixed, nil)
	judge(t, s, domain.TopicsOf("work"))
	f := newFixture(t, s, options)

	for ceiling := domain.Shareable; ceiling <= domain.MaxDelegated; ceiling++ {
		t.Run(fmt.Sprintf("ceiling-L%d", ceiling), func(t *testing.T) {
			name := fmt.Sprintf("agent-l%d", ceiling)
			for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
				f.grant(name, scope, ceiling)
			}
			client := f.client(name)
			search := call(t, client, "search_memory", map[string]any{"query": "shared", "limit": 50}).text
			timeline := call(t, client, "get_timeline", map[string]any{"date": testDay}).text
			memory := call(t, client, "get_memory", map[string]any{"category": "work"}).text
			mixedDetail := call(t, client, "get_observation", map[string]any{"id": "obs-mixed"}).text
			for _, c := range levelCases() {
				visible := c.visibleAt(ceiling)
				found := call(t, client, "search_observations", map[string]any{"query": c.word("obs")}).text
				direct := call(t, client, "get_observation", map[string]any{"id": ids[c.name][0]})
				check := func(where, text, word string) {
					t.Helper()
					expect(t, strings.Contains(text, word) == visible, "%s: %s visible=%v, want %v", where, word, !visible, visible)
				}
				check("search_memory/memory", search, c.word("mem"))
				check("search_memory/activity", search, c.word("act"))
				check("get_timeline/entry", timeline, c.word("act"))
				check("get_timeline/note", timeline, c.word("daynote"))
				check("get_memory/entry", memory, c.word("mem"))
				check("get_memory/note", memory, c.word("note"))
				check("search_observations", found, c.word("obs"))
				check("get_observation", direct.text, c.word("obs"))
				check("get_observation/title", direct.text, "titlewordobs-"+c.name)
				check("get_observation/mixed", mixedDetail, c.word("mix"))
				for kind, id := range map[string]string{"activity": ids[c.name][1], "memory": ids[c.name][2]} {
					result := call(t, client, "get_evidence", map[string]any{"kind": kind, "id": id})
					expect(t, result.isError != visible, "get_evidence %s %s: %s", kind, c.name, result.text)
				}
			}
		})
	}
}

// 六个记忆类别各自独立：只开放一个时，其余类别、活动记录与屏幕历史都读不到。
func TestBoundary_EachCategoryGrantIsIsolated(t *testing.T) {
	onBothSearchPaths(t, eachCategoryGrantIsIsolated)
}

func eachCategoryGrantIsIsolated(t *testing.T, s *store.Store, options fixtureOptions) {
	word := func(category string) string { return "catword" + category + "x" }
	ids := map[string]string{}
	for _, category := range memoryCategories {
		ids[category] = writeMemory(t, s, category, "shared "+word(category), fixed(domain.Shareable))
	}
	activity := writeActivity(t, s, 0, "Entry actwordx", "shared actwordx", fixed(domain.Shareable))
	writeObservation(t, s, "obs-1", 0, domain.Level(domain.Shareable), []store.BlockWrite{block("shared obswordx", domain.Level(domain.Shareable))}, nil)
	judge(t, s, 0)
	f := newFixture(t, s, options)

	for _, granted := range memoryCategories {
		t.Run(granted, func(t *testing.T) {
			f.grant("only-"+granted, domain.ScopeMemory(granted), domain.Sensitive)
			client := f.client("only-" + granted)
			search := call(t, client, "search_memory", map[string]any{"query": "shared", "limit": 50})
			expect(t, !search.isError, "search: %s", search.text)
			expectAbsent(t, "search_memory", search.text, "actwordx", "obswordx")
			for _, category := range memoryCategories {
				own := category == granted
				expect(t, strings.Contains(search.text, word(category)) == own, "search_memory: %s", category)
				read := call(t, client, "get_memory", map[string]any{"category": category})
				expect(t, read.isError != own && strings.Contains(read.text, word(category)) == own, "get_memory %s: %s", category, read.text)
				evidence := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": ids[category]})
				expect(t, evidence.isError != own, "get_evidence %s: %s", category, evidence.text)
			}
			for name, args := range map[string]map[string]any{
				"get_timeline": {"date": testDay}, "search_observations": {"query": "shared"}, "get_observation": {"id": "obs-1"},
				"get_evidence": {"kind": "activity", "id": activity},
			} {
				result := call(t, client, name, args)
				expect(t, result.isError, "%s without its grant: %s", name, result.text)
				expectAbsent(t, name, result.text, "actwordx", "obswordx")
			}
		})
	}
	// 反过来：只开放活动记录或屏幕历史时，长期记忆读不到。
	for scope, own := range map[domain.AccessScope]string{domain.ScopeActivity: "actwordx", domain.ScopeObservation: "obswordx"} {
		name := "only-" + strings.TrimSuffix(own, "wordx")
		f.grant(name, scope, domain.Sensitive)
		client := f.client(name)
		var all strings.Builder
		for _, tool := range allTools {
			args := map[string]map[string]any{
				"search_memory": {"query": "shared", "limit": 50}, "get_timeline": {"date": testDay}, "get_memory": {"category": "work"},
				"search_observations": {"query": "shared"}, "get_observation": {"id": "obs-1"}, "get_evidence": {"kind": "memory", "id": ids["work"]},
			}[tool]
			all.WriteString(call(t, client, tool, args).text)
		}
		expect(t, strings.Contains(all.String(), own), "%s did not get its own scope", name)
		expectAbsent(t, name, all.String(), "catword")
		for _, other := range []string{"actwordx", "obswordx"} {
			if other != own {
				expectAbsent(t, name, all.String(), other)
			}
		}
	}
}

// 派生数据随证据变高：引用整条感知数据时取其中最高的等级，只引用一个内容块时取那个块的等级，并逐级传给记忆。
func TestBoundary_DerivedDataInheritsFromItsEvidence(t *testing.T) {
	onBothSearchPaths(t, derivedDataInheritsFromItsEvidence)
}

func derivedDataInheritsFromItsEvidence(t *testing.T, s *store.Store, options fixtureOptions) {
	l1, l2 := domain.Level(domain.Personal), domain.Level(domain.Sensitive)
	writeObservation(t, s, "obs-1", 0, l1, []store.BlockWrite{block("plain linewordx", l1), block("secret linewordy", l2)}, nil)
	plain := ownerBlock(t, s, "obs-1", "linewordx")
	whole := writeActivity(t, s, 0, "Entry", "actwholex", declared(domain.Personal), store.KeyLink(store.ObservationTarget("obs-1")))
	part := writeActivity(t, s, 10*time.Minute, "Entry", "actpartx", declared(domain.Personal), store.KeyLink(store.BlockTarget(plain)))
	writeMemory(t, s, "work", "memwholex", declared(domain.Personal), store.KeyLink(store.ActivityTarget(whole)))
	partMemory := writeMemory(t, s, "work", "mempartx", declared(domain.Personal), store.KeyLink(store.ActivityTarget(part)))
	judge(t, s, domain.TopicsOf("work"))
	f := newFixture(t, s, options)
	for name, ceiling := range map[string]domain.PrivacyLevel{"l1": domain.Personal, "l2": domain.Sensitive} {
		for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
			f.grant(name, scope, ceiling)
		}
	}
	low, high := f.client("l1"), f.client("l2")
	for word, atL1 := range map[string]bool{"actwholex": false, "memwholex": false, "actpartx": true, "mempartx": true} {
		expect(t, readable(t, low, word) == atL1, "%s at L1, want %v", word, atL1)
		expect(t, readable(t, high, word), "%s at L2", word)
	}
	expect(t, len(evidenceOf(t, low, "memory", partMemory)) == 1, "evidence of the L1 chain")

	// 证据被调高到 L3：下一次调用起，整条链（块 → 活动 → 记忆）对两个客户端都不可见。
	must[int](t)(s.SetBlockPrivacy(ctxBg, []int64{plain}, domain.Level(domain.Restricted), domain.BasisUser, store.PrivacyWriteOptions{}))
	for _, client := range []*mcp.ClientSession{low, high} {
		for _, word := range []string{"actwholex", "memwholex", "actpartx", "mempartx"} {
			expect(t, !readable(t, client, word), "%s still readable after its evidence became L3", word)
		}
		expectAbsent(t, "get_observation", call(t, client, "get_observation", map[string]any{"id": "obs-1"}).text, "linewordx")
	}
}

// 派生数据自己可读、证据不可读时：只列出读得到的证据，读不到的既不给内容也不给 id。
func TestBoundary_EvidenceNeverPointsAtUnreadableItems(t *testing.T) {
	s := openTestStore(t)
	l1, l2 := domain.Level(domain.Personal), domain.Level(domain.Sensitive)
	writeObservation(t, s, "obs-low", 0, l1, []store.BlockWrite{block("low", l1)}, nil)
	writeObservation(t, s, "obs-high", time.Minute, l2, []store.BlockWrite{block("high", l2)}, nil)
	lowActivity := writeActivity(t, s, 0, "Entry", "low", fixed(domain.Personal), store.KeyLink(store.ObservationTarget("obs-low")))
	highActivity := writeActivity(t, s, 10*time.Minute, "Entry", "high", fixed(domain.Sensitive), store.KeyLink(store.ObservationTarget("obs-high")))
	memory := writeMemory(t, s, "work", "memx", fixed(domain.Personal),
		store.KeyLink(store.ActivityTarget(lowActivity)), store.KeyLink(store.ActivityTarget(highActivity)),
		store.KeyLink(store.ObservationTarget("obs-low")), store.KeyLink(store.ObservationTarget("obs-high")))
	judge(t, s, domain.TopicsOf("work"))
	f := newFixture(t, s, fixtureOptions{})
	f.grant("memory-only", domain.ScopeMemory("work"), domain.Personal)
	f.grant("both", domain.ScopeMemory("work"), domain.Personal)
	f.grant("both", domain.ScopeActivity, domain.Personal)
	f.grant("all", domain.ScopeMemory("work"), domain.Personal)
	f.grant("all", domain.ScopeActivity, domain.Personal)
	f.grant("all", domain.ScopeObservation, domain.Personal)
	for name, want := range map[string][]string{"memory-only": {}, "both": {lowActivity}, "all": {lowActivity, "obs-low"}} {
		items := evidenceOf(t, f.client(name), "memory", memory)
		got := map[string]bool{}
		for _, item := range items {
			got[item.ID] = true
		}
		expect(t, len(got) == len(want), "%s: evidence %v, want %v", name, items, want)
		for _, id := range want {
			expect(t, got[id], "%s: missing %s in %v", name, id, items)
		}
	}
}

const missingID = "00000000-0000-0000-0000-000000000000"

// 在已授权的范围里，等级不够与不存在的回答完全相同：不能用 id 试探出某一项存在。
func TestBoundary_HiddenByLevelAndMissingLookTheSame(t *testing.T) {
	s := openTestStore(t)
	l3 := domain.Level(domain.Restricted)
	writeObservation(t, s, "obs-hidden", 0, l3, []store.BlockWrite{block("hiddenwordx", l3)}, nil)
	activity := writeActivity(t, s, 0, "Entry", "hiddenwordx", declared(domain.Restricted))
	memory := writeMemory(t, s, "work", "hiddenwordx", declared(domain.Restricted))
	f := newFixture(t, s, fixtureOptions{})
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Sensitive)
	}
	client := f.client("agent")
	for kind, id := range map[string]string{"activity": activity, "memory": memory} {
		hidden := call(t, client, "get_evidence", map[string]any{"kind": kind, "id": id})
		absent := call(t, client, "get_evidence", map[string]any{"kind": kind, "id": missingID})
		expect(t, hidden.isError && hidden == absent, "%s: hidden %q, missing %q", kind, hidden.text, absent.text)
	}
	hidden := call(t, client, "get_observation", map[string]any{"id": "obs-hidden"})
	absent := call(t, client, "get_observation", map[string]any{"id": missingID})
	expect(t, hidden.isError && hidden == absent, "observation: hidden %q, missing %q", hidden.text, absent.text)
}

// 类别授权跟着内容走（ADR-0024 决定一）：没有开放健康的客户端，在活动记录与屏幕历史里也读不到健康信息；
// 同一条活动里只说工作的句子仍然读得到，隐藏的那句既不出现，也不能用来检索到这条活动。
func TestBoundary_CategoryGrantFollowsTheContent(t *testing.T) {
	onBothSearchPaths(t, categoryGrantFollowsTheContent)
}

func categoryGrantFollowsTheContent(t *testing.T, s *store.Store, options fixtureOptions) {
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-1", 0, l1, []store.BlockWrite{block("clinic visit obswordx", l1), block("release plan workwordx", l1)}, nil)
	health := writeActivity(t, s, 0, "Clinic", "clinic visit actwordx", fixed(domain.Personal))
	mixed := writeActivity(t, s, 10*time.Minute, "Release plan", "Wrote the release plan mixworkx. Then booked the clinic mixhealthx.", fixed(domain.Personal))
	writeMemory(t, s, "health", "clinic visit memwordx", fixed(domain.Personal))
	options.classifier = privacy.NewService(s, privacy.StoreDerived(s), func(context.Context) privacy.Availability {
		return privacy.Available(wordTopics{}, "").WithTopics(wordTopics{})
	}, privacy.DefaultServiceOptions())
	f := newFixture(t, s, options)
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("no-health", scope, domain.Personal)
		f.grant("with-health", scope, domain.Personal)
	}
	f.grant("with-health", domain.ScopeMemory("health"), domain.Personal)
	client := f.client("no-health")
	// 第一次检索就用隐藏的那句里的词：判定之前索引里有整条文字，也不能因此命中。
	hidden := call(t, client, "search_memory", map[string]any{"query": "mixhealthx", "limit": 50})
	expect(t, hidden == call(t, client, "search_memory", map[string]any{"query": "nosuchwordx", "limit": 50}), "searching for a hidden sentence: %s", hidden.text)
	search := call(t, client, "search_memory", map[string]any{"query": "release plan", "limit": 50}).text
	expect(t, strings.Contains(search, "mixworkx"), "the sentence about work: %s", search)
	expectAbsent(t, "search_memory", search, "memwordx", "actwordx", "mixhealthx", "Clinic")
	timeline := call(t, client, "get_timeline", map[string]any{"date": testDay}).text
	expect(t, strings.Contains(timeline, "mixworkx"), "the sentence about work: %s", timeline)
	expectAbsent(t, "get_timeline", timeline, "actwordx", "mixhealthx", "Clinic")
	screen := call(t, client, "get_observation", map[string]any{"id": "obs-1"}).text
	expect(t, strings.Contains(screen, "workwordx"), "the line about work: %s", screen)
	expectAbsent(t, "get_observation", screen, "obswordx")
	expectAbsent(t, "search_observations", call(t, client, "search_observations", map[string]any{"query": "clinic"}).text, "obswordx", "obs-1")
	refused := call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": health})
	expect(t, refused.isError && refused == call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": missingID}), "evidence: %s", refused.text)
	expect(t, !call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": mixed}).isError, "evidence of the partly readable activity")

	full := f.client("with-health")
	timeline = call(t, full, "get_timeline", map[string]any{"date": testDay}).text
	for _, word := range []string{"actwordx", "mixworkx", "mixhealthx"} {
		expect(t, strings.Contains(timeline, word), "%s with both categories: %s", word, timeline)
	}
	expect(t, strings.Contains(call(t, full, "search_observations", map[string]any{"query": "clinic"}).text, "obswordx"), "screen history with health")

	// 收窄授权之后立即生效：缓存索引里还有整条文字，不能再用隐藏的那句检索到。
	expect(t, readable(t, full, "mixhealthx"), "before narrowing")
	noError(t, s.RemoveGrant(ctxBg, domain.External("mcp:with-health"), domain.ScopeMemory("health")))
	expect(t, call(t, full, "search_memory", map[string]any{"query": "mixhealthx", "limit": 50}).text ==
		call(t, full, "search_memory", map[string]any{"query": "nosuchwordx", "limit": 50}).text, "after narrowing")
}

// wordTopics 是按词判断的假分类器：全部 L1；说到 clinic 的是健康，其余是工作。
type wordTopics struct{}

func (wordTopics) Identifier() string { return "test:words" }

func (wordTopics) Classify(_ context.Context, batch privacy.Batch) (privacy.Result, error) {
	result := privacy.Result{Levels: map[privacy.Target]domain.PrivacyLevel{}, Topics: map[privacy.Target]domain.Topics{}}
	topicsOf := func(text string) domain.Topics {
		if strings.Contains(strings.ToLower(text), "clinic") {
			return domain.TopicsOf("health")
		}
		return domain.TopicsOf("work")
	}
	for _, window := range batch.Windows {
		result.Topics[privacy.AppTarget(window.ContextID)] = 0
		if window.WindowTitle != nil {
			result.Topics[privacy.TitleTarget(window.ContextID)] = topicsOf(*window.WindowTitle)
		}
		for _, b := range window.Blocks {
			result.Topics[privacy.BlockTarget(b.ID)] = topicsOf(b.Text)
		}
	}
	for target := range batch.Targets() {
		result.Levels[target] = domain.Personal
	}
	return result, nil
}

// 同一条消息的 OCR 与 AX 文字是同一信息，等级取高的那份：低的那份不能绕过它读到（ADR-0024 决定二）。
// 同屏互不相关的一行不受影响。
func TestBoundary_OCRAndAXCopiesShareTheHighestLevel(t *testing.T) {
	for _, copies := range [][2]domain.PrivacyLevel{{domain.Personal, domain.Sensitive}, {domain.Sensitive, domain.Personal}} {
		s := openTestStore(t)
		l1 := domain.Level(domain.Personal)
		writeObservation(t, s, "obs-1", 0, l1,
			[]store.BlockWrite{block("release moves to friday", domain.Level(copies[0])), block("lunch menu publicwordx", l1)},
			[]store.BlockWrite{axNode("release moves to friday", domain.Level(copies[1]))})
		f := newFixture(t, s, fixtureOptions{})
		f.open("agent", domain.ScopeObservation, domain.Personal)
		client := f.client("agent")
		detail := call(t, client, "get_observation", map[string]any{"id": "obs-1"}).text
		expectAbsent(t, "get_observation", detail, "release moves to friday")
		expect(t, strings.Contains(detail, "publicwordx"), "the unrelated line: %s", detail)
		expectAbsent(t, "search_observations", call(t, client, "search_observations", map[string]any{"query": "publicwordx"}).text, "release moves")
		expectAbsent(t, "search by the hidden text", call(t, client, "search_observations", map[string]any{"query": "friday"}).text, "obs-1")
	}
}
