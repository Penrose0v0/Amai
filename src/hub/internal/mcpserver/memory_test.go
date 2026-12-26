package mcpserver

import (
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对外 MCP 的记忆与活动工具：权限由主数据库按客户端强制，逐条按隐私等级过滤。
// 移植自 Tests/AmaiMCPTests/MCPDatabaseMemoryTests.swift（主数据库来源的部分）。

const desktop = "claude-desktop"

// 任何授权下都不该出现的内容：未分类的、L4 的。人物的名字也不该出现（人物不经 MCP 暴露）。
var neverVisible = []string{"mystery", "vault", "passphrase", "Unsorted browsing", "unclassified", "scribble", "Zephyrine"}

func expectAbsent(t *testing.T, what, text string, words ...string) {
	t.Helper()
	for _, word := range words {
		if strings.Contains(text, word) {
			t.Errorf("%s leaked %q", what, word)
		}
	}
}

// refusedWithoutGrant
func TestMemory_RefusedWithoutGrant(t *testing.T) {
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{})
	client := f.client(desktop)
	calls := []struct {
		name string
		args map[string]any
	}{
		{"search_memory", map[string]any{"query": "project salary sleep"}},
		{"get_timeline", map[string]any{"date": testDay}},
		{"get_memory", map[string]any{"category": "work"}},
		{"get_evidence", map[string]any{"kind": "memory", "id": seeded.project}},
		{"get_evidence", map[string]any{"kind": "activity", "id": seeded.planning}},
	}
	for _, c := range calls {
		result := call(t, client, c.name, c.args)
		expect(t, result.isError, "%s answered without a grant", c.name)
		expect(t, result.text == unavailableTo(desktop), "%s: %s", c.name, result.text)
		expectAbsent(t, c.name, result.text, append([]string{"SQLite", "salary", "Sleeps", "Refactor", "Handwritten"}, neverVisible...)...)
	}
}

// oneCategory
func TestMemory_OneCategoryUpToItsCeiling(t *testing.T) {
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	client := f.client(desktop)

	search := call(t, client, "search_memory", map[string]any{"query": "project salary sleep mystery vault Zephyrine"})
	expect(t, !search.isError, "search failed: %s", search.text)
	expect(t, strings.Contains(search.text, "SQLite") && strings.Contains(search.text, seeded.project), "search: %s", search.text)
	expect(t, strings.Contains(search.text, `"kind" : "memory"`) && !strings.Contains(search.text, `"kind" : "activity"`), "search kinds: %s", search.text)
	expectAbsent(t, "search", search.text, append([]string{"salary", "Sleeps", "Refactor planning", "Payroll"}, neverVisible...)...)

	work := call(t, client, "get_memory", map[string]any{"category": "work"})
	expect(t, !work.isError, "get_memory failed: %s", work.text)
	for _, want := range []string{"Projects", "SQLite", "Handwritten: ask about the roadmap", testDay} {
		expect(t, strings.Contains(work.text, want), "work lacks %q", want)
	}
	expectAbsent(t, "work", work.text, "salary", "Compensation")

	for _, c := range []struct {
		name string
		args map[string]any
	}{
		{"get_memory", map[string]any{"category": "health"}}, {"get_memory", map[string]any{"category": "general"}},
		{"get_timeline", map[string]any{"date": testDay}},
	} {
		refused := call(t, client, c.name, c.args)
		expect(t, refused.isError && refused.text == unavailableTo(desktop), "%s %v: %s", c.name, c.args, refused.text)
	}
	// 授权按客户端记：另一个客户端仍然什么都读不到。
	other := f.client("another-agent")
	expect(t, call(t, other, "get_memory", map[string]any{"category": "work"}).isError, "another client read work")
}

// timeline
func TestMemory_TimelineInOrderWithNotes(t *testing.T) {
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	judge(t, s, domain.TopicsOf("goals"))
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("goals"), domain.Sensitive)
	f.grant(desktop, domain.ScopeActivity, domain.Personal)
	client := f.client(desktop)

	first := call(t, client, "get_timeline", map[string]any{"date": testDay})
	expect(t, !first.isError, "timeline failed: %s", first.text)
	expect(t, strings.Contains(first.text, "Refactor planning") && strings.Contains(first.text, seeded.planning), "timeline: %s", first.text)
	expect(t, strings.Contains(first.text, `"exists" : true`) && strings.Contains(first.text, "Handwritten: long day"), "timeline: %s", first.text)
	expect(t, strings.Contains(first.text, `"lowConfidence" : false`), "timeline: %s", first.text)
	expect(t, regexp.MustCompile(`"start" : "\d\d:\d\d"`).MatchString(first.text), "timeline start: %s", first.text)
	expectAbsent(t, "timeline", first.text, append([]string{"Payroll", "salary"}, neverVisible...)...)

	// 提高上限（需要额外确认）之后，L2 的活动出现，排在更早的活动之后，并标出低置信。
	f.grant(desktop, domain.ScopeActivity, domain.Sensitive)
	raised := call(t, client, "get_timeline", map[string]any{"date": testDay})
	planning, payroll := strings.Index(raised.text, "Refactor planning"), strings.Index(raised.text, "Payroll review")
	expect(t, planning >= 0 && payroll > planning, "order: %s", raised.text)
	expect(t, strings.Contains(raised.text, `"lowConfidence" : true`), "low confidence: %s", raised.text)
	expectAbsent(t, "raised timeline", raised.text, neverVisible...)

	// 没有任何记录的一天：不是错误。
	empty := call(t, client, "get_timeline", map[string]any{"date": "2026-01-02"})
	expect(t, !empty.isError && strings.Contains(empty.text, `"exists" : false`), "empty day: %s", empty.text)
	// 检索：有活动授权、开放的分区里没有记忆时，只返回活动。
	search := call(t, client, "search_memory", map[string]any{"query": "project plan salary"})
	expect(t, !search.isError && strings.Contains(search.text, `"kind" : "activity"`) && !strings.Contains(search.text, `"kind" : "memory"`), "search: %s", search.text)
	expect(t, strings.Contains(search.text, `"category" : "daily"`), "search category: %s", search.text)
}

// 有活动同时进行时给出不重复计算的合计；主体看不到的活动不影响它。
func TestMemory_TimelineCountsOverlappingTimeOnce(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	judge(t, s, domain.TopicsOf("goals"))
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("goals"), domain.Sensitive)
	f.grant(desktop, domain.ScopeActivity, domain.Personal)
	client := f.client(desktop)
	add := func(from, to time.Duration, title string, level domain.PrivacyLevel) {
		t.Helper()
		_, err := s.UpsertActivity(ctxBg, store.ActivityWrite{
			Day: testDay, Start: base.Add(from), End: base.Add(to), Title: title, Category: "other", Privacy: fixed(level),
		}, nil, domain.AuthorSystem("test"), base)
		noError(t, err)
		judge(t, s, domain.TopicsOf("goals"))
	}
	// 已有 0–25 分钟的 Refactor planning。L2 的活动与它重叠，但这个客户端看不到。
	add(5*time.Minute, 20*time.Minute, "Hidden overlap", domain.Sensitive)
	first := call(t, client, "get_timeline", map[string]any{"date": testDay}).text
	expectAbsent(t, "no visible overlap", first, "activeMinutes", "durationNote", "Hidden overlap")

	add(10*time.Minute, 40*time.Minute, "Watching a talk", domain.Personal)
	second := call(t, client, "get_timeline", map[string]any{"date": testDay}).text
	expect(t, strings.Contains(second, `"activeMinutes" : 40`) && strings.Contains(second, `"parallelMinutes" : 15`), "union: %s", second)
	expect(t, strings.Contains(second, "do not add up the entries"), "note: %s", second)
	expectAbsent(t, "hidden", second, "Hidden overlap")
}

// evidence
func TestMemory_EvidenceFollowedOnlyAsFarAsGranted(t *testing.T) {
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	client := f.client(desktop)

	memoryOnly := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": seeded.project})
	expect(t, !memoryOnly.isError && !strings.Contains(memoryOnly.text, seeded.planning), "memory only: %s", memoryOnly.text)
	expect(t, call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": seeded.planning}).isError, "activity evidence without a grant")

	f.open(desktop, domain.ScopeActivity, domain.Personal)
	withActivity := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": seeded.project})
	expect(t, strings.Contains(withActivity.text, seeded.planning) && strings.Contains(withActivity.text, `"role" : "key"`), "with activity: %s", withActivity.text)
	activityOnly := call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": seeded.planning})
	expect(t, !activityOnly.isError && !strings.Contains(activityOnly.text, "obs-1"), "activity only: %s", activityOnly.text)

	f.open(desktop, domain.ScopeObservation, domain.Personal)
	full := call(t, client, "get_evidence", map[string]any{"kind": "activity", "id": seeded.planning})
	expect(t, strings.Contains(full.text, "obs-1") && strings.Contains(full.text, `"kind" : "observation"`), "full: %s", full.text)

	// 看不到的条目与不存在的条目，回答相同。
	f.grant(desktop, domain.ScopeMemory("general"), domain.Sensitive)
	hidden := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": seeded.vault})
	missing := call(t, client, "get_evidence", map[string]any{"kind": "memory", "id": "no-such-memory"})
	expect(t, hidden.isError && missing.isError && hidden.text == missing.text, "hidden %q vs missing %q", hidden.text, missing.text)
	// 即使整个分区开放到 L2，未分类与 L4 的记忆仍不可见。
	general := call(t, client, "get_memory", map[string]any{"category": "general"})
	expect(t, !general.isError, "general: %s", general.text)
	expectAbsent(t, "general", general.text, neverVisible...)
}

// topics
func TestMemory_TopicNarrowsAndListsTopics(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Sensitive)
	client := f.client(desktop)
	all := call(t, client, "get_memory", map[string]any{"category": "work"})
	expect(t, strings.Contains(all.text, "SQLite") && strings.Contains(all.text, "salary negotiation"), "all: %s", all.text)
	narrowed := call(t, client, "get_memory", map[string]any{"category": "work", "topic": "compensation"})
	expect(t, !narrowed.isError && strings.Contains(narrowed.text, "salary negotiation") && !strings.Contains(narrowed.text, "SQLite"), "narrowed: %s", narrowed.text)
	// 专题列表仍是完整的，供调用方改选。
	expect(t, strings.Contains(narrowed.text, `"Projects"`), "topics: %s", narrowed.text)
	// 大小写与变音符号不敏感（Swift 的 .caseInsensitive, .diacriticInsensitive）。
	accented := call(t, client, "get_memory", map[string]any{"category": "work", "topic": " CÓMPENSATÍON "})
	expect(t, strings.Contains(accented.text, "salary negotiation") && strings.Contains(accented.text, `"topic" : "CÓMPENSATÍON"`), "accented: %s", accented.text)
	nothing := call(t, client, "get_memory", map[string]any{"category": "work", "topic": "no such topic"})
	expect(t, !nothing.isError && !strings.Contains(nothing.text, "SQLite"), "nothing: %s", nothing.text)
}

// failClosed（总开关与参数错误；"主数据库缺失"在 Hub 里不存在：存储是必需的）。
func TestMemory_FailClosedAndBadArguments(t *testing.T) {
	off := openTestStore(t)
	seedDerived(t, off)
	disabled := newFixture(t, off, fixtureOptions{disabled: true})
	disabled.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	result := call(t, disabled.client(desktop), "get_memory", map[string]any{"category": "work"})
	expect(t, result.isError && result.text == messageDisabled, "disabled: %s", result.text)

	// 设置读不出来：同样拒绝。
	disabled.settings.enabled.Store(true)
	disabled.settings.broken.Store(true)
	broken := call(t, disabled.client(desktop), "get_memory", map[string]any{"category": "work"})
	expect(t, broken.isError && broken.text == messageUnreadableConfig, "broken settings: %s", broken.text)

	s := openTestStore(t)
	seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	f.open(desktop, domain.ScopeActivity, domain.Personal)
	client := f.client(desktop)
	bad := []struct {
		name string
		args map[string]any
		want string
	}{
		{"search_memory", map[string]any{}, "query is required"},
		{"search_memory", map[string]any{"query": "   "}, "query is required"},
		{"search_memory", map[string]any{"query": 42}, "query is required"},
		{"get_timeline", map[string]any{}, "date is required"},
		{"get_timeline", map[string]any{"date": "2026-13-40"}, `Invalid date "2026-13-40". Use YYYY-MM-DD, today or yesterday.`},
		{"get_timeline", map[string]any{"date": "last week"}, `Invalid date "last week". Use YYYY-MM-DD, today or yesterday.`},
		{"get_memory", map[string]any{}, "category must be one of: general, work, goals, social, health, finance"},
		{"get_memory", map[string]any{"category": "daily"}, "category must be one of: general, work, goals, social, health, finance"},
		{"get_memory", map[string]any{"category": "../work"}, "category must be one of: general, work, goals, social, health, finance"},
		{"get_evidence", map[string]any{"id": "x"}, "kind must be memory or activity"},
		{"get_evidence", map[string]any{"kind": "note", "id": "x"}, "kind must be memory or activity"},
		{"get_evidence", map[string]any{"kind": "memory"}, "id is required"},
		{"get_evidence", map[string]any{"kind": "activity", "id": "not-a-uuid"}, unavailableTo(desktop)},
		{"no_such_tool", map[string]any{}, "Unknown tool no_such_tool"},
	}
	for _, c := range bad {
		got := call(t, client, c.name, c.args)
		expect(t, got.isError && got.text == c.want, "%s %v: %q", c.name, c.args, got.text)
	}
	// 数字参数的边界值不放大返回量，也不出错。
	for _, limit := range []any{1e300, -1e300, 9223372036854775808.0, "20", true, 2.9} {
		huge := call(t, client, "search_memory", map[string]any{"query": "project", "limit": limit})
		expect(t, !huge.isError, "limit %v: %s", limit, huge.text)
	}
	// 只有符号的查询：没有可检索的词，返回空结果而不是全部。
	symbols := call(t, client, "search_memory", map[string]any{"query": "!!! ???"})
	expect(t, !symbols.isError && !strings.Contains(symbols.text, "SQLite"), "symbols: %s", symbols.text)
	// FTS5 的查询语法不导致错误，也不绕过过滤（MCPHostileInputTests.pathLikeDates 的后半）。
	fts := call(t, client, "search_memory", map[string]any{"query": `" OR * NEAR( ) AND salary`})
	expect(t, !fts.isError && !strings.Contains(fts.text, "salary negotiation"), "fts: %s", fts.text)
	// 路径形式的日期一律拒绝（MCPHostileInputTests.pathLikeDates 的前半）。
	for _, date := range []string{"../work", "2026-10-19/../../work", "../../config", "2026-10-19.md", "2026-02-30", " 2026-10-19/.."} {
		got := call(t, client, "get_timeline", map[string]any{"date": date})
		expect(t, got.isError, "%q accepted: %s", date, got.text)
	}
}

// enableSwitch（AmaiMCPServerTests）：拨动总开关在下一次调用立即生效，不需要重连。
func TestMemory_SwitchTakesEffectOnTheNextCall(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	f := newFixture(t, s, fixtureOptions{disabled: true})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	client := f.client(desktop)
	expect(t, call(t, client, "get_memory", map[string]any{"category": "work"}).isError, "answered while off")
	f.settings.enabled.Store(true)
	expect(t, !call(t, client, "get_memory", map[string]any{"category": "work"}).isError, "refused after turning on")
	f.settings.enabled.Store(false)
	off := call(t, client, "search_observations", nil)
	expect(t, off.isError && off.text == messageDisabled, "observation tool while off: %s", off.text)
	unknown := call(t, client, "nope", nil)
	expect(t, unknown.isError && unknown.text == messageDisabled, "unknown tool while off: %s", unknown.text)
}

// resolveDay
func TestResolveDay(t *testing.T) {
	tokyo, err := time.LoadLocation("Asia/Tokyo")
	noError(t, err)
	// 2026-10-19T16:30:00Z：东京已经是 20 日。
	now := time.Unix(1_792_427_400, 0)
	check := func(text, want string, ok bool) {
		t.Helper()
		got, gotOK := resolveDay(text, now, tokyo)
		if gotOK != ok || got != want {
			t.Errorf("resolveDay(%q) = %q, %v; want %q, %v", text, got, gotOK, want, ok)
		}
	}
	check("today", "2026-10-20", true)
	check(" Yesterday ", "2026-10-19", true)
	check("2026-02-28", "2026-02-28", true)
	for _, bad := range []string{"2026-02-30", "2026-13-01", "2026-1-5", "20261019", "", "tomorrow", "2026-10-19T00:00:00Z", "２０２６-10-19"} {
		check(bad, "", false)
	}
	// 月初的 yesterday 跨月。
	got, _ := resolveDay("yesterday", time.Date(2026, 3, 1, 0, 30, 0, 0, tokyo), tokyo)
	expect(t, got == "2026-02-28", "yesterday across a month: %s", got)
}

// limitParsing（MCPHostileInputTests）
func TestLimitParsing(t *testing.T) {
	cases := map[string]int{
		``: 10, `5`: 5, `0`: 1, `9223372036854775807`: 50, `-9223372036854775808`: 1, `2.9`: 2, `1e300`: 50, `-1e300`: 1,
		`"20"`: 10, `null`: 10, `true`: 10, `[]`: 10, `1e400`: 10,
	}
	for raw, want := range cases {
		args := arguments{}
		if raw != "" {
			args["limit"] = []byte(raw)
		}
		if got := args.limit("limit", 10); got != want {
			t.Errorf("limit(%s) = %d, want %d", raw, got, want)
		}
	}
}
