package store

import (
	"bytes"
	"context"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 全文索引是可重建数据：清空或损坏之后，用 textrules.IndexTerms 从主数据重建，检索结果与之前相同。

func TestRebuildFullTextIndexes_RestoresSearchAfterTheIndexIsLost(t *testing.T) {
	s := seededSearchStore(t)
	queries := []string{"酒店", "截止日期", "ミーティング", "sqlite", "API 设计", "东京站前酒店 截止日期"}
	before := map[string][]string{}
	for _, q := range queries {
		for _, hit := range search(t, s, owner, keywords(q)) {
			before[q] = append(before[q], hit.ID)
		}
		if len(before[q]) == 0 {
			t.Fatalf("query %q finds nothing before the rebuild", q)
		}
	}
	// 索引整个丢失：关键词检索什么都找不到，主数据还在。
	exec(t, s, "INSERT INTO block_fts (block_fts) VALUES ('delete-all')")
	equal(t, "hits without the index", len(search(t, s, owner, keywords("酒店"))), 0)
	equal(t, "hits without keywords", len(search(t, s, owner, nil)), 4)

	noError(t, s.RebuildFullTextIndexes(ctxBg))
	equal(t, "index rows", count(t, s, "SELECT COUNT(*) FROM block_fts"), stats(t, s).Blocks)
	for _, q := range queries {
		var after []string
		for _, hit := range search(t, s, owner, keywords(q)) {
			after = append(after, hit.ID)
		}
		equalSlices(t, "hits for "+q, after, before[q])
	}
	// 重建是幂等的；重建之后照常写入与删除。
	noError(t, s.RebuildFullTextIndexes(ctxBg))
	equal(t, "index rows after a second rebuild", count(t, s, "SELECT COUNT(*) FROM block_fts"), stats(t, s).Blocks)
	mustWrite(t, s, capture(500, withText("重建之后写入的内容 afterrebuild")))
	equal(t, "new content", len(search(t, s, owner, keywords("afterrebuild"))), 1)
	erase(t, s, 490, 510, 100_000)
	equal(t, "erased content", len(search(t, s, owner, keywords("afterrebuild"))), 0)
}

// 四张索引表都重建：活动（标题与摘要）、记忆（文字与小节名）、人物（自己与并入的旧档案的名称、别名、属性的值）。
// 这三类数据的写入不在这次移植的范围里，这里直接插入行来验证重建本身。
func TestRebuildFullTextIndexes_CoversTheDerivedTables(t *testing.T) {
	s := openStore(t)
	exec(t, s, `INSERT INTO activity (id, day, start_time, end_time, title, summary, category, origin, created_at, updated_at)
	            VALUES ('A1', '2026-10-19', 0, 10, '评审存储接口', '讨论了感知数据的去重', 'work', 'agent:r1', 0, 0)`)
	exec(t, s, `INSERT INTO memory (id, category, section, text, position, origin, created_at, updated_at)
	            VALUES ('m-00000001', 'work', '项目', '正在把后端迁到 Go', 0, 'agent:r1', 0, 0)`)
	exec(t, s, `INSERT INTO person (id, display_name, aliases, attributes, origin, created_at, updated_at)
	            VALUES ('P1', '陈晓', '["导师"]', '{"机构":"东都大学","角色":"教授"}', 'agent:r1', 0, 0)`)
	exec(t, s, `INSERT INTO person (id, display_name, aliases, attributes, status, merged_into, origin, created_at, updated_at)
	            VALUES ('P2', 'Xiao Chen', '[]', '{}', 'merged', 'P1', 'agent:r1', 0, 0)`)
	noError(t, s.RebuildFullTextIndexes(ctxBg))

	matches := func(table, source, keywords string) int {
		t.Helper()
		expression, ok := FullTextExpression(keywords, MatchAll)
		if !ok {
			t.Fatalf("no searchable terms in %q", keywords)
		}
		return count(t, s, "SELECT COUNT(*) FROM "+source+" WHERE seq IN (SELECT rowid FROM "+table+" WHERE "+table+" MATCH ?)", expression)
	}
	equal(t, "activity by title", matches("activity_fts", "activity", "存储接口"), 1)
	equal(t, "activity by summary", matches("activity_fts", "activity", "去重"), 1)
	equal(t, "memory by text", matches("memory_fts", "memory", "后端"), 1)
	equal(t, "memory by section", matches("memory_fts", "memory", "项目"), 1)
	equal(t, "person by name", matches("person_fts", "person", "陈晓"), 1)
	equal(t, "person by alias", matches("person_fts", "person", "导师"), 1)
	equal(t, "person by attribute", matches("person_fts", "person", "东都大学"), 1)
	// 被并入的档案不单独索引，它的名称记在保留的那份档案名下。
	equal(t, "person by merged name", matches("person_fts", "person", "xiao chen"), 1)
	equal(t, "person index rows", count(t, s, "SELECT COUNT(*) FROM person_fts"), 1)
}

// 完整性检查不把正常的索引报成损坏：FTS5 在每个连接上缓存索引的结构，完整性检查不核对它是否过期。
// 别的连接压实（用户删除）或重建过索引之后，在一个早先查询过的读连接上直接跑 quick_check 会误报
// "fts5: corruption found reading blob …"；IntegrityProblems 先让缓存与当前快照一致。
func TestIntegrityProblems_AreNotReportedFromAStaleIndexCacheOnAReadConnection(t *testing.T) {
	s := seededSearchStore(t)
	// 只留一个读连接：检查一定落在缓存过旧结构的那个连接上。
	s.readDB.SetMaxOpenConns(1)
	rawCheck := func() string {
		t.Helper()
		var line string
		noError(t, s.readDB.QueryRow("PRAGMA quick_check").Scan(&line))
		return line
	}
	problems := func() []string {
		t.Helper()
		p, err := s.IntegrityProblems(ctxBg)
		noError(t, err)
		return p
	}
	equal(t, "raw check on a fresh cache", rawCheck(), "ok")
	noError(t, s.RebuildFullTextIndexes(ctxBg))
	stale := rawCheck()
	equal(t, "problems after a rebuild", len(problems()), 0)
	mustWrite(t, s, capture(500, withText("会被删除的内容")))
	equal(t, "problems after a write", len(problems()), 0)
	erase(t, s, 490, 510, 100_000)
	equal(t, "problems after an erase", len(problems()), 0)
	// 记录这个误报确实存在（SQLite 的行为变了的话，这里的绕行可以去掉）。
	if stale == "ok" {
		t.Log("the stale-cache false positive did not reproduce with this SQLite build")
	}
	// 真正的问题仍然报得出来：全文索引的数据表被破坏。
	exec(t, s, "UPDATE block_fts_data SET block = x'00010203' WHERE id > 10")
	if len(problems()) == 0 {
		t.Fatal("real index damage was not reported")
	}
}

// MARK: 日志不含内容

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// 用含 canary 的数据跑一遍主要流程（写入、检索、分级、删除、被读者挡住的截断、墓碑重放）之后，日志里没有任何内容字段。
func TestLogging_NeverContainsContent(t *testing.T) {
	var logs syncBuffer
	dir := t.TempDir()
	opts := testOptions()
	opts.Logger = slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	s, err := Open(ctxBg, dir, opts)
	noError(t, err)
	canaries := []string{"logcanarytext", "logcanarytitle", "logcanaryapp"}
	mustWrite(t, s, capture(0, withText("含有 logcanarytext 的一行"), withTitle("logcanarytitle"), withApp("logcanaryapp", "com.example.logcanaryapp")))
	search(t, s, owner, keywords("logcanarytext"))
	_, err = s.SetContextPrivacy(ctxBg, "o-c-0.0", ContextTitle, l2, domain.BasisUser, noOpts)
	noError(t, err)
	_, err = s.Observation(ctxBg, cloud, "o-c-0.0")
	expectError(t, err, domain.ErrAccessDenied)
	if strings.Contains(err.Error(), "logcanary") {
		t.Fatal("an access error carries content")
	}
	// 截断被读者挡住：会写一条错误日志。
	reader, err := s.readDB.BeginTx(ctxBg, nil)
	noError(t, err)
	var n int
	noError(t, reader.QueryRow("SELECT COUNT(*) FROM capture").Scan(&n))
	s.sleep = func(context.Context, time.Duration) error { return nil }
	_, err = s.Erase(ctxBg, at(-1), at(10), at(100))
	expectError(t, err, domain.ErrResidueNotCleared)
	noError(t, reader.Rollback())
	noError(t, s.Close())
	if !strings.Contains(logs.String(), "wal truncate") {
		t.Fatalf("expected the residue to be logged, got %q", logs.String())
	}
	for _, canary := range canaries {
		if strings.Contains(logs.String(), canary) {
			t.Fatalf("the log contains content (%s)", canary)
		}
	}
}
