package store

import (
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

// 差分核对：同一份合成数据库（grdb-attribution-window）上，Go 的检索与 Swift 的 `amai-store search` 给出相同的结果——
// 同样的条目、同样的顺序、同样的合并次数、同样的应用与标题、**逐字相同的摘录**。
//
// testdata/swift-search-golden.txt 是 Swift 工具的原始输出（生成脚本 swift-search-golden.sh 已随 Swift 后端移除，最后能重新生成的提交是 171ff95；现在是冻结的参照）；
// 每一节以 "### <参数>" 开头。时间的写法随区域设置变化，不比较。

type goldenHit struct {
	id, app, title, excerpt string
	count                   int
}

var goldenCount = regexp.MustCompile(`（(\d+) 次）$`)

func parseGolden(t *testing.T) map[string][]goldenHit {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", "swift-search-golden.txt"))
	noError(t, err)
	out := map[string][]goldenHit{}
	var section string
	var order []string
	for _, line := range strings.Split(strings.TrimRight(string(data), "\n"), "\n") {
		switch {
		case strings.HasPrefix(line, "### "), line == "###":
			section = strings.TrimPrefix(strings.TrimPrefix(line, "###"), " ")
			out[section] = nil
			order = append(order, section)
		case line == "没有结果":
		case strings.HasPrefix(line, "    "):
			hits := out[section]
			hits[len(hits)-1].excerpt = strings.TrimPrefix(line, "    ")
		default:
			// <时间>  <应用>[ · <标题>]  [<标识>]
			open := strings.LastIndex(line, "  [")
			first := strings.Index(line, "  ")
			if open < 0 || first < 0 || first == open || !strings.HasSuffix(line, "]") {
				t.Fatalf("unrecognized golden line: %q", line)
			}
			hit := goldenHit{id: line[open+3 : len(line)-1], count: 1}
			if m := goldenCount.FindStringSubmatch(line[:first]); m != nil {
				hit.count, _ = strconv.Atoi(m[1])
			}
			hit.app, hit.title, _ = strings.Cut(line[first+2:open], " · ")
			out[section] = append(out[section], hit)
		}
	}
	if len(order) < 10 {
		t.Fatalf("only %d golden sections", len(order))
	}
	return out
}

func TestSearch_MatchesTheSwiftImplementationOnTheSyntheticDatabase(t *testing.T) {
	s := openStoreAt(t, fixtureDir(t, "grdb-attribution-window"))
	total := 0
	for args, want := range parseGolden(t) {
		query := NewObservationQuery()
		query.Limit = 100
		var words []string
		fields := strings.Fields(args)
		for i := 0; i < len(fields); i++ {
			switch fields[i] {
			case "--any":
				query.Match = MatchAny
			case "--app":
				i++
				query.AppName = fields[i]
			case "--bundle":
				i++
				query.BundleIDs = []string{fields[i]}
			default:
				words = append(words, fields[i])
			}
		}
		query.Keywords = strings.Join(words, " ")
		hits, err := s.SearchObservations(ctxBg, owner, query)
		noError(t, err)
		if len(hits) != len(want) {
			t.Fatalf("query %q: %d hits, Swift returned %d", args, len(hits), len(want))
		}
		for i, hit := range hits {
			got := goldenHit{id: hit.ID, app: deref(hit.AppName), title: deref(hit.WindowTitle), excerpt: hit.Excerpt, count: hit.Count}
			if hit.AppName == nil {
				got.app = "-"
			}
			if got != want[i] {
				t.Fatalf("query %q, hit %d:\n  Go:    %+v\n  Swift: %+v", args, i, got, want[i])
			}
		}
		total += len(hits)
	}
	t.Logf("%d hits identical to the Swift output", total)
}
