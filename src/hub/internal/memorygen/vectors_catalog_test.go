package memorygen

import (
	"slices"
	"sort"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// TestVectorsCatalog：工具目录与 Swift 逐字节相同（testdata/spec/memorygen/catalog.jsonl）。
//   - 三种语言 × 全部工具 / "识别人物"子集：每个工具的名称、读写标记、说明、参数 schema 原文与 schema 的规范化形式，
//     以及整份目录的 toolsDigest（ToolCatalog.digest，运行记录里的 toolsDigest）；
//   - "识别人物"子集的名单（PersonTools.identificationToolNames）；
//   - 各语言的分区小节说明（create_memory / update_memory 说明里的一段）。
func TestVectorsCatalog(t *testing.T) {
	type tool struct {
		Name           string `json:"name"`
		Access         string `json:"access"`
		Description    string `json:"description"`
		ParametersJSON string `json:"parametersJSON"`
	}
	type row struct {
		Kind     string   `json:"kind"`
		Language string   `json:"language"`
		Only     string   `json:"only"`
		Digest   string   `json:"digest"`
		Tools    []tool   `json:"tools"`
		Names    []string `json:"names"`
		Text     string   `json:"text"`
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "catalog.jsonl")
	counts := map[string]int{}
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		counts[r.Kind]++
		switch r.Kind {
		case "identificationToolNames":
			var got []string
			for name := range IdentificationToolNames {
				got = append(got, name)
			}
			sort.Strings(got)
			want := slices.Clone(r.Names)
			sort.Strings(want)
			if !slices.Equal(got, want) {
				failures.add("identification tool names:\n got %v\nwant %v", got, want)
			}
		case "sectionGuide":
			if got := sectionGuide(Language(r.Language)); got != r.Text {
				failures.add("sectionGuide(%s):\n got %q\nwant %q", r.Language, got, r.Text)
			}
		case "catalog":
			var only map[string]bool
			switch r.Only {
			case "all":
			case "identification":
				only = IdentificationToolNames
			default:
				t.Fatalf("unknown subset %q", r.Only)
			}
			catalog, err := NewCatalog(vecCatalogEnvironment(Language(r.Language)), only)
			if err != nil {
				t.Fatalf("NewCatalog(%s, %s): %v", r.Language, r.Only, err)
			}
			want := make([]string, len(r.Tools))
			for i, w := range r.Tools {
				want[i] = w.Name
			}
			if got := catalog.Names(); !slices.Equal(got, want) {
				failures.add("catalog(%s, %s) names:\n got %v\nwant %v", r.Language, r.Only, got, want)
			}
			for _, w := range r.Tools {
				g, ok := catalog.Tool(w.Name)
				if !ok {
					continue
				}
				where := r.Language + "/" + r.Only + "/" + w.Name
				if string(g.Access()) != w.Access {
					failures.add("%s access: got %s, want %s", where, g.Access(), w.Access)
				}
				if g.Description() != w.Description {
					failures.add("%s description:\n got %q\nwant %q", where, g.Description(), w.Description)
				}
				if g.ParametersJSON() != w.ParametersJSON {
					failures.add("%s parametersJSON:\n got %q\nwant %q", where, g.ParametersJSON(), w.ParametersJSON)
				}
				// 规范化形式由 agent 包按 Swift 的算法求（键排序）；原文相同时它必然相同，这里再按单个工具的摘要核对一次，
				// 让 schema 解析上的差异（而不只是原文差异）也能定位到具体工具。
				single, err := toolloop.NewCatalog(g)
				if err != nil {
					t.Fatal(err)
				}
				expected, err := toolloop.NewTool(w.Name, w.Description, w.ParametersJSON, toolloop.Access(w.Access), nil)
				if err != nil {
					failures.add("%s: Swift schema rejected by the Go dialect: %v", where, err)
					continue
				}
				reference, _ := toolloop.NewCatalog(expected)
				if single.Digest() != reference.Digest() {
					failures.add("%s: per-tool digest differs", where)
				}
			}
			if got := catalog.Digest(); got != r.Digest {
				failures.add("toolsDigest(%s, %s) = %s, want %s", r.Language, r.Only, got, r.Digest)
			}
		default:
			t.Fatalf("unknown kind %q", r.Kind)
		}
	}
	failures.done(len(lines))
	if counts["catalog"] != 6 || counts["identificationToolNames"] != 1 || counts["sectionGuide"] != 3 {
		t.Fatalf("unexpected vector counts: %v", counts)
	}
}

// vecCatalogEnvironment 是只用来建目录的环境：建工具不访问数据库，处理函数在这里不会被调用。
func vecCatalogEnvironment(language Language) ToolEnvironment {
	return ToolEnvironment{
		Ledger: NewRunReadLedger(), Evidence: NewRunEvidenceIndex(), Location: time.UTC, Language: language,
		Policy: DefaultPolicy(),
	}
}
