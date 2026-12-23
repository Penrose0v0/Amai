package mcpserver

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 权限限制的提示（ADR-0024）：返回里没有任何东西随"有没有内容被略去"变化。
// 判断的办法是比较：同一个客户端、同一组调用，隐藏内容存在与不存在时，返回逐字节相同。

// probes 是六个工具的一组调用；args 里的标识都指向可见的条目，或不存在的条目。
func probes(activity, memory string) []struct {
	name string
	args map[string]any
} {
	return []struct {
		name string
		args map[string]any
	}{
		{"search_memory", map[string]any{"query": "shared", "limit": 50}},
		{"search_memory", map[string]any{"query": "closedwordx"}},
		{"get_timeline", map[string]any{"date": testDay}},
		{"get_timeline", map[string]any{"date": "2026-10-18"}},
		{"get_memory", map[string]any{"category": "work"}},
		{"get_memory", map[string]any{"category": "work", "topic": "Hidden"}},
		{"get_memory", map[string]any{"category": "goals"}},
		{"get_memory", map[string]any{"category": "health"}},
		{"search_observations", map[string]any{}},
		{"search_observations", map[string]any{"query": "shared"}},
		{"search_observations", map[string]any{"query": "closedwordx"}},
		{"search_observations", map[string]any{"app": "obs-closed"}},
		{"get_observation", map[string]any{"id": "obs-open"}},
		{"get_observation", map[string]any{"id": "obs-closed"}},
		{"get_evidence", map[string]any{"kind": "memory", "id": memory}},
		{"get_evidence", map[string]any{"kind": "activity", "id": activity}},
		{"get_evidence", map[string]any{"kind": "memory", "id": missingID}},
	}
}

func runProbes(t *testing.T, client *mcp.ClientSession, activity, memory string) map[string]toolResult {
	t.Helper()
	out := map[string]toolResult{}
	for _, probe := range probes(activity, memory) {
		out[probe.name+jsonString(probe.args)] = call(t, client, probe.name, probe.args)
	}
	return out
}

func compareProbes(t *testing.T, stage string, before, after map[string]toolResult) {
	t.Helper()
	for name, want := range before {
		expect(t, after[name] == want, "%s: %s changed\n before: %s\n after: %s", stage, name, want.text, after[name].text)
	}
}

// 写入等级太高、未分类、或属于没有授权的类别的记忆、活动、笔记与整条感知数据，六个工具的返回都不变。
func TestDisclosure_HiddenItemsLeaveEveryResponseUnchanged(t *testing.T) {
	onBothSearchPaths(t, hiddenItemsLeaveEveryResponseUnchanged)
}

func hiddenItemsLeaveEveryResponseUnchanged(t *testing.T, s *store.Store, options fixtureOptions) {
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-open", 0, l1, []store.BlockWrite{block("shared openline", l1)}, nil)
	activity := writeActivity(t, s, 0, "Entry", "shared openact", fixed(domain.Personal), store.KeyLink(store.ObservationTarget("obs-open")))
	memory := writeMemory(t, s, "work", "shared openmem", fixed(domain.Personal), store.KeyLink(store.ActivityTarget(activity)))
	judge(t, s, domain.TopicsOf("work"))
	f := newFixture(t, s, options)
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeMemory("goals"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Personal)
	}
	client := f.client("agent")
	before := runProbes(t, client, activity, memory)
	for name, result := range before {
		if strings.Contains(name, "openline") || strings.HasPrefix(name, `get_observation{"id":"obs-open"`) {
			expect(t, strings.Contains(result.text, "openline"), "the open content is missing: %s", result.text)
		}
	}

	for i, c := range []levelCase{{"none", nil}, {"lv2", domain.Level(domain.Sensitive)}, {"lv3", domain.Level(domain.Restricted)}, {"lv4", domain.Level(domain.CloudProhibited)}} {
		offset := time.Duration(i+1) * 20 * time.Minute
		id := "obs-closed" + strings.Repeat("-", i)
		writeObservation(t, s, id, offset, c.level, []store.BlockWrite{block("shared closedwordx", c.level)}, []store.BlockWrite{axNode("shared closedwordx ax", c.level)})
		unclassified := store.InheritedPrivacy(store.PrivacyFloor{})
		hidden := writeActivity(t, s, offset, "Entry closedwordx", "shared closedwordx", unclassified)
		created, err := s.CreateMemory(ctxBg, store.MemoryWrite{
			Category: "work", Section: store.Str("Hidden"), Text: "shared closedwordx", SourceDays: []string{testDay}, Privacy: unclassified,
		}, nil, domain.AuthorImporter(), base.Add(offset))
		noError(t, err)
		goal := writeMemory(t, s, "goals", "shared closedwordx", unclassified)
		var note *domain.PrivacyVerdict
		if c.level != nil {
			noError(t, s.SetActivityPrivacy(ctxBg, hidden, *c.level))
			noError(t, s.SetMemoryPrivacy(ctxBg, created.ID, *c.level))
			noError(t, s.SetMemoryPrivacy(ctxBg, goal, *c.level))
			note = domain.Verdict(*c.level, domain.BasisUser)
		}
		must[string](t)(s.CreateNote(ctxBg, store.CategoryNotes("work"), "closedwordx", note, store.NoteAuthorUser, base.Add(offset)))
		must[string](t)(s.CreateNote(ctxBg, store.DayNotes(testDay), "closedwordx", note, store.NoteAuthorUser, base.Add(offset)))
		// 可见的记忆与活动另外引用了看不到的证据。
		must[int](t)(s.AddLinks(ctxBg, store.MemoryRef(memory), []store.LinkWrite{
			{Target: store.ActivityTarget(hidden), Role: store.LinkCoverage}, {Target: store.ObservationTarget(id), Role: store.LinkCoverage},
			{Target: store.BlockTarget(ownerBlock(t, s, id, "closedwordx")), Role: store.LinkCoverage},
		}, domain.AuthorImporter(), base.Add(offset)))
		compareProbes(t, c.name, before, runProbes(t, client, activity, memory))
		evidence := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": created.ID})
		expect(t, evidence.isError && evidence.text == unavailableTo("agent"), "%s: evidence of a hidden memory: %s", c.name, evidence.text)
	}
	// 没有授权的类别里的内容，等级再低也不改变任何返回；它的标识与不存在的标识回答相同。
	health := writeMemory(t, s, "health", "shared closedwordx", fixed(domain.Shareable))
	compareProbes(t, "ungranted category", before, runProbes(t, client, activity, memory))
	hidden := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": health})
	expect(t, hidden == call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": missingID}), "ungranted memory: %s", hidden.text)
}

// 同一条感知数据里有几块被略去：返回与那几块根本不存在时相同（不透明的标识除外），标识也看不出缺了几块。
func TestDisclosure_HiddenBlocksLeaveNoGap(t *testing.T) {
	l1 := domain.Level(domain.Personal)
	write := func(withHidden bool) toolResult {
		s := openTestStore(t)
		var blocks, ax []store.BlockWrite
		for i := range 4 {
			blocks = append(blocks, block(fmt.Sprintf("open line %d", i), l1))
			ax = append(ax, axNode(fmt.Sprintf("open node %d", i), l1))
			if withHidden {
				for j, c := range []*domain.PrivacyLevel{nil, domain.Level(domain.Sensitive), domain.Level(domain.CloudProhibited)} {
					blocks = append(blocks, block(fmt.Sprintf("closed line %d-%d", i, j), c))
					ax = append(ax, axNode(fmt.Sprintf("closed node %d-%d", i, j), c))
				}
			}
		}
		writeObservation(t, s, "obs-1", 0, l1, blocks, ax)
		f := newFixture(t, s, fixtureOptions{})
		f.open("agent", domain.ScopeObservation, domain.Personal)
		client := f.client("agent")
		search := call(t, client, "search_observations", map[string]any{"query": "open"})
		detail := call(t, client, "get_observation", map[string]any{"id": "obs-1"})
		return toolResult{isError: search.isError || detail.isError, text: search.text + detail.text}
	}
	identifier := regexp.MustCompile(`"id" : "[A-Za-z0-9_-]{11}"`)
	with, without := write(true), write(false)
	expectAbsent(t, "get_observation", with.text, "closed", "partial", "withheld")
	expect(t, len(identifier.FindAllString(with.text, -1)) == 8, "opaque ids: %s", with.text)
	expect(t, identifier.ReplaceAllString(with.text, "id") == identifier.ReplaceAllString(without.text, "id"),
		"hidden blocks change the response\n with: %s\n without: %s", with.text, without.text)
}

// 内容块的标识：同一客户端里稳定，能对照 get_evidence 与 get_observation；换客户端、换密钥就不同；看不出内部编号。
func TestDisclosure_BlockIdentifiersAreOpaqueAndStable(t *testing.T) {
	s := openTestStore(t)
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-1", 0, l1, []store.BlockWrite{block("first line", l1), block("second line", l1), block("third line", l1)}, nil)
	var links []store.LinkWrite
	internal := map[string]int64{}
	for _, word := range []string{"first", "second", "third"} {
		internal[word+" line"] = ownerBlock(t, s, "obs-1", word)
		links = append(links, store.KeyLink(store.BlockTarget(internal[word+" line"])))
	}
	memory := writeMemory(t, s, "work", "memwordx", fixed(domain.Personal), links...)
	f := newFixture(t, s, fixtureOptions{})
	read := func(name string) map[string]string {
		f.grant(name, domain.ScopeMemory("work"), domain.Personal)
		f.open(name, domain.ScopeObservation, domain.Personal)
		client := f.client(name)
		var detail struct{ Blocks []struct{ ID, Text string } }
		noError(t, json.Unmarshal([]byte(call(t, client, "get_observation", map[string]any{"id": "obs-1"}).text), &detail))
		ids := map[string]string{}
		for _, b := range detail.Blocks {
			ids[b.Text] = b.ID
			expect(t, b.ID != fmt.Sprint(internal[b.Text]) && len(b.ID) == 11, "id %q", b.ID)
		}
		cited := map[string]bool{}
		previous := ""
		for _, item := range evidenceOf(t, client, "memory", memory) {
			cited[item.ID] = true
			expect(t, item.Kind == "block" && item.ID > previous, "evidence order gives the internal order away: %v", item)
			previous = item.ID
		}
		for text, id := range ids {
			expect(t, cited[id], "evidence does not cite %q by the same id", text)
		}
		return ids
	}
	one, again, other := read("one"), read("one"), read("two")
	expect(t, len(one) == 3 && jsonString(one) == jsonString(again), "ids changed between calls: %v, %v", one, again)
	for text := range one {
		expect(t, one[text] != other[text], "two clients share the id of %q", text)
	}
	principal := domain.External("mcp:one")
	server := func(key []byte) *Server {
		return must[*Server](t)(New(Options{Store: s, Settings: alwaysOn{}, IdentifierKey: key, Logger: discardLogger()}))
	}
	expect(t, server([]byte("k")).blockIdentifier(principal, 1) == server([]byte("k")).blockIdentifier(principal, 1), "the same key gives different ids")
	expect(t, server(nil).blockIdentifier(principal, 1) != server(nil).blockIdentifier(principal, 1), "the fallback key is not random")
}

// 每次成功的返回带同一个 access，只取决于授权；每次读不到都是同一句话。
func TestDisclosure_NoticesAreTheSameInEveryTool(t *testing.T) {
	s := openTestStore(t)
	l1 := domain.Level(domain.Personal)
	writeObservation(t, s, "obs-1", 0, l1, []store.BlockWrite{block("openwordx", l1), block("closedwordx", nil)}, nil)
	activity := writeActivity(t, s, 0, "Entry", "openwordx", fixed(domain.Personal))
	memory := writeMemory(t, s, "work", "openwordx", fixed(domain.Personal))
	writeMemory(t, s, "health", "closedwordx", fixed(domain.Shareable))
	judge(t, s, domain.TopicsOf("work"))
	f := newFixture(t, s, fixtureOptions{})
	for _, scope := range []domain.AccessScope{domain.ScopeMemory("work"), domain.ScopeMemory("social"), domain.ScopeActivity, domain.ScopeObservation} {
		f.grant("agent", scope, domain.Personal)
	}
	calls := map[string]map[string]any{
		"search_memory": {"query": "openwordx"}, "get_timeline": {"date": testDay}, "get_memory": {"category": "work"},
		"search_observations": {}, "get_observation": {"id": "obs-1"}, "get_evidence": {"kind": "memory", "id": memory},
	}
	expect(t, len(calls) == len(allTools), "a tool is missing from this test")
	client, nobody := f.client("agent"), f.client("nobody")
	want := map[string]any{"memory_categories": []any{"work", "social"}, "activity": true, "screen_history": true, "note": accessNote + accessUnjudged}
	for name, args := range calls {
		var parsed struct{ Access map[string]any }
		result := call(t, client, name, args)
		noError(t, json.Unmarshal([]byte(result.text), &parsed))
		expect(t, jsonString(parsed.Access) == jsonString(want), "%s: access %v", name, parsed.Access)
		refused := call(t, nobody, name, args)
		expect(t, refused.isError && refused.text == unavailableTo("nobody"), "%s without a grant: %s", name, refused.text)
	}
	for name, args := range map[string]map[string]any{
		"get_memory": {"category": "health"}, "get_observation": {"id": missingID}, "get_evidence": {"kind": "activity", "id": missingID},
	} {
		refused := call(t, client, name, args)
		expect(t, refused.isError && refused.text == unavailableTo("agent"), "%s: %s", name, refused.text)
	}
	expect(t, !call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": activity}).isError, "evidence of an open activity")
}

// 感知数据只认完整的标识：前缀在存储层是否唯一，取决于这个客户端看不到的数据。
func TestDisclosure_ObservationPrefixesAreNotAccepted(t *testing.T) {
	s := openTestStore(t)
	l1 := domain.Level(domain.Personal)
	id := "ABCDEF01-0000-4000-8000-000000000001"
	writeObservation(t, s, id, 0, l1, []store.BlockWrite{block("openwordx", l1)}, nil)
	f := newFixture(t, s, fixtureOptions{})
	f.open("agent", domain.ScopeObservation, domain.Personal)
	client := f.client("agent")
	expect(t, !call(t, client, "get_observation", map[string]any{"id": id}).isError, "the full id")
	prefix := call(t, client, "get_observation", map[string]any{"id": id[:8]})
	expect(t, prefix.isError && prefix.text == unavailableTo("agent"), "a prefix: %s", prefix.text)
}

// social 列在 get_memory 的参数说明里，是否可读仍由授权决定。
func TestDisclosure_SocialIsListedAndStillNeedsAGrant(t *testing.T) {
	s := openTestStore(t)
	writeMemory(t, s, "social", "socialwordx", fixed(domain.Personal))
	for _, tool := range mcpTools() {
		if tool.Name == "get_memory" {
			for _, category := range memoryCategories {
				expect(t, strings.Contains(jsonString(tool.InputSchema), `"`+category+`"`), "%s is not listed", category)
			}
		}
	}
	f := newFixture(t, s, fixtureOptions{})
	client := f.client("agent")
	refused := call(t, client, "get_memory", map[string]any{"category": "social"})
	expect(t, refused.isError && refused.text == unavailableTo("agent"), "social without a grant: %s", refused.text)
	f.grant("agent", domain.ScopeMemory("social"), domain.Personal)
	expect(t, strings.Contains(call(t, client, "get_memory", map[string]any{"category": "social"}).text, "socialwordx"), "social with a grant")
}

// 检索把同一份内容的连续出现合并成一条，按客户端看得见的部分判断：只有隐藏的部分变了时仍是一条，条数不泄漏隐藏内容的变化。
func TestDisclosure_HiddenChangesDoNotSplitMergedResults(t *testing.T) {
	s := openTestStore(t)
	l1, l3 := domain.Level(domain.Personal), domain.Level(domain.Restricted)
	for i, hidden := range []string{"closed one", "closed two"} {
		at := base.Add(time.Duration(i) * time.Minute)
		_, err := s.Write(ctxBg, store.SealedBatch{Capture: store.CaptureWrite{
			ID: fmt.Sprintf("cap-%d", i), WallTime: at, MonoTime: uint64(i) + 1, TriggerKind: "click", Origin: "test",
			Observations: []store.ObservationWrite{{
				ID: fmt.Sprintf("obs-%d", i), Scope: "display",
				Context: store.ContextWrite{AppName: store.Str("App"), AppPrivacy: verdict(domain.Personal), CloudCheck: "test"},
				Blocks:  []store.BlockWrite{block("openwordx", l1), block(hidden, l3)}, OCRState: "fresh", RedactionVersion: 1,
			}},
		}})
		noError(t, err)
	}
	f := newFixture(t, s, fixtureOptions{})
	f.open("agent", domain.ScopeObservation, domain.Personal)
	var parsed struct{ Results []struct{ Count int } }
	noError(t, json.Unmarshal([]byte(call(t, f.client("agent"), "search_observations", map[string]any{"query": "openwordx"}).text), &parsed))
	expect(t, len(parsed.Results) == 1 && parsed.Results[0].Count == 2, "merged results: %+v", parsed.Results)
}
