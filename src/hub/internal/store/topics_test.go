package store

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 内容的类别与权限（ADR-0024 决定一）。类别由测试直接写入，分类器见 internal/privacy。

var (
	workTopic   = domain.TopicsOf("work")
	healthTopic = domain.TopicsOf("health")
)

const (
	testActivity1 = "00000000-0000-4000-8000-000000000001"
	testActivity2 = "00000000-0000-4000-8000-000000000002"
	testActivity3 = "00000000-0000-4000-8000-000000000003"
)

// workAgent 开放了活动、屏幕历史与工作（都到 L1），没有开放其他类别。
func workAgent(t *testing.T, s *Store) domain.Principal {
	t.Helper()
	agent := domain.External("mcp:work")
	for _, scope := range []domain.AccessScope{domain.ScopeActivity, domain.ScopeObservation, domain.ScopeMemory("work")} {
		grant(t, s, agent, scope, domain.Personal, GrantOptions{})
	}
	return agent
}

// settleActivity 像按需分类那样判定一条活动：title 是标题的类别，其余依次是各句的。
func settleActivity(t *testing.T, s *Store, id string, title domain.Topics, sentences ...domain.Topics) {
	t.Helper()
	agent := workAgent(t, s)
	need, err := s.TopicNeed(ctxBg, agent, domain.ScopeActivity)
	noError(t, err)
	items, err := s.DerivedMissingTopics(ctxBg, domain.Owner(), []DerivedClassificationTarget{ClassifyActivity(id)}, need)
	noError(t, err)
	if len(items) != 1 {
		t.Fatalf("items waiting for topics: %+v", items)
	}
	written, err := s.ApplyDerivedTopics(ctxBg, items[0], title, sentences)
	noError(t, err)
	if !written {
		t.Fatal("topics were not written")
	}
}

// settleScreen 判定一条感知数据里各行的类别（按文字）；应用与标题不涉及任何类别。
func settleScreen(t *testing.T, s *Store, observation string, topics map[string]domain.Topics) {
	t.Helper()
	detail, err := s.Observation(ctxBg, domain.Owner(), observation)
	noError(t, err)
	var context int64
	noError(t, s.readDB.QueryRow("SELECT context_id FROM observation WHERE id = ?", observation).Scan(&context))
	none := domain.Topics(0)
	found := ScreenTopics{ContextID: context, App: &none, Title: &none, Blocks: map[int64]domain.Topics{}}
	for _, block := range append(slices.Clone(detail.Blocks), detail.AXBlocks...) {
		if value, ok := topics[block.Text]; ok {
			found.Blocks[block.ID] = value
		}
	}
	_, err = s.ApplyScreenTopics(ctxBg, found)
	noError(t, err)
}

func screenTexts(t *testing.T, s *Store, reader domain.Principal, observation string) []string {
	t.Helper()
	detail, err := s.Observation(ctxBg, reader, observation)
	noError(t, err)
	var out []string
	if detail != nil {
		for _, block := range detail.Blocks {
			out = append(out, block.Text)
		}
	}
	return out
}

func personal() *domain.PrivacyLevel { return domain.Level(domain.Personal) }

// 每个类别 × 开放哪个类别：读得到的恰好是涉及的类别全部开放的那些；没有判定的只有六个都开放时才读得到。
func TestTopics_EveryCategoryAgainstEveryGrant(t *testing.T) {
	s := openStore(t)
	ids, lines := map[string]string{}, map[string]domain.Topics{}
	for i, category := range memoryCategories {
		lines["line "+category] = domain.TopicsOf(category)
		ids[category] = addActivity(t, s, activityWrite(float64(i*1000), actTitle("about "+category), actSummary("x"), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
		settleActivity(t, s, ids[category], domain.TopicsOf(category), 0)
	}
	unjudged := addActivity(t, s, activityWrite(9000, actTitle("unjudged"), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
	var text []string
	levels := []*domain.PrivacyLevel{}
	for _, category := range memoryCategories {
		text, levels = append(text, "line "+category), append(levels, personal())
	}
	mustWrite(t, s, capture(1, withID("c1"), withText(strings.Join(append(text, "line unjudged"), "\n")), withLevels(append(levels, personal())...)))
	observation := search(t, s, domain.Owner(), nil)[0].ID
	settleScreen(t, s, observation, lines)

	for _, granted := range memoryCategories {
		agent := domain.External("mcp:only-" + granted)
		for _, scope := range []domain.AccessScope{domain.ScopeActivity, domain.ScopeObservation, domain.ScopeMemory(granted)} {
			grant(t, s, agent, scope, domain.Personal, GrantOptions{})
		}
		if got := activityIDs(searchActivities(t, s, agent, nil)); !slices.Equal(got, []string{ids[granted]}) {
			t.Errorf("%s: activities %v", granted, got)
		}
		if got := screenTexts(t, s, agent, observation); !slices.Equal(got, []string{"line " + granted}) {
			t.Errorf("%s: screen %v", granted, got)
		}
		for _, category := range memoryCategories {
			hits := search(t, s, agent, keywords(category))
			if (len(hits) > 0) != (category == granted) {
				t.Errorf("%s searching for %s: %v", granted, category, hits)
			}
		}
	}
	all := domain.External("mcp:all")
	grantFully(t, s, all, domain.ScopeActivity, domain.Personal, GrantOptions{})
	grantFully(t, s, all, domain.ScopeObservation, domain.Personal, GrantOptions{})
	if got := activityIDs(searchActivities(t, s, all, nil)); len(got) != 7 || !slices.Contains(got, unjudged) {
		t.Errorf("everything open: %v", got)
	}
	if got := screenTexts(t, s, all, observation); len(got) != 7 {
		t.Errorf("everything open: %v", got)
	}
	// 只开放了这一层、一个类别也没有开放：什么都读不到，不是出错。
	none := domain.External("mcp:none")
	grant(t, s, none, domain.ScopeActivity, domain.Personal, GrantOptions{})
	if got := searchActivities(t, s, none, nil); len(got) != 0 {
		t.Errorf("no category open: %v", got)
	}
}

// 类别的等级上限：内容的等级不能超过它涉及的每个类别的上限，不只是这一层的。
func TestTopics_EachCategoryKeepsItsOwnCeiling(t *testing.T) {
	s := openStore(t)
	agent := domain.External("mcp:x")
	grant(t, s, agent, domain.ScopeActivity, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	grant(t, s, agent, domain.ScopeMemory("work"), domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	grant(t, s, agent, domain.ScopeMemory("health"), domain.Personal, GrantOptions{})
	for level := domain.Shareable; level <= domain.Restricted; level++ {
		for name, topics := range map[string]domain.Topics{"work": workTopic, "health": healthTopic, "both": workTopic | healthTopic} {
			id := addActivity(t, s, activityWrite(1, actPrivacy(fixed(domain.Level(level)))), nil, domain.AuthorSystem("test"))
			noError(t, s.SetActivityTopics(ctxBg, id, &topics))
			record, err := s.Activity(ctxBg, agent, id)
			noError(t, err)
			want := level <= domain.Personal || (level == domain.Sensitive && name == "work")
			if (record != nil) != want {
				t.Errorf("L%d %s: readable %v, want %v", level, name, record != nil, want)
			}
		}
	}
}

// 能按句拆开时只去掉读不到的句子，没有任何地方说明去掉过；标题读不到时整条不交付。
func TestTopics_AnActivityIsReadSentenceBySentence(t *testing.T) {
	s := openStore(t)
	summary := "Reviewed the release plan. Booked a checkup at 3.5 pm; 和团队开会。改了简历。"
	if got := splitSentences(summary); len(got) != 4 || strings.Join(got, "") != summary {
		t.Fatalf("sentences: %q", got)
	}
	id := addActivity(t, s, activityWrite(1, actTitle("Release"), actSummary(summary), actCategory("health"), actApps("Clinic"), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
	agent := workAgent(t, s)
	if got, err := s.Activity(ctxBg, agent, id); err != nil || got != nil {
		t.Fatalf("before it was judged: %+v %v", got, err)
	}
	settleActivity(t, s, id, workTopic, workTopic, healthTopic, workTopic, workTopic|domain.TopicsOf("goals"))
	got := requireActivity(t, s, agent, id)
	if got.Summary != "Reviewed the release plan. 和团队开会。" || got.Title != "Release" || got.Category != "" || len(got.Apps) != 0 || !got.Partial {
		t.Fatalf("what the agent reads: %+v", got)
	}
	// 用隐藏的句子检索不到；用读得到的可以。
	for query, want := range map[string]int{"checkup": 0, "简历": 0, "release checkup": 0, "release plan": 1} {
		if hits := searchActivities(t, s, agent, func(q *ActivityQuery) { q.Keywords = query }); len(hits) != want {
			t.Errorf("%q: %d hits, want %d", query, len(hits), want)
		}
	}
	if owner := requireActivity(t, s, domain.Owner(), id); owner.Summary != summary || owner.Partial {
		t.Fatalf("the owner reads: %+v", owner)
	}

	hidden := addActivity(t, s, activityWrite(5000, actTitle("Checkup"), actSummary("Release plan."), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
	settleActivity(t, s, hidden, healthTopic, workTopic)
	if got, err := s.Activity(ctxBg, agent, hidden); err != nil || got != nil {
		t.Fatalf("with a hidden title: %+v %v", got, err)
	}
}

// 直接引用的内容块带着某个类别，而没有一句话说到它：定位不到，整条按全部类别判断。证据后来才判定、或后来被删掉时也一样。
func TestTopics_EvidenceThatCannotBeLocatedClosesTheWholeActivity(t *testing.T) {
	s := openStore(t)
	agent := workAgent(t, s)
	mustWrite(t, s, capture(1, withID("c1"), withText("lab results\nrelease plan"), withLevels(personal(), personal())))
	observation := search(t, s, domain.Owner(), nil)[0].ID
	ids := blockIDsOf(t, s, observation)
	cites := func(start float64, block int64) string {
		id := addActivity(t, s, activityWrite(start, actSummary("Wrote. Read."), actPrivacy(fixed(personal()))), []LinkWrite{KeyLink(BlockTarget(block))}, domain.AuthorSystem("test"))
		settleActivity(t, s, id, workTopic, workTopic, workTopic)
		return id
	}
	lab, plan := cites(1, ids[0]), cites(5000, ids[1])
	for _, id := range []string{lab, plan} {
		requireActivity(t, s, agent, id)
	}
	settleScreen(t, s, observation, map[string]domain.Topics{"lab results": healthTopic, "release plan": workTopic})
	if got, err := s.Activity(ctxBg, agent, lab); err != nil || got != nil {
		t.Fatalf("after its evidence was judged as health: %+v %v", got, err)
	}
	requireActivity(t, s, agent, plan)

	// 证据过期删除之后不会放开：累计过的类别留着。
	_, err := s.PurgeObservations(ctxBg, at(1000))
	noError(t, err)
	if got, err := s.Activity(ctxBg, agent, lab); err != nil || got != nil {
		t.Fatalf("after its evidence expired: %+v %v", got, err)
	}
	// 用户知道这条活动只涉及工作：手动设定之后可读，不需要模型。
	noError(t, s.SetActivityTopics(ctxBg, lab, &workTopic))
	if got := requireActivity(t, s, agent, lab); got.Partial {
		t.Fatalf("set by the user: %+v", got)
	}
	if owner := requireActivity(t, s, domain.Owner(), lab); !owner.TopicsByUser || owner.Topics == nil || *owner.Topics != workTopic {
		t.Fatalf("the owner sees: %+v", owner)
	}
	noError(t, s.SetActivityTopics(ctxBg, lab, nil))
	if got, err := s.Activity(ctxBg, agent, lab); err != nil || got != nil {
		t.Fatalf("after the setting was withdrawn: %+v %v", got, err)
	}
}

// 文字改写之后原来的判定作废；判定期间改写过的，迟到的结果不写。
func TestTopics_RewritingAnActivityDiscardsItsTopics(t *testing.T) {
	s := openStore(t)
	agent := workAgent(t, s)
	id := addActivity(t, s, activityWrite(1, actID(testActivity1), actSummary("Wrote the plan."), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
	need, err := s.TopicNeed(ctxBg, agent, domain.ScopeActivity)
	noError(t, err)
	late, err := s.DerivedMissingTopics(ctxBg, domain.Owner(), []DerivedClassificationTarget{ClassifyActivity(id)}, need)
	noError(t, err)
	settleActivity(t, s, id, workTopic, workTopic)
	requireActivity(t, s, agent, id)
	addActivity(t, s, activityWrite(1, actID(testActivity1), actSummary("Saw a doctor."), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
	if got, err := s.Activity(ctxBg, agent, id); err != nil || got != nil {
		t.Fatalf("rewritten: %+v %v", got, err)
	}
	if written, err := s.ApplyDerivedTopics(ctxBg, late[0], workTopic, []domain.Topics{workTopic}); err != nil || written {
		t.Fatalf("a late result for the old text was written: %v %v", written, err)
	}
}

// 每天的笔记整条判断；分区笔记与长期记忆按分区授权，不看类别。
func TestTopics_DayNotesAreJudgedAsAWhole(t *testing.T) {
	s := openStore(t)
	agent := workAgent(t, s)
	verdict := domain.Verdict(domain.Personal, domain.BasisUser)
	note, err := s.CreateNote(ctxBg, DayNotes("2026-10-19"), "Planned the release. Felt sick.", verdict, NoteAuthorUser, at(0))
	noError(t, err)
	category, err := s.CreateNote(ctxBg, CategoryNotes("work"), "Release notes.", verdict, NoteAuthorUser, at(0))
	noError(t, err)
	read := func(scope NoteScope) int {
		notes, err := s.Notes(ctxBg, agent, scope)
		noError(t, err)
		return len(notes)
	}
	need, err := s.TopicNeed(ctxBg, agent, domain.ScopeActivity)
	noError(t, err)
	items, err := s.DerivedMissingTopics(ctxBg, domain.Owner(), []DerivedClassificationTarget{ClassifyNote(note), ClassifyNote(category)}, need)
	noError(t, err)
	if len(items) != 1 || len(items[0].Sentences) != 2 || read(DayNotes("2026-10-19")) != 0 || read(CategoryNotes("work")) != 1 {
		t.Fatalf("waiting: %+v", items)
	}
	_, err = s.ApplyDerivedTopics(ctxBg, items[0], 0, []domain.Topics{workTopic, healthTopic})
	noError(t, err)
	if read(DayNotes("2026-10-19")) != 0 {
		t.Fatal("a note that touches health is readable")
	}
	noError(t, s.UpdateNote(ctxBg, note, "Planned the release.", NoteAuthorUser, at(1)))
	items, err = s.DerivedMissingTopics(ctxBg, domain.Owner(), []DerivedClassificationTarget{ClassifyNote(note)}, need)
	noError(t, err)
	if len(items) != 1 {
		t.Fatalf("a rewritten note is not judged again: %+v", items)
	}
	_, err = s.ApplyDerivedTopics(ctxBg, items[0], 0, []domain.Topics{workTopic})
	noError(t, err)
	if read(DayNotes("2026-10-19")) != 1 {
		t.Fatal("a note about work is not readable")
	}
}

// 隐藏的内容不留痕迹：读到的与那几行、那几条根本不存在时逐字节相同。
func TestTopics_HiddenContentLeavesNoTrace(t *testing.T) {
	read := func(withHidden bool) string {
		s := openStore(t)
		text, levels := []string{"release plan", "meeting at four"}, []*domain.PrivacyLevel{personal(), personal()}
		if withHidden {
			text, levels = append(text, "blood test", "not judged"), append(levels, personal(), personal())
		}
		mustWrite(t, s, capture(1, withID("c1"), withText(strings.Join(text, "\n")), withLevels(levels...)))
		observation := search(t, s, domain.Owner(), nil)[0].ID
		settleScreen(t, s, observation, map[string]domain.Topics{"release plan": workTopic, "meeting at four": workTopic, "blood test": healthTopic})
		open := addActivity(t, s, activityWrite(1, actID(testActivity1), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
		settleActivity(t, s, open, workTopic, workTopic)
		if withHidden {
			hidden := addActivity(t, s, activityWrite(5000, actID(testActivity2), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
			noError(t, s.SetActivityTopics(ctxBg, hidden, &healthTopic))
			addActivity(t, s, activityWrite(8000, actID(testActivity3), actPrivacy(fixed(personal()))), nil, domain.AuthorSystem("test"))
		}
		agent := workAgent(t, s)
		var out strings.Builder
		show := func(value any) {
			encoded, err := json.Marshal(value)
			noError(t, err)
			fmt.Fprintf(&out, "%s\n", encoded)
		}
		for _, hit := range search(t, s, agent, nil) {
			show([]any{hit.Excerpt, hit.Count, hit.AppName, hit.WindowTitle})
		}
		show(screenTexts(t, s, agent, observation))
		show(search(t, s, agent, keywords("blood")))
		for _, a := range searchActivities(t, s, agent, nil) {
			show([]any{a.ID, a.Title, a.Summary, a.Category, a.Apps, a.Partial})
		}
		return out.String()
	}
	if without, with := read(false), read(true); without != with {
		t.Fatalf("hidden content shows:\n%s\nwithout it:\n%s", with, without)
	}
}

// 需要判定的只有"判定了才知道能不能读"的内容：全部开放、或一个类别都没有开放时不需要；本人与引擎不受影响。
func TestTopics_NeedOnlyWhatDecidesAccess(t *testing.T) {
	s := openStore(t)
	need := func(p domain.Principal) TopicNeed {
		n, err := s.TopicNeed(ctxBg, p, domain.ScopeObservation)
		noError(t, err)
		return n
	}
	all, none, stranger := domain.External("mcp:all"), domain.External("mcp:none"), domain.External("mcp:stranger")
	grantFully(t, s, all, domain.ScopeObservation, domain.Personal, GrantOptions{})
	grant(t, s, none, domain.ScopeObservation, domain.Personal, GrantOptions{})
	for name, p := range map[string]domain.Principal{"all": all, "stranger": stranger, "owner": domain.Owner()} {
		if need(p).Any() {
			t.Errorf("%s needs topics", name)
		}
	}
	// 一个类别都没有开放：只有 L0 可能不涉及任何类别。
	if n := need(none); !n.Includes(domain.Level(domain.Shareable)) || n.Includes(personal()) {
		t.Errorf("no category open: %+v", n)
	}
	partly := need(workAgent(t, s))
	if !partly.Includes(personal()) || partly.Includes(domain.Level(domain.Sensitive)) || partly.Includes(nil) {
		t.Errorf("work open up to L1: %+v", partly)
	}

	// 待分类的窗口只带没有判定的内容；判定过的作为上下文，不重复判定。
	mustWrite(t, s, capture(1, withID("c1"), withText("release plan\nblood test"), withLevels(personal(), domain.Level(domain.Sensitive))))
	observation := search(t, s, domain.Owner(), nil)[0].ID
	restriction := RestrictToObservations([]string{observation}).MissingTopics(partly)
	contexts, err := s.ContextIDsMissingTopics(ctxBg, restriction)
	noError(t, err)
	if len(contexts) != 1 {
		t.Fatalf("contexts: %v", contexts)
	}
	window, err := s.PrivacyClassificationWindow(ctxBg, domain.OnDevice("test"), contexts[0], 10, 10, restriction)
	noError(t, err)
	if ids := window.PendingBlockIDs(); len(ids) != 1 || len(window.Blocks) != 2 {
		t.Fatalf("window: %+v", window)
	}
	settleScreen(t, s, observation, map[string]domain.Topics{"release plan": workTopic})
	if contexts, err = s.ContextIDsMissingTopics(ctxBg, restriction); err != nil || len(contexts) != 0 {
		t.Fatalf("after judging: %v %v", contexts, err)
	}
}
