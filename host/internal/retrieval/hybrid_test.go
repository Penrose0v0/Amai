package retrieval

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"math/rand"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 混合检索。对应 Tests/AmaiMemoryTests/HybridSearchTests.swift。Swift 的夹具是 Markdown 文件，经分块进入索引；
// Host 的索引只有主数据库来源，这里把同样的块直接作为记录写入（每条记录一块，标题与正文与 Swift 分块的结果相同）。

var bg = context.Background()

// conceptEmbedder 按"概念"生成向量：文字里出现某个概念的任何一种说法，对应的维度就是 1。对应 Swift 的 ConceptEmbedder。
type conceptEmbedder struct {
	identifier string
	available  bool
	fails      bool
	delay      time.Duration

	mu       sync.Mutex
	passages []string
}

var concepts = [][]string{
	{"锻炼", "跑步", "健身", "运动", "exercise"},
	{"睡", "休息", "失眠"},
	{"花", "钱", "元", "买", "cost"},
	{"论文", "投稿", "paper"},
	{"同步", "sync"},
}

func newConcepts(identifier string) *conceptEmbedder {
	return &conceptEmbedder{identifier: identifier, available: true}
}

func (e *conceptEmbedder) Identifier() string                  { return e.identifier }
func (e *conceptEmbedder) IsAvailable() bool                   { return e.available }
func (e *conceptEmbedder) SimilarityRange() (float32, float32) { return 0.1, 0.9 }

func (e *conceptEmbedder) embedded() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	return append([]string(nil), e.passages...)
}

func (e *conceptEmbedder) Embed(ctx context.Context, texts []string, kind EmbeddingKind) ([][]float32, error) {
	if e.delay > 0 {
		timer := time.NewTimer(e.delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if e.fails {
		return nil, context.Canceled
	}
	if kind == EmbedPassage {
		e.mu.Lock()
		e.passages = append(e.passages, texts...)
		e.mu.Unlock()
	}
	out := make([][]float32, len(texts))
	for i, text := range texts {
		lower := strings.ToLower(text)
		var vector []float32
		none := true
		for _, words := range concepts {
			v := float32(0)
			for _, word := range words {
				if strings.Contains(lower, word) {
					v = 1
					none = false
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
		norm := float32(0)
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

type hybridFixture struct {
	index   *Index
	db      *store.RecallIndex
	now     time.Time
	records map[string]Record
}

func dayOf(name string) *time.Time {
	day, err := time.ParseInLocation("2006-01-02", name, time.UTC)
	if err != nil {
		panic(err)
	}
	return &day
}

// 与 Swift 夹具里四个 Markdown 文件分块后的 7 块相同。
func baseRecords() []Record {
	return []Record{
		{Ref: "m:lumen", File: "work.md", Heading: "Lumen", Content: "- 放弃 CloudKit，改用自建同步服务"},
		{Ref: "m:paper", File: "work.md", Heading: "论文", Content: "- 论文投到了 CHI 2027"},
		{Ref: "m:run", File: "health.md", Heading: "运动", Content: "- 每周在健身房跑步三次"},
		{Ref: "m:sleep", File: "health.md", Heading: "睡眠", Content: "- 通常凌晨一点睡"},
		{Ref: "m:monitor", File: "finance.md", Heading: "支出", Content: "- 买显示器花了 3200 元"},
		{Ref: "a:chi", File: "daily/2026-11-10.md", Heading: "时间线", Content: "- 10:00–11:30 提交 CHI 论文\n  在投稿系统里上传了终稿。", Day: dayOf("2026-11-10")},
		{Ref: "a:mail", File: "daily/2026-11-10.md", Heading: "时间线", Content: "- 14:00–15:00 回复邮件", Day: dayOf("2026-11-10")},
	}
}

func newHybridFixture(t *testing.T, extra ...Record) *hybridFixture {
	t.Helper()
	db, err := store.OpenRecallIndex(bg, filepath.Join(t.TempDir(), "index", "assistant-recall.sqlite"),
		store.RecallIndexOptions{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	f := &hybridFixture{index: NewIndex(db, slog.New(slog.NewTextHandler(io.Discard, nil))), db: db,
		now: time.Date(2026, 11, 11, 12, 0, 0, 0, time.UTC), records: map[string]Record{}}
	f.sync(t, append(baseRecords(), extra...)...)
	return f
}

func (f *hybridFixture) sync(t *testing.T, records ...Record) {
	t.Helper()
	f.records = map[string]Record{}
	for _, r := range records {
		f.records[r.Ref] = r
	}
	if _, applied, err := f.index.SyncRecords(bg, records, f.index.RemovalGeneration()); err != nil || !applied {
		t.Fatalf("sync: %v %v", applied, err)
	}
}

func (f *hybridFixture) options() SearchOptions { return DefaultSearchOptions(f.now) }

func (f *hybridFixture) search(t *testing.T, query string, embedder Embedder, options SearchOptions) []ChunkHit {
	t.Helper()
	var e Embedder
	if embedder != nil {
		e = embedder
	}
	hits, err := f.index.Search(bg, query, e, options)
	if err != nil {
		t.Fatal(err)
	}
	return hits
}

func (f *hybridFixture) content(hit ChunkHit) string { return f.records[hit.Ref].Content }

// keywordHitKeepsSimilarity：关键词命中得好、却没进向量候选的块，补上它真实的语义得分而不是当作 0。
func TestKeywordHitKeepsSimilarity(t *testing.T) {
	var extra []Record
	day := dayOf("2026-11-09")
	for i := 0; i < 5; i++ {
		extra = append(extra, Record{Ref: fmt.Sprintf("a:sync%d", i), File: "daily/2026-11-09.md", Heading: "时间线",
			Content: fmt.Sprintf("- 0%d:00–0%d:30 调试同步冲突第 %d 次", i, i, i), Day: day})
	}
	for i := 0; i < 40; i++ {
		extra = append(extra, Record{Ref: fmt.Sprintf("a:other%d", i), File: "daily/2026-11-09.md", Heading: "时间线",
			Content: fmt.Sprintf("- 1%d:%02d:00 整理第 %d 份文档", i%10, i, i), Day: day})
	}
	extra = append(extra, Record{Ref: "a:target", File: "daily/2026-11-09.md", Heading: "时间线",
		Content: "- 23:00–23:30 XK9 的同步服务器花钱续费，熬夜失眠", Day: day})
	f := newHybridFixture(t, extra...)
	embedder := newConcepts("fake:concepts")
	if _, err := f.index.EmbedPending(bg, embedder, 0, 0); err != nil {
		t.Fatal(err)
	}
	options := f.options()
	options.MaxResults = 10
	var target *ChunkHit
	for _, hit := range f.search(t, "同步 XK9", embedder, options) {
		if hit.Ref == "a:target" {
			target = &hit
		}
	}
	if target == nil {
		t.Fatal("the keyword hit was dropped")
	}
	if target.VectorScore == nil || target.KeywordScore == nil || target.Score < options.MinScore {
		t.Fatalf("target = %+v", target)
	}
}

// mmrUnchanged：增量更新相似度的 MMR 与每轮重算的参照实现选出完全相同的结果。
func TestDiversifyMatchesFullRecomputation(t *testing.T) {
	reference := func(items []Ranked, lambda float64, limit int) []int64 {
		high, low := math.Inf(-1), math.Inf(1)
		for _, item := range items {
			high, low = math.Max(high, item.Ranking), math.Min(low, item.Ranking)
		}
		span := high - low
		sets := make([]map[string]bool, len(items))
		for i, item := range items {
			sets[i] = termSet(item.Candidate.Terms)
		}
		var remaining []int
		for i := range items {
			remaining = append(remaining, i)
		}
		var selected []int
		for len(selected) < limit && len(remaining) > 0 {
			bestOffset, bestScore := 0, math.Inf(-1)
			for offset, index := range remaining {
				relevance := 1.0
				if span > 0 {
					relevance = (items[index].Ranking - low) / span
				}
				similarity := 0.0
				for _, s := range selected {
					similarity = math.Max(similarity, Jaccard(sets[index], sets[s]))
				}
				if score := lambda*relevance - (1-lambda)*similarity; score > bestScore {
					bestScore, bestOffset = score, offset
				}
			}
			selected = append(selected, remaining[bestOffset])
			remaining = append(remaining[:bestOffset], remaining[bestOffset+1:]...)
		}
		ids := make([]int64, len(selected))
		for i, s := range selected {
			ids[i] = items[s].Candidate.ID
		}
		return ids
	}
	random := rand.New(rand.NewSource(20261111))
	words := []string{"同步", "冲突", "论文", "跑步", "邮件", "lumen", "orbit", "会议", "显示", "旅馆"}
	for round := 0; round < 20; round++ {
		items := make([]Ranked, 60)
		for i := range items {
			var terms []string
			for j := 0; j < 4; j++ {
				terms = append(terms, words[random.Intn(len(words))])
			}
			r := random.Float64()
			items[i] = Ranked{Candidate: Candidate{ID: int64(i), Terms: strings.Join(terms, " "), Keyword: &r}, Score: r, Ranking: r}
		}
		var got []int64
		for _, item := range Diversify(append([]Ranked(nil), items...), 0.7, 50) {
			got = append(got, item.Candidate.ID)
		}
		if want := reference(items, 0.7, 50); fmt.Sprint(got) != fmt.Sprint(want) {
			t.Fatalf("round %d: %v != %v", round, got, want)
		}
	}
}

// keywordOnly：关键词检索回答自然语言的问题；措辞完全不同时无能为力。
func TestKeywordSearchAnswersAQuestion(t *testing.T) {
	f := newHybridFixture(t)
	hits := f.search(t, "我的论文投到哪里了？", nil, f.options())
	if len(hits) == 0 || hits[0].Ref != "m:paper" || hits[0].File != "work.md" {
		t.Fatalf("hits = %+v", hits)
	}
	for _, hit := range hits {
		if hit.VectorScore != nil || hit.KeywordScore == nil {
			t.Fatalf("keyword-only hit has the wrong legs: %+v", hit)
		}
	}
	if hits := f.search(t, "我最近锻炼了吗", nil, f.options()); len(hits) != 0 {
		t.Fatalf("paraphrase found something: %+v", hits)
	}
	if hits := f.search(t, "这是什么？", nil, f.options()); len(hits) != 0 {
		t.Fatalf("question words found something: %+v", hits)
	}
}

// hybrid：有向量时换了说法也找得到；两路都命中的排在只命中一路的前面；分区过滤对两路都生效。
func TestHybridSearch(t *testing.T) {
	f := newHybridFixture(t)
	embedder := newConcepts("fake:concepts")
	if n, err := f.index.EmbedPending(bg, embedder, 0, 0); err != nil || n != 7 {
		t.Fatalf("embedded %d %v", n, err)
	}
	if status, _ := f.index.EmbeddingStatus(bg, embedder.Identifier()); status != (EmbeddingStatus{Chunks: 7, Embedded: 7}) {
		t.Fatalf("status = %+v", status)
	}
	exercise := f.search(t, "我最近锻炼了吗", embedder, f.options())
	if len(exercise) == 0 || exercise[0].Ref != "m:run" || exercise[0].KeywordScore != nil || exercise[0].VectorScore == nil || *exercise[0].VectorScore <= 0.9 {
		t.Fatalf("exercise = %+v", exercise)
	}
	paper := f.search(t, "论文投到哪里了", embedder, f.options())
	if len(paper) == 0 || paper[0].Ref != "m:paper" || paper[0].KeywordScore == nil || paper[0].VectorScore == nil {
		t.Fatalf("paper = %+v", paper)
	}
	foundDaily := false
	for _, hit := range paper {
		if hit.Ref == "a:chi" {
			foundDaily = true
		}
		if hit.Score > paper[0].Score {
			t.Fatalf("a single-leg hit outranks the double hit: %+v", hit)
		}
	}
	if !foundDaily {
		t.Fatalf("the semantic-only daily hit is missing: %+v", paper)
	}
	restricted := f.options()
	restricted.Categories = NewCategorySet(Work, Daily)
	if hits := f.search(t, "我最近锻炼了吗", embedder, restricted); len(hits) != 0 {
		t.Fatalf("category filter ignored: %+v", hits)
	}
}

// fallback：向量模型不可用、失败、超时，或索引里还没有向量时，只用关键词。
func TestSearchFallsBackToKeywords(t *testing.T) {
	f := newHybridFixture(t)
	embedder := newConcepts("fake:concepts")
	if _, err := f.index.EmbedPending(bg, embedder, 0, 0); err != nil {
		t.Fatal(err)
	}
	embedder.available = false
	if hits := f.search(t, "我最近锻炼了吗", embedder, f.options()); len(hits) != 0 {
		t.Fatalf("unavailable embedder still used: %+v", hits)
	}
	if hits := f.search(t, "论文投到哪里了", embedder, f.options()); len(hits) == 0 || hits[0].VectorScore != nil {
		t.Fatalf("unavailable: %+v", hits)
	}
	embedder.available = true
	embedder.fails = true
	if hits := f.search(t, "论文投到哪里了", embedder, f.options()); len(hits) == 0 || hits[0].Ref != "m:paper" {
		t.Fatalf("failing: %+v", hits)
	}
	embedder.fails = false
	embedder.delay = 5 * time.Second
	options := f.options()
	options.EmbeddingTimeout = 100 * time.Millisecond
	started := time.Now()
	hits := f.search(t, "论文投到哪里了", embedder, options)
	if len(hits) == 0 || hits[0].VectorScore != nil || time.Since(started) >= 2*time.Second {
		t.Fatalf("timeout: %+v after %v", hits, time.Since(started))
	}
	// 索引里还没有向量（刚下载模型）。
	fresh := newHybridFixture(t)
	embedder.delay = 0
	if hits := fresh.search(t, "论文投到哪里了", embedder, fresh.options()); len(hits) == 0 || hits[0].VectorScore != nil {
		t.Fatalf("no vectors yet: %+v", hits)
	}
}

// embeddingCache：每份内容只算一次向量；改动只重算变了的，删除后清理，换模型全部重算。
// Swift 最后一步"从 Markdown 全量重建后向量按内容哈希接上"是 Markdown 来源专有的，不移植。
func TestEmbeddingCache(t *testing.T) {
	f := newHybridFixture(t)
	embedder := newConcepts("fake:concepts")
	if _, err := f.index.EmbedPending(bg, embedder, 0, 0); err != nil {
		t.Fatal(err)
	}
	if len(embedder.embedded()) != 7 {
		t.Fatalf("embedded %d", len(embedder.embedded()))
	}
	if n, _ := f.index.EmbedPending(bg, embedder, 0, 0); n != 0 {
		t.Fatalf("re-embedded %d", n)
	}
	records := append(baseRecords(), Record{Ref: "m:hike", File: "health.md", Heading: "运动", Content: "- 周末去爬山"})
	f.sync(t, records...)
	if n, _ := f.index.EmbedPending(bg, embedder, 0, 0); n != 1 {
		t.Fatalf("embedded %d after adding one", n)
	}
	if passages := embedder.embedded(); passages[len(passages)-1] != "运动\n- 周末去爬山" {
		t.Fatalf("last passage = %q", passages[len(passages)-1])
	}
	// 删掉财务的记录：它的块和向量都清掉。
	var kept []Record
	for _, r := range records {
		if r.File != "finance.md" {
			kept = append(kept, r)
		}
	}
	f.sync(t, kept...)
	if _, err := f.index.EmbedPending(bg, embedder, 0, 0); err != nil {
		t.Fatal(err)
	}
	if status, _ := f.index.EmbeddingStatus(bg, embedder.Identifier()); status != (EmbeddingStatus{Chunks: 7, Embedded: 7}) {
		t.Fatalf("status = %+v", status)
	}
	other := newConcepts("fake:other")
	if status, _ := f.index.EmbeddingStatus(bg, other.Identifier()); status.Embedded != 0 {
		t.Fatalf("other model status = %+v", status)
	}
	if n, _ := f.index.EmbedPending(bg, other, 0, 0); n != 7 {
		t.Fatalf("other model embedded %d", n)
	}
	if status, _ := f.index.EmbeddingStatus(bg, embedder.Identifier()); status.Embedded != 0 {
		t.Fatalf("old model vectors kept: %+v", status)
	}
}

// diversityAndRecency：几乎相同的时间线条目被分散开；同分的内容里近的日子排前面，旧的不被排除。
func TestDiversityAndRecency(t *testing.T) {
	var extra []Record
	for _, day := range []string{"2026-09-01", "2026-11-08", "2026-11-09"} {
		for i, slot := range []string{"09:00–10:00", "10:00–11:00"} {
			extra = append(extra, Record{Ref: fmt.Sprintf("a:%s-%d", day, i), File: "daily/" + day + ".md", Heading: "时间线",
				Content: "- " + slot + " 调试 Lumen 的同步冲突", Day: dayOf(day)})
		}
	}
	f := newHybridFixture(t, extra...)
	options := f.options()
	options.MaxResults = 3
	hits := f.search(t, "Lumen 同步冲突", nil, options)
	if len(hits) == 0 || hits[0].Day == nil || hits[0].Day.Format("2006-01-02") != "2026-11-09" {
		t.Fatalf("hits = %+v", hits)
	}
	all := f.options()
	all.MaxResults = 10
	found := false
	for _, hit := range f.search(t, "Lumen 同步冲突", nil, all) {
		if hit.Day != nil && hit.Day.Format("2006-01-02") == "2026-09-01" {
			found = true
		}
	}
	if !found {
		t.Fatal("the old day was excluded")
	}
	if d := Decay(dayOf("2026-09-01"), options); d < options.DecayFloor {
		t.Fatalf("decay = %v", d)
	}
	if d := Decay(nil, options); d != 1 {
		t.Fatalf("decay without a day = %v", d)
	}
}

// MemorySearchTextTests.bm25：与 OpenClaw 的 bm25RankToScore 相同的折算。
func TestScoreBM25(t *testing.T) {
	if ScoreBM25(-3) != 0.75 || ScoreBM25(0) != 1 || ScoreBM25(math.Inf(1)) != 0.001 || !(ScoreBM25(-9) > ScoreBM25(-1)) {
		t.Fatalf("%v %v %v", ScoreBM25(-3), ScoreBM25(0), ScoreBM25(math.Inf(1)))
	}
}

// MARK: InferenceEmbedder

type fakeEmbedClient struct {
	endpoint   *inference.Endpoint
	identifier string
	calls      []inference.EmbedCall
}

func (c *fakeEmbedClient) Embed(_ context.Context, texts []string, kind inference.EmbedKind, model string) (inference.EmbedResponse, error) {
	m := model
	c.calls = append(c.calls, inference.EmbedCall{Model: &m, Texts: append([]string(nil), texts...), Kind: kind})
	vectors := make([][]float32, len(texts))
	for i := range vectors {
		vectors[i] = []float32{1, 0}
	}
	return inference.EmbedResponse{Identifier: c.identifier, Vectors: vectors}, nil
}

type fakeEndpointClient struct {
	*fakeEmbedClient
}

func (c fakeEndpointClient) Endpoint() inference.Endpoint { return *c.endpoint }

func TestInferenceEmbedder(t *testing.T) {
	client := &fakeEmbedClient{identifier: "mlx:Qwen3-Embedding-0.6B-4bit-DWQ"}
	embedder := NewInferenceEmbedder(client, "", nil)
	if embedder.Identifier() != "mlx:Qwen3-Embedding-0.6B-4bit-DWQ" || !embedder.IsAvailable() || embedder.SendsDataOffDevice() {
		t.Fatalf("defaults: %s %v %v", embedder.Identifier(), embedder.IsAvailable(), embedder.SendsDataOffDevice())
	}
	if low, high := embedder.SimilarityRange(); low != 0.30 || high != 0.62 {
		t.Fatalf("range = %v…%v", low, high)
	}
	if vectors, err := embedder.Embed(bg, nil, EmbedQuery); err != nil || vectors != nil || len(client.calls) != 0 {
		t.Fatalf("empty input called the service: %v %v", vectors, err)
	}
	if _, err := embedder.Embed(bg, []string{"a"}, EmbedQuery); err != nil {
		t.Fatal(err)
	}
	if _, err := embedder.Embed(bg, []string{"b"}, EmbedPassage); err != nil {
		t.Fatal(err)
	}
	if client.calls[0].Kind != inference.EmbedQuery || client.calls[1].Kind != inference.EmbedPassage || *client.calls[0].Model != DefaultEmbeddingModelTag {
		t.Fatalf("calls = %+v", client.calls)
	}
	// 服务用别的模型算的向量不能与库里的比较。
	client.identifier = "mlx:other"
	if _, err := embedder.Embed(bg, []string{"a"}, EmbedQuery); !errors.Is(err, ErrEmbeddingModelMismatch) {
		t.Fatalf("mismatch = %v", err)
	}
	if NewInferenceEmbedder(client, "org/custom-embed", func() bool { return false }).Identifier() != "mlx:custom-embed" {
		t.Fatal("identifier is not derived from the tag")
	}
}

// 推理服务不在本机时，段落过外发闸门的数据段检查，问题只做凭据替换；在本机时原样发送。
func TestInferenceEmbedderScreensTextLeavingTheDevice(t *testing.T) {
	const key = "sk-ant-api03-abcdefghijklmnopqrstuv"
	passage := "周五的会议改到三点\n密码：hunter2\n记得带电脑 " + key
	question := "帮我找 " + key + " 相关的记录"

	remote := inference.TCP("10.0.0.5", 8080)
	client := fakeEndpointClient{&fakeEmbedClient{identifier: "mlx:Qwen3-Embedding-0.6B-4bit-DWQ", endpoint: &remote}}
	embedder := NewInferenceEmbedder(client, "", nil)
	if !embedder.SendsDataOffDevice() {
		t.Fatal("a remote service is reported on-device")
	}
	if _, err := embedder.Embed(bg, []string{passage}, EmbedPassage); err != nil {
		t.Fatal(err)
	}
	if _, err := embedder.Embed(bg, []string{question}, EmbedQuery); err != nil {
		t.Fatal(err)
	}
	sent := client.calls[0].Texts[0]
	if strings.Contains(sent, "hunter2") || strings.Contains(sent, key) || !strings.Contains(sent, llm.WithheldLine) || !strings.Contains(sent, "周五的会议改到三点") {
		t.Fatalf("passage sent off-device = %q", sent)
	}
	if q := client.calls[1].Texts[0]; strings.Contains(q, key) || strings.Contains(q, llm.WithheldLine) || !strings.Contains(q, "帮我找") {
		t.Fatalf("question sent off-device = %q", q)
	}

	local := inference.UnixSocket("/tmp/amai-inference.sock")
	onDevice := fakeEndpointClient{&fakeEmbedClient{identifier: "mlx:Qwen3-Embedding-0.6B-4bit-DWQ", endpoint: &local}}
	embedder = NewInferenceEmbedder(onDevice, "", nil)
	if embedder.SendsDataOffDevice() {
		t.Fatal("a unix socket is reported off-device")
	}
	_, _ = embedder.Embed(bg, []string{passage}, EmbedPassage)
	if onDevice.calls[0].Texts[0] != passage {
		t.Fatalf("on-device text changed: %q", onDevice.calls[0].Texts[0])
	}
}
