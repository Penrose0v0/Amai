package assistant

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 用户删除数据之后，助手的检索索引（index/assistant-recall.sqlite）里不再留有被删内容（缺陷 Q4）。
// 对应 Tests/AmaiAssistantTests/RecallIndexScrubTests.swift，12 个测试逐一移植，外加日志不含内容的检查。
//
// 字节级：直接读索引目录下全部文件（主文件、-wal、-shm）的原始字节，找被删内容的原文、分词与向量。
// 全部是合成数据；canary 用生僻字，与保留的内容没有共同的字，所以它的 bigram 只可能来自被删的记录。

const (
	scrubDay            = "2026-10-19"
	scrubMemoryCanary   = "鼹鼯鼷鼩鼱獬豸饕餮"
	scrubActivityCanary = "狻猊貔貅魑魅魍魉"
	scrubKeptText       = "Lumen 放弃 CloudKit，因为要支持安卓"
)

var scrubBackground = context.Background()

// scrubAt：2026-10-19 00:00 UTC 之后若干分钟。
func scrubAt(minutes float64) time.Time {
	return time.Unix(1_792_368_000, 0).UTC().Add(time.Duration(minutes * float64(time.Minute)))
}

func scrubPersonal() store.DerivedPrivacy {
	return store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")})
}

func scrubEverything() domain.AssistantAccess {
	ceilings := map[domain.AccessScope]domain.PrivacyLevel{}
	for _, scope := range domain.AssistantScopes() {
		ceilings[scope] = domain.Sensitive
	}
	return domain.NewAssistantAccess(ceilings)
}

func scrubAllCategories() retrieval.CategorySet {
	return retrieval.NewCategorySet(retrieval.AllCategories...)
}

func scrubQuiet() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

// 向量的原始字节是一段可辨认的 ASCII 标记：被删内容的向量有没有留在文件里，也能按字节查出来。对应 MarkedVectors。
const (
	scrubMemoryMark   = "VEC#MEMORY-CANARY-0001##"
	scrubActivityMark = "VEC#ACTIVITY-CANARY-0002"
	scrubKeptMark     = "VEC#KEPT-CONTENT-0003###"
)

type scrubMarkedVectors struct{}

func (scrubMarkedVectors) Identifier() string                  { return "fake:marked" }
func (scrubMarkedVectors) IsAvailable() bool                   { return true }
func (scrubMarkedVectors) SimilarityRange() (float32, float32) { return 0.1, 0.9 }

func scrubMark(text string) string {
	switch {
	case strings.Contains(text, scrubMemoryCanary):
		return scrubMemoryMark
	case strings.Contains(text, scrubActivityCanary):
		return scrubActivityMark
	}
	return scrubKeptMark
}

func (scrubMarkedVectors) Embed(_ context.Context, texts []string, _ retrieval.EmbeddingKind) ([][]float32, error) {
	out := make([][]float32, len(texts))
	for i, text := range texts {
		mark := []byte(scrubMark(text))
		for offset := 0; offset < len(mark); offset += 4 {
			out[i] = append(out[i], math.Float32frombits(binary.LittleEndian.Uint32(mark[offset:])))
		}
	}
	return out, nil
}

// scrubConcepts 按"概念"给向量：同一概念的不同说法向量相同。对应 DatabaseMemorySourceTests.Concepts。
type scrubConcepts struct{}

var scrubConceptWords = [][]string{{"锻炼", "跑步", "健身"}, {"同步", "sync"}, {"安卓", "android"}}

func (scrubConcepts) Identifier() string                  { return "fake:concepts" }
func (scrubConcepts) IsAvailable() bool                   { return true }
func (scrubConcepts) SimilarityRange() (float32, float32) { return 0.1, 0.9 }

func (scrubConcepts) Embed(_ context.Context, texts []string, _ retrieval.EmbeddingKind) ([][]float32, error) {
	out := make([][]float32, len(texts))
	for i, text := range texts {
		lower := strings.ToLower(text)
		var vector []float32
		none := true
		for _, words := range scrubConceptWords {
			v := float32(0)
			for _, word := range words {
				if strings.Contains(lower, word) {
					v, none = 1, false
					break
				}
			}
			vector = append(vector, v)
		}
		if none {
			vector = append(vector, 1)
		} else {
			vector = append(vector, 0)
		}
		var norm float32
		for _, v := range vector {
			norm += v * v
		}
		norm = float32(math.Sqrt(float64(norm)))
		for j := range vector {
			vector[j] /= norm
		}
		out[i] = vector
	}
	return out, nil
}

// scrubFixture：磁盘上的检索索引 + 主数据库：一条带 canary 的记忆、一条带 canary 的活动（另一条记忆以它为唯一依据），
// 以及保留的内容。
type scrubFixture struct {
	directory string
	database  *store.Store
	recall    *store.RecallIndex
	index     *retrieval.Index
	source    *DatabaseSource
	cleaner   *retrieval.Cleaner
	memory    string
	activity  string
	dependent string
	kept      string
}

func scrubIndexPath(directory string) string {
	return filepath.Join(directory, "index", "assistant-recall.sqlite")
}

type scrubOptions struct {
	embedder retrieval.Embedder
	fillers  int
	logger   *slog.Logger
}

func newScrubFixture(t *testing.T, options scrubOptions) *scrubFixture {
	t.Helper()
	if options.embedder == nil {
		options.embedder = scrubMarkedVectors{}
	}
	if options.logger == nil {
		options.logger = scrubQuiet()
	}
	ctx := scrubBackground
	now := scrubAt(5000)
	database, err := store.Open(ctx, t.TempDir(), store.Options{Now: func() time.Time { return now }, Logger: options.logger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = database.Close() })
	f := &scrubFixture{directory: t.TempDir(), database: database}
	section := "Lumen"
	memory := func(write store.MemoryWrite, links ...store.LinkWrite) string {
		created, err := database.CreateMemory(ctx, write, links, domain.AuthorImporter(), now)
		if err != nil {
			t.Fatal(err)
		}
		return created.ID
	}
	activity := func(day string, start, end float64, title string) string {
		outcome, err := database.UpsertActivity(ctx, store.ActivityWrite{
			Day: day, Start: scrubAt(start), End: scrubAt(end), Title: title, Category: "work", Privacy: scrubPersonal(),
		}, nil, domain.AuthorImporter(), now)
		if err != nil || outcome.ID == "" {
			t.Fatalf("activity: %+v %v", outcome, err)
		}
		return outcome.ID
	}
	f.kept = memory(store.MemoryWrite{Category: "work", Section: &section, Text: scrubKeptText, Privacy: scrubPersonal()})
	f.memory = memory(store.MemoryWrite{Category: "work", Section: &section, Text: "体检结论 " + scrubMemoryCanary, Privacy: scrubPersonal()})
	f.activity = activity(scrubDay, 540, 600, "整理 "+scrubActivityCanary)
	// 只以这条活动为依据的记忆：活动随时间段删除时它一并删除。文字里也带活动的 canary。
	f.dependent = memory(store.MemoryWrite{Category: "goals", Text: "计划 " + scrubActivityCanary, SourceDays: []string{scrubDay}, Privacy: scrubPersonal()},
		store.KeyLink(store.ActivityTarget(f.activity)))
	// 另一天的活动：不在被删的时间段里。
	activity("2026-10-20", 1440+540, 1440+600, "评审 Lumen 的同步方案")
	// 被删时间段里的一批活动：删掉之后索引文件里会有整页空出来。
	for n := 0; n < options.fillers; n++ {
		activity(scrubDay, 700+float64(n), 700.5+float64(n),
			fmt.Sprintf("第 %d 段 %s 的校对与誊写，编号 %d", n, scrubActivityCanary, n*7919))
	}
	if err := database.SyncAssistantGrants(ctx, scrubEverything(), now); err != nil {
		t.Fatal(err)
	}
	f.recall, err = store.OpenRecallIndex(ctx, scrubIndexPath(f.directory), store.RecallIndexOptions{Logger: options.logger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.recall.Close() })
	f.index = retrieval.NewIndex(f.recall, options.logger)
	f.source = NewDatabaseSource(database, f.index, scrubAllCategories(), true, DatabaseSourceOptions{
		Embedder: options.embedder, Location: time.UTC, Logger: options.logger, Now: func() time.Time { return now },
	})
	f.cleaner = retrieval.NewCleaner(database, f.index)
	// 同步并补算向量：正文、分词（FTS）与向量都落盘。
	if _, err := f.source.Sync(ctx, true, scrubAt(4000)); err != nil {
		t.Fatal(err)
	}
	if n, err := f.source.EmbedPending(ctx, 0, scrubAt(4000)); err != nil || n == 0 {
		t.Fatalf("embed pending: %d %v", n, err)
	}
	return f
}

func scrubRawBytes(t *testing.T, directory string) map[string][]byte {
	t.Helper()
	folder := filepath.Join(directory, "index")
	entries, err := os.ReadDir(folder)
	if err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{}
	for _, entry := range entries {
		data, err := os.ReadFile(filepath.Join(folder, entry.Name()))
		if err != nil {
			t.Fatal(err)
		}
		files[entry.Name()] = data
	}
	return files
}

func (f *scrubFixture) rawBytes(t *testing.T) map[string][]byte { return scrubRawBytes(t, f.directory) }

func (f *scrubFixture) refs(t *testing.T) map[string]bool {
	t.Helper()
	return scrubRefs(t, f.recall)
}

func scrubRefs(t *testing.T, x *store.RecallIndex) map[string]bool {
	t.Helper()
	refs, err := x.Refs(scrubBackground)
	if err != nil {
		t.Fatal(err)
	}
	set := map[string]bool{}
	for _, ref := range refs {
		set[ref] = true
	}
	return set
}

type scrubTrace struct {
	label  string
	needle []byte
}

// scrubTraces：一段被删内容在文件里可能出现的各种形式：原文、terms 列里空格分隔的分词、单个 bigram、向量的字节。
func scrubTraces(canary, vectorMark string) []scrubTrace {
	terms := textrules.IndexTerms(canary)
	traces := []scrubTrace{
		{"text", []byte(canary)}, {"terms", []byte(strings.Join(terms, " "))}, {"vector", []byte(vectorMark)},
	}
	seen := map[string]bool{}
	for _, term := range terms {
		if !seen[term] {
			seen[term] = true
			traces = append(traces, scrubTrace{"bigram " + term, []byte(term)})
		}
	}
	return traces
}

var (
	scrubMemoryTraces   = scrubTraces(scrubMemoryCanary, scrubMemoryMark)
	scrubActivityTraces = scrubTraces(scrubActivityCanary, scrubActivityMark)
)

// scrubFound：在哪些文件里找到了哪些形式（"文件名: 形式"）。
func scrubFound(traces []scrubTrace, files map[string][]byte) []string {
	var names []string
	for name := range files {
		names = append(names, name)
	}
	sort.Strings(names)
	var result []string
	for _, name := range names {
		for _, trace := range traces {
			if bytes.Contains(files[name], trace.needle) {
				result = append(result, name+": "+trace.label)
			}
		}
	}
	return result
}

func scrubContains(list []string, item string) bool {
	for _, x := range list {
		if x == item {
			return true
		}
	}
	return false
}

func scrubHasSuffix(list []string, suffix string) bool {
	for _, x := range list {
		if strings.HasSuffix(x, suffix) {
			return true
		}
	}
	return false
}

// 删除之前这些形式确实都在文件里（否则后面的"找不到"什么也说明不了）。
func (f *scrubFixture) expectPresent(t *testing.T) {
	t.Helper()
	files := f.rawBytes(t)
	if _, ok := files["assistant-recall.sqlite"]; !ok {
		t.Fatalf("no index file: %v", reflect.ValueOf(files).MapKeys())
	}
	if _, ok := files["assistant-recall.sqlite-wal"]; !ok {
		t.Fatal("no wal file")
	}
	for _, traces := range [][]scrubTrace{scrubMemoryTraces, scrubActivityTraces} {
		hits := scrubFound(traces, files)
		for _, label := range []string{"text", "terms", "vector"} {
			if !scrubHasSuffix(hits, ": "+label) {
				t.Fatalf("%s not on disk before deletion: %v", label, hits)
			}
		}
		found := false
		for _, hit := range hits {
			found = found || strings.Contains(hit, ": bigram ")
		}
		if !found {
			t.Fatalf("no bigram on disk before deletion: %v", hits)
		}
	}
}

// 保留的内容还在，检索得到。
func (f *scrubFixture) expectKeptIntact(t *testing.T) {
	t.Helper()
	files := f.rawBytes(t)
	text, mark := false, false
	for _, data := range files {
		text = text || bytes.Contains(data, []byte(scrubKeptText))
		mark = mark || bytes.Contains(data, []byte(scrubKeptMark))
	}
	if !text || !mark {
		t.Fatalf("kept content missing from disk: text=%v vector=%v", text, mark)
	}
	if !f.refs(t)["m:"+f.kept] {
		t.Fatal("kept record missing from the index")
	}
}

func (f *scrubFixture) scrub(t *testing.T, compact bool) int {
	t.Helper()
	removed, err := f.cleaner.ScrubDeleted(scrubBackground, compact)
	if err != nil {
		t.Fatalf("scrub: %v", err)
	}
	return removed
}

func scrubMustDelete(t *testing.T, ok bool, err error) {
	t.Helper()
	if err != nil || !ok {
		t.Fatalf("delete: %v %v", ok, err)
	}
}

func scrubWalEmpty(t *testing.T, files map[string][]byte) {
	t.Helper()
	if wal, ok := files["assistant-recall.sqlite-wal"]; ok && len(wal) != 0 {
		t.Fatalf("wal has %d bytes", len(wal))
	}
}

// MARK: 字节级残留

func TestScrubDeletingAMemoryLeavesNoBytesInTheIndex(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	f.expectPresent(t)
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	if n := f.scrub(t, false); n != 1 {
		t.Fatalf("removed %d", n)
	}
	files := f.rawBytes(t)
	if found := scrubFound(scrubMemoryTraces, files); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	if wal, ok := files["assistant-recall.sqlite-wal"]; !ok || len(wal) != 0 {
		t.Fatalf("wal: present=%v size=%d", ok, len(wal))
	}
	if f.refs(t)["m:"+f.memory] {
		t.Fatal("deleted memory still indexed")
	}
	// 没删的活动原样保留。
	if !scrubContains(scrubFound(scrubActivityTraces, files), "assistant-recall.sqlite: text") {
		t.Fatal("the activity that was not deleted is gone")
	}
	f.expectKeptIntact(t)
}

func TestScrubDeletingAnActivityLeavesNoBytesInTheIndex(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	f.expectPresent(t)
	// 以它为依据的那条记忆不随单条活动的删除而删除；这里先把它删掉，剩下的 canary 只属于活动。
	ok, err := f.database.DeleteMemory(scrubBackground, f.dependent, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	ok, err = f.database.DeleteActivity(scrubBackground, f.activity, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	if n := f.scrub(t, false); n != 2 {
		t.Fatalf("removed %d", n)
	}
	files := f.rawBytes(t)
	if found := scrubFound(scrubActivityTraces, files); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	if f.refs(t)["a:"+f.activity] {
		t.Fatal("deleted activity still indexed")
	}
	if !scrubContains(scrubFound(scrubMemoryTraces, files), "assistant-recall.sqlite: text") {
		t.Fatal("the memory that was not deleted is gone")
	}
	f.expectKeptIntact(t)
}

func TestScrubErasingATimeRangeLeavesNoBytesInTheIndex(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{fillers: 40})
	f.expectPresent(t)
	// 删掉 10 月 19 日全天：这一天的活动，以及只以它们为依据的记忆。
	outcome, err := f.database.Erase(scrubBackground, scrubAt(0), scrubAt(1439), scrubAt(5000))
	if err != nil || outcome.Derived.DeletedActivities != 41 || outcome.Derived.DeletedMemories != 1 {
		t.Fatalf("erase: %+v %v", outcome.Derived, err)
	}
	if n := f.scrub(t, false); n != 42 {
		t.Fatalf("removed %d", n)
	}
	if found := scrubFound(scrubActivityTraces, f.rawBytes(t)); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	refs := f.refs(t)
	if refs["a:"+f.activity] || refs["m:"+f.dependent] {
		t.Fatal("erased records still indexed")
	}
	// 不在时间段里、与它无关的内容保留。
	activities := 0
	for ref := range refs {
		if strings.HasPrefix(ref, "a:") {
			activities++
		}
	}
	if !refs["m:"+f.memory] || activities != 1 {
		t.Fatalf("unrelated content lost: %v", refs)
	}
	f.expectKeptIntact(t)
}

// 对照：不做清理、只靠助手下一次同步把行删掉（修复之前的行为）时，同样的扫描确实能查出残留。
func TestScrubWithoutScrubbingTheScanFindsResidue(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	// 删除之后没有用过助手：整条记录原样留在索引里。
	if !scrubHasSuffix(scrubFound(scrubMemoryTraces, f.rawBytes(t)), ": text") {
		t.Fatal("the scan cannot see the record before the sync")
	}
	// 用了助手：同步删掉了行，但文件里还有原文、分词与向量。
	result, err := f.source.Sync(scrubBackground, true, scrubAt(4000))
	if err != nil || result.Removed != 1 {
		t.Fatalf("sync: %+v %v", result, err)
	}
	if f.refs(t)["m:"+f.memory] {
		t.Fatal("sync kept the deleted memory")
	}
	residue := scrubFound(scrubMemoryTraces, f.rawBytes(t))
	for _, label := range []string{"text", "terms", "vector"} {
		if !scrubHasSuffix(residue, ": "+label) {
			t.Fatalf("expected %s residue without scrubbing: %v", label, residue)
		}
	}
	// 清理之后消失。
	if n := f.scrub(t, false); n != 0 {
		t.Fatalf("removed %d", n)
	}
	if found := scrubFound(scrubMemoryTraces, f.rawBytes(t)); len(found) != 0 {
		t.Fatalf("residue after scrub: %v", found)
	}
}

// MARK: 启动时的清理

// 删除之后没有清理索引（上一次运行里发生的删除、到期清理）：下次启动时清掉，文件里没有残留。
func TestScrubCleanupAtLaunchRemovesWhatTheDatabaseNoLongerHas(t *testing.T) {
	// 上一次运行：建好索引，主数据库里删了数据，然后退出（索引的连接随之关闭）。
	f := newScrubFixture(t, scrubOptions{fillers: 120})
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	if _, err := f.database.Erase(scrubBackground, scrubAt(0), scrubAt(1439), scrubAt(5000)); err != nil {
		t.Fatal(err)
	}
	if err := f.recall.Close(); err != nil {
		t.Fatal(err)
	}
	if found := scrubFound(append(append([]scrubTrace{}, scrubMemoryTraces...), scrubActivityTraces...), f.rawBytes(t)); len(found) == 0 {
		t.Fatal("expected residue before the launch cleanup")
	}

	// 这一次启动：没有助手的任何对象，只有清理。
	recall, err := store.OpenRecallIndex(scrubBackground, scrubIndexPath(f.directory), store.RecallIndexOptions{Logger: scrubQuiet()})
	if err != nil {
		t.Fatal(err)
	}
	defer recall.Close()
	removed, err := retrieval.NewCleaner(f.database, retrieval.NewIndex(recall, scrubQuiet())).ScrubDeleted(scrubBackground, true)
	if err != nil || removed != 123 {
		t.Fatalf("launch cleanup removed %d: %v", removed, err)
	}
	refs := scrubRefs(t, recall)
	if refs["m:"+f.memory] || refs["a:"+f.activity] || refs["m:"+f.dependent] || !refs["m:"+f.kept] || len(refs) != 2 {
		t.Fatalf("refs = %v", refs)
	}
	files := f.rawBytes(t)
	if found := scrubFound(append(append([]scrubTrace{}, scrubMemoryTraces...), scrubActivityTraces...), files); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	// 重写过文件：没有空闲页，-wal 是空的。
	_, embeddings, free, err := recall.Counts(scrubBackground)
	if err != nil || free != 0 || embeddings != 2 {
		t.Fatalf("free pages %d, embeddings %d: %v", free, embeddings, err)
	}
	scrubWalEmpty(t, files)
}

// 每个连接都开启 secure_delete：删掉的行在页面里清零，清理之后主文件里不再有原文。
// PRAGMA 层面的逐连接检查在 store 包（TestRecallIndexConnectionsUseSecureDeleteAndWAL）：只有 store 能直接访问数据库。
func TestScrubEveryIndexConnectionUsesSecureDelete(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	f.scrub(t, false)
	main := f.rawBytes(t)["assistant-recall.sqlite"]
	if bytes.Contains(main, []byte(scrubMemoryCanary)) || bytes.Contains(main, []byte(scrubMemoryMark)) {
		t.Fatal("deleted row content left in a freed cell: secure_delete is not in effect")
	}
}

// MARK: 助手没有启用

// 清理不依赖助手：授权全部收回、没有任何记忆来源对象时，删除之后索引照样清掉。
func TestScrubCleanupDoesNotNeedTheAssistant(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	if err := f.database.SyncAssistantGrants(scrubBackground, domain.NewAssistantAccess(nil), scrubAt(5000)); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{f.memory, f.dependent} {
		ok, err := f.database.DeleteMemory(scrubBackground, id, domain.AuthorUser())
		scrubMustDelete(t, ok, err)
	}
	ok, err := f.database.DeleteActivity(scrubBackground, f.activity, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	// 只用主数据库与索引构造，与 f.source 无关。
	removed, err := retrieval.NewCleaner(f.database, f.index).ScrubDeleted(scrubBackground, false)
	if err != nil || removed != 3 {
		t.Fatalf("removed %d: %v", removed, err)
	}
	if found := scrubFound(append(append([]scrubTrace{}, scrubMemoryTraces...), scrubActivityTraces...), f.rawBytes(t)); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	// 只删不加：授权收回本身不是删除，没被删的记录留给下一次同步按授权处理。
	if !f.refs(t)["m:"+f.kept] {
		t.Fatal("the cleanup removed a record that was not deleted")
	}
}

// MARK: 检索结果

var scrubQueries = []string{"CloudKit 安卓", "Lumen 同步", "锻炼习惯", "评审", "体检"}

func scrubResults(t *testing.T, source *DatabaseSource) [][]RecallHit {
	t.Helper()
	var all [][]RecallHit
	for _, query := range scrubQueries {
		hits, err := source.SearchForRecall(scrubBackground, query, 10, scrubAt(4000), nil)
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, hits)
	}
	return all
}

func scrubAnyNonEmpty(lists [][]RecallHit) bool {
	for _, list := range lists {
		if len(list) > 0 {
			return true
		}
	}
	return false
}

// 没有删除发生时，清理（含启动时重写文件的那种）前后，同一查询的结果（条目、顺序、得分）完全相同。
func TestScrubbingWithoutDeletionsLeavesSearchResultsUnchanged(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{embedder: scrubConcepts{}, fillers: 12})
	before := scrubResults(t, f.source)
	if !scrubAnyNonEmpty(before) {
		t.Fatal("no results to compare")
	}
	status, _ := f.index.EmbeddingStatus(scrubBackground, scrubConcepts{}.Identifier())
	if n := f.scrub(t, false); n != 0 {
		t.Fatalf("removed %d", n)
	}
	if after := scrubResults(t, f.source); !reflect.DeepEqual(after, before) {
		t.Fatalf("results changed:\n%+v\n%+v", before, after)
	}
	if n := f.scrub(t, true); n != 0 {
		t.Fatalf("removed %d", n)
	}
	if after := scrubResults(t, f.source); !reflect.DeepEqual(after, before) {
		t.Fatalf("results changed after compaction:\n%+v\n%+v", before, after)
	}
	if again, _ := f.index.EmbeddingStatus(scrubBackground, scrubConcepts{}.Identifier()); again != status {
		t.Fatalf("vectors changed: %+v → %+v", status, again)
	}
}

// 删除之后：被删的内容检索不到；其余结果与"只靠现有的同步删掉这一行"的另一份索引完全相同——清理没有改变检索。
func TestScrubAfterDeletionSearchMatchesThePlainSync(t *testing.T) {
	// 两份索引里块的写入顺序不同，得分完全相同的条目之间先后不定（与清理无关）：比较时按标识排序。
	canonical := func(lists [][]RecallHit) [][]RecallHit {
		out := make([][]RecallHit, len(lists))
		for i, list := range lists {
			out[i] = append([]RecallHit(nil), list...)
			sort.SliceStable(out[i], func(a, b int) bool { return out[i][a].ID < out[i][b].ID })
		}
		return out
	}
	f := newScrubFixture(t, scrubOptions{embedder: scrubConcepts{}})
	plainDirectory := filepath.Join(f.directory, "plain")
	plainRecall, err := store.OpenRecallIndex(scrubBackground, scrubIndexPath(plainDirectory), store.RecallIndexOptions{Logger: scrubQuiet()})
	if err != nil {
		t.Fatal(err)
	}
	defer plainRecall.Close()
	plain := NewDatabaseSource(f.database, retrieval.NewIndex(plainRecall, scrubQuiet()), scrubAllCategories(), true,
		DatabaseSourceOptions{Embedder: scrubConcepts{}, Location: time.UTC, Logger: scrubQuiet()})
	if _, err := plain.Sync(scrubBackground, true, scrubAt(4000)); err != nil {
		t.Fatal(err)
	}
	if n, err := plain.EmbedPending(scrubBackground, 0, scrubAt(4000)); err != nil || n == 0 {
		t.Fatalf("plain embed: %d %v", n, err)
	}
	before := scrubResults(t, f.source)
	foundMemory := false
	for _, list := range before {
		for _, hit := range list {
			foundMemory = foundMemory || hit.ID == f.memory
		}
	}
	if !foundMemory {
		t.Fatal("the memory to delete is not found before deletion")
	}
	if got := canonical(scrubResults(t, plain)); !reflect.DeepEqual(got, canonical(before)) {
		t.Fatalf("the two indexes differ before deletion:\n%+v\n%+v", canonical(before), got)
	}

	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	if n := f.scrub(t, false); n != 1 {
		t.Fatalf("removed %d", n)
	}
	if _, err := plain.Sync(scrubBackground, true, scrubAt(4000)); err != nil {
		t.Fatal(err)
	}
	after := scrubResults(t, f.source)
	for _, list := range after {
		for _, hit := range list {
			if hit.ID == f.memory || strings.Contains(hit.Content, scrubMemoryCanary) {
				t.Fatalf("deleted memory still found: %+v", hit)
			}
		}
	}
	if !scrubAnyNonEmpty(after) {
		t.Fatal("nothing left to compare")
	}
	if got := canonical(scrubResults(t, plain)); !reflect.DeepEqual(canonical(after), got) {
		t.Fatalf("scrubbed and plain indexes differ:\n%+v\n%+v", canonical(after), got)
	}
}

// 逐条删除、每次都清理：全文索引里不留被删的词。只压实（optimize）全文索引时，这种情况下删除标记连同词会留在段里。
func TestScrubRepeatedSingleDeletionsLeaveNoIndexTerms(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{fillers: 60})
	victims := scrubVictims(t, f)
	if len(victims) != 61 {
		t.Fatalf("victims = %d", len(victims))
	}
	ok, err := f.database.DeleteMemory(scrubBackground, f.dependent, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	for _, id := range victims {
		ok, err := f.database.DeleteActivity(scrubBackground, id, domain.AuthorUser())
		scrubMustDelete(t, ok, err)
		f.scrub(t, false)
	}
	if found := scrubFound(scrubActivityTraces, f.rawBytes(t)); len(found) != 0 {
		t.Fatalf("residue: %v", found)
	}
	f.expectKeptIntact(t)
}

func scrubVictims(t *testing.T, f *scrubFixture) []string {
	t.Helper()
	query := store.NewActivityQuery()
	day := scrubDay
	query.Day = &day
	query.Limit = 500
	activities, err := f.database.SearchActivities(scrubBackground, domain.Owner(), query)
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, activity := range activities {
		ids = append(ids, activity.ID)
	}
	return ids
}

// MARK: 并发

// 读记录期间发生了删除清理的同步，不能把旧的读取结果写回索引。
func TestScrubASyncReadBeforeTheCleanupDoesNotWriteDeletedRecordsBack(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{})
	stale := retrieval.Record{Ref: "m:" + f.memory, File: "work.md", Heading: "Lumen", Content: "- 体检结论 " + scrubMemoryCanary}
	generation := f.index.RemovalGeneration()
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	f.scrub(t, false)
	if _, applied, err := f.index.SyncRecords(scrubBackground, []retrieval.Record{stale}, generation); err != nil || applied {
		t.Fatalf("stale sync applied=%v err=%v", applied, err)
	}
	if f.refs(t)["m:"+f.memory] {
		t.Fatal("stale records were written back")
	}
	// 清理之后重新读取的同步照常进行，也不会把已删除的带回来。
	if _, err := f.source.Sync(scrubBackground, true, scrubAt(4000)); err != nil {
		t.Fatal(err)
	}
	refs := f.refs(t)
	if refs["m:"+f.memory] || !refs["m:"+f.kept] {
		t.Fatalf("refs = %v", refs)
	}
}

// 助手正在检索、补算向量时发生删除与清理：不崩溃、不死锁，结束时索引与主数据库一致。
func TestScrubDeletionWhileSearchingNeitherCrashesNorDeadlocks(t *testing.T) {
	f := newScrubFixture(t, scrubOptions{embedder: scrubConcepts{}, fillers: 60})
	victims := scrubVictims(t, f)
	if len(victims) != 61 {
		t.Fatalf("victims = %d", len(victims))
	}
	ctx, cancel := context.WithTimeout(scrubBackground, 2*time.Minute)
	defer cancel()
	var wg sync.WaitGroup
	errs := make(chan error, 16)
	for worker := 0; worker < 4; worker++ {
		wg.Go(func() {
			query := "CloudKit 安卓"
			if worker%2 == 1 {
				query = "校对 誊写"
			}
			for round := 0; round < 25; round++ {
				if _, err := f.source.SearchForRecall(ctx, query, 10, scrubAt(4000+float64(round)), nil); err != nil {
					errs <- fmt.Errorf("search: %w", err)
					return
				}
				if round%5 == 0 {
					if _, err := f.source.Sync(ctx, true, scrubAt(4000+float64(round))); err != nil {
						errs <- fmt.Errorf("sync: %w", err)
						return
					}
				}
			}
		})
	}
	wg.Go(func() {
		for i := 0; i < 10; i++ {
			if _, err := f.source.EmbedPending(ctx, 0, scrubAt(4000)); err != nil {
				errs <- fmt.Errorf("embed: %w", err)
				return
			}
		}
	})
	wg.Go(func() {
		for _, id := range victims {
			if _, err := f.database.DeleteActivity(ctx, id, domain.AuthorUser()); err != nil {
				errs <- fmt.Errorf("delete: %w", err)
				return
			}
			if _, err := f.cleaner.ScrubDeleted(ctx, false); err != nil {
				errs <- fmt.Errorf("scrub: %w", err)
				return
			}
		}
	})
	done := make(chan struct{})
	go func() { wg.Wait(); close(done) }()
	select {
	case <-done:
	case <-ctx.Done():
		t.Fatal("deadlock: workers did not finish within the time limit")
	}
	close(errs)
	for err := range errs {
		if errors.Is(err, domain.ErrResidueNotCleared) {
			t.Errorf("a scrub could not truncate the log while searches were running: %v", err)
			continue
		}
		t.Error(err)
	}
	f.scrub(t, false)
	refs := f.refs(t)
	activities := 0
	for ref := range refs {
		if strings.HasPrefix(ref, "a:") {
			activities++
		}
	}
	for _, id := range victims {
		if refs["a:"+id] {
			t.Fatalf("deleted activity %s still indexed", id)
		}
	}
	// 剩下的活动只有另一天的那一条，文件里没有被删活动的原文与分词。
	if activities != 1 {
		t.Fatalf("activities left = %d", activities)
	}
	ok, err := f.database.DeleteMemory(scrubBackground, f.dependent, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	f.scrub(t, false)
	files := f.rawBytes(t)
	if found := scrubFound(scrubActivityTraces, files); len(found) != 0 {
		sizes := map[string]int{}
		for name, data := range files {
			sizes[name] = len(data)
		}
		t.Fatalf("residue %v (sizes %v)", found, sizes)
	}
}

// MARK: 日志

type scrubLockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *scrubLockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *scrubLockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// 同步、补算向量、检索、删除与清理的日志里只有数量与错误类别，没有被检索的内容。
func TestScrubLogsCarryNoContent(t *testing.T) {
	var buffer scrubLockedBuffer
	logger := slog.New(slog.NewTextHandler(&buffer, &slog.HandlerOptions{Level: slog.LevelDebug}))
	f := newScrubFixture(t, scrubOptions{fillers: 3, logger: logger})
	for _, query := range append(scrubQueries, scrubMemoryCanary, scrubActivityCanary) {
		if _, err := f.source.SearchForRecall(scrubBackground, query, 10, scrubAt(4000), nil); err != nil {
			t.Fatal(err)
		}
	}
	ok, err := f.database.DeleteMemory(scrubBackground, f.memory, domain.AuthorUser())
	scrubMustDelete(t, ok, err)
	if _, err := f.database.Erase(scrubBackground, scrubAt(0), scrubAt(1439), scrubAt(5000)); err != nil {
		t.Fatal(err)
	}
	f.scrub(t, true)
	if _, err := f.source.Sync(scrubBackground, true, scrubAt(4100)); err != nil {
		t.Fatal(err)
	}
	logs := buffer.String()
	if !strings.Contains(logs, "recall index") {
		t.Fatalf("expected some recall index logs, got %q", logs)
	}
	for _, trace := range append(append(append([]scrubTrace{}, scrubMemoryTraces...), scrubActivityTraces...),
		scrubTrace{"kept", []byte(scrubKeptText)}, scrubTrace{"lumen", []byte("Lumen")}) {
		if strings.Contains(logs, string(trace.needle)) {
			t.Fatalf("log contains %s: %q", trace.label, logs)
		}
	}
}
