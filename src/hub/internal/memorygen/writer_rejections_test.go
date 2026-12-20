package memorygen

import (
	"bufio"
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// 拒绝说明逐字节：testdata/spec/memorygen/rejections.jsonl 是从 Swift 静态提取的每个 `WriteRejection(code, 说明模板)`
// （`{}` 是插值），literals.jsonl 是 Swift 源文件里的字符串字面量的静态片段。这里用 go/parser 收集 writer*.go
// （不含测试）里的全部字符串字面量——`+` 连接的相邻常量先求值合成一段——断言：
//   - 每个拒绝代码都作为完整的字面量出现；
//   - 每条模板按 `{}` 切开后的每个静态片段都是某个 Go 字面量的子串；
//   - literals.jsonl 里来自 MemoryWriter*.swift 的每个片段同样如此。
// 插值的部分（标识、数字、字段名、列表）由行为测试里的完整说明逐字节断言覆盖。

type wrRejection struct {
	Code     string `json:"code"`
	File     string `json:"file"`
	Line     int    `json:"line"`
	Template string `json:"template"`
}

type wrLiteral struct {
	File      string   `json:"file"`
	Line      int      `json:"line"`
	Fragments []string `json:"fragments"`
}

func wrReadJSONL[T any](t *testing.T, name string) []T {
	t.Helper()
	file, err := os.Open(filepath.Join(vecDirectory, name))
	if err != nil {
		t.Fatalf("open %s: %v", name, err)
	}
	defer file.Close()
	var items []T
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<20), 1<<24)
	for scanner.Scan() {
		if strings.TrimSpace(scanner.Text()) == "" {
			continue
		}
		var item T
		if err := json.Unmarshal(scanner.Bytes(), &item); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		items = append(items, item)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return items
}

// wrGoLiterals 收集 writer*.go 里的字符串字面量。`a + b + c` 里相邻的常量操作数（字面量或字符串常量）连成一段，
// 每一段与每个单独的字面量都收集。
func wrGoLiterals(t *testing.T) []string {
	t.Helper()
	paths, err := filepath.Glob("writer*.go")
	if err != nil {
		t.Fatal(err)
	}
	fileSet := token.NewFileSet()
	var files []*ast.File
	for _, path := range paths {
		if strings.HasSuffix(path, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fileSet, path, nil, 0)
		if err != nil {
			t.Fatalf("parse %s: %v", path, err)
		}
		files = append(files, file)
	}
	if len(files) < 5 {
		t.Fatalf("found only %d writer files", len(files))
	}
	// 包级的字符串常量：连接时当作常量求值。
	constants := map[string]string{}
	for _, file := range files {
		for _, declaration := range file.Decls {
			general, ok := declaration.(*ast.GenDecl)
			if !ok || general.Tok != token.CONST {
				continue
			}
			for _, spec := range general.Specs {
				value := spec.(*ast.ValueSpec)
				for i, name := range value.Names {
					if i < len(value.Values) {
						if literal, ok := value.Values[i].(*ast.BasicLit); ok && literal.Kind == token.STRING {
							if text, err := strconv.Unquote(literal.Value); err == nil {
								constants[name.Name] = text
							}
						}
					}
				}
			}
		}
	}
	constant := func(expression ast.Expr) (string, bool) {
		switch e := expression.(type) {
		case *ast.BasicLit:
			if e.Kind != token.STRING {
				return "", false
			}
			text, err := strconv.Unquote(e.Value)
			return text, err == nil
		case *ast.Ident:
			text, ok := constants[e.Name]
			return text, ok
		}
		return "", false
	}
	// operands 把左结合的 + 链展开成操作数序列。
	var operands func(ast.Expr) []ast.Expr
	operands = func(expression ast.Expr) []ast.Expr {
		if binary, ok := expression.(*ast.BinaryExpr); ok && binary.Op == token.ADD {
			return append(operands(binary.X), operands(binary.Y)...)
		}
		if paren, ok := expression.(*ast.ParenExpr); ok {
			return operands(paren.X)
		}
		return []ast.Expr{expression}
	}
	var literals []string
	visited := map[ast.Expr]bool{}
	for _, file := range files {
		ast.Inspect(file, func(node ast.Node) bool {
			switch n := node.(type) {
			case *ast.BasicLit:
				if text, ok := constant(n); ok {
					literals = append(literals, text)
				}
			case *ast.BinaryExpr:
				if n.Op != token.ADD || visited[n] {
					return true
				}
				// 只从链的最外层展开一次。
				var mark func(ast.Expr)
				mark = func(expression ast.Expr) {
					if binary, ok := expression.(*ast.BinaryExpr); ok && binary.Op == token.ADD {
						visited[binary] = true
						mark(binary.X)
						mark(binary.Y)
					}
				}
				mark(n)
				run, inRun := "", false
				for _, operand := range operands(n) {
					if text, ok := constant(operand); ok {
						run += text
						inRun = true
						continue
					}
					if inRun {
						literals = append(literals, run)
					}
					run, inRun = "", false
				}
				if inRun {
					literals = append(literals, run)
				}
			}
			return true
		})
	}
	return literals
}

func wrFound(literals []string, fragment string) bool {
	for _, literal := range literals {
		if strings.Contains(literal, fragment) {
			return true
		}
	}
	return false
}

func TestWriterRejections_everySwiftTemplateAppearsInTheGoSource(t *testing.T) {
	rejections := wrReadJSONL[wrRejection](t, "rejections.jsonl")
	literals := wrGoLiterals(t)
	exact := map[string]bool{}
	for _, literal := range literals {
		exact[literal] = true
	}

	codes := map[string]bool{}
	fragments, missing := 0, 0
	for _, rejection := range rejections {
		codes[rejection.Code] = true
		for _, fragment := range strings.Split(rejection.Template, "{}") {
			if fragment == "" {
				continue
			}
			fragments++
			if !wrFound(literals, fragment) {
				missing++
				t.Errorf("%s:%d %s: fragment %q not in any Go literal", rejection.File, rejection.Line, rejection.Code, fragment)
			}
		}
	}
	var missingCodes []string
	for code := range codes {
		if !exact[code] {
			missingCodes = append(missingCodes, code)
		}
	}
	sort.Strings(missingCodes)
	if len(missingCodes) > 0 {
		t.Errorf("codes not found as Go literals: %v", missingCodes)
	}
	t.Logf("rejections: %d templates, %d codes, %d fragments, %d missing", len(rejections), len(codes), fragments, missing)
	if len(rejections) != 89 || len(codes) != 52 {
		t.Errorf("spec changed: %d templates, %d codes (expected 89, 52)", len(rejections), len(codes))
	}

	// literals.jsonl 里来自 MemoryWriter*.swift 的条目。
	entries, checked := 0, 0
	for _, literal := range wrReadJSONL[wrLiteral](t, "literals.jsonl") {
		if !strings.HasPrefix(literal.File, "MemoryWriter") {
			continue
		}
		entries++
		for _, fragment := range literal.Fragments {
			if fragment == "" {
				continue
			}
			checked++
			if !wrFound(literals, fragment) {
				t.Errorf("%s:%d: literal fragment %q not in any Go literal", literal.File, literal.Line, fragment)
			}
		}
	}
	t.Logf("literals: %d MemoryWriter entries, %d fragments", entries, checked)
}

// wrExpected 取出 rejections.jsonl 里 file:line 那一条的模板，按顺序填入插值——得到 Swift 会给出的完整说明。
func wrExpected(t *testing.T, file string, line int, values ...string) (code, message string) {
	t.Helper()
	for _, rejection := range wrReadJSONL[wrRejection](t, "rejections.jsonl") {
		if rejection.File != file || rejection.Line != line {
			continue
		}
		parts := strings.Split(rejection.Template, "{}")
		if len(parts) != len(values)+1 {
			t.Fatalf("%s:%d has %d slots, got %d values", file, line, len(parts)-1, len(values))
		}
		var builder strings.Builder
		for i, part := range parts {
			builder.WriteString(part)
			if i < len(values) {
				builder.WriteString(values[i])
			}
		}
		return rejection.Code, builder.String()
	}
	t.Fatalf("no template at %s:%d", file, line)
	return "", ""
}

func wrExpectRejection(t *testing.T, outcome WriteOutcome, err error, file string, line int, values ...string) {
	t.Helper()
	code, message := wrExpected(t, file, line, values...)
	if err != nil {
		t.Fatalf("%s:%d: err = %v", file, line, err)
	}
	if outcome.Rejection == nil {
		t.Fatalf("%s:%d: accepted: %s", file, line, outcome.Message)
	}
	if outcome.Rejection.Code != code || outcome.Rejection.Message != message {
		t.Errorf("%s:%d:\n got %s %q\nwant %s %q", file, line, outcome.Rejection.Code, outcome.Rejection.Message, code, message)
	}
	// 工具输出：没有写入：+ 说明。
	output := outcome.ToolOutput()
	if len(output.Parts) != 1 || output.Parts[0].Text != "没有写入："+message || !output.IsError || output.RejectCode != code {
		t.Errorf("%s:%d: tool output = %+v", file, line, output)
	}
}

// 完整说明（含插值）与 Swift 的模板逐字节一致。
func TestWriterRejections_fullMessagesAreByteIdentical(t *testing.T) {
	const writer, activities, memories, people, classification = "MemoryWriter.swift", "MemoryWriter+Activities.swift",
		"MemoryWriter+Memories.swift", "MemoryWriter+People.swift", "MemoryWriter+Classification.swift"
	database := wcSeeded(t)
	policy := DefaultPolicy()
	policy.MaxRemovalsPerRun = 1
	policy.MaxNewPeoplePerRun = 1
	session := wtNewSession(t, database, wtPolicy(policy))
	principal := session.principal()
	w := session.writer

	outcome, err := w.CreateMemory(wtCtx, MemoryDraft{Category: "daily", Section: "x", Text: "x", PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, memories, 261, "general、work、goals、social、health、finance")

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: "x", PrivacyLevel: 4}, principal)
	wrExpectRejection(t, outcome, err, writer, 411)

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: strings.Repeat("字", 161), PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, writer, 456, "text", "160", "161")

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: "数据库选型", PrivacyLevel: 1, Evidence: []string{"o:obs-adr", "x:1"}}, principal)
	wrExpectRejection(t, outcome, err, writer, 508, "2")

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: "数据库选型", PrivacyLevel: 1, Evidence: []string{"o:missing"}}, principal)
	wrExpectRejection(t, outcome, err, writer, 518, "o:missing")

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: "数据库选型", PrivacyLevel: 1, Evidence: []string{"b:999999"}}, principal)
	wrExpectRejection(t, outcome, err, writer, 531, "999999")

	outcome, err = w.CreateMemory(wtCtx, MemoryDraft{Category: "work", Section: "Amai", Text: "数据库选型", PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, memories, 19)

	outcome, err = w.MergeMemories(wtCtx, "m-1", []string{"m-1"}, principal)
	wrExpectRejection(t, outcome, err, memories, 189)

	outcome, err = w.RetireMemory(wtCtx, "m-none", []string{"o:obs-adr"}, principal)
	wrExpectRejection(t, outcome, err, memories, 274)

	// 活动：时间。
	start, end := wtAt(30), wtAt(5)
	outcome, err = w.UpsertActivity(wtCtx, ActivityDraft{Start: &start, End: &end, Title: "评审", PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, activities, 91)
	end = wtAt(30.5)
	outcome, err = w.UpsertActivity(wtCtx, ActivityDraft{Start: &start, End: &end, Title: "评审", PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, activities, 95)
	start, end = wtAt(100), wtAt(200)
	outcome, err = w.UpsertActivity(wtCtx, ActivityDraft{Start: &start, End: &end, Title: "评审", PrivacyLevel: 1}, principal)
	wrExpectRejection(t, outcome, err, activities, 100, wtRunWindow)

	// 人物。
	outcome, err = w.ProposeMerge(wtCtx, "p:not-a-uuid", "p:x", "同一个人", principal)
	wrExpectRejection(t, outcome, err, people, 326)
	outcome, err = w.CreatePerson(wtCtx, wcPerson("王磊"), principal)
	if err != nil || !outcome.IsAccepted() {
		t.Fatalf("create person = %+v, %v", outcome, err)
	}
	outcome, err = w.CreatePerson(wtCtx, wcPerson("李娜"), principal)
	wrExpectRejection(t, outcome, err, people, 115, "1")

	// 防大量丢失：上限 1。
	ids := wcSeedMemories(t, database, 6)
	if outcome, err = w.RetireMemory(wtCtx, ids[0], []string{"o:obs-adr"}, principal); err != nil || !outcome.IsAccepted() {
		t.Fatalf("retire = %+v, %v", outcome, err)
	}
	outcome, err = w.RetireMemory(wtCtx, ids[1], []string{"o:obs-adr"}, principal)
	wrExpectRejection(t, outcome, err, memories, 485, "1", "1")

	// 分类：全部条目读不到时，拒绝说明是第一条的问题。
	outcome, err = w.Classify(wtCtx, []ClassificationItem{{Ref: "a:1", Level: 1}}, principal)
	wrExpectRejection(t, outcome, err, classification, 29, "1")

	// 被拒绝的每一次写入都有一条审计。
	rejected := 0
	for _, write := range session.audit() {
		if !write.Accepted {
			rejected++
		}
	}
	if rejected != 16 {
		t.Errorf("rejected audit rows = %d", rejected)
	}
}

// 按分区比例的防大量丢失：完整说明。
func TestWriterRejections_lossGuardMessage(t *testing.T) {
	database := wcSeeded(t)
	ids := wcSeedMemories(t, database, 6)
	session := wtNewSession(t, database)
	for i := 0; i < 3; i++ {
		if outcome, err := session.writer.RetireMemory(wtCtx, ids[i], []string{"o:obs-adr"}, session.principal()); err != nil || !outcome.IsAccepted() {
			t.Fatalf("retire %d = %+v, %v", i, outcome, err)
		}
	}
	outcome, err := session.writer.RetireMemory(wtCtx, ids[3], []string{"o:obs-adr"}, session.principal())
	wrExpectRejection(t, outcome, err, "MemoryWriter+Memories.swift", 499, "work", "6")
}

// 没有授权的云端引擎：access_denied 的完整说明。
func TestWriterRejections_accessDeniedMessage(t *testing.T) {
	database := wcSeeded(t)
	session := wtNewSession(t, database, wtCloud(), wtUnauthorized())
	outcome, err := session.writer.CreateMemory(wtCtx, wcDraft("Amai 的主数据库采用 SQLite"), session.principal())
	wrExpectRejection(t, outcome, err, "MemoryWriter.swift", 299)
}
