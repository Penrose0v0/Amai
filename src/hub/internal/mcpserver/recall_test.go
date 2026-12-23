package mcpserver

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// search_memory 与助手共用检索（docs/project-structure-plan.md §5）：每个客户端一个索引、按它自己的主体同步与读取。
// 这里的装配与 internal/app 的 mcpRecall 相同，只是没有向量服务（检索只用关键词）、不分类。

// testRecall 给每个主体一个索引文件（在 dir 里）与一个检索来源；每次调用按当前的授权重建来源。
type testRecall struct {
	t     *testing.T
	store *store.Store
	dir   string

	mu      sync.Mutex
	indexes map[string]*retrieval.Index
	opened  []string
}

func newTestRecall(t *testing.T, s *store.Store) *testRecall {
	return &testRecall{t: t, store: s, dir: t.TempDir(), indexes: map[string]*retrieval.Index{}}
}

func (r *testRecall) source(ctx context.Context, principal domain.Principal) (RecallSource, error) {
	r.mu.Lock()
	index, ok := r.indexes[principal.Identifier()]
	if !ok {
		name := strings.NewReplacer(":", "_").Replace(principal.Identifier()) + ".sqlite"
		file, err := store.OpenRecallIndex(ctx, filepath.Join(r.dir, name), store.RecallIndexOptions{Logger: discardLogger()})
		if err != nil {
			r.mu.Unlock()
			return nil, err
		}
		r.t.Cleanup(func() { _ = file.Close() })
		index = retrieval.NewIndex(file, discardLogger())
		r.indexes[principal.Identifier()] = index
		r.opened = append(r.opened, name)
	}
	r.mu.Unlock()
	access, err := assistant.ReadAccessFor(ctx, r.store, principal)
	if err != nil {
		return nil, err
	}
	return assistant.NewDatabaseSource(r.store, index, assistant.RecallCategories(access), false, assistant.DatabaseSourceOptions{
		Principal: principal, Logger: discardLogger(), Now: func() time.Time { return base },
	}), nil
}

func TestRecall_RefusedWithoutAnyGrant(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	recall := newTestRecall(t, s)
	f := newFixture(t, s, fixtureOptions{recall: recall.source})
	result := call(t, f.client(desktop), "search_memory", map[string]any{"query": "project"})
	expect(t, result.isError && result.text == unavailableTo(desktop), "search: %s", result.text)
}

func TestRecall_ReadsOnlyWhatTheClientMayReadInTheSameShape(t *testing.T) {
	s := openTestStore(t)
	seeded := seedDerived(t, s)
	judge(t, s, domain.TopicsOf("goals"))
	recall := newTestRecall(t, s)
	f := newFixture(t, s, fixtureOptions{recall: recall.source})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	f.grant(desktop, domain.ScopeMemory("goals"), domain.Personal)
	f.grant(desktop, domain.ScopeActivity, domain.Personal)
	client := f.client(desktop)
	search := call(t, client, "search_memory", map[string]any{"query": "project"})
	expect(t, !search.isError, "search failed: %s", search.text)
	// 记忆：分区、标题、正文、来源日期、等级；活动：标题在 section、摘要在 content（与关键词检索的字段相同）。
	for _, want := range []string{
		seeded.project, `"section" : "Projects"`, "The Amai project stores observations in SQLite", `"category" : "work"`,
		seeded.planning, `"section" : "Refactor planning"`, `"content" : "Drafted the storage project plan"`, `"category" : "daily"`,
		`"date" : "` + testDay + `"`, `"privacy_level" : 1`,
	} {
		expect(t, strings.Contains(search.text, want), "search lacks %q: %s", want, search.text)
	}
	// L2、L4、未分类、没有授权的分区都不出现。
	expectAbsent(t, "search", search.text, append([]string{"salary", "Payroll", "Sleeps", "mystery", "vault", "Unsorted"}, neverVisible...)...)
	for _, query := range []string{"salary", "Sleeps", "mystery", "vault passphrase", "Unsorted browsing"} {
		hidden := call(t, client, "search_memory", map[string]any{"query": query})
		expect(t, !hidden.isError && strings.Contains(hidden.text, `"results" : [`) && !strings.Contains(hidden.text, `"id"`), "%s: %s", query, hidden.text)
	}
}

// 每个客户端一个索引：授权不同的两个客户端交替检索，互不影响（共用一个索引时会互相覆盖）。
func TestRecall_EachClientHasItsOwnIndex(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	judge(t, s, domain.TopicsOf("goals"))
	recall := newTestRecall(t, s)
	f := newFixture(t, s, fixtureOptions{recall: recall.source})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	f.grant("timeline-agent", domain.ScopeMemory("goals"), domain.Personal)
	f.grant("timeline-agent", domain.ScopeActivity, domain.Personal)
	work, timeline := f.client(desktop), f.client("timeline-agent")
	for range 2 {
		a := call(t, work, "search_memory", map[string]any{"query": "project"})
		b := call(t, timeline, "search_memory", map[string]any{"query": "project"})
		expect(t, strings.Contains(a.text, "SQLite") && !strings.Contains(a.text, "Refactor planning"), "work client: %s", a.text)
		expect(t, strings.Contains(b.text, "Refactor planning") && !strings.Contains(b.text, "SQLite"), "timeline client: %s", b.text)
	}
	expect(t, len(recall.opened) == 2, "index files: %v", recall.opened)
}

// 给不出检索来源时退回关键词检索。
func TestRecall_FallsBackToKeywords(t *testing.T) {
	s := openTestStore(t)
	seedDerived(t, s)
	broken := func(context.Context, domain.Principal) (RecallSource, error) {
		return nil, errors.New("index unavailable")
	}
	f := newFixture(t, s, fixtureOptions{recall: broken})
	f.grant(desktop, domain.ScopeMemory("work"), domain.Personal)
	search := call(t, f.client(desktop), "search_memory", map[string]any{"query": "project"})
	expect(t, !search.isError && strings.Contains(search.text, "SQLite"), "fallback: %s", search.text)
}
