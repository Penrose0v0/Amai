package assistant

import (
	"fmt"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对应 Tests/AmaiAssistantTests/DatabaseMemorySourceTests.swift：助手从主数据库检索——混合检索、隐私等级、来源关联、
// 时间线、屏幕文字、权限（下游主体 assistant 的授权与上限）与按需分类。全部是合成数据。

type dbFixture struct {
	*testDB
	activity  string
	memory    string
	sensitive string
}

func newDBFixture(t *testing.T) *dbFixture {
	t.Helper()
	d := openTestDB(t, dbAt(5000))
	f := &dbFixture{testDB: d}
	f.activity = d.activity(dbDay, dbAt(540), dbAt(600), "实现 Lumen 的离线同步", "决定放弃 CloudKit，改用自建同步服务", personalPrivacy())
	f.memory = d.memory("work", "Lumen", "Lumen 放弃 CloudKit，因为要支持安卓", []string{dbDay}, personalPrivacy(),
		store.KeyLink(store.ActivityTarget(f.activity)))
	f.sensitive = d.memory("health", "", "每周跑步三次，膝盖有旧伤", nil, fixedPrivacy(domain.Level(domain.Sensitive)))
	return f
}

// src 对应 Fixture.source：授权写进授权表，由存储层执行。默认全部范围开放到 L2，向量用"概念"假模型。
func (f *dbFixture) src(a *domain.AssistantAccess, classification Classification) *DatabaseSource {
	granted := everything()
	if a != nil {
		granted = *a
	}
	return f.source(granted, conceptEmbedder{}, classification)
}

func search(t *testing.T, source *DatabaseSource, query string) []RecallHit {
	t.Helper()
	hits, err := source.SearchForRecall(bg, query, 10, dbAt(2000), nil)
	if err != nil {
		t.Fatalf("search %q: %v", query, err)
	}
	return hits
}

func findHit(hits []RecallHit, id string) *RecallHit {
	for i := range hits {
		if hits[i].ID == id {
			return &hits[i]
		}
	}
	return nil
}

func TestDatabaseKeywordHitsCarryPrivacyLevelAndEvidence(t *testing.T) {
	f := newDBFixture(t)
	hits := search(t, f.src(nil, nil), "CloudKit")
	memory := findHit(hits, f.memory)
	if memory == nil {
		t.Fatalf("memory not found: %+v", hits)
	}
	if memory.Kind != HitMemory || memory.Category != retrieval.Work || memory.File != "work.md" || memory.Section != "Lumen" {
		t.Fatalf("memory: %+v", memory)
	}
	if memory.PrivacyLevel == nil || *memory.PrivacyLevel != domain.Personal {
		t.Fatal("privacy level")
	}
	if !slices.Equal(memory.Evidence, []string{"2026-10-19 09:00–10:00 实现 Lumen 的离线同步"}) {
		t.Fatalf("evidence: %v", memory.Evidence)
	}
	activity := findHit(hits, f.activity)
	if activity == nil || activity.Kind != HitActivity || activity.Date != dbDay {
		t.Fatalf("activity: %+v", activity)
	}
}

func TestDatabaseSemanticSearchFindsMemoriesWithoutSharedWords(t *testing.T) {
	f := newDBFixture(t)
	source := f.src(nil, nil)
	if n, err := source.EmbedPending(bg, 0, dbAt(2000)); err != nil || n == 0 {
		t.Fatalf("embed: %d %v", n, err)
	}
	hit := findHit(search(t, source, "我的锻炼习惯"), f.sensitive)
	if hit == nil || hit.PrivacyLevel == nil || *hit.PrivacyLevel != domain.Sensitive {
		t.Fatalf("hit: %+v", hit)
	}
	// 格式里注明敏感。
	if !strings.Contains(formatHit(*hit), "health, sensitive") {
		t.Fatalf("format: %s", formatHit(*hit))
	}
}

// 索引只是缓存：改了、撤下的记忆立即按数据库为准。
func TestDatabaseEditsAndRetirementsTakeEffect(t *testing.T) {
	f := newDBFixture(t)
	source := f.src(nil, nil)
	search(t, source, "CloudKit")
	text := "Lumen 改用 iCloud Drive 做同步"
	if ok, err := f.store.UpdateMemory(bg, f.memory, store.MemoryChange{Text: &text}, nil, domain.AuthorUser(), f.now); !ok || err != nil {
		t.Fatalf("update: %v %v", ok, err)
	}
	if _, err := source.Sync(bg, true, dbAt(2000)); err != nil {
		t.Fatal(err)
	}
	if hit := findHit(search(t, source, "iCloud"), f.memory); hit == nil || hit.Content != text {
		t.Fatalf("updated: %+v", hit)
	}
	if ok, err := f.store.RetireMemory(bg, f.sensitive, domain.AuthorUser(), f.now); !ok || err != nil {
		t.Fatalf("retire: %v %v", ok, err)
	}
	if _, err := source.Sync(bg, true, dbAt(2000)); err != nil {
		t.Fatal(err)
	}
	if hits := search(t, source, "膝盖"); len(hits) != 0 {
		t.Fatalf("retired memory found: %+v", hits)
	}
}

func TestDatabaseCategoriesFromTheSettingsAreRespected(t *testing.T) {
	f := newDBFixture(t)
	a := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Sensitive})
	source := f.src(&a, nil)
	for _, hit := range search(t, source, "膝盖 CloudKit") {
		if hit.Category != retrieval.Work {
			t.Fatalf("hit outside work: %+v", hit)
		}
	}
	if _, err := source.Timeline(bg, dbDay); err == nil {
		t.Fatal("timeline without the activity grant")
	}
}

// 社交是主数据库的分区之一：勾选时能检索到，不勾时读不到。
func TestDatabaseSocialMemoriesFollowTheSetting(t *testing.T) {
	f := newDBFixture(t)
	social := f.testDB.memory("social", "王芳", "王芳是 Lumen 的设计师，每周二一起评审", nil, personalPrivacy())
	granted := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Sensitive, domain.ScopeMemory("social"): domain.Sensitive})
	hit := findHit(search(t, f.src(&granted, nil), "王芳 评审"), social)
	if hit == nil || hit.Category != retrieval.Social || hit.File != "social.md" || hit.Section != "王芳" {
		t.Fatalf("social: %+v", hit)
	}
	withheld := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Sensitive})
	if findHit(search(t, f.src(&withheld, nil), "王芳 评审"), social) != nil {
		t.Fatal("social memory without the grant")
	}
}

// 助手的可读分区要覆盖主数据库的全部分区。
func TestDatabaseEveryCategoryCanBeGrantedToTheAssistant(t *testing.T) {
	for _, name := range domain.MemoryCategories {
		category, ok := retrieval.ParseCategory(name)
		file, hasFile := category.File()
		if !ok || !hasFile || file != name+".md" {
			t.Errorf("%s: %v %s", name, ok, file)
		}
	}
	if category, ok := retrieval.CategoryOfFile("social.md"); !ok || category != retrieval.Social {
		t.Fatal("social.md")
	}
}

func TestDatabaseTimelineComesFromActivities(t *testing.T) {
	f := newDBFixture(t)
	timeline, err := f.src(nil, nil).Timeline(bg, dbDay)
	if err != nil || !timeline.Exists || len(timeline.Entries) != 1 {
		t.Fatalf("timeline: %+v %v", timeline, err)
	}
	if timeline.Entries[0].Start != "09:00" || timeline.Entries[0].Title != "实现 Lumen 的离线同步" {
		t.Fatalf("entry: %+v", timeline.Entries[0])
	}
	if other, err := f.src(nil, nil).Timeline(bg, "2026-10-20"); err != nil || other.Exists {
		t.Fatalf("empty day: %+v %v", other, err)
	}
}

// 同时进行的活动：交给模型的内容里说明合计，各条的时长不能相加。
func TestDatabaseRecallCountsOverlappingTimeOnce(t *testing.T) {
	f := newDBFixture(t)
	recall := func() string {
		return NewMemoryRecall(f.src(nil, nil), time.UTC, DefaultTokenBudget).Recall(bg, dbDay+" 做了什么？", "", nil, nil, dbAt(2000)).Text
	}
	const note = "some activities ran at the same time"
	if text := recall(); strings.Contains(text, note) {
		t.Fatalf("nothing overlaps: %s", text)
	}
	only, err := f.src(nil, nil).Timeline(bg, dbDay)
	if err != nil {
		t.Fatal(err)
	}
	records, err := f.store.SearchActivities(bg, domain.Owner(), store.NewActivityQuery())
	if err != nil || len(records) != 1 {
		t.Fatalf("activities: %d %v", len(records), err)
	}
	coding := records[0]
	// 后半段同时在看讲座，看到写完之后 30 分钟。
	half := coding.Start.Add(coding.End.Sub(coding.Start) / 2)
	f.testDB.activity(dbDay, half, coding.End.Add(30*time.Minute), "看讲座", "一边写代码一边看", store.InheritedPrivacy(store.PrivacyFloor{Level: domain.Level(domain.Personal)}))
	f.judge(domain.TopicsOf("work"))
	timeline, err := f.src(nil, nil).Timeline(bg, dbDay)
	if err != nil || timeline.Time.Total != only.Time.Total+30*time.Minute || timeline.Time.Parallel != coding.End.Sub(half) {
		t.Fatalf("time: %+v (alone %+v) %v", timeline.Time, only.Time, err)
	}
	if text := recall(); !strings.Contains(text, note) || !strings.Contains(text, "Do not add up") {
		t.Fatalf("missing note: %s", text)
	}
}

// 助手按自己的授权读取，不借用引擎授权。
func TestDatabaseTheAssistantReadsOnlyWithItsOwnGrants(t *testing.T) {
	f := newDBFixture(t)
	if err := f.store.AuthorizeCloudEngine(bg, "fake-cloud", false, f.now); err != nil {
		t.Fatal(err)
	}
	none := access(nil)
	if hits := search(t, f.src(&none, nil), "CloudKit"); len(hits) != 0 {
		t.Fatalf("hits without grants: %+v", hits)
	}
	granted := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Personal})
	if findHit(search(t, f.src(&granted, nil), "CloudKit"), f.memory) == nil {
		t.Fatal("granted memory not found")
	}
}

// 上限由存储层执行：L2 的健康记忆在上限 L1 时读不到，开放到 L2 才读得到；L3 无论如何都读不到。
func TestDatabaseTheCeilingIsEnforcedAndL3IsNeverReadable(t *testing.T) {
	f := newDBFixture(t)
	restricted := f.testDB.memory("health", "", "膝盖旧伤在做心理咨询相关的康复", nil, fixedPrivacy(domain.Level(domain.Restricted)))
	personal := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("health"): domain.Personal})
	if hits := search(t, f.src(&personal, nil), "膝盖"); len(hits) != 0 {
		t.Fatalf("hits under L1: %+v", hits)
	}
	sensitive := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("health"): domain.Sensitive})
	hits := search(t, f.src(&sensitive, nil), "膝盖")
	if findHit(hits, f.sensitive) == nil || findHit(hits, restricted) != nil {
		t.Fatalf("hits under L2: %+v", hits)
	}
}

// 还没有等级的记忆：没有分类器时读不到；有分类器时命中后先分类、写回，再按助手的上限交付（分高了照旧读不到）。
func TestDatabaseUnclassifiedMemoriesAreClassifiedOnDemandBeforeDelivery(t *testing.T) {
	f := newDBFixture(t)
	pending := f.testDB.memory("work", "", "Orbit 的标注工具改用 JSONL", nil, migratedPrivacy())
	secret := f.testDB.memory("work", "", "Orbit 的合同报价", nil, migratedPrivacy())
	a := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Personal})
	if hits := search(t, f.src(&a, nil), "Orbit"); len(hits) != 0 {
		t.Fatalf("unclassified hits without a classifier: %+v", hits)
	}
	classification := &fakeClassification{database: f.store, available: true, level: func(target privacy.DerivedTarget) *domain.PrivacyLevel {
		if target.ID == secret {
			return domain.Level(domain.Sensitive)
		}
		return domain.Level(domain.Personal)
	}}
	hits := search(t, f.src(&a, classification), "Orbit")
	if len(hits) != 1 || hits[0].ID != pending {
		t.Fatalf("hits: %+v", hits)
	}
	requested := map[string]bool{}
	for _, target := range classification.requestedTargets() {
		requested[string(target.Kind)+":"+target.ID] = true
	}
	if !requested[string(privacy.DerivedMemory)+":"+pending] || !requested[string(privacy.DerivedMemory)+":"+secret] {
		t.Fatalf("requested: %v", requested)
	}
	memory, err := f.store.Memory(bg, domain.Owner(), pending)
	if err != nil || memory.PrivacyLevel == nil || *memory.PrivacyLevel != domain.Personal {
		t.Fatalf("written back: %+v %v", memory, err)
	}
}

// 时间线：当天还没有等级的活动先分类，再按活动记录的授权交付。
func TestDatabaseTheTimelineClassifiesUnclassifiedActivitiesFirst(t *testing.T) {
	f := newDBFixture(t)
	f.testDB.activity(dbDay, dbAt(700), dbAt(720), "整理 Orbit 的批次", "", migratedPrivacy())
	f.judge(goalsOnly)
	a := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeActivity: domain.Personal, domain.ScopeMemory("goals"): domain.Personal})
	timeline, err := f.src(&a, nil).Timeline(bg, dbDay)
	if err != nil || len(timeline.Entries) != 1 {
		t.Fatalf("without classifier: %+v %v", timeline, err)
	}
	classification := &fakeClassification{database: f.store, available: true, level: func(privacy.DerivedTarget) *domain.PrivacyLevel {
		return domain.Level(domain.Personal)
	}}
	timeline, err = f.src(&a, classification).Timeline(bg, dbDay)
	if err != nil {
		t.Fatal(err)
	}
	var titles []string
	for _, entry := range timeline.Entries {
		titles = append(titles, entry.Title)
	}
	if !slices.Equal(titles, []string{"实现 Lumen 的离线同步", "整理 Orbit 的批次"}) {
		t.Fatalf("titles: %v", titles)
	}
}

var ingestCounter atomic.Int64

// ingestWindow 写入一次采集（Safari 的一个窗口），返回感知数据的标识。对应 ObservationBridge.ingest。
func ingestWindow(t *testing.T, database *store.Store, title string, lines []string, minutes float64) string {
	t.Helper()
	id := fmt.Sprintf("obs-%04d", ingestCounter.Add(1))
	var blocks []store.BlockWrite
	confidence := float32(0.9)
	for index, text := range lines {
		blocks = append(blocks, store.BlockWrite{
			Text: text, Confidence: &confidence, CloudCheck: "test",
			Box: &store.Box{X: 0.1, Y: 0.05 * float64(index), Width: 0.5, Height: 0.03},
		})
	}
	app, bundle := "Safari", "com.apple.Safari"
	windowID := uint32(1)
	outcome, err := database.Write(bg, store.SealedBatch{Capture: store.CaptureWrite{
		ID: "c-" + id, WallTime: dbAt(minutes), MonoTime: uint64(minutes*60e9) + 1, TriggerKind: "click", Origin: "test",
		Observations: []store.ObservationWrite{{
			ID: id, Scope: "window", WindowID: &windowID,
			Context:   store.ContextWrite{AppName: &app, BundleID: &bundle, WindowTitle: &title, CloudCheck: "test"},
			IsFocused: true, Blocks: blocks, OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	if err != nil || outcome.Result != store.Written {
		t.Fatalf("ingest: %v (%+v)", err, outcome)
	}
	return id
}

// setAllObservations 把全部感知数据定为 L1（对应测试里的假分类器）。
func setAllObservations(t *testing.T, database *store.Store, level domain.PrivacyLevel) {
	t.Helper()
	query := store.NewObservationQuery()
	query.Limit = 1000
	hits, err := database.SearchObservations(bg, domain.Owner(), query)
	if err != nil {
		t.Fatal(err)
	}
	for _, hit := range hits {
		if err := database.SetObservationPrivacy(bg, hit.ID, domain.Level(level), domain.BasisModel("fake"), store.PrivacyWriteOptions{}); err != nil {
			t.Fatal(err)
		}
	}
}

func TestDatabaseScreenTextMatchingTheQuestionIsRecalled(t *testing.T) {
	f := newDBFixture(t)
	ingestWindow(t, f.store, "Stripe Docs", []string{"Stripe prorations guide", "proration_behavior create_prorations"}, 700)
	ingestWindow(t, f.store, "News", []string{"Weather today is sunny"}, 710)
	question := "Stripe 的 prorations 是怎么算的"
	// 屏幕文字刚入库时没有等级：没有分类器时助手读不到。
	if seen := f.src(nil, nil).Observations(bg, question, nil, 3); len(seen) != 0 {
		t.Fatalf("unclassified screen text: %+v", seen)
	}
	classification := &fakeClassification{database: f.store, available: true,
		level:  func(privacy.DerivedTarget) *domain.PrivacyLevel { return nil },
		blocks: func([]int64) { setAllObservations(t, f.store, domain.Personal) },
	}
	source := f.src(nil, classification)
	seen := source.Observations(bg, question, nil, 3)
	if len(seen) != 1 || seen[0].WindowTitle != "Stripe Docs" {
		t.Fatalf("seen: %+v", seen)
	}
	classification.mu.Lock()
	asked := len(classification.blockIDs)
	classification.mu.Unlock()
	if asked == 0 {
		t.Fatal("no blocks were sent for classification")
	}
	// 召回结果里作为最后一节。
	recalled := NewMemoryRecall(source, time.UTC, DefaultTokenBudget).Recall(bg, question, "", nil, nil, dbAt(2000))
	if recalled == nil || !strings.Contains(recalled.Text, screenHeader) || !strings.Contains(recalled.Text, "Stripe prorations guide") {
		t.Fatalf("recalled: %+v", recalled)
	}
}

// 只开放了屏幕历史：检索照常进行，只交付屏幕文字。
func TestDatabaseScreenHistoryAloneStillRecalls(t *testing.T) {
	f := newDBFixture(t)
	ingestWindow(t, f.store, "Stripe Docs", []string{"Stripe prorations guide"}, 700)
	// 与任何人无关的公开内容（L0、不涉及任何类别）：不需要开放哪个类别。
	setAllObservations(t, f.store, domain.Shareable)
	f.judge(0)
	a := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeObservation: domain.Personal})
	source := f.src(&a, nil)
	if len(source.Categories()) != 0 || !source.ReadsScreenHistory() {
		t.Fatal("source scopes")
	}
	recall := NewMemoryRecall(source, time.UTC, DefaultTokenBudget)
	if !recall.IsEnabled() {
		t.Fatal("recall disabled")
	}
	recalled := recall.Recall(bg, "Stripe 的 prorations 是怎么算的", "", nil, nil, dbAt(2000))
	if recalled == nil || !strings.Contains(recalled.Text, "Stripe prorations guide") || strings.Contains(recalled.Text, "CloudKit") {
		t.Fatalf("recalled: %+v", recalled)
	}
	none := access(nil)
	if NewMemoryRecall(f.src(&none, nil), time.UTC, DefaultTokenBudget).IsEnabled() {
		t.Fatal("recall enabled without any grant")
	}
}

func TestDatabaseRecallIncludesEvidence(t *testing.T) {
	f := newDBFixture(t)
	recalled := NewMemoryRecall(f.src(nil, nil), time.UTC, DefaultTokenBudget).Recall(bg, "为什么放弃 CloudKit？", "", nil, nil, dbAt(2000))
	if recalled == nil || !strings.Contains(recalled.Text, "Lumen 放弃 CloudKit") || !strings.Contains(recalled.Text, "based on: 2026-10-19 09:00–10:00") {
		t.Fatalf("recalled: %+v", recalled)
	}
	found := false
	for _, source := range recalled.Sources {
		found = found || source.File == "work.md"
	}
	if !found {
		t.Fatalf("sources: %+v", recalled.Sources)
	}
}

// 索引里有为按需分类准备的未分类候选（以 owner 读出），但它们绝不直接进入提示词：
// 分类器不可用、分类失败、分到超过上限时，提示词里都没有它的文字；只有分好、按助手主体读得到之后才出现。
func TestUnclassifiedCandidatesNeverReachThePromptDirectly(t *testing.T) {
	const canary = "Orbit 獬豸标注规范"
	cases := []struct {
		name      string
		available bool
		level     *domain.PrivacyLevel
		appears   bool
	}{
		{"classifier unavailable", false, domain.Level(domain.Personal), false},
		{"classification fails", true, nil, false},
		{"classified above the ceiling", true, domain.Level(domain.Restricted), false},
		{"classified within the ceiling", true, domain.Level(domain.Personal), true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := newDBFixture(t)
			id := f.testDB.memory("work", "", canary, nil, migratedPrivacy())
			a := access(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Sensitive})
			// 候选进索引要求分类器可用：先用可用的分类器同步一次（不分类，只把候选放进索引），再换成被测的那一个。
			indexer := &fakeClassification{database: f.store, available: true, level: func(privacy.DerivedTarget) *domain.PrivacyLevel { return nil }}
			source := f.src(&a, indexer)
			if _, err := source.Sync(bg, true, dbAt(2000)); err != nil {
				t.Fatal(err)
			}
			if !slices.Contains(mustRefs(t, source), retrieval.MemoryRef(id)) {
				t.Fatal("the candidate is not in the index")
			}
			source.classification = &fakeClassification{database: f.store, available: c.available,
				level: func(privacy.DerivedTarget) *domain.PrivacyLevel { return c.level }}
			source.syncedAt = dbAt(2000)
			model := llmtest.New(scripted(say("好")))
			service := newTestService(model, source)
			ask(service, AskRequest{SessionID: "s", Question: "Orbit 獬豸标注规范是什么？", SkipScreenContext: true})
			message := lastUserText(t, model.Requests()[0])
			// 问题里也有这段文字：只看问题之前的部分（屏幕上下文与记忆块）。
			before, _, _ := strings.Cut(message, "User's message:")
			if strings.Contains(before, canary) != c.appears {
				t.Fatalf("appears=%v, message: %s", !c.appears, message)
			}
		})
	}
}

func mustRefs(t *testing.T, source *DatabaseSource) []string {
	t.Helper()
	refs, err := source.index.Refs(bg)
	if err != nil {
		t.Fatal(err)
	}
	return refs
}
