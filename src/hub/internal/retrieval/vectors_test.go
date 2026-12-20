package retrieval

import (
	"bufio"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"testing"
	"time"
)

// 混合检索的纯函数与 Swift 的逐值比较：testdata/spec/assistant/hybrid.jsonl（原由 testdata/spec/assistant/gen 从 MemoryHybridSearch.swift 生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。
// 浮点数在向量里是 IEEE 754 的位模式。除时间衰减（exp/log 的实现不同，允许 1e-12 的相对误差）外一律逐位相等。

func refSpecPath(t *testing.T, name string) string {
	t.Helper()
	_, file, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(file), "..", "..", "testdata", "spec", "assistant", name)
}

func refLines(t *testing.T, name string) []map[string]json.RawMessage {
	t.Helper()
	f, err := os.Open(refSpecPath(t, name))
	if err != nil {
		t.Fatalf("open %s: %v", name, err)
	}
	defer f.Close()
	var out []map[string]json.RawMessage
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 64<<20), 64<<20)
	for scanner.Scan() {
		var line map[string]json.RawMessage
		if err := json.Unmarshal(scanner.Bytes(), &line); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		out = append(out, line)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	if len(out) == 0 {
		t.Fatalf("%s is empty", name)
	}
	return out
}

func refFloat(t *testing.T, raw json.RawMessage) float64 {
	t.Helper()
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		t.Fatalf("float bits: %v (%s)", err, raw)
	}
	b, err := strconv.ParseUint(s, 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	return math.Float64frombits(b)
}

func refFloatPtr(t *testing.T, raw json.RawMessage) *float64 {
	if string(raw) == "null" {
		return nil
	}
	v := refFloat(t, raw)
	return &v
}

func refFloat32(t *testing.T, raw json.RawMessage) float32 {
	t.Helper()
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		t.Fatal(err)
	}
	b, err := strconv.ParseUint(s, 10, 32)
	if err != nil {
		t.Fatal(err)
	}
	return math.Float32frombits(uint32(b))
}

func refDecode[T any](t *testing.T, raw json.RawMessage) T {
	t.Helper()
	var v T
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("decode %s: %v", raw, err)
	}
	return v
}

func refTime(seconds float64) time.Time {
	whole, frac := math.Modf(seconds)
	return time.Unix(int64(whole), int64(math.Round(frac*1e9))).UTC()
}

func refTimePtr(t *testing.T, raw json.RawMessage) *time.Time {
	if string(raw) == "null" {
		return nil
	}
	v := refTime(refDecode[float64](t, raw))
	return &v
}

func refSame(a, b float64) bool {
	return math.Float64bits(a) == math.Float64bits(b) || (math.IsNaN(a) && math.IsNaN(b))
}

func TestHybridMatchesSwiftReference(t *testing.T) {
	counts := map[string]int{}
	for index, line := range refLines(t, "hybrid.jsonl") {
		kind := refDecode[string](t, line["kind"])
		counts[kind]++
		switch kind {
		case "select":
			var candidates []Candidate
			for _, raw := range refDecode[[]map[string]json.RawMessage](t, line["candidates"]) {
				candidates = append(candidates, Candidate{
					ID: refDecode[int64](t, raw["id"]), Terms: refDecode[string](t, raw["terms"]), Day: refTimePtr(t, raw["day"]),
					Keyword: refFloatPtr(t, raw["keyword"]), Vector: refFloatPtr(t, raw["vector"]),
				})
			}
			options := DefaultSearchOptions(refTime(refDecode[float64](t, line["now"])))
			options.MaxResults = refDecode[int](t, line["maxResults"])
			options.MMRLambda = refFloat(t, line["mmrLambda"])
			got := Select(candidates, refDecode[bool](t, line["vectorUsed"]), options)
			want := refDecode[[]map[string]json.RawMessage](t, line["selected"])
			if len(got) != len(want) {
				t.Fatalf("line %d select: %d results, want %d", index, len(got), len(want))
			}
			for i, w := range want {
				if got[i].Candidate.ID != refDecode[int64](t, w["id"]) || !refSame(got[i].Score, refFloat(t, w["score"])) {
					t.Fatalf("line %d select[%d]: got id %d score %v, want %s", index, i, got[i].Candidate.ID, got[i].Score, w["id"])
				}
				// 排序值含时间衰减：允许 exp/log 的末位差异。
				if r := refFloat(t, w["ranking"]); math.Abs(got[i].Ranking-r) > 1e-12*math.Max(1, math.Abs(r)) {
					t.Fatalf("line %d select[%d]: ranking %v, want %v", index, i, got[i].Ranking, r)
				}
			}
		case "keywordScore":
			got := KeywordScore(refFloat(t, line["rank"]), refDecode[[]string](t, line["terms"]),
				refDecode[string](t, line["chunkTerms"]), refDecode[string](t, line["heading"]))
			if want := refFloat(t, line["score"]); !refSame(got, want) {
				t.Fatalf("line %d keywordScore: %v, want %v", index, got, want)
			}
		case "calibrate":
			var scored []Cosine
			for _, raw := range refDecode[[]map[string]json.RawMessage](t, line["scored"]) {
				scored = append(scored, Cosine{ID: refDecode[int64](t, raw["id"]), Value: refFloat(t, raw["cosine"])})
			}
			got := Calibrate(scored, refFloat32(t, line["low"]), refFloat32(t, line["high"]), refFloat(t, line["minZ"]))
			want := refDecode[[]map[string]json.RawMessage](t, line["result"])
			if len(got) != len(want) {
				t.Fatalf("line %d calibrate: %d results, want %d", index, len(got), len(want))
			}
			for i, w := range want {
				if got[i].ID != refDecode[int64](t, w["id"]) || !refSame(got[i].Value, refFloat(t, w["score"])) {
					t.Fatalf("line %d calibrate[%d]: %+v, want %s", index, i, got[i], w["id"])
				}
			}
		case "decay":
			options := DefaultSearchOptions(refTime(refDecode[float64](t, line["now"])))
			options.HalfLifeDays = refFloat(t, line["halfLifeDays"])
			got := Decay(refTimePtr(t, line["day"]), options)
			// 日期在向量里是十进制的秒数（可能带小数），exp 的实现也不同：允许极小的相对误差。
			if want := refFloat(t, line["value"]); math.Abs(got-want) > 1e-9 {
				t.Fatalf("line %d decay: %v, want %v", index, got, want)
			}
		case "bm25":
			if got, want := ScoreBM25(refFloat(t, line["rank"])), refFloat(t, line["value"]); !refSame(got, want) {
				t.Fatalf("line %d bm25: %v, want %v", index, got, want)
			}
		case "linear":
			got := Linear(refFloat(t, line["cosine"]), refFloat32(t, line["low"]), refFloat32(t, line["high"]))
			if want := refFloat(t, line["value"]); !refSame(got, want) {
				t.Fatalf("line %d linear: %v, want %v", index, got, want)
			}
		case "diversify":
			var items []Ranked
			for _, raw := range refDecode[[]map[string]json.RawMessage](t, line["items"]) {
				r := refFloat(t, raw["ranking"])
				items = append(items, Ranked{Candidate: Candidate{ID: refDecode[int64](t, raw["id"]), Terms: refDecode[string](t, raw["terms"])}, Score: r, Ranking: r})
			}
			got := Diversify(items, refFloat(t, line["lambda"]), refDecode[int](t, line["limit"]))
			want := refDecode[[]int64](t, line["selected"])
			if len(got) != len(want) {
				t.Fatalf("line %d diversify: %d, want %d", index, len(got), len(want))
			}
			for i := range want {
				if got[i].Candidate.ID != want[i] {
					t.Fatalf("line %d diversify[%d]: %d, want %d", index, i, got[i].Candidate.ID, want[i])
				}
			}
		default:
			t.Fatalf("line %d: unknown kind %q", index, kind)
		}
	}
	t.Logf("hybrid vectors: %v", counts)
}

func TestSearchDefaultsMatchSwiftReference(t *testing.T) {
	var strings map[string]json.RawMessage
	data, err := os.ReadFile(refSpecPath(t, "strings.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &strings); err != nil {
		t.Fatal(err)
	}
	search := refDecode[map[string]json.RawMessage](t, strings["search"])
	o := DefaultSearchOptions(time.Time{})
	checks := []struct {
		name string
		got  float64
	}{
		{"minScore", o.MinScore}, {"vectorWeight", o.VectorWeight}, {"textWeight", o.TextWeight}, {"mmrLambda", o.MMRLambda},
		{"halfLifeDays", o.HalfLifeDays}, {"decayFloor", o.DecayFloor}, {"vectorMinZ", o.VectorMinZ}, {"embeddingTimeout", o.EmbeddingTimeout.Seconds()},
	}
	for _, c := range checks {
		if want := refFloat(t, search[c.name]); !refSame(c.got, want) {
			t.Errorf("%s = %v, want %v", c.name, c.got, want)
		}
	}
	if o.MaxResults != refDecode[int](t, search["maxResults"]) || o.CandidateMultiplier != refDecode[int](t, search["candidateMultiplier"]) {
		t.Errorf("maxResults / candidateMultiplier differ: %+v", o)
	}
	if MaxSearchLimit != refDecode[int](t, strings["searchLimit"]) {
		t.Errorf("MaxSearchLimit = %d", MaxSearchLimit)
	}
}
