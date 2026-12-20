package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 助手的检索索引（recall_index.go）。对应 Swift 的 MemoryIndexDatabase 与 MemoryIndex 里数据库来源用到的部分，
// 以及 Tests/AmaiMemoryTests/IndexCorruptionTests.swift。数据全部是合成的。

func recallQuietLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func openRecall(t testing.TB, path string) *RecallIndex {
	t.Helper()
	x, err := OpenRecallIndex(ctxBg, path, RecallIndexOptions{Logger: recallQuietLogger()})
	if err != nil {
		t.Fatalf("open recall index: %v", err)
	}
	t.Cleanup(func() { _ = x.Close() })
	return x
}

func recallPath(t testing.TB) string {
	return filepath.Join(t.TempDir(), "index", "assistant-recall.sqlite")
}

func recallRecord(ref, file, content string, day *time.Time) RecallRecord {
	return RecallRecord{Ref: ref, File: file, Heading: "", Content: content, Day: day, Terms: content, Hash: "h-" + content + "|" + file}
}

func syncAll(t testing.TB, x *RecallIndex, records ...RecallRecord) RecallSyncResult {
	t.Helper()
	result, applied, err := x.SyncRecords(ctxBg, records, x.RemovalGeneration())
	if err != nil || !applied {
		t.Fatalf("sync: applied=%v err=%v", applied, err)
	}
	return result
}

func refsOf(t testing.TB, x *RecallIndex) []string {
	t.Helper()
	refs, err := x.Refs(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(refs)
	return refs
}

func pragmaInt(t testing.TB, db *sql.DB, pragma string) int {
	t.Helper()
	var v int
	if err := db.QueryRowContext(ctxBg, "PRAGMA "+pragma).Scan(&v); err != nil {
		t.Fatalf("pragma %s: %v", pragma, err)
	}
	return v
}

func TestRecallIndexCreatesSchemaAndReopens(t *testing.T) {
	path := recallPath(t)
	x, err := OpenRecallIndex(ctxBg, path, RecallIndexOptions{Logger: recallQuietLogger()})
	if err != nil {
		t.Fatal(err)
	}
	if v := pragmaInt(t, x.writeDB, "user_version"); v != recallIndexSchemaVersion {
		t.Fatalf("user_version = %d", v)
	}
	syncAll(t, x, recallRecord("m:1", "work.md", "lumen sync", nil))
	if err := x.Close(); err != nil {
		t.Fatal(err)
	}
	y := openRecall(t, path)
	if got := refsOf(t, y); len(got) != 1 || got[0] != "m:1" {
		t.Fatalf("refs after reopen = %v", got)
	}
}

// 每个连接（读与写）都开启 secure_delete，WAL 模式。对应 RecallIndexScrubTests.everyIndexConnectionUsesSecureDelete 的存储部分。
func TestRecallIndexConnectionsUseSecureDeleteAndWAL(t *testing.T) {
	x := openRecall(t, recallPath(t))
	for name, db := range map[string]*sql.DB{"write": x.writeDB, "read": x.readDB} {
		if v := pragmaInt(t, db, "secure_delete"); v != 1 {
			t.Errorf("%s secure_delete = %d", name, v)
		}
		var mode string
		if err := db.QueryRowContext(ctxBg, "PRAGMA journal_mode").Scan(&mode); err != nil || mode != "wal" {
			t.Errorf("%s journal_mode = %q (%v)", name, mode, err)
		}
	}
}

func TestRecallIndexSchemaMismatchIsRebuilt(t *testing.T) {
	path := recallPath(t)
	x, err := OpenRecallIndex(ctxBg, path, RecallIndexOptions{Logger: recallQuietLogger()})
	if err != nil {
		t.Fatal(err)
	}
	syncAll(t, x, recallRecord("m:1", "work.md", "lumen", nil))
	if _, err := x.writeDB.ExecContext(ctxBg, "PRAGMA user_version = 99"); err != nil {
		t.Fatal(err)
	}
	_ = x.Close()
	y := openRecall(t, path)
	if got := refsOf(t, y); len(got) != 0 {
		t.Fatalf("expected an empty rebuilt index, got %v", got)
	}
	if v := pragmaInt(t, y.writeDB, "user_version"); v != recallIndexSchemaVersion {
		t.Fatalf("user_version = %d", v)
	}
}

// 400 条记录，建好后关闭（并合并 WAL），保证接下来对文件的破坏落在主文件上。对应 IndexCorruptionTests.Fixture.buildIndex。
func buildCorruptibleIndex(t *testing.T, path string) {
	t.Helper()
	x, err := OpenRecallIndex(ctxBg, path, RecallIndexOptions{Logger: recallQuietLogger()})
	if err != nil {
		t.Fatal(err)
	}
	var records []RecallRecord
	for i := 0; i < 400; i++ {
		content := fmt.Sprintf("lumen offline sync queue regression record%d", i)
		records = append(records, RecallRecord{
			Ref: fmt.Sprintf("m:%d", i), File: "work.md", Content: "- " + content, Terms: content, Hash: fmt.Sprintf("h%d|work.md", i),
		})
	}
	syncAll(t, x, records...)
	hits, err := x.KeywordHits(ctxBg, `"lumen"`, RecallFilter{}, 5)
	if err != nil || len(hits) == 0 {
		t.Fatalf("hits before damage: %d %v", len(hits), err)
	}
	if _, err := x.writeDB.ExecContext(ctxBg, "PRAGMA wal_checkpoint(TRUNCATE)"); err != nil {
		t.Fatal(err)
	}
	if err := x.Close(); err != nil {
		t.Fatal(err)
	}
}

func rebuildsAndSearches(t *testing.T, path string) {
	t.Helper()
	x := openRecall(t, path)
	var lines []string
	rows, err := x.readDB.QueryContext(ctxBg, "PRAGMA integrity_check")
	if err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
		var line string
		_ = rows.Scan(&line)
		lines = append(lines, line)
	}
	_ = rows.Close()
	if len(lines) != 1 || lines[0] != "ok" {
		t.Fatalf("integrity after rebuild: %v", lines)
	}
	// 索引是派生物：重建后为空，下一次同步重新写入，检索照常。
	syncAll(t, x, recallRecord("m:399", "work.md", "record399 lumen", nil))
	hits, err := x.KeywordHits(ctxBg, `"record399"`, RecallFilter{Restricted: true, Files: []string{"work.md"}}, 5)
	if err != nil || len(hits) != 1 || hits[0].Chunk.Ref != "m:399" {
		t.Fatalf("hits after rebuild: %+v %v", hits, err)
	}
}

// IndexCorruptionTests.notADatabase：整个文件都不是数据库。
func TestRecallIndexNotADatabaseIsRebuilt(t *testing.T) {
	path := recallPath(t)
	buildCorruptibleIndex(t, path)
	if err := os.WriteFile(path, []byte(strings.Repeat("Z", 8192)), 0o600); err != nil {
		t.Fatal(err)
	}
	rebuildsAndSearches(t, path)
}

// IndexCorruptionTests.damagedPages：文件头完好、后面的数据页被破坏。
func TestRecallIndexDamagedPagesAreRebuilt(t *testing.T) {
	path := recallPath(t)
	buildCorruptibleIndex(t, path)
	bytes, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	const pageSize = 4096
	if len(bytes) <= pageSize*4 {
		t.Fatalf("index too small to damage beyond page 1: %d", len(bytes))
	}
	for i := pageSize * 2; i < len(bytes); i++ {
		if i%7 == 0 {
			bytes[i] = 0xA5
		}
	}
	if err := os.WriteFile(path, bytes, 0o600); err != nil {
		t.Fatal(err)
	}
	rebuildsAndSearches(t, path)
}

func TestRecallSyncRecordsIsIncremental(t *testing.T) {
	x := openRecall(t, recallPath(t))
	a := recallRecord("m:a", "work.md", "alpha", nil)
	b := recallRecord("m:b", "work.md", "beta", nil)
	c := recallRecord("a:c", "daily/2026-10-19.md", "gamma", nil)
	if got := syncAll(t, x, a, b, c); got != (RecallSyncResult{Indexed: 3}) {
		t.Fatalf("first sync = %+v", got)
	}
	if err := x.StoreEmbeddings(ctxBg, "fake", []RecallEmbedding{{Hash: b.Hash, Vector: []byte{1, 2, 3, 4}}, {Hash: a.Hash, Vector: []byte{5, 6, 7, 8}}}); err != nil {
		t.Fatal(err)
	}
	// b 改了内容，c 不再存在；同一个 ref 出现两次以最后一条为准。
	b2 := recallRecord("m:b", "work.md", "beta two", nil)
	stale := recallRecord("m:a", "work.md", "alpha stale", nil)
	got := syncAll(t, x, stale, a, b2)
	if got != (RecallSyncResult{Indexed: 1, Removed: 1, Unchanged: 1}) {
		t.Fatalf("second sync = %+v", got)
	}
	if refs := refsOf(t, x); strings.Join(refs, ",") != "m:a,m:b" {
		t.Fatalf("refs = %v", refs)
	}
	// b 旧内容的向量不再被引用，随同步清掉；a 的保留。
	_, embedded, err := x.EmbeddingStatus(ctxBg, "fake")
	if err != nil || embedded != 1 {
		t.Fatalf("embedded = %d %v", embedded, err)
	}
	_, embeddings, _, _ := x.Counts(ctxBg)
	if embeddings != 1 {
		t.Fatalf("embeddings = %d", embeddings)
	}
	if got := syncAll(t, x, a, b2); got != (RecallSyncResult{Unchanged: 2}) {
		t.Fatalf("third sync = %+v", got)
	}
}

// 读主数据库之前取的代际在删除清理之后失效：这批记录不写入。
func TestRecallSyncRejectsRecordsReadBeforeARemoval(t *testing.T) {
	x := openRecall(t, recallPath(t))
	syncAll(t, x, recallRecord("m:a", "work.md", "alpha", nil))
	generation := x.RemovalGeneration()
	removed, err := x.RemoveRecordsNotIn(ctxBg, map[string]bool{})
	if err != nil || removed != 1 {
		t.Fatalf("removed = %d %v", removed, err)
	}
	result, applied, err := x.SyncRecords(ctxBg, []RecallRecord{recallRecord("m:a", "work.md", "alpha", nil)}, generation)
	if err != nil || applied || result != (RecallSyncResult{}) {
		t.Fatalf("stale sync applied=%v result=%+v err=%v", applied, result, err)
	}
	if refs := refsOf(t, x); len(refs) != 0 {
		t.Fatalf("refs = %v", refs)
	}
	if x.RemovalGeneration() != generation+1 {
		t.Fatalf("generation = %d", x.RemovalGeneration())
	}
}

func TestRecallRemoveRecordsNotInPrunesVectors(t *testing.T) {
	x := openRecall(t, recallPath(t))
	a := recallRecord("m:a", "work.md", "alpha", nil)
	b := recallRecord("m:b", "work.md", "beta", nil)
	syncAll(t, x, a, b)
	if err := x.StoreEmbeddings(ctxBg, "fake", []RecallEmbedding{{Hash: a.Hash, Vector: []byte{1}}, {Hash: b.Hash, Vector: []byte{2}}}); err != nil {
		t.Fatal(err)
	}
	removed, err := x.RemoveRecordsNotIn(ctxBg, map[string]bool{"m:a": true})
	if err != nil || removed != 1 {
		t.Fatalf("removed = %d %v", removed, err)
	}
	chunks, embeddings, _, err := x.Counts(ctxBg)
	if err != nil || chunks != 1 || embeddings != 1 {
		t.Fatalf("chunks=%d embeddings=%d %v", chunks, embeddings, err)
	}
}

func TestRecallFiltersApplyToAllReads(t *testing.T) {
	x := openRecall(t, recallPath(t))
	d19 := time.Date(2026, 10, 19, 0, 0, 0, 0, time.UTC)
	d20 := d19.AddDate(0, 0, 1)
	records := []RecallRecord{
		recallRecord("m:w", "work.md", "lumen work", nil),
		recallRecord("m:h", "health.md", "lumen health", nil),
		recallRecord("a:19", "daily/2026-10-19.md", "lumen day19", &d19),
		recallRecord("a:20", "daily/2026-10-20.md", "lumen day20", &d20),
		// LIKE 的通配符要转义：`daily_x` 不能当作 `daily/` 的前缀命中。
		recallRecord("m:x", "dailyX.md", "lumen odd", nil),
	}
	syncAll(t, x, records...)
	var embeddings []RecallEmbedding
	for _, r := range records {
		embeddings = append(embeddings, RecallEmbedding{Hash: r.Hash, Vector: []byte{1, 0, 0, 0}})
	}
	if err := x.StoreEmbeddings(ctxBg, "fake", embeddings); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name   string
		filter RecallFilter
		want   string
	}{
		{"all", RecallFilter{}, "a:19,a:20,m:h,m:w,m:x"},
		{"files", RecallFilter{Restricted: true, Files: []string{"work.md"}}, "m:w"},
		{"daily prefix", RecallFilter{Restricted: true, FilePrefixes: []string{"daily/"}}, "a:19,a:20"},
		{"files and prefix", RecallFilter{Restricted: true, Files: []string{"health.md"}, FilePrefixes: []string{"daily/"}}, "a:19,a:20,m:h"},
		{"empty set", RecallFilter{Restricted: true}, ""},
		{"day range", RecallFilter{DayFrom: &d20, DayTo: &d20}, "a:20"},
		{"day range and files", RecallFilter{Restricted: true, Files: []string{"work.md"}, DayFrom: &d19, DayTo: &d20}, ""},
	}
	for _, c := range cases {
		hits, err := x.KeywordHits(ctxBg, `"lumen"`, c.filter, 50)
		if err != nil {
			t.Fatal(err)
		}
		var keyword []string
		for _, hit := range hits {
			keyword = append(keyword, hit.Chunk.Ref)
		}
		var ids []int64
		if err := x.EachVector(ctxBg, "fake", c.filter, func(id int64, _ []byte) { ids = append(ids, id) }); err != nil {
			t.Fatal(err)
		}
		chunks, err := x.Chunks(ctxBg, ids)
		if err != nil {
			t.Fatal(err)
		}
		var vector []string
		for _, chunk := range chunks {
			vector = append(vector, chunk.Ref)
		}
		sort.Strings(keyword)
		sort.Strings(vector)
		if strings.Join(keyword, ",") != c.want || strings.Join(vector, ",") != c.want {
			t.Errorf("%s: keyword=%v vector=%v want %s", c.name, keyword, vector, c.want)
		}
	}
	// 日期原样往返。
	chunks, _ := x.Chunks(ctxBg, []int64{3})
	if len(chunks) != 1 || chunks[0].Day == nil || !chunks[0].Day.Equal(d19) {
		t.Fatalf("day round trip: %+v", chunks)
	}
	// 别的模型的向量不参与。
	count := 0
	_ = x.EachVector(ctxBg, "other", RecallFilter{}, func(int64, []byte) { count++ })
	if count != 0 {
		t.Fatalf("vectors of another model: %d", count)
	}
}

func TestRecallEmbeddingBookkeeping(t *testing.T) {
	x := openRecall(t, recallPath(t))
	a := recallRecord("m:a", "work.md", "alpha", nil)
	b := recallRecord("m:b", "work.md", "beta", nil)
	// 同一份内容出现在两个块里（同一个哈希）：只算一次。
	twin := recallRecord("m:twin", "work.md", "alpha", nil)
	syncAll(t, x, a, b, twin)
	pending, err := x.PendingEmbeddings(ctxBg, "fake", 10)
	if err != nil || len(pending) != 2 {
		t.Fatalf("pending = %+v %v", pending, err)
	}
	if chunks, embedded, _ := x.EmbeddingStatus(ctxBg, "fake"); chunks != 2 || embedded != 0 {
		t.Fatalf("status = %d/%d", embedded, chunks)
	}
	if err := x.StoreEmbeddings(ctxBg, "fake", []RecallEmbedding{{Hash: a.Hash, Vector: []byte{1}}}); err != nil {
		t.Fatal(err)
	}
	// 算向量期间块被删除：不再有块引用的向量不写入。
	if _, err := x.RemoveRecordsNotIn(ctxBg, map[string]bool{"m:a": true, "m:twin": true}); err != nil {
		t.Fatal(err)
	}
	if err := x.StoreEmbeddings(ctxBg, "fake", []RecallEmbedding{{Hash: b.Hash, Vector: []byte{2}}}); err != nil {
		t.Fatal(err)
	}
	if _, embeddings, _, _ := x.Counts(ctxBg); embeddings != 1 {
		t.Fatalf("embeddings = %d", embeddings)
	}
	if chunks, embedded, _ := x.EmbeddingStatus(ctxBg, "fake"); chunks != 1 || embedded != 1 {
		t.Fatalf("status = %d/%d", embedded, chunks)
	}
	// 换模型：旧模型的向量清掉。
	if err := x.PruneEmbeddings(ctxBg, "other"); err != nil {
		t.Fatal(err)
	}
	if _, embeddings, _, _ := x.Counts(ctxBg); embeddings != 0 {
		t.Fatalf("embeddings after model change = %d", embeddings)
	}
	if pending, _ := x.PendingEmbeddings(ctxBg, "other", 10); len(pending) != 1 {
		t.Fatalf("pending for the new model = %d", len(pending))
	}
}

// 有读事务占着时截断 WAL 不报错、也不截断：清理重试，最终报 ResidueNotCleared；读事务结束后成功。
func TestRecallScrubRetriesWhileReadersHoldTheLog(t *testing.T) {
	path := recallPath(t)
	x := openRecall(t, path)
	syncAll(t, x, recallRecord("m:a", "work.md", "alpha", nil), recallRecord("m:b", "work.md", "beta", nil))
	var waits []time.Duration
	x.sleep = func(ctx context.Context, d time.Duration) error {
		waits = append(waits, d)
		return nil
	}
	// 一个打开的读事务，读过数据之后持有 WAL 的快照。
	reader, err := x.readDB.BeginTx(ctxBg, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	var n int
	if err := reader.QueryRow("SELECT COUNT(*) FROM chunk").Scan(&n); err != nil {
		t.Fatal(err)
	}
	// 读事务开始之后再写一次：WAL 里有读者还需要的帧。
	if _, err := x.RemoveRecordsNotIn(ctxBg, map[string]bool{"m:a": true}); err != nil {
		t.Fatal(err)
	}
	err = x.ScrubDeletedContent(ctxBg, false)
	if !errors.Is(err, domain.ErrResidueNotCleared) {
		t.Fatalf("scrub with a reader = %v", err)
	}
	if len(waits) != 10 || waits[0] != 100*time.Millisecond || waits[9] != time.Second {
		t.Fatalf("waits = %v", waits)
	}
	_ = reader.Rollback()
	if err := x.ScrubDeletedContent(ctxBg, false); err != nil {
		t.Fatalf("scrub after the reader finished: %v", err)
	}
	if info, err := os.Stat(path + "-wal"); err != nil || info.Size() != 0 {
		t.Fatalf("wal after scrub: %v %v", info, err)
	}
	// 清理只删不加，留下的块照常检索得到（全文索引按现有的块重建）。
	hits, err := x.KeywordHits(ctxBg, `"alpha" OR "beta"`, RecallFilter{}, 10)
	if err != nil || len(hits) != 1 || hits[0].Chunk.Ref != "m:a" {
		t.Fatalf("hits after scrub = %+v %v", hits, err)
	}
}

func TestRecallScrubCompactsTheFile(t *testing.T) {
	path := recallPath(t)
	x := openRecall(t, path)
	var records []RecallRecord
	for i := 0; i < 300; i++ {
		records = append(records, recallRecord(fmt.Sprintf("a:%d", i), "daily/2026-10-19.md", fmt.Sprintf("filler entry number%d %s", i, strings.Repeat("x", 200)), nil))
	}
	syncAll(t, x, records...)
	if _, err := x.RemoveRecordsNotIn(ctxBg, map[string]bool{"a:0": true}); err != nil {
		t.Fatal(err)
	}
	if err := x.ScrubDeletedContent(ctxBg, false); err != nil {
		t.Fatal(err)
	}
	if _, _, free, _ := x.Counts(ctxBg); free == 0 {
		t.Fatal("expected free pages after a large deletion")
	}
	if err := x.ScrubDeletedContent(ctxBg, true); err != nil {
		t.Fatal(err)
	}
	if _, _, free, _ := x.Counts(ctxBg); free != 0 {
		t.Fatalf("free pages after compaction = %d", free)
	}
	if info, err := os.Stat(path + "-wal"); err != nil || info.Size() != 0 {
		t.Fatalf("wal after compaction: %v %v", info, err)
	}
	if refs := refsOf(t, x); len(refs) != 1 {
		t.Fatalf("refs = %v", refs)
	}
}
