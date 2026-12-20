package memorygen

import (
	"fmt"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// search_memories / get_memory / get_memory_evidence 的直接测试。记忆、人物与来源关联直接用存储层的写接口建；
// 期望的文本照 MemoryTools.swift 与 PersonTools.swift 推出。

type mtSeed struct {
	store *store.Store
	// plain：agent 写的 work / Amai，关联了一个人物；finance：带结构化字段；userMade：用户创建；confirmed：用户确认过；
	// edited：用户修改过；retired：已撤下；unclassified：未分级、没有小节；merged：并入 plain 的旧标识；hidden：L4。
	plain, finance, userMade, confirmed, edited, retired, unclassified, merged, hidden string
	person                                                                             store.PersonRecord
}

func mtSeeded(t testing.TB) mtSeed {
	t.Helper()
	s := fixtureStore(t)
	seed := mtSeed{store: s}
	section := func(name string) *string { return &name }
	memory := func(category string, sectionName *string, text string, privacy store.DerivedPrivacy) store.MemoryWrite {
		return store.MemoryWrite{Category: category, Section: sectionName, Text: text, Privacy: privacy}
	}
	seed.plain = rtAddMemory(t, s, memory("work", section("Amai"), "存储层迁移到 Go，由王芳评审", rtInherited(fixtureL1)), nil, rtAgentAuthor, fixtureBase)
	seed.merged = rtAddMemory(t, s, memory("work", section("Amai"), "王芳评审存储层的迁移", rtInherited(fixtureL1)), nil, rtAgentAuthor, fixtureBase)
	if err := s.MergeMemories(fixtureContext, seed.plain, []string{seed.merged}, rtAgentAuthor, fixtureAt(1)); err != nil {
		t.Fatalf("merge memories: %v", err)
	}
	financeWrite := memory("finance", section("支出"), "十月的房租是 85000 日元", rtInherited(fixtureL2))
	financeWrite.Attributes = map[string]string{"currency": "JPY", "amount": "85000", "date": "2026-10-01", "date_type": "transaction", "subject": "self"}
	seed.finance = rtAddMemory(t, s, financeWrite, nil, rtAgentAuthor, fixtureAt(2))
	seed.userMade = rtAddMemory(t, s, memory("general", section("偏好"), "习惯在上午写代码",
		store.FixedPrivacy(domain.PrivacyVerdict{Level: fixtureL0, Basis: domain.BasisUser})), nil, domain.AuthorUser(), fixtureAt(3))
	seed.confirmed = rtAddMemory(t, s, memory("goals", section("计划"), "十二月完成架构迁移", rtInherited(fixtureL1)), nil, rtAgentAuthor, fixtureAt(4))
	if err := s.ConfirmMemory(fixtureContext, seed.confirmed, fixtureAt(5)); err != nil {
		t.Fatalf("confirm memory: %v", err)
	}
	seed.edited = rtAddMemory(t, s, memory("goals", section("计划"), "一月开始写论文", rtInherited(fixtureL1)), nil, rtAgentAuthor, fixtureAt(4))
	revised := "一月中旬开始写论文"
	if _, err := s.UpdateMemory(fixtureContext, seed.edited, store.MemoryChange{Text: &revised}, nil, domain.AuthorUser(), fixtureAt(6)); err != nil {
		t.Fatalf("update memory: %v", err)
	}
	seed.retired = rtAddMemory(t, s, memory("work", section("Amai"), "后端全部用 Swift 实现", rtInherited(fixtureL1)), nil, rtAgentAuthor, fixtureAt(4))
	if _, err := s.RetireMemory(fixtureContext, seed.retired, rtAgentAuthor, fixtureAt(7)); err != nil {
		t.Fatalf("retire memory: %v", err)
	}
	seed.unclassified = rtAddMemory(t, s, memory("health", nil, "最近睡得比较晚", rtInherited(nil)), nil, rtAgentAuthor, fixtureAt(4))
	// 关键证据是 L4 的内容块：记忆的等级随之是 L4，引擎读不到。
	fixtureObserve(t, s, 1, "secret", []fixtureLine{{"只能留在本机的内容", fixtureL4}})
	seed.hidden = rtAddMemory(t, s, memory("work", section("Amai"), "密钥保存在本机的保险库里", rtInherited(fixtureL1)),
		[]store.LinkWrite{store.KeyLink(store.BlockTarget(fixtureBlocks(t, s, "secret")[0]))}, rtAgentAuthor, fixtureAt(4))
	seed.person = rtAddPerson(t, s, store.PersonWrite{
		DisplayName: "王芳", Attributes: map[string]string{store.PersonAttributeRelationship: "导师"}, Privacy: rtInherited(fixtureL2),
	}, []string{seed.plain}, rtAgentAuthor, fixtureAt(8))
	return seed
}

// entries 是各条记忆在 search_memories 里的写法。
func (seed mtSeed) entries() map[string]string {
	return map[string]string{
		seed.plain:        "[" + seed.plain + "] work / Amai · L1 · 人物：王芳[p:" + seed.person.ID + "]\n  存储层迁移到 Go，由王芳评审",
		seed.finance:      "[" + seed.finance + "] finance / 支出 · L2\n  十月的房租是 85000 日元",
		seed.userMade:     "[" + seed.userMade + "] general / 偏好 · L0 · 用户创建\n  习惯在上午写代码",
		seed.confirmed:    "[" + seed.confirmed + "] goals / 计划 · L1 · 用户确认过\n  十二月完成架构迁移",
		seed.edited:       "[" + seed.edited + "] goals / 计划 · L1 · 用户修改过\n  一月中旬开始写论文",
		seed.retired:      "[" + seed.retired + "] work / Amai · L1 · 已撤下\n  后端全部用 Swift 实现",
		seed.unclassified: "[" + seed.unclassified + "] health · 未分级\n  最近睡得比较晚",
	}
}

// expected 按存储层给这个主体的顺序拼出期望的列表（顺序由存储层决定，条目的写法由上面的表给出）。
func (seed mtSeed) expected(t testing.TB, configure func(*store.MemoryQuery)) (text string, ids []string) {
	t.Helper()
	query := store.NewMemoryQuery()
	query.Limit = 20
	if configure != nil {
		configure(&query)
	}
	records, err := seed.store.SearchMemories(fixtureContext, domain.OnDevice("tester"), query)
	if err != nil {
		t.Fatal(err)
	}
	entries := seed.entries()
	lines := make([]string, len(records))
	for i, record := range records {
		entry, ok := entries[record.ID]
		if !ok {
			t.Fatalf("unexpected memory %s in the result", record.ID)
		}
		lines[i] = entry
		ids = append(ids, record.ID)
	}
	return strings.Join(lines, "\n"), ids
}

func TestSearchMemories_OutputFormat(t *testing.T) {
	seed := mtSeeded(t)
	h := newRTHarness(t, seed.store)

	// 默认只有有效的记忆；引擎读不到 L4 的那条；被合并掉的不单独出现。
	want, ids := seed.expected(t, nil)
	if len(ids) != 6 {
		t.Fatalf("active memories = %v", ids)
	}
	all := h.text("search_memories", nil)
	rtExpectText(t, "all", all, want)
	if strings.Contains(all, seed.hidden) || strings.Contains(all, seed.merged) || strings.Contains(all, seed.retired) {
		t.Errorf("hidden, merged or retired memories are listed: %s", all)
	}
	// 账本：记忆的等级，加上列出的人物的等级（L2）；未分级的那条。
	rtExpectDisclosure(t, h.Ledger, 2, true, 1)

	// 包括已撤下的。
	want, ids = seed.expected(t, func(q *store.MemoryQuery) {
		q.Statuses = []store.MemoryStatus{store.MemoryActive, store.MemoryRetired}
	})
	if len(ids) != 7 {
		t.Fatalf("active and retired memories = %v", ids)
	}
	rtExpectText(t, "include_retired", h.text("search_memories", map[string]any{"include_retired": true}), want)

	// 分区、小节、关键词。
	rtExpectText(t, "categories", h.text("search_memories", map[string]any{"categories": []string{"goals"}}),
		seed.entries()[seed.confirmed]+"\n"+seed.entries()[seed.edited])
	rtExpectText(t, "section", h.text("search_memories", map[string]any{"section": "支出"}), seed.entries()[seed.finance])
	rtExpectText(t, "keywords", h.text("search_memories", map[string]any{"keywords": "房租"}), seed.entries()[seed.finance])
	rtExpectText(t, "none", h.text("search_memories", map[string]any{"keywords": "不存在的词语"}), "没有符合条件的记忆。")
	if text := h.text("search_memories", map[string]any{"keywords": "房租 论文", "match": "any"}); !strings.Contains(text, seed.finance) || !strings.Contains(text, seed.edited) {
		t.Errorf("match any: %s", text)
	}

	// 分页：条数等于 limit 时提示可能还有更多；放不下时在条目的边界上停。只统计列出的条目的等级。
	_, order := seed.expected(t, nil)
	entries := seed.entries()
	paged := newRTHarness(t, seed.store)
	rtExpectText(t, "limit", paged.text("search_memories", map[string]any{"limit": 2, "offset": 1}),
		entries[order[1]]+"\n"+entries[order[2]]+"\n（可能还有更多：用 offset=3 继续。）")
	tight := newRTHarness(t, seed.store)
	rtExpectText(t, "tight", fixtureUnwrap(t, tight.run(false, 200, "search_memories", nil)),
		entries[order[0]]+"\n（还有结果没有列出：用 offset=1 继续。）")
	first, err := seed.store.Memory(fixtureContext, domain.Owner(), order[0])
	if err != nil || first == nil {
		t.Fatal(err)
	}
	if order[0] == seed.plain {
		rtExpectDisclosure(t, tight.Ledger, 2, false, 1)
	} else if first.PrivacyLevel != nil {
		rtExpectDisclosure(t, tight.Ledger, int(*first.PrivacyLevel), false, 1)
	}

	// 云端引擎没有授权。
	denied := h.run(true, 12_000, "search_memories", nil)
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取长期记忆的授权。")
}

// unlinked_only：只列还没有关联人物的；翻页仍按没有过滤的位置算。
func TestSearchMemories_UnlinkedOnly(t *testing.T) {
	seed := mtSeeded(t)
	h := newRTHarness(t, seed.store)
	_, order := seed.expected(t, nil)
	entries := seed.entries()
	var unlinked []string
	position := -1
	for index, id := range order {
		if id == seed.plain {
			position = index
			continue
		}
		unlinked = append(unlinked, entries[id])
	}
	if position < 0 {
		t.Fatal("the linked memory is not in the result")
	}
	rtExpectText(t, "unlinked", h.text("search_memories", map[string]any{"unlinked_only": true}),
		strings.Join(unlinked, "\n")+"\n（已经关联了人物的没有列出。）")
	// 没有列出的那条（与它的人物，L2）不进账本：其余的最高是 finance 的 L2，这里换一个只含 L1 以下的范围来区分。
	scoped := newRTHarness(t, seed.store)
	rtExpectText(t, "work only", scoped.text("search_memories", map[string]any{"unlinked_only": true, "categories": []string{"work"}}),
		"这一页的 1 条记忆都已经关联了人物。")
	rtExpectDisclosure(t, scoped.Ledger, -1, false, 1)

	// 这一页都已经关联了人物，并且条数等于 limit：下一页从没有过滤的位置继续。
	rtExpectText(t, "full page of linked", h.text("search_memories", map[string]any{"unlinked_only": true, "limit": 1, "offset": position}),
		fmt.Sprintf("这一页的 1 条记忆都已经关联了人物。\n（后面可能还有：用 offset=%d 继续。）", position+1))
	// 条数等于 limit。
	limited := h.text("search_memories", map[string]any{"unlinked_only": true, "limit": 6})
	rtExpectText(t, "limit reached", limited, strings.Join(unlinked, "\n")+"\n（已经关联了人物的没有列出。）\n（后面可能还有：用 offset=6 继续。）")
	// 放不下：在条目的边界上停，下一页从停下的那一条在没有过滤的结果里的位置开始。
	tight := fixtureUnwrap(t, h.run(false, 200, "search_memories", map[string]any{"unlinked_only": true}))
	firstUnlinked, next := "", 0
	for index, id := range order {
		if id == seed.plain {
			continue
		}
		if firstUnlinked == "" {
			firstUnlinked = entries[id]
			continue
		}
		next = index
		break
	}
	rtExpectText(t, "tight", tight, firstUnlinked+"\n（已经关联了人物的没有列出。）\n"+fmt.Sprintf("（后面可能还有：用 offset=%d 继续。）", next))
}

func TestGetMemory_OutputFormat(t *testing.T) {
	seed := mtSeeded(t)
	h := newRTHarness(t, seed.store)
	plain := "[" + seed.plain + "] work / Amai · L1 · 人物：王芳[p:" + seed.person.ID + "]\n" +
		"文字：存储层迁移到 Go，由王芳评审\n创建：2026-10-19 03:00:00\n最近修改："
	record, err := seed.store.Memory(fixtureContext, domain.Owner(), seed.plain)
	if err != nil || record == nil {
		t.Fatal(err)
	}
	plain += FormatToolTime(record.UpdatedAt, fixtureBase.Location())
	// 标识容错：两端的空白与方括号。
	for _, id := range []string{seed.plain, "[" + seed.plain + "]", "  " + seed.plain + " ", " [" + seed.plain + "]\t"} {
		rtExpectText(t, "get "+id, h.text("get_memory", map[string]any{"id": id}), plain)
	}
	// 账本：记忆的 L1 与关联人物的 L2。
	rtExpectDisclosure(t, h.Ledger, 2, false, 4)

	// 被合并掉的旧标识：返回保留的那条，并说明。
	rtExpectText(t, "merged", h.text("get_memory", map[string]any{"id": seed.merged}),
		strings.Replace(plain, "\n文字：", "\n（你给的标识已经并入这一条。）\n文字：", 1))
	// 结构化字段按键排序。
	rtExpectText(t, "finance", h.text("get_memory", map[string]any{"id": seed.finance}),
		"["+seed.finance+"] finance / 支出 · L2\n文字：十月的房租是 85000 日元\n"+
			"字段：amount=85000，currency=JPY，date=2026-10-01，date_type=transaction，subject=self\n"+
			"创建：2026-10-19 03:02:00\n最近修改：2026-10-19 03:02:00")
	rtExpectText(t, "user made", h.text("get_memory", map[string]any{"id": seed.userMade}),
		"["+seed.userMade+"] general / 偏好 · L0 · 用户创建\n文字：习惯在上午写代码\n创建：2026-10-19 03:03:00\n最近修改：2026-10-19 03:03:00")
	rtExpectText(t, "edited", h.text("get_memory", map[string]any{"id": seed.edited}),
		"["+seed.edited+"] goals / 计划 · L1 · 用户修改过\n文字：一月中旬开始写论文\n创建：2026-10-19 03:04:00\n最近修改：2026-10-19 03:06:00")
	rtExpectText(t, "retired", h.text("get_memory", map[string]any{"id": seed.retired}),
		"["+seed.retired+"] work / Amai · L1 · 已撤下\n文字：后端全部用 Swift 实现\n创建：2026-10-19 03:04:00\n最近修改：2026-10-19 03:07:00")
	rtExpectText(t, "unclassified", h.text("get_memory", map[string]any{"id": seed.unclassified}),
		"["+seed.unclassified+"] health · 未分级\n文字：最近睡得比较晚\n创建：2026-10-19 03:04:00\n最近修改：2026-10-19 03:04:00")
	confirmed := h.text("get_memory", map[string]any{"id": seed.confirmed})
	if !strings.HasPrefix(confirmed, "["+seed.confirmed+"] goals / 计划 · L1 · 用户确认过\n文字：十二月完成架构迁移\n创建：2026-10-19 03:04:00\n最近修改：") {
		t.Errorf("confirmed: %s", confirmed)
	}

	// 不存在与无权读取（L4）：同一句话，不记账本。
	reads := h.Ledger.Reads()
	for _, id := range []string{seed.hidden, "m-00000000", "[]", "a:" + seed.plain} {
		rtExpectText(t, "missing "+id, h.failure("get_memory", map[string]any{"id": id}), "没有这条记忆，或者你无权读取它。")
	}
	if h.Ledger.Reads() != reads {
		t.Errorf("failed reads were recorded")
	}
	denied := h.run(true, 12_000, "get_memory", map[string]any{"id": seed.plain})
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取这个分区的授权。")
}

func TestGetMemoryEvidence_OutputFormat(t *testing.T) {
	s := fixtureStore(t)
	fixtureObserve(t, s, 1, "9F8E7D6C-3333-4000-8000-000000000003",
		[]fixtureLine{{"迁移方案第一节：数据表的拆分顺序", fixtureL1}, {"尚未分类的补充说明", nil}}, fixtureTitle("Plan.md"))
	fixtureObserve(t, s, 2, "other", []fixtureLine{{"另一条感知数据里的一行", fixtureL2}}, fixtureApp("Notes", "com.apple.Notes"))
	// L4 的内容块放在另一条感知数据里：活动以"other"整条为关键证据，"other"里有 L4 的块会让活动（与引用它的记忆）成为 L4，
	// 引擎就看不到它们了。
	fixtureObserve(t, s, 3, "secret", []fixtureLine{{"只能留在本机的一行", fixtureL4}}, fixtureApp("Notes", "com.apple.Notes"))
	planned := fixtureBlocks(t, s, "9F8E7D6C-3333-4000-8000-000000000003")
	other := fixtureBlocks(t, s, "other")
	secret := fixtureBlocks(t, s, "secret")
	activity := rtAddActivity(t, s, store.ActivityWrite{
		Day: "2026-10-19", Start: fixtureAt(0), End: fixtureAt(5), Title: "整理迁移方案", Category: "work", Status: store.ActivityClosed,
		Privacy: rtInherited(fixtureL1),
	}, []store.LinkWrite{store.KeyLink(store.ObservationTarget("other"))}, rtAgentAuthor, fixtureBase)
	section := "Amai"
	memory := rtAddMemory(t, s, store.MemoryWrite{Category: "work", Section: &section, Text: "迁移方案先拆数据表", Privacy: rtInherited(fixtureL1)},
		[]store.LinkWrite{
			store.KeyLink(store.BlockTarget(planned[0])),
			store.KeyLink(store.BlockTarget(planned[1])),
			store.KeyLink(store.BlockTarget(other[0])),
			store.KeyLink(store.ObservationTarget("9F8E7D6C-3333-4000-8000-000000000003")),
			store.KeyLink(store.ActivityTarget(activity)),
			// 覆盖范围的关联不决定等级：指向 L4 的内容块，引擎看不到这一条。
			store.CoverageLink(store.BlockTarget(secret[0])),
			store.CoverageLink(store.ObservationTarget("other")),
		}, rtAgentAuthor, fixtureBase)
	list, err := s.Evidence(fixtureContext, domain.OnDevice("tester"), store.MemoryRef(memory))
	if err != nil || list == nil {
		t.Fatalf("evidence: %v", err)
	}
	if len(list.Links) != 6 || list.HiddenCount == nil || *list.HiddenCount != 1 {
		t.Fatalf("links = %d, hidden = %v", len(list.Links), list.HiddenCount)
	}

	h := newRTHarness(t, s)
	// 各条证据的写法。内容块的原文只在这次运行读过它所在的感知数据之后才给出。
	line := func(link store.EvidenceLink, read bool) string {
		role := "覆盖范围"
		if link.Role == store.LinkKey {
			role = "关键证据"
		}
		switch link.Target {
		case store.BlockTarget(planned[0]):
			if read {
				return fmt.Sprintf("[b:%d] 内容块 · %s · L1\n  迁移方案第一节：数据表的拆分顺序", planned[0], role)
			}
			return fmt.Sprintf("[b:%d] 内容块 · %s\n  （原文不在这次运行读过的感知数据里。）", planned[0], role)
		case store.BlockTarget(planned[1]):
			if read {
				return fmt.Sprintf("[b:%d] 内容块 · %s · 未分级\n  尚未分类的补充说明", planned[1], role)
			}
			return fmt.Sprintf("[b:%d] 内容块 · %s\n  （原文不在这次运行读过的感知数据里。）", planned[1], role)
		case store.BlockTarget(other[0]):
			if read {
				return fmt.Sprintf("[b:%d] 内容块 · %s · L2\n  另一条感知数据里的一行", other[0], role)
			}
			return fmt.Sprintf("[b:%d] 内容块 · %s\n  （原文不在这次运行读过的感知数据里。）", other[0], role)
		case store.ObservationTarget("9F8E7D6C-3333-4000-8000-000000000003"):
			return "[o:9F8E7D6C] 感知数据 · " + role + " · 2026-10-19 03:01:00 · Xcode · Plan.md"
		case store.ObservationTarget("other"):
			return "[o:other] 感知数据 · " + role + " · 2026-10-19 03:02:00 · Notes"
		case store.ActivityTarget(activity):
			return "[a:" + activity + "] 活动 · " + role + " · 2026-10-19 03:00:00 – 2026-10-19 03:05:00\n  整理迁移方案"
		}
		t.Fatalf("unexpected link %+v", link)
		return ""
	}
	expected := func(read bool, offset, count int) string {
		lines := make([]string, 0, count)
		for _, link := range list.Links[offset : offset+count] {
			lines = append(lines, line(link, read))
		}
		text := fmt.Sprintf("证据（第 %d–%d 条，共 6 条）：\n", offset+1, offset+count) + strings.Join(lines, "\n")
		if offset+count < 6 {
			text += fmt.Sprintf("\n（后面还有：用 offset=%d 继续。）", offset+count)
		}
		return text + "\n（另有 1 条证据你无权读取。）"
	}
	// 证据列表按存储层给出的顺序（关键证据在前）。第一次：这次运行还没有读过任何感知数据——
	// 但列表里指向感知数据的证据在排版时会被读取并记进证据索引，排在它后面的内容块因此带上原文。
	first := h.text("get_memory_evidence", map[string]any{"id": memory})
	second := h.text("get_memory_evidence", map[string]any{"id": "[" + memory + "]"})
	rtExpectText(t, "after the observations were read", second, expected(true, 0, 6))
	if first != second {
		// 第一次调用时，排在所在感知数据之前的内容块没有原文。
		position := map[store.EvidenceTarget]int{}
		for index, link := range list.Links {
			position[link.Target] = index
		}
		// 内容块所在的感知数据排在它前面时，排版到它的时候已经读过。
		home := map[store.EvidenceTarget]int{
			store.BlockTarget(planned[0]): position[store.ObservationTarget("9F8E7D6C-3333-4000-8000-000000000003")],
			store.BlockTarget(planned[1]): position[store.ObservationTarget("9F8E7D6C-3333-4000-8000-000000000003")],
			store.BlockTarget(other[0]):   position[store.ObservationTarget("other")],
		}
		lines := make([]string, len(list.Links))
		for index, link := range list.Links {
			at, isBlock := home[link.Target]
			lines[index] = line(link, isBlock && index > at)
		}
		rtExpectText(t, "first call", first, "证据（第 1–6 条，共 6 条）：\n"+strings.Join(lines, "\n")+"\n（另有 1 条证据你无权读取。）")
	}
	// 读到的感知数据记进了证据索引；账本里是列出的内容的等级（L1 的块与应用、标题，L2 的块；未分级的块）。
	if home, ok := h.Evidence.ObservationContaining(planned[0]); !ok || home != "9F8E7D6C-3333-4000-8000-000000000003" {
		t.Errorf("evidence index = %q %v", home, ok)
	}
	if h.Ledger.Reads() != 2 {
		t.Errorf("reads = %d", h.Ledger.Reads())
	}
	disclosure := h.Ledger.Disclosure()
	if disclosure.MaxLevel == nil || *disclosure.MaxLevel != domain.Sensitive || !disclosure.IncludesUnclassified {
		t.Errorf("ledger = %+v", disclosure)
	}
	// 读后分类不由这个工具触发。
	if observations, blocks := h.classified(); len(observations) != 0 || len(blocks) != 0 {
		t.Errorf("classified = %v %v", observations, blocks)
	}

	// 分页：offset 与放不下时的提示。
	rtExpectText(t, "offset", h.text("get_memory_evidence", map[string]any{"id": memory, "offset": 4}), expected(true, 4, 2))
	rtExpectText(t, "offset beyond", h.text("get_memory_evidence", map[string]any{"id": memory, "offset": 99}),
		"证据（第 7–6 条，共 6 条）：\n\n（另有 1 条证据你无权读取。）")
	tight := fixtureUnwrap(t, h.run(false, 240, "get_memory_evidence", map[string]any{"id": memory}))
	if !strings.HasPrefix(tight, "证据（第 1–") || !strings.Contains(tight, "条，共 6 条）：\n"+line(list.Links[0], true)) ||
		!strings.Contains(tight, "\n（后面还有：用 offset=") || !strings.HasSuffix(tight, "\n（另有 1 条证据你无权读取。）") {
		t.Errorf("tight: %s", tight)
	}

	// 活动的证据：标识写成 a:…。
	rtExpectText(t, "activity", h.text("get_memory_evidence", map[string]any{"id": "a:" + activity}),
		"证据（第 1–1 条，共 1 条）：\n[o:other] 感知数据 · 关键证据 · 2026-10-19 03:02:00 · Notes")
	// 没有证据的记忆；不存在的标识。
	bare := rtAddMemory(t, s, store.MemoryWrite{Category: "general", Text: "没有证据的一条", Privacy: rtInherited(fixtureL0)}, nil, rtAgentAuthor, fixtureBase)
	rtExpectText(t, "no evidence", h.text("get_memory_evidence", map[string]any{"id": bare}), "它没有可以列出的证据。")
	for _, id := range []string{"m-00000000", "a:00000000-0000-4000-8000-000000000000", "  "} {
		rtExpectText(t, "missing "+id, h.failure("get_memory_evidence", map[string]any{"id": id}), "没有这条记忆或活动，或者你无权读取它。")
	}
	denied := h.run(true, 12_000, "get_memory_evidence", map[string]any{"id": memory})
	if denied.Outcome != toolloop.OutcomeToolError {
		t.Errorf("outcome = %v", denied.Outcome)
	}
	rtExpectText(t, "denied", fixtureUnwrap(t, denied), "当前没有读取它的授权。")
}

// 证据全部看不到时说明还有多少条；来源被用户删除之后标明已失效；一页最多 20 条。
func TestGetMemoryEvidence_HiddenInvalidatedAndPageSize(t *testing.T) {
	s := fixtureStore(t)
	fixtureObserve(t, s, 1, "secret", []fixtureLine{{"可以引用的一行", fixtureL1}, {"只能留在本机的一行", fixtureL4}})
	blocks := fixtureBlocks(t, s, "secret")
	onlyHidden := rtAddMemory(t, s, store.MemoryWrite{Category: "general", Text: "证据都看不到的一条", Privacy: rtInherited(fixtureL0)},
		[]store.LinkWrite{store.CoverageLink(store.BlockTarget(blocks[1]))}, rtAgentAuthor, fixtureBase)
	h := newRTHarness(t, s)
	rtExpectText(t, "only hidden", h.text("get_memory_evidence", map[string]any{"id": onlyHidden}), "它没有可以列出的证据。（另有 1 条你无权读取。）")

	// 25 条证据：一页 20 条。
	var links []store.LinkWrite
	for index := 0; index < 25; index++ {
		id := fmt.Sprintf("page-%02d", index)
		fixtureObserve(t, s, 10+float64(index), id, []fixtureLine{{fmt.Sprintf("第 %d 条感知数据", index), fixtureL1}})
		links = append(links, store.KeyLink(store.ObservationTarget(id)))
	}
	many := rtAddMemory(t, s, store.MemoryWrite{Category: "general", Text: "证据很多的一条", Privacy: rtInherited(fixtureL0)}, links, rtAgentAuthor, fixtureBase)
	first := h.text("get_memory_evidence", map[string]any{"id": many})
	if !strings.HasPrefix(first, "证据（第 1–20 条，共 25 条）：\n[o:page-") || !strings.HasSuffix(first, "\n（后面还有：用 offset=20 继续。）") ||
		strings.Count(first, "] 感知数据 · 关键证据 · ") != 20 {
		t.Errorf("first page: %s", first)
	}
	rest := h.text("get_memory_evidence", map[string]any{"id": many, "offset": 20})
	if !strings.HasPrefix(rest, "证据（第 21–25 条，共 25 条）：\n") || strings.Contains(rest, "后面还有") || strings.Count(rest, "] 感知数据 · 关键证据 · ") != 5 {
		t.Errorf("second page: %s", rest)
	}

	// 用户删除了一部分来源：留下的记忆里那些证据标明已失效，不再读取它指向的对象。
	if _, err := s.Erase(fixtureContext, fixtureAt(10), fixtureAt(12.5), fixtureAt(200)); err != nil {
		t.Fatalf("erase: %v", err)
	}
	after := h.text("get_memory_evidence", map[string]any{"id": many})
	if strings.Count(after, "] 感知数据 · 关键证据 · 已失效（来源已被用户删除）") != 3 {
		t.Errorf("after erase: %s", after)
	}
	for _, id := range []string{"page-00", "page-01", "page-02"} {
		if !strings.Contains(after, "[o:"+id+"] 感知数据 · 关键证据 · 已失效（来源已被用户删除）") {
			t.Errorf("%s is not marked as invalidated: %s", id, after)
		}
	}
}

func TestWriteMemoryID(t *testing.T) {
	for raw, want := range map[string]string{
		"m-1a2b3c4d":      "m-1a2b3c4d",
		" [m-1a2b3c4d]\t": "m-1a2b3c4d",
		"[ m-1a2b3c4d ]":  " m-1a2b3c4d ",
		"[m-1a2b3c4d":     "[m-1a2b3c4d",
		"[]":              "",
		"[":               "[",
		"":                "",
		"　m-1a2b3c4d":     "m-1a2b3c4d",
	} {
		if got := writeMemoryID(raw); got != want {
			t.Errorf("writeMemoryID(%q) = %q, want %q", raw, got, want)
		}
	}
}
