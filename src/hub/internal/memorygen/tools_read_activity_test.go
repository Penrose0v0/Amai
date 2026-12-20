package memorygen

import (
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// search_activities / get_activity 的直接测试。活动直接用存储层的写接口建；期望的文本照 ActivityTools.swift 推出。

type atSeed struct {
	store *store.Store
	// 按时间从早到晚：agent 写的进行中的活动、用户创建的、用户修改过的、未分级的、导入的、系统写的、引擎读不到的（L4）。
	open, user, edited, unclassified, imported, system, hidden string
}

func atSeeded(t testing.TB) atSeed {
	t.Helper()
	s := fixtureStore(t)
	seed := atSeed{store: s}
	write := func(startMinute float64, title, summary string, configure func(*store.ActivityWrite)) store.ActivityWrite {
		activity := store.ActivityWrite{
			Day: "2026-10-19", Start: fixtureAt(startMinute), End: fixtureAt(startMinute + 10), Title: title, Summary: summary,
			Category: "work", Status: store.ActivityClosed, Privacy: rtInherited(fixtureL1),
		}
		if configure != nil {
			configure(&activity)
		}
		return activity
	}
	seed.open = rtAddActivity(t, s, write(10, "编写存储层", "实现 activity 与 memory 的表结构", func(a *store.ActivityWrite) {
		a.Apps = []string{"com.apple.dt.Xcode", "com.apple.Terminal"}
		a.Status = store.ActivityOpen
	}), nil, rtAgentAuthor, fixtureBase)
	seed.user = rtAddActivity(t, s, write(30, "和导师开会", strings.Repeat("讨论迁移方案的十个字", 20), func(a *store.ActivityWrite) {
		a.Privacy = store.FixedPrivacy(domain.PrivacyVerdict{Level: fixtureL2, Basis: domain.BasisUser})
	}), nil, domain.AuthorUser(), fixtureBase)
	seed.edited = rtAddActivity(t, s, write(50, "整理周报", "", nil), nil, rtAgentAuthor, fixtureBase)
	rtAddActivity(t, s, write(50, "整理周报与月报", "", func(a *store.ActivityWrite) { a.ID = &seed.edited }), nil, domain.AuthorUser(), fixtureAt(1))
	seed.unclassified = rtAddActivity(t, s, write(70, "浏览文档", "", func(a *store.ActivityWrite) { a.Privacy = rtInherited(nil) }), nil, rtAgentAuthor, fixtureBase)
	seed.imported = rtAddActivity(t, s, write(90, "旧片段", "从旧数据来的摘要", func(a *store.ActivityWrite) {
		a.Privacy = store.FixedPrivacy(domain.PrivacyVerdict{Level: fixtureL0, Basis: domain.BasisRule("migration")})
	}), nil, domain.AuthorImporter(), fixtureBase)
	seed.system = rtAddActivity(t, s, write(110, "使用 Safari", "", func(a *store.ActivityWrite) {
		a.Privacy = store.FixedPrivacy(domain.PrivacyVerdict{Level: fixtureL1, Basis: domain.BasisRule("fallback")})
	}), nil, domain.AuthorSystem("fallback:rules-v1"), fixtureBase)
	// 关键证据是 L4 的内容块：活动的等级随之是 L4，引擎读不到。
	fixtureObserve(t, s, 130, "secret", []fixtureLine{{"只能留在本机的内容", fixtureL4}})
	seed.hidden = rtAddActivity(t, s, write(130, "查看密钥", "", nil),
		[]store.LinkWrite{store.KeyLink(store.BlockTarget(fixtureBlocks(t, s, "secret")[0]))}, rtAgentAuthor, fixtureBase)
	return seed
}

func TestSearchActivities_OutputFormat(t *testing.T) {
	seed := atSeeded(t)
	h := newRTHarness(t, seed.store)
	longSummary := strings.Repeat("讨论迁移方案的十个字", 20)
	entries := []string{
		"[a:" + seed.system + "] 2026-10-19 04:50:00 – 2026-10-19 05:00:00 · 已结束 · L1\n  使用 Safari",
		"[a:" + seed.imported + "] 2026-10-19 04:30:00 – 2026-10-19 04:40:00 · 已结束 · L0\n  旧片段\n  从旧数据来的摘要",
		"[a:" + seed.unclassified + "] 2026-10-19 04:10:00 – 2026-10-19 04:20:00 · 已结束 · 未分级\n  浏览文档",
		"[a:" + seed.edited + "] 2026-10-19 03:50:00 – 2026-10-19 04:00:00 · 已结束 · L1 · 用户修改过\n  整理周报与月报",
		// 摘要超过 160 个字符时只显示开头。
		"[a:" + seed.user + "] 2026-10-19 03:30:00 – 2026-10-19 03:40:00 · 已结束 · L2 · 用户创建\n  和导师开会\n  " +
			string([]rune(longSummary)[:160]) + "…",
		"[a:" + seed.open + "] 2026-10-19 03:10:00 – 2026-10-19 03:20:00 · 进行中 · L1\n  编写存储层\n  实现 activity 与 memory 的表结构",
	}
	// 引擎读不到 L4 的那条；结果从新到旧。
	all := h.text("search_activities", nil)
	rtExpectText(t, "all", all, strings.Join(entries, "\n"))
	if strings.Contains(all, seed.hidden) || strings.Contains(all, "查看密钥") {
		t.Errorf("an L4 activity reached the engine: %s", all)
	}
	rtExpectDisclosure(t, h.Ledger, 2, true, 1)

	// 时间范围：与 [from, to] 有重叠的活动；只给日期的上界取那一天的结束。
	rtExpectText(t, "range", h.text("search_activities", map[string]any{"from": fixtureTime(25), "to": fixtureTime(55)}),
		entries[3]+"\n"+entries[4])
	rtExpectText(t, "day", h.text("search_activities", map[string]any{"from": "2026-10-19", "to": "2026-10-19"}), strings.Join(entries, "\n"))
	rtExpectText(t, "keywords", h.text("search_activities", map[string]any{"keywords": "存储层"}), entries[5])
	rtExpectText(t, "none", h.text("search_activities", map[string]any{"keywords": "不存在的词语"}), "没有符合条件的活动记录。")
	if text := h.text("search_activities", map[string]any{"keywords": "存储层 周报", "match": "any"}); text != entries[3]+"\n"+entries[5] {
		t.Errorf("match any: %s", text)
	}

	// 分页：条数等于 limit 时提示可能还有更多；放不下时在条目的边界上停。只统计列出的条目的等级。
	paged := newRTHarness(t, seed.store)
	rtExpectText(t, "limit", paged.text("search_activities", map[string]any{"limit": 2, "offset": 1}),
		entries[1]+"\n"+entries[2]+"\n（可能还有更多：用 offset=3 继续。）")
	rtExpectDisclosure(t, paged.Ledger, 0, true, 1)
	tight := newRTHarness(t, seed.store)
	rtExpectText(t, "tight", fixtureUnwrap(t, tight.run(false, 260, "search_activities", nil)),
		entries[0]+"\n（还有结果没有列出：用 offset=1 继续。）")
	rtExpectDisclosure(t, tight.Ledger, 1, false, 1)

	// 时间写错：这两个工具回的是完整的格式说明（ToolText.time）。
	rtExpectText(t, "bad from", h.failure("search_activities", map[string]any{"from": "上周三"}),
		"from 不是可识别的时间。请写本地时间 YYYY-MM-DD HH:MM:SS（也接受 YYYY-MM-DD）。")
	rtExpectText(t, "bad to", h.failure("search_activities", map[string]any{"from": fixtureTime(0), "to": "明天"}),
		"to 不是可识别的时间。请写本地时间 YYYY-MM-DD HH:MM:SS（也接受 YYYY-MM-DD）。")
	// 云端引擎没有授权。
	denied := h.run(true, 12_000, "search_activities", nil)
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取活动记录的授权。")
}

func TestGetActivity_OutputFormat(t *testing.T) {
	seed := atSeeded(t)
	h := newRTHarness(t, seed.store)
	open := "[a:" + seed.open + "] 2026-10-19 03:10:00 – 2026-10-19 03:20:00 · 进行中 · L1\n" +
		"标题：编写存储层\n摘要：实现 activity 与 memory 的表结构\n应用：com.apple.dt.Xcode、com.apple.Terminal\n来源：记忆整理程序"
	// 标识容错：带 a: 前缀、小写、两端有空白都认。
	for _, id := range []string{seed.open, "a:" + seed.open, strings.ToLower(seed.open), "  a:" + strings.ToLower(seed.open) + "\t"} {
		rtExpectText(t, "get "+id, h.text("get_activity", map[string]any{"id": id}), open)
	}
	rtExpectDisclosure(t, h.Ledger, 1, false, 4)

	rtExpectText(t, "user", h.text("get_activity", map[string]any{"id": seed.user}),
		"[a:"+seed.user+"] 2026-10-19 03:30:00 – 2026-10-19 03:40:00 · 已结束 · L2 · 用户创建\n"+
			"标题：和导师开会\n摘要："+strings.Repeat("讨论迁移方案的十个字", 20)+"\n来源：用户创建")
	rtExpectText(t, "edited", h.text("get_activity", map[string]any{"id": seed.edited}),
		"[a:"+seed.edited+"] 2026-10-19 03:50:00 – 2026-10-19 04:00:00 · 已结束 · L1 · 用户修改过\n"+
			"标题：整理周报与月报\n摘要：（无）\n来源：记忆整理程序")
	rtExpectText(t, "unclassified", h.text("get_activity", map[string]any{"id": seed.unclassified}),
		"[a:"+seed.unclassified+"] 2026-10-19 04:10:00 – 2026-10-19 04:20:00 · 已结束 · 未分级\n"+
			"标题：浏览文档\n摘要：（无）\n来源：记忆整理程序")
	rtExpectText(t, "imported", h.text("get_activity", map[string]any{"id": seed.imported}),
		"[a:"+seed.imported+"] 2026-10-19 04:30:00 – 2026-10-19 04:40:00 · 已结束 · L0\n"+
			"标题：旧片段\n摘要：从旧数据来的摘要\n来源：从旧数据导入")
	// 其余的来源原样写出（Amai 自己写的固定取值）。
	rtExpectText(t, "system", h.text("get_activity", map[string]any{"id": seed.system}),
		"[a:"+seed.system+"] 2026-10-19 04:50:00 – 2026-10-19 05:00:00 · 已结束 · L1\n"+
			"标题：使用 Safari\n摘要：（无）\n来源：fallback:rules-v1")
	rtExpectDisclosure(t, h.Ledger, 2, true, 9)

	// 不存在、无权读取（L4）、不是 UUID 的写法：同一句话，都不记账本。
	const missing = "没有这条活动，或者你无权读取它。"
	for _, id := range []string{seed.hidden, "00000000-0000-4000-8000-000000000000", "not-a-uuid", "[a:" + seed.open + "]", "m-1a2b3c4d"} {
		rtExpectText(t, "missing "+id, h.failure("get_activity", map[string]any{"id": id}), missing)
	}
	if h.Ledger.Reads() != 9 {
		t.Errorf("failed reads were recorded: %d", h.Ledger.Reads())
	}
	denied := h.run(true, 12_000, "get_activity", map[string]any{"id": seed.open})
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取活动记录的授权。")
}

func TestToolActivityID(t *testing.T) {
	const upper = "0A1B2C3D-1111-4000-8000-00000000000F"
	cases := []struct {
		raw     string
		present bool
		want    string
		ok      bool
	}{
		{upper, true, upper, true},
		{"a:" + strings.ToLower(upper), true, upper, true},
		{"　a:" + upper + " ", true, upper, true},
		{"A:" + upper, true, "", false},
		{"a: " + upper, true, "", false},
		{"[a:" + upper + "]", true, "", false},
		{"", true, "", false},
		{upper, false, "", false},
	}
	for _, c := range cases {
		got, ok := toolActivityID(c.raw, c.present)
		if got != c.want || ok != c.ok {
			t.Errorf("toolActivityID(%q, %v) = %q %v, want %q %v", c.raw, c.present, got, ok, c.want, c.ok)
		}
	}
}
