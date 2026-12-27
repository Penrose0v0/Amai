package assistant

import (
	"slices"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 从主数据库检索：混合检索、隐私等级、来源关联、权限（下游主体的授权与上限，这里用 assistant）与按需分类。全部是合成数据。
// 时间线与屏幕文字见 database_days_test.go。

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
