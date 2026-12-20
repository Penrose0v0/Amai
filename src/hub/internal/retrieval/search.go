package retrieval

import (
	"context"
	"encoding/binary"
	"math"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 浮点运算与 Swift 逐位一致：Go 在 arm64 上会把 x*y + z 融合成一条 FMA（只舍入一次），Swift 不会。
// 乘积外面的 float64(...) 是显式的舍入，阻止融合（Go 语言规范的"Floating-point operators"一节）。
// testdata/spec/assistant/hybrid.jsonl 的比较测试钉住这一点。向量的点积除外：Swift 用 vDSP_dotpr，累加的顺序与精度本来就不同。

// MaxSearchLimit 对应 MemoryAPI.maxSearchLimit：一次检索最多取多少条。
const MaxSearchLimit = 50

// ChunkHit 是混合检索的一条结果。对应 MemoryChunkHit，但**不带正文与标题**：索引里的文字是缓存，
// 其中有助手主体读不到的未分类候选；调用方按 Ref 回主数据库、以访问主体重新读取。
type ChunkHit struct {
	ID int64
	// Ref 是记录的标识（MemoryRef / ActivityRef）。
	Ref  string
	File string
	// Day 是活动所在的日期（当天 00:00）；长期记忆为 nil。
	Day *time.Time
	// Score 是融合后的相关度（0…1），不含时间衰减。
	Score float64
	// VectorScore 是语义相似度（按模型的有效区间换算到 0…1）；没有向量时为 nil。
	VectorScore *float64
	// KeywordScore 是关键词得分（0…1）；关键词没有命中时为 nil。
	KeywordScore *float64
}

// SearchOptions 是混合检索的参数。对应 MemorySearchOptions；默认值见 DefaultSearchOptions。
type SearchOptions struct {
	MaxResults          int
	MinScore            float64
	VectorWeight        float64
	TextWeight          float64
	CandidateMultiplier int
	MMRLambda           float64
	HalfLifeDays        float64
	// DecayFloor 是时间衰减的下限：只让新旧影响排序，不让旧内容彻底沉底。
	DecayFloor float64
	// VectorMinZ：向量命中至少要比索引的平均相似度高出多少个标准差。
	VectorMinZ float64
	// Categories 为 nil 时不限分区；非 nil 时只在其中的分区里找（空集没有结果）。
	Categories CategorySet
	// DayFrom、DayTo 都不为 nil 时只要这几天（含两端）的活动，长期记忆不参与。
	DayFrom *time.Time
	DayTo   *time.Time
	// EmbeddingTimeout 是等待问题向量的最长时间：超过就只用关键词（向量模型可能正在加载，或在给后台任务让路）。
	EmbeddingTimeout time.Duration
	Now              time.Time
}

// DefaultSearchOptions 的取值与 Swift 的 MemorySearchOptions 相同（出自 OpenClaw 的 memory search）：
// 向量 0.7 / 关键词 0.3 加权求和、每路取 4 倍候选、最多 6 条、MMR λ=0.7、时间衰减半衰期 30 天、下限 0.6、
// 最低分 0.30、向量门槛 1.5 个标准差、问题向量最多等 2 秒。
func DefaultSearchOptions(now time.Time) SearchOptions {
	return SearchOptions{
		MaxResults: 6, MinScore: 0.30, VectorWeight: 0.7, TextWeight: 0.3, CandidateMultiplier: 4,
		MMRLambda: 0.7, HalfLifeDays: 30, DecayFloor: 0.6, VectorMinZ: 1.5,
		EmbeddingTimeout: 2 * time.Second, Now: now,
	}
}

func (o SearchOptions) filter() store.RecallFilter {
	filter := store.RecallFilter{DayFrom: o.DayFrom, DayTo: o.DayTo}
	if o.Categories != nil {
		filter.Restricted = true
		for _, category := range AllCategories {
			if !o.Categories[category] {
				continue
			}
			if file, ok := category.File(); ok {
				filter.Files = append(filter.Files, file)
			} else {
				filter.FilePrefixes = append(filter.FilePrefixes, DailyDirectory+"/")
			}
		}
	}
	return filter
}

// Candidate 是进入融合的一个候选块。对应 MemoryIndex.Candidate（只留打分用到的字段）。
type Candidate struct {
	ID int64
	// Terms 是空格分隔的检索词（MMR 用它算相似度）。
	Terms string
	Day   *time.Time
	// Keyword、Vector 为 nil 表示那一路没有命中。
	Keyword *float64
	Vector  *float64
}

// Ranked 是打过分的候选：Score 是衰减前的得分，Ranking 是衰减后的排序值。
type Ranked struct {
	Candidate Candidate
	Score     float64
	Ranking   float64
}

// Search 是关键词（BM25）与向量两路检索，加权融合，再做时间衰减与去重（MMR）。对应 MemoryIndex.search。
//
//   - 没有向量模型、模型不可用、问题向量超时或索引里还没有向量时，只用关键词；
//   - 关键词一条都没命中而向量可用时，只用向量。
func (x *Index) Search(ctx context.Context, query string, embedder Embedder, options SearchOptions) ([]ChunkHit, error) {
	q := trimWhitespace(query)
	if q == "" || options.MaxResults <= 0 {
		return nil, nil
	}
	limit := max(24, options.MaxResults*options.CandidateMultiplier)
	filter := options.filter()

	rows := map[int64]store.RecallChunk{}
	merged := map[int64]*Candidate{}
	terms := textrules.QueryTerms(q)
	keywordHits, err := x.keywordCandidates(ctx, terms, filter, limit)
	if err != nil {
		return nil, err
	}
	for _, hit := range keywordHits {
		rows[hit.chunk.ID] = hit.chunk
		score := hit.score
		merged[hit.chunk.ID] = &Candidate{ID: hit.chunk.ID, Terms: hit.chunk.Terms, Day: hit.chunk.Day, Keyword: &score}
	}

	vectorUsed := false
	if embedder != nil && embedder.IsAvailable() {
		if vector := queryVector(ctx, q, embedder, options.EmbeddingTimeout); vector != nil {
			hits, similarities, err := x.vectorCandidates(ctx, vector, embedder, options, filter, limit)
			if err != nil {
				return nil, err
			}
			vectorUsed = len(hits) > 0
			for _, hit := range hits {
				similarity := hit.score
				if candidate, ok := merged[hit.chunk.ID]; ok {
					candidate.Vector = &similarity
				} else {
					rows[hit.chunk.ID] = hit.chunk
					merged[hit.chunk.ID] = &Candidate{ID: hit.chunk.ID, Terms: hit.chunk.Terms, Day: hit.chunk.Day, Vector: &similarity}
				}
			}
			// 关键词命中、却没进向量候选的块：补上它真实的语义得分，而不是当作 0。
			// 否则它的融合得分最多只有 TextWeight（0.3），过不了最低分，关键词命中得再好也会被丢掉。
			if vectorUsed {
				for id, candidate := range merged {
					if candidate.Vector == nil {
						if similarity, ok := similarities[id]; ok {
							candidate.Vector = &similarity
						}
					}
				}
			}
		}
	}
	if len(merged) == 0 {
		return nil, nil
	}
	candidates := make([]Candidate, 0, len(merged))
	for _, candidate := range merged {
		candidates = append(candidates, *candidate)
	}
	selected := Select(candidates, vectorUsed, options)
	hits := make([]ChunkHit, len(selected))
	for i, item := range selected {
		row := rows[item.Candidate.ID]
		hits[i] = ChunkHit{
			ID: row.ID, Ref: row.Ref, File: row.File, Day: row.Day, Score: item.Score,
			VectorScore: item.Candidate.Vector, KeywordScore: item.Candidate.Keyword,
		}
	}
	return hits, nil
}

// Select 是检索的后半段，纯函数：融合两路得分、按门槛筛选、时间衰减、排序、MMR 去重，给出最终的条目与顺序。
// 对应 MemoryIndex.search 里从"融合"到 diversify 的部分。candidates 的顺序不影响结果。
func Select(candidates []Candidate, vectorUsed bool, options SearchOptions) []Ranked {
	// 融合（OpenClaw hybrid.ts）：关键词得分先按"相对最强命中"折算，并且不超过最好的向量得分，
	// 避免一个只是碰巧含有几个常见词的块压过语义上真正相关的块。
	bestVector, strongest := 0.0, 0.0
	for _, candidate := range candidates {
		if candidate.Vector != nil {
			bestVector = math.Max(bestVector, *candidate.Vector)
		}
		if candidate.Keyword != nil {
			strongest = math.Max(strongest, relevance(*candidate.Keyword))
		}
	}
	scored := make([]Ranked, 0, len(candidates))
	best := 0.0
	for _, candidate := range candidates {
		keyword := 0.0
		if candidate.Keyword != nil {
			keyword = *candidate.Keyword
		}
		score := keyword
		if vectorUsed {
			if keyword > 0 && strongest > 0 {
				share := 1.0
				if keyword < 1 {
					share = relevance(keyword) / strongest
				}
				keyword = math.Min(keyword, share*bestVector)
			}
			vector := 0.0
			if candidate.Vector != nil {
				vector = *candidate.Vector
			}
			score = float64(options.VectorWeight*vector) + float64(options.TextWeight*keyword)
		}
		scored = append(scored, Ranked{Candidate: candidate, Score: score})
		best = math.Max(best, score)
	}
	// 门槛按衰减前的得分判断：时间只影响先后，不把旧内容排除在外。
	// 只有关键词时，再去掉远弱于最佳命中的结果（OR 查询会带回只沾到一个常见词的块）。
	kept := scored[:0]
	for _, item := range scored {
		if item.Score >= options.MinScore && (vectorUsed || item.Score >= best*0.6) {
			item.Ranking = item.Score * Decay(item.Candidate.Day, options)
			kept = append(kept, item)
		}
	}
	if len(kept) == 0 {
		return nil
	}
	sort.Slice(kept, func(i, j int) bool {
		if kept[i].Ranking != kept[j].Ranking {
			return kept[i].Ranking > kept[j].Ranking
		}
		return kept[i].Candidate.ID > kept[j].Candidate.ID
	})
	return Diversify(kept, options.MMRLambda, options.MaxResults)
}

func relevance(score float64) float64 {
	if score >= 1 {
		return math.Inf(1)
	}
	return score / (1 - score)
}

// MARK: 两路候选

type scoredChunk struct {
	chunk store.RecallChunk
	score float64
}

// keywordCandidates 是关键词一路：各检索词之间是"或"，由 BM25 排序（少见的词权重高）。
// 得分 = BM25 折算到 0…1，再按"问题里的词命中了多少"加成（OpenClaw 的 lexical boost）。
func (x *Index) keywordCandidates(ctx context.Context, terms []string, filter store.RecallFilter, limit int) ([]scoredChunk, error) {
	if len(terms) == 0 {
		return nil, nil
	}
	quoted := make([]string, len(terms))
	for i, term := range terms {
		quoted[i] = `"` + strings.ReplaceAll(term, `"`, "") + `"`
	}
	hits, err := x.db.KeywordHits(ctx, strings.Join(quoted, " OR "), filter, limit)
	if err != nil {
		return nil, err
	}
	out := make([]scoredChunk, len(hits))
	for i, hit := range hits {
		out[i] = scoredChunk{chunk: hit.Chunk, score: KeywordScore(hit.Rank, terms, hit.Chunk.Terms, hit.Chunk.Heading)}
	}
	return out, nil
}

// KeywordScore 是关键词一路的得分。queryTerms 是问题的检索词，chunkTerms 是块的检索词（空格分隔），heading 是块的标题。
func KeywordScore(bm25Rank float64, queryTerms []string, chunkTerms, heading string) float64 {
	present := termSet(chunkTerms)
	headingTerms := map[string]bool{}
	for _, term := range textrules.IndexTerms(heading) {
		headingTerms[term] = true
	}
	covered, inHeading := 0, false
	for _, term := range queryTerms {
		if present[term] {
			covered++
		}
		if headingTerms[term] {
			inHeading = true
		}
	}
	boost := float64(float64(covered) / float64(len(queryTerms)) * 0.45)
	if inHeading {
		boost += 0.18
	}
	return (ScoreBM25(bm25Rank) + boost) / (1 + boost)
}

// vectorCandidates 是向量一路：把（过滤后的）全部向量读出来逐个算点积。个人记忆是几千块的量级，
// 暴力扫描在毫秒级，不值得为此引入向量索引扩展。
// 返回进入候选的块（通过 Calibrate 的门槛），以及所有块换算后的语义得分（不做门槛，供关键词候选补分）。
func (x *Index) vectorCandidates(
	ctx context.Context, query []float32, embedder Embedder, options SearchOptions, filter store.RecallFilter, limit int,
) ([]scoredChunk, map[int64]float64, error) {
	var scored []Cosine
	err := x.db.EachVector(ctx, embedder.Identifier(), filter, func(id int64, data []byte) {
		// 维度对不上的向量（换过模型、维度变了）不参与比较。
		if len(data) != len(query)*4 {
			return
		}
		var dot float32
		for i, q := range query {
			dot += q * math.Float32frombits(binary.LittleEndian.Uint32(data[4*i:]))
		}
		scored = append(scored, Cosine{ID: id, Value: float64(dot)})
	})
	if err != nil {
		return nil, nil, err
	}
	low, high := embedder.SimilarityRange()
	similarities := make(map[int64]float64, len(scored))
	for _, item := range scored {
		if _, ok := similarities[item.ID]; !ok {
			similarities[item.ID] = Linear(item.Value, low, high)
		}
	}
	top := Calibrate(scored, low, high, options.VectorMinZ)
	sort.SliceStable(top, func(i, j int) bool { return top[i].Value > top[j].Value })
	if len(top) > limit {
		top = top[:limit]
	}
	if len(top) == 0 {
		return nil, similarities, nil
	}
	ids := make([]int64, len(top))
	byID := make(map[int64]float64, len(top))
	for i, item := range top {
		ids[i] = item.ID
		byID[item.ID] = item.Value
	}
	chunks, err := x.db.Chunks(ctx, ids)
	if err != nil {
		return nil, nil, err
	}
	hits := make([]scoredChunk, len(chunks))
	for i, chunk := range chunks {
		hits[i] = scoredChunk{chunk: chunk, score: byID[chunk.ID]}
	}
	return hits, similarities, nil
}

// queryVector 计算问题的向量，最多等 timeout；失败或超时返回 nil（只用关键词）。
func queryVector(ctx context.Context, query string, embedder Embedder, timeout time.Duration) []float32 {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	result := make(chan []float32, 1)
	go func() {
		vectors, err := embedder.Embed(ctx, []string{query}, EmbedQuery)
		if err != nil || len(vectors) == 0 {
			result <- nil
			return
		}
		result <- vectors[0]
	}()
	select {
	case vector := <-result:
		return vector
	case <-ctx.Done():
		return nil
	}
}

// MARK: 打分

// Cosine 是一个块与问题的余弦相似度（Calibrate 之后是换算过的语义得分）。
type Cosine struct {
	ID    int64
	Value float64
}

// Calibrate 把余弦相似度换算成 0…1 的语义得分：按模型给出的有效区间线性换算。对应 MemoryIndex.calibrate。
//
// 另外要求这个块在本次查询里明显高于索引的平均水平（minZ 个标准差）：
// 有些问题（很短、很泛）与所有内容的相似度都偏高，光看绝对值会把一批不相干的块放进来。
// 块太少（不到 30）时分布不可靠，不做这项检查。
func Calibrate(scored []Cosine, low, high float32, minZ float64) []Cosine {
	if len(scored) == 0 {
		return nil
	}
	sum := 0.0
	for _, item := range scored {
		sum += item.Value
	}
	mean := sum / float64(len(scored))
	squares := 0.0
	for _, item := range scored {
		squares += float64((item.Value - mean) * (item.Value - mean))
	}
	deviation := math.Max(math.Sqrt(squares/float64(len(scored))), 0.01)
	var out []Cosine
	for _, item := range scored {
		if len(scored) >= 30 && (item.Value-mean)/deviation < minZ {
			continue
		}
		if score := Linear(item.Value, low, high); score > 0 {
			out = append(out, Cosine{ID: item.ID, Value: score})
		}
	}
	return out
}

// Linear 把余弦相似度按模型的有效区间线性换算到 0…1。对应 MemoryIndex.linear。
func Linear(cosine float64, low, high float32) float64 {
	l, h := float64(low), float64(high)
	return math.Min(1, math.Max(0, (cosine-l)/math.Max(h-l, 0.01)))
}

// ScoreBM25 折算 FTS5 的 bm25()（越小越相关）。折算方式与 OpenClaw 的 bm25RankToScore 相同。对应 MemoryIndex.score(bm25:)。
func ScoreBM25(rank float64) float64 {
	if math.IsInf(rank, 0) || math.IsNaN(rank) {
		return 1.0 / 1000
	}
	if rank < 0 {
		return -rank / (1 - rank)
	}
	return 1 / (1 + rank)
}

// Decay 是时间衰减：只作用于有日期的内容（daily）；长期记忆不衰减。对应 MemoryIndex.decay。
func Decay(day *time.Time, options SearchOptions) float64 {
	if day == nil || options.HalfLifeDays <= 0 {
		return 1
	}
	age := math.Max(0, options.Now.Sub(*day).Seconds()/86_400)
	decay := math.Exp(-math.Ln2 / options.HalfLifeDays * age)
	return options.DecayFloor + float64((1-options.DecayFloor)*decay)
}

// Diversify 是 MMR：每次选"相关度高、且与已选结果不重复"的一条。相似度用词集合的 Jaccard（与 OpenClaw 相同），
// 不需要向量，纯关键词模式下也能去重——时间线里相邻片段常常讲的是同一件事。对应 MemoryIndex.diversify。
func Diversify(items []Ranked, lambda float64, limit int) []Ranked {
	if len(items) <= 1 {
		return items[:min(len(items), max(limit, 0))]
	}
	high, low := items[0].Ranking, items[0].Ranking
	for _, item := range items {
		high = math.Max(high, item.Ranking)
		low = math.Min(low, item.Ranking)
	}
	span := high - low
	sets := make([]map[string]bool, len(items))
	for i, item := range items {
		sets[i] = termSet(item.Candidate.Terms)
	}
	remaining := make([]int, len(items))
	for i := range remaining {
		remaining[i] = i
	}
	// 每个候选与已选结果的最大相似度，只在新选中一条时更新。
	closest := make([]float64, len(items))
	var selected []Ranked
	for len(selected) < limit && len(remaining) > 0 {
		bestOffset, bestScore := 0, math.Inf(-1)
		for offset, index := range remaining {
			rel := 1.0
			if span > 0 {
				rel = (items[index].Ranking - low) / span
			}
			if score := float64(lambda*rel) - float64((1-lambda)*closest[index]); score > bestScore {
				bestScore, bestOffset = score, offset
			}
		}
		chosen := remaining[bestOffset]
		remaining = append(remaining[:bestOffset], remaining[bestOffset+1:]...)
		selected = append(selected, items[chosen])
		for _, index := range remaining {
			closest[index] = math.Max(closest[index], Jaccard(sets[index], sets[chosen]))
		}
	}
	return selected
}

// Jaccard 是两个词集合的相似度。对应 SearchTerms.jaccard。
func Jaccard(a, b map[string]bool) float64 {
	if len(a) == 0 && len(b) == 0 {
		return 1
	}
	shared := 0
	for term := range a {
		if b[term] {
			shared++
		}
	}
	union := len(a) + len(b) - shared
	if union == 0 {
		return 0
	}
	return float64(shared) / float64(union)
}

func termSet(terms string) map[string]bool {
	set := map[string]bool{}
	for _, term := range strings.Split(terms, " ") {
		if term != "" {
			set[term] = true
		}
	}
	return set
}

// trimWhitespace 对应 trimmingCharacters(in: .whitespacesAndNewlines)：
// 该字符集是 Unicode 的 Z 类加 U+0009–U+000D、U+0085 与 U+200B（Swift 实测，见 internal/toolloop 的 trimRanges）。
func trimWhitespace(s string) string {
	return strings.TrimFunc(s, func(r rune) bool {
		return unicode.Is(unicode.Z, r) || (r >= 0x09 && r <= 0x0D) || r == 0x85 || r == 0x200B
	})
}
