package assistant

import (
	"context"
	"database/sql"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 会话、主数据库来源、对话记录与端到端测试共用的夹具。数据全部是合成的；时间全部显式给出。
// 对应 Tests/AmaiAssistantTests 里的 ScriptedModel、FakeLive、MemoryFixture、FixedClock 与 DatabaseMemorySourceTests.Fixture。

var bg = context.Background()

func quiet() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// testClock 是 2026-11-11 12:00 UTC（星期三）：合成记忆里的 2026-11-10 是"昨天"。对应 AssistantTests 的 clock。
var testClock = time.Date(2026, 11, 11, 12, 0, 0, 0, time.UTC)

// dbAt 是 2026-10-19 00:00 UTC 之后若干分钟。对应 DatabaseMemorySourceTests.at。
func dbAt(minutes float64) time.Time {
	return time.Unix(1_792_368_000, 0).UTC().Add(time.Duration(minutes * float64(time.Minute)))
}

const dbDay = "2026-10-19"

func fixedPrivacy(level *domain.PrivacyLevel) store.DerivedPrivacy {
	return store.FixedPrivacy(domain.PrivacyVerdict{Level: level, Basis: domain.BasisRule("test")})
}

func personalPrivacy() store.DerivedPrivacy { return fixedPrivacy(domain.Level(domain.Personal)) }

// migratedPrivacy：旧版迁移进来的记录，没有等级（rule:migration）。
func migratedPrivacy() store.DerivedPrivacy {
	return store.FixedPrivacy(domain.PrivacyVerdict{Basis: domain.BasisRule("migration")})
}

// everything：全部范围开放到 L2。对应 Fixture.everything。
func everything() domain.AssistantAccess {
	ceilings := map[domain.AccessScope]domain.PrivacyLevel{}
	for _, scope := range domain.AssistantScopes() {
		ceilings[scope] = domain.Sensitive
	}
	return domain.NewAssistantAccess(ceilings)
}

func access(ceilings map[domain.AccessScope]domain.PrivacyLevel) domain.AssistantAccess {
	return domain.NewAssistantAccess(ceilings)
}

// testDB 是一个真实的主数据库与检索索引（临时目录）。
type testDB struct {
	t     *testing.T
	store *store.Store
	dir   string
	now   time.Time
}

func openTestDB(t *testing.T, now time.Time) *testDB {
	t.Helper()
	database, err := store.Open(bg, t.TempDir(), store.Options{Now: func() time.Time { return now }, Logger: quiet()})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = database.Close() })
	return &testDB{t: t, store: database, dir: t.TempDir(), now: now}
}

func (d *testDB) memory(category, section, text string, sourceDays []string, privacy store.DerivedPrivacy, links ...store.LinkWrite) string {
	d.t.Helper()
	write := store.MemoryWrite{Category: category, Text: text, SourceDays: sourceDays, Privacy: privacy}
	if section != "" {
		write.Section = &section
	}
	created, err := d.store.CreateMemory(bg, write, links, domain.AuthorImporter(), d.now)
	if err != nil {
		d.t.Fatalf("create memory: %v", err)
	}
	return created.ID
}

func (d *testDB) activity(day string, start, end time.Time, title, summary string, privacy store.DerivedPrivacy) string {
	d.t.Helper()
	outcome, err := d.store.UpsertActivity(bg, store.ActivityWrite{
		Day: day, Start: start, End: end, Title: title, Summary: summary, Category: "work", Privacy: privacy,
	}, nil, domain.AuthorImporter(), d.now)
	if err != nil || outcome.ID == "" {
		d.t.Fatalf("upsert activity: %+v %v", outcome, err)
	}
	return outcome.ID
}

func (d *testDB) grant(a domain.AssistantAccess) {
	d.t.Helper()
	if err := d.store.SyncAssistantGrants(bg, a, d.now); err != nil {
		d.t.Fatalf("grants: %v", err)
	}
}

// judge 把现在的全部屏幕内容、活动与每天的笔记记为涉及这些类别（不经模型）。
func (d *testDB) judge(topics domain.Topics) {
	d.t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(d.store.Directory(), store.DatabaseFileName)+"?_pragma=busy_timeout(5000)")
	if err != nil {
		d.t.Fatal(err)
	}
	defer db.Close()
	for _, statement := range []string{
		"UPDATE block SET own_topics = ?1, topics = ?1", "UPDATE context SET app_topics = ?1, title_topics = ?1",
		"UPDATE activity SET topics = ?1", "UPDATE note SET topics = ?1 WHERE scope LIKE 'daily:%'",
	} {
		if _, err := db.Exec(statement, int64(topics)); err != nil {
			d.t.Fatal(err)
		}
	}
}

// goalsOnly 是不考察类别的测试用的类别：内容记为只涉及它，并给读活动或屏幕历史的助手开放它（这些测试里没有目标分区的记忆）。
var goalsOnly = domain.TopicsOf("goals")

// index 打开（必要时创建）这个夹具的检索索引：<dir>/<name>/index/assistant-recall.sqlite。
func (d *testDB) index(name string) *retrieval.Index {
	d.t.Helper()
	recall, err := store.OpenRecallIndex(bg, filepath.Join(d.dir, name, "index", "assistant-recall.sqlite"), store.RecallIndexOptions{Logger: quiet()})
	if err != nil {
		d.t.Fatalf("open recall index: %v", err)
	}
	d.t.Cleanup(func() { _ = recall.Close() })
	return retrieval.NewIndex(recall, quiet())
}

// source 按授权表写入 a 之后创建主数据库来源。对应 Fixture.source。
func (d *testDB) source(a domain.AssistantAccess, embedder retrieval.Embedder, classification Classification) *DatabaseSource {
	d.t.Helper()
	d.grant(a)
	_, screen := a.Ceiling(domain.ScopeObservation)
	return NewDatabaseSource(d.store, d.index(nextIndexName()), RecallCategories(a), screen, DatabaseSourceOptions{
		Embedder: embedder, Classification: classification, Location: time.UTC, Logger: quiet(), Now: func() time.Time { return d.now },
	})
}

var indexCounter atomic.Int64

// nextIndexName 让每个来源有自己的索引文件（与 Swift 的每个 Fixture.source 一个内存索引相同）。
func nextIndexName() string { return fmt.Sprintf("index-%d", indexCounter.Add(1)) }

// conceptEmbedder 按"概念"给向量：同一概念的不同说法向量相同。对应 DatabaseMemorySourceTests.Concepts。
type conceptEmbedder = scrubConcepts

// fakeClassification 是可编程的按需分类：把请求的目标按 levels 写回（没有给出的按 fallback），并记下请求过的目标。
type fakeClassification struct {
	database  *store.Store
	available bool
	level     func(target privacy.DerivedTarget) *domain.PrivacyLevel
	blocks    func(ids []int64)

	mu        sync.Mutex
	requested []privacy.DerivedTarget
	blockIDs  []int64
}

func (f *fakeClassification) IsAvailable(context.Context) bool { return f.available }

func (f *fakeClassification) Derived(ctx context.Context, targets []privacy.DerivedTarget) {
	f.mu.Lock()
	f.requested = append(f.requested, targets...)
	f.mu.Unlock()
	levels := map[store.DerivedClassificationTarget]domain.PrivacyLevel{}
	for _, target := range targets {
		level := f.level(target)
		if level == nil {
			continue
		}
		switch target.Kind {
		case privacy.DerivedMemory:
			levels[store.ClassifyMemory(target.ID)] = *level
		case privacy.DerivedActivity:
			levels[store.ClassifyActivity(target.ID)] = *level
		case privacy.DerivedNote:
			levels[store.ClassifyNote(target.ID)] = *level
		}
	}
	_, _ = f.database.ApplyDerivedClassification(ctx, levels, domain.BasisModel("fake"))
}

func (f *fakeClassification) Blocks(_ context.Context, ids []int64) {
	f.mu.Lock()
	f.blockIDs = append(f.blockIDs, ids...)
	f.mu.Unlock()
	if f.blocks != nil {
		f.blocks(ids)
	}
}

func (f *fakeClassification) requestedTargets() []privacy.DerivedTarget {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]privacy.DerivedTarget(nil), f.requested...)
}
