package overview

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"testing"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// 黄金向量测试：testdata/spec/overview 下每行是一条 {"in": 输入, "out": Swift 参照实现的输出}。
// Go 实现对同样的输入算出结果，渲染文本逐字节比较，结构化结果逐字段比较（浮点数比较位模式）。
// 向量的生成见 eval/experiments/E21-overview-golden。

// loadSources 读 testdata/spec/overview/sources.jsonl：构建用例按名字引用的输入。
func loadSources(t testing.TB, path string) map[string]*Source {
	sources := map[string]*Source{}
	readLines(t, path, func(line []byte) {
		var named namedSource
		if err := json.Unmarshal(line, &named); err != nil {
			t.Fatal(err)
		}
		sources[named.Name] = named.Source
	})
	return sources
}

type tally struct {
	total, passed int
	shown         int
}

func (c *tally) record(t *testing.T, name string, problems []string) {
	c.total++
	if len(problems) == 0 {
		c.passed++
		return
	}
	if c.shown < 5 {
		c.shown++
		t.Errorf("%s:\n  %s", name, joinLines(problems))
	}
}

func joinLines(lines []string) string {
	var b bytes.Buffer
	for i, line := range lines {
		if i > 0 {
			b.WriteString("\n  ")
		}
		b.WriteString(line)
	}
	return b.String()
}

func (c *tally) finish(t *testing.T, what string, minimum int) {
	t.Logf("%s: %d 条向量，%d 条一致，%d 条不一致", what, c.total, c.passed, c.total-c.passed)
	if c.total < minimum {
		t.Errorf("%s: only %d vectors, expected at least %d", what, c.total, minimum)
	}
	if c.passed != c.total {
		t.Errorf("%s: %d of %d vectors differ from the Swift reference", what, c.total-c.passed, c.total)
	}
}

func TestBuildVectors(t *testing.T) {
	sources := loadSources(t, specPath("sources.jsonl"))
	var count tally
	renderings := 0
	readLines(t, specPath("build.jsonl"), func(line []byte) {
		var v vector
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		var vc buildCase
		if err := json.Unmarshal(v.In, &vc); err != nil {
			t.Fatal(err)
		}
		src := sources[vc.Source]
		if src == nil {
			t.Fatalf("%s: unknown source %s", vc.Name, vc.Source)
		}
		renderings += len(vc.TimeZones)
		count.record(t, vc.Name, compareBuild(goBuildOutput(t, src, &vc), v.Out))
	})
	t.Logf("构建用例引用了 %d 份输入，共比较 %d 段渲染文本", len(sources), renderings)
	count.finish(t, "build", 1000)
}

func TestPrimitiveVectors(t *testing.T) {
	var count tally
	readLines(t, specPath("primitives.jsonl"), func(line []byte) {
		var v vector
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		var text string
		if err := json.Unmarshal(v.In, &text); err != nil {
			t.Fatal(err)
		}
		var want primitiveOutput
		if err := json.Unmarshal(v.Out, &want); err != nil {
			t.Fatal(err)
		}
		var problems []string
		if got := goPrimitive(text); got != want {
			problems = append(problems, fmt.Sprintf("got  %+v\n  want %+v", got, want))
		}
		count.record(t, strconv.Quote(text), problems)
	})
	count.finish(t, "primitives", 8000)
}

func TestTimeVectors(t *testing.T) {
	var count tally
	readLines(t, specPath("time.jsonl"), func(line []byte) {
		var v vector
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		var in timeInput
		var want timeOutput
		if err := json.Unmarshal(v.In, &in); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(v.Out, &want); err != nil {
			t.Fatal(err)
		}
		var problems []string
		if got := goTime(t, in); got != want {
			problems = append(problems, fmt.Sprintf("got  %+v\n  want %+v", got, want))
		}
		count.record(t, fmt.Sprintf("%v–%v %s", bitsFloat(in.From), bitsFloat(in.To), in.TZ), problems)
	})
	count.finish(t, "time", 2000)
}

func TestDurationVectors(t *testing.T) {
	var count tally
	readLines(t, specPath("duration.jsonl"), func(line []byte) {
		var v struct {
			In  string `json:"in"`
			Out string `json:"out"`
		}
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		var problems []string
		if got := durationText(bitsFloat(v.In)); got != v.Out {
			problems = append(problems, fmt.Sprintf("got %s, want %s", got, v.Out))
		}
		count.record(t, fmt.Sprint(bitsFloat(v.In)), problems)
	})
	count.finish(t, "duration", 3000)
}

var neutralRoles = map[string]string{
	"AXTextField": "text_field", "AXTextArea": "text_area", "AXComboBox": "combo_box", "AXSearchField": "search_field",
}

func TestDraftKind(t *testing.T) {
	small, large := &Box{Height: 0.1}, &Box{Height: EditingAreaHeight}
	for _, c := range []struct {
		role string
		box  *Box
		want string
	}{
		{"AXTextField", small, "输入框"}, {"text_field", small, "输入框"}, {"search_field", nil, "输入框"}, {"combo_box", small, "输入框"},
		{"AXTextArea", large, "编辑区"}, {"text_area", large, "编辑区"},
		{"AXButton", small, "Button"}, {"UIA.Button", small, "Button"}, {"UIA.Edit", small, "Edit"}, {"Custom", small, "Custom"},
	} {
		if got := DraftKind(c.role, c.box); got != c.want {
			t.Errorf("DraftKind(%s) = %q, want %q", c.role, got, c.want)
		}
	}
	for _, role := range []string{"", "AXStaticText", "UIA.Edit", "UIA.Document", "textfield", "TEXT_FIELD", "text"} {
		if IsEditableRole(role) {
			t.Errorf("%q must not count as editable", role)
		}
	}
}

func TestAnnotateVectors(t *testing.T) {
	var count tally
	labelled, drafted := 0, 0
	readLines(t, specPath("annotate.jsonl"), func(line []byte) {
		var v vector
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		var in annotateInput
		if err := json.Unmarshal(v.In, &in); err != nil {
			t.Fatal(err)
		}
		got := goAnnotate(&in)
		if len(got.Labels) > 0 {
			labelled++
		}
		if len(got.Drafts) > 0 {
			drafted++
		}
		var problems []string
		if !sameJSON(marshal(got), v.Out) {
			problems = append(problems, fmt.Sprintf("got  %s\n  want %s", marshal(got), v.Out))
		}
		// 平台无关的可编辑角色与 macOS 的角色名是同一回事。
		for i := range in.Ax {
			if role := in.Ax[i].Role; role != nil && neutralRoles[*role] != "" {
				neutral := neutralRoles[*role]
				in.Ax[i].Role = &neutral
			}
		}
		if neutral := goAnnotate(&in); !reflect.DeepEqual(neutral, got) {
			problems = append(problems, fmt.Sprintf("with neutral roles %s\n  want %s", marshal(neutral), marshal(got)))
		}
		count.record(t, string(v.In), problems)
	})
	t.Logf("其中 %d 条有标签，%d 条有草稿", labelled, drafted)
	// 向量开头是 Swift 测试里的规则用例：Go 的结果与测试里的断言一致（见 swift_transient_test.go）。
	for i, want := range []string{"1:11", "", "", "", "", "", "", "", "4:18", "", "1:20", "1:31", ""} {
		got := ""
		for line, label := range Annotate(labelRuleInputs()[i].Ax, labelRuleInputs()[i].Text, Characters(1000), labelRuleInputs()[i].Parameters.parameters()).Labels {
			got = fmt.Sprintf("%d:%d", line, label.ID)
		}
		if got != want {
			t.Errorf("label rule case %d: got %q, want %q", i, got, want)
		}
	}
	count.finish(t, "annotate", 1000)
}

// TestVectorInputsAreCurrent：testdata/spec/overview 里的输入就是现在这份代码生成的输入。
// 移植的测试、补充情形或随机生成器变了而向量没有重新生成时，这里会失败。
func TestVectorInputsAreCurrent(t *testing.T) {
	c := buildCorpus(t)
	sources, err := os.ReadFile(specPath("sources.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(sources, jsonLines(c.sources)) {
		t.Errorf("testdata/spec/overview/sources.jsonl is stale: regenerate the vectors (eval/experiments/E21-overview-golden/run.sh)")
	}
	checkInputs(t, "build.jsonl", toRaw(c.cases))
	checkInputs(t, "primitives.jsonl", toRaw(primitiveInputs(c)))
	checkInputs(t, "time.jsonl", toRaw(timeInputs()))
	checkInputs(t, "duration.jsonl", toRaw(durationInputs()))
	checkInputs(t, "annotate.jsonl", toRaw(annotateInputs()))
}

func toRaw[T any](items []T) [][]byte {
	out := make([][]byte, len(items))
	for i := range items {
		out[i] = marshal(items[i])
	}
	return out
}

func checkInputs(t *testing.T, name string, inputs [][]byte) {
	t.Helper()
	index := 0
	stale := false
	readLines(t, specPath(name), func(line []byte) {
		var v vector
		if err := json.Unmarshal(line, &v); err != nil {
			t.Fatal(err)
		}
		if index >= len(inputs) || !sameJSON(v.In, inputs[index]) {
			stale = true
		}
		index++
	})
	if stale || index != len(inputs) {
		t.Errorf("testdata/spec/overview/%s is stale (%d vectors, %d inputs): regenerate the vectors (eval/experiments/E21-overview-golden/run.sh)", name, index, len(inputs))
	}
}

// TestWriteVectors 生成 testdata/spec/overview 下的全部向量：输入由这份代码生成，输出来自 Swift 参照生成器。
// 只在 OVERVIEW_WRITE_VECTORS=1 且 E21REF 指向参照生成器时运行（见 eval/experiments/E21-overview-golden/run.sh）。
func TestWriteVectors(t *testing.T) {
	if os.Getenv("OVERVIEW_WRITE_VECTORS") != "1" {
		t.Skip("只在重新生成向量时运行")
	}
	requireReference(t)
	c := buildCorpus(t)
	if t.Failed() {
		t.Fatal("scenario assertions failed; not writing vectors")
	}
	if err := os.MkdirAll(specPath(""), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(specPath("sources.jsonl"), jsonLines(c.sources), 0o644); err != nil {
		t.Fatal(err)
	}
	absolute, err := filepath.Abs(specPath("sources.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	writeVectors(t, "build.jsonl", toRaw(c.cases), "build", absolute)
	writeVectors(t, "primitives.jsonl", toRaw(primitiveInputs(c)), "primitives")
	writeVectors(t, "time.jsonl", toRaw(timeInputs()), "time")
	writeVectors(t, "duration.jsonl", toRaw(durationInputs()), "duration")
	writeVectors(t, "annotate.jsonl", toRaw(annotateInputs()), "annotate")
}

func writeVectors(t *testing.T, name string, inputs [][]byte, args ...string) {
	t.Helper()
	joined := append(bytes.Join(inputs, []byte("\n")), '\n')
	// 调试用：把输入单独存一份，便于直接对着参照生成器重放。
	if directory := os.Getenv("OVERVIEW_INPUTS_DIR"); directory != "" {
		if err := os.WriteFile(filepath.Join(directory, name+".in"), joined, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	outputs := reference(t, joined, args...)
	if len(outputs) != len(inputs) {
		t.Fatalf("%s: %d inputs, %d outputs", name, len(inputs), len(outputs))
	}
	var buffer bytes.Buffer
	for i := range inputs {
		buffer.WriteString(`{"in":`)
		buffer.Write(inputs[i])
		buffer.WriteString(`,"out":`)
		buffer.Write(outputs[i])
		buffer.WriteString("}\n")
	}
	if err := os.WriteFile(specPath(name), buffer.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Logf("wrote testdata/spec/overview/%s: %d vectors, %d bytes", name, len(inputs), buffer.Len())
}

// ---- 直接对着参照生成器跑的差分（不落盘）：范围比提交的向量大。需要 E21REF。 ----

// TestLiveRandomTimelines 用另外的种子生成随机时间线，与参照生成器逐条比较。条数由 OVERVIEW_LIVE_CASES 指定（默认 2000）。
func TestLiveRandomTimelines(t *testing.T) {
	requireReference(t)
	count := 2000
	if text := os.Getenv("OVERVIEW_LIVE_CASES"); text != "" {
		parsed, err := strconv.Atoi(text)
		if err != nil {
			t.Fatal(err)
		}
		count = parsed
	}
	c := newCorpus()
	addRandomCases(c, "live", 99, count, 80)
	addRandomCases(c, "live-large", 100, count/100, 900)
	compareLive(t, c)
}

func compareLive(t *testing.T, c *corpus) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "sources.jsonl")
	if err := os.WriteFile(path, jsonLines(c.sources), 0o644); err != nil {
		t.Fatal(err)
	}
	inputs := toRaw(c.cases)
	outputs := reference(t, append(bytes.Join(inputs, []byte("\n")), '\n'), "build", path)
	if len(outputs) != len(inputs) {
		t.Fatalf("%d inputs, %d outputs", len(inputs), len(outputs))
	}
	sources := map[string]*Source{}
	for _, named := range c.sources {
		sources[named.Name] = named.Source
	}
	var tallied tally
	for i := range c.cases {
		vc := &c.cases[i]
		tallied.record(t, vc.Name, compareBuild(goBuildOutput(t, sources[vc.Source], vc), outputs[i]))
	}
	tallied.finish(t, "live build", 1)
}

// TestLiveEveryScalar 对每一个 Unicode 标量比较基础函数（线索里的"是不是字母"、标签用的规范化、截断、开销）。
func TestLiveEveryScalar(t *testing.T) {
	requireReference(t)
	var texts []string
	for value := rune(0); value <= 0x10FFFF; value++ {
		if value >= 0xD800 && value <= 0xDFFF {
			continue
		}
		texts = append(texts, scalarProbe(value))
	}
	outputs := reference(t, jsonLines(texts), "primitives")
	if len(outputs) != len(texts) {
		t.Fatalf("%d inputs, %d outputs", len(texts), len(outputs))
	}
	different := 0
	for i, text := range texts {
		var want primitiveOutput
		if err := json.Unmarshal(outputs[i], &want); err != nil {
			t.Fatal(err)
		}
		if got := goPrimitive(text); got != want {
			different++
			if different <= 40 {
				t.Errorf("U+%04X: got %+v, want %+v", []rune(text)[0], got, want)
			}
		}
	}
	t.Logf("%d 个标量，%d 个不一致", len(texts), different)
}

// TestLiveWeightExponent：WeightExponent 不是 0.5 时权重由各自平台的 pow 算出（Swift 用系统的 libm，Go 用 math.Pow），
// 两者不保证逐位相同。这里看实际差多少。默认值 0.5 时两边都等于开平方（见包文档）。
func TestLiveWeightExponent(t *testing.T) {
	requireReference(t)
	c := newCorpus()
	addRandomCases(c, "pow", 4242, 300, 80)
	base := c.cases
	c.cases, c.caseNames = nil, map[string]bool{}
	for _, vc := range base {
		for j, exponent := range []float64{0.3, 0.7, 1.3} {
			copied := vc
			overrides := paramOverrides{}
			if vc.Parameters != nil {
				overrides = *vc.Parameters
			}
			overrides.WeightExponent = ptr(exponent)
			copied.Parameters = &overrides
			copied.Name = fmt.Sprintf("%s-e%d", vc.Name, j)
			c.addCase(copied)
		}
	}
	compareLive(t, c)
}

// TestLiveCompatibilityNormalization 比较标签规则用的兼容等价归一（foundationNFKC）与 Foundation 的
// `precomposedStringWithCompatibilityMapping`：每个有分解、有结合类或属于谚文字母的标量，单独、与普通字符两两、
// 随机三到五连，加上谚文字母与假名浊点的针对性组合。
//
// 调用方（ElementLabels）只用到结果的标量数与按规范等价的比较，所以"不一致"分两种：只是结合用标量的先后不同
// （规范等价、标量数相同，观察不到），与标量数或规范等价类不同（会影响结果）。后一种只允许出现在含非基本平面标量的输入里
// （CoreFoundation 在那里有按 16 位截断的缺陷，没有模仿，见包文档）。
func TestLiveCompatibilityNormalization(t *testing.T) {
	requireReference(t)
	var special []rune
	isJamo := func(r rune) bool {
		return (r >= 0x1100 && r <= 0x11FF) || (r >= 0xA960 && r <= 0xA97F) || (r >= 0xD7B0 && r <= 0xD7FF) || (r >= 0x3130 && r <= 0x318F) || (r >= 0xFFA0 && r <= 0xFFDC)
	}
	for r := rune(0); r <= 0x10FFFF; r++ {
		if r >= 0xD800 && r <= 0xDFFF {
			continue
		}
		s := string(r)
		if norm.NFKC.String(s) == s && norm.NFKD.String(s) == s && norm.NFD.PropertiesString(s).CCC() == 0 && !unicode.Is(unicode.M, r) && !isJamo(r) {
			continue
		}
		// 谚文音节与兼容表意文字数量很大、行为相同：抽样。
		if (r >= 0xAC00 && r <= 0xD7A3 && r%97 != 0) || (r >= 0x2F800 && r <= 0x2FA1F && r%13 != 0) || (r >= 0xF900 && r <= 0xFAFF && r%13 != 0) {
			continue
		}
		special = append(special, r)
	}
	plain := []rune("aeAoı カかハはウ 가각ᄀ1ン")
	r := rand.New(rand.NewPCG(1, 2))
	var texts []string
	for _, c := range special {
		texts = append(texts, string(c))
		for _, p := range plain {
			texts = append(texts, string(p)+string(c), string(c)+string(p))
		}
	}
	for i := 0; i < 400_000; i++ {
		var runes []rune
		for n := 2 + r.IntN(4); n > 0; n-- {
			if r.IntN(4) == 0 {
				runes = append(runes, plain[r.IntN(len(plain))])
			} else {
				runes = append(runes, special[r.IntN(len(special))])
			}
		}
		texts = append(texts, string(runes))
	}
	var jamo []rune
	for c := rune(0x1100); c <= 0x11FF; c++ {
		jamo = append(jamo, c)
	}
	for c := rune(0x3131); c <= 0x318E; c++ {
		jamo = append(jamo, c)
	}
	for c := rune(0xFFA0); c <= 0xFFDC; c++ {
		jamo = append(jamo, c)
	}
	jamo = append(jamo, 0xAC00, 0xAC01, 0xD788, 0xD7A3, 0xB098)
	for _, a := range jamo {
		for _, c := range jamo {
			texts = append(texts, string(a)+string(c))
		}
	}
	for i := 0; i < 200_000; i++ {
		var runes []rune
		for n := 3 + r.IntN(3); n > 0; n-- {
			runes = append(runes, jamo[r.IntN(len(jamo))])
		}
		texts = append(texts, string(runes))
	}
	marks := []rune{0xFF9E, 0xFF9F, 0x3099, 0x309A, 0x309B, 0x309C}
	for c := rune(0x3041); c <= 0xFF9F; c++ {
		if c > 0x30FF && c < 0xFF61 {
			continue
		}
		for _, m := range marks {
			texts = append(texts, string(c)+string(m), string(c)+string(m)+"a", "x"+string(c)+string(m)+string(m))
		}
	}
	outputs := reference(t, jsonLines(texts), "nfkc")
	if len(outputs) != len(texts) {
		t.Fatalf("%d inputs, %d outputs", len(texts), len(outputs))
	}
	identical, orderOnly, differentAstral, differentBMP, standardDiffers := 0, 0, 0, 0, 0
	for i, text := range texts {
		var want string
		if err := json.Unmarshal(outputs[i], &want); err != nil {
			t.Fatal(err)
		}
		if norm.NFKC.String(text) != want {
			standardDiffers++
		}
		got := foundationNFKC(text)
		switch {
		case got == want:
			identical++
		case utf8.RuneCountInString(got) == utf8.RuneCountInString(want) && norm.NFD.String(got) == norm.NFD.String(want):
			orderOnly++
		default:
			astral := false
			for _, c := range text {
				astral = astral || c > 0xFFFF
			}
			if astral {
				if differentAstral++; differentAstral <= 12 {
					t.Logf("非基本平面，未模仿：%+q → got %+q, want %+q", text, got, want)
				}
			} else {
				differentBMP++
				t.Errorf("%+q: got %+q, want %+q", text, got, want)
			}
		}
	}
	t.Logf("%d 条输入：%d 条逐字节一致，%d 条只是结合用标量的先后不同，%d 条标量数或等价类不同（全部含非基本平面的标量），基本平面内 %d 条不同；标准 NFKC 与参照实现有 %d 条不同",
		len(texts), identical, orderOnly, differentAstral, differentBMP, standardDiffers)
}

// TestLiveLabelContainment 比较标签规则里"元素的文字包含这一行的文字"的判定。Swift 的 `String.contains` 按字符（扩展字形簇）比较，
// 所以结果取决于字形簇怎么切：这一行的开头或结尾如果在元素的文字里落在一个字形簇的中间，就不算包含。
// 这里把每一个可能与相邻标量结合的标量（结合用标量、格式控制符、谚文字母、区域指示符、表情修饰符、印度系文字的辅音与连接符等）
// 放在这一行的前后各种位置上，经完整的标签规则（`annotate`）与参照实现比较。
func TestLiveLabelContainment(t *testing.T) {
	requireReference(t)
	var joiners []rune
	for r := rune(0x80); r <= 0x10FFFF; r++ {
		if r >= 0xD800 && r <= 0xDFFF {
			continue
		}
		indic := isIndic(r)
		hangul := (r >= 0x1100 && r <= 0x11FF) || (r >= 0xA960 && r <= 0xA97F) || (r >= 0xD7B0 && r <= 0xD7FF) || (r >= 0xAC00 && r <= 0xD7A3 && r%211 == 0)
		emoji := (r >= 0x1F1E6 && r <= 0x1F1FF) || (r >= 0x1F3FB && r <= 0x1F3FF) || (r >= 0x1F466 && r <= 0x1F469) || r == 0x2764 || r == 0x1F3F4 || (r >= 0xE0020 && r <= 0xE007F)
		if unicode.Is(unicode.M, r) || unicode.Is(unicode.Cf, r) || indic || hangul || emoji {
			joiners = append(joiners, r)
		}
	}
	role := "AXCell"
	lineBox := &Box{X: 0.4, Y: 0.4, Width: 0.1, Height: 0.02}
	frame := &Box{X: 0.3, Y: 0.38, Width: 0.5, Height: 0.06}
	var inputs []annotateInput
	add := func(line, element string) {
		inputs = append(inputs, annotateInput{
			Unit: "characters",
			Text: []ElementBlock{{ID: 1, Text: line, Box: lineBox}},
			Ax:   []ElementBlock{{ID: 2, Text: element, Role: &role, Box: frame}},
		})
	}
	for _, r := range joiners {
		s := string(r)
		add("abcd", "zz:abcd"+s+"q")
		add("abcd", "zz"+s+"abcd!")
		add("abcd"+s, "zz:abcd"+s+"q")
		add(s+"abcd", "zz"+s+"abcd!")
		add("abcd"+s, "zz:abcd"+s+s+"q")
		add("abcd"+s, "zz:abcd"+s+"‍"+s)
		add("abc"+s+"्", "zz:abc"+s+"्"+s)
		add("abc"+s+"্", "zz:abc"+s+"্‍"+s)
		add("abcᄀ", "zz:abcᄀ"+s)
		add("abc\U0001F469", "zz:abc\U0001F469"+s+"\U0001F467")
	}
	r := rand.New(rand.NewPCG(3, 4))
	for i := 0; i < 150_000; i++ {
		pick := func(n int) string {
			var b []rune
			for ; n > 0; n-- {
				if r.IntN(5) == 0 {
					b = append(b, []rune("aあ가👩क")[r.IntN(5)])
				} else {
					b = append(b, joiners[r.IntN(len(joiners))])
				}
			}
			return string(b)
		}
		middle := "ab" + pick(r.IntN(3)) + "cd"
		add(pick(r.IntN(2))+middle+pick(r.IntN(2)), "zz"+pick(r.IntN(3))+middle+pick(r.IntN(3))+"q")
	}
	lines := make([][]byte, len(inputs))
	for i := range inputs {
		lines[i] = marshal(inputs[i])
	}
	outputs := reference(t, append(bytes.Join(lines, []byte("\n")), '\n'), "annotate")
	if len(outputs) != len(inputs) {
		t.Fatalf("%d inputs, %d outputs", len(inputs), len(outputs))
	}
	different, labelled, indicCases, otherCases := 0, 0, 0, 0
	otherScalars := map[rune]int{}
	for i := range inputs {
		got := goAnnotate(&inputs[i])
		if len(got.Labels) > 0 {
			labelled++
		}
		if sameJSON(marshal(got), outputs[i]) {
			continue
		}
		different++
		// 已知的两类原因之一：印度系文字的连写（辅音 + 连接符 + 辅音，Unicode 15.1 的 GB9c 规则）。
		conjunct := false
		for _, c := range inputs[i].Ax[0].Text {
			conjunct = conjunct || isIndic(c)
		}
		if conjunct {
			if indicCases++; indicCases <= 3 {
				t.Logf("印度系文字：line %+q, element %+q: got %s, want %s", inputs[i].Text[0].Text, inputs[i].Ax[0].Text, marshal(got), outputs[i])
			}
			continue
		}
		for _, c := range inputs[i].Ax[0].Text {
			if c >= 0x80 {
				otherScalars[c]++
			}
		}
		if otherCases++; otherCases <= 6 {
			t.Logf("其他：line %+q, element %+q: got %s, want %s", inputs[i].Text[0].Text, inputs[i].Ax[0].Text, marshal(got), outputs[i])
		}
	}
	// 其余不同的输入里出现次数最多的标量：它们是 rivo/uniseg（Unicode 15.0）不认识的新标量。
	type frequency struct {
		scalar rune
		count  int
	}
	var frequent []frequency
	for scalar, count := range otherScalars {
		frequent = append(frequent, frequency{scalar, count})
	}
	sort.Slice(frequent, func(i, j int) bool {
		return frequent[i].count > frequent[j].count || (frequent[i].count == frequent[j].count && frequent[i].scalar < frequent[j].scalar)
	})
	var suspects []string
	for i := 0; i < len(frequent) && i < 30; i++ {
		suspects = append(suspects, fmt.Sprintf("U+%04X×%d", frequent[i].scalar, frequent[i].count))
	}
	t.Logf("%d 条输入（Go 判定其中 %d 条有标签），%d 条与参照实现不同：%d 条含印度系文字，%d 条其他（其中出现最多的标量：%v）",
		len(inputs), labelled, different, indicCases, otherCases, suspects)
	if different > 0 {
		t.Errorf("%d of %d label decisions differ from the Swift reference", different, len(inputs))
	}
}

func isIndic(r rune) bool {
	return (r >= 0x0900 && r <= 0x0DFF) || (r >= 0x1000 && r <= 0x109F) || (r >= 0x1780 && r <= 0x17FF) || (r >= 0x1B00 && r <= 0x1B7F) || (r >= 0xA980 && r <= 0xA9DF) || (r >= 0x11000 && r <= 0x11FFF)
}
