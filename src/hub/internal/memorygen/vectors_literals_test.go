package memorygen

import (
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

// TestVectorsLiterals：工具与提示词里给模型看的每一段固定文字，都原样出现在 Go 源码里。
//
// testdata/spec/memorygen/literals.jsonl 是从 Swift 源码静态提取的含非 ASCII 字符的字符串字面量，按插值切成静态片段
// （当时由 testdata/spec/memorygen/gen/literals.py 提取；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。这里用 go/parser 读工具、目录与提示词的 Go 源文件，收集字符串字面量，
// 并把用 `+` 相接的字面量与包内的字符串常量求值接起来（不能静态求值的操作数是断点）；
// 下面几个 Swift 文件的每个片段都必须是某段 Go 文字的子串。
//
// 向量与工具说明、结果文本的逐字节比较（catalog / prompts 向量，以及各工具测试里的完整结果）互为补充：
// 它覆盖到那些测试没有走到的失败说明与边角文字。
func TestVectorsLiterals(t *testing.T) {
	swiftFiles := map[string]bool{
		"OverviewTools.swift": true, "ObservationTools.swift": true, "ActivityTools.swift": true,
		"MemoryTools.swift": true, "PersonTools.swift": true, "GenerationTools.swift": true,
		"GenerationPrompts.swift": true,
	}
	// 在 Go 里不需要的片段，逐条说明原因（文件 → 片段 → 原因）。
	notNeeded := map[string]map[string]string{}

	texts := vecGoTexts(t, vecToolSourceFiles(t))
	type row struct {
		File      string   `json:"file"`
		Line      int      `json:"line"`
		Fragments []string `json:"fragments"`
	}
	failures := vecFailures{t: t}
	checked, exempted := 0, 0
	lines := vecLines(t, "literals.jsonl")
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		if !swiftFiles[r.File] {
			continue
		}
		for _, fragment := range r.Fragments {
			checked++
			if _, ok := notNeeded[r.File][fragment]; ok {
				exempted++
				continue
			}
			if !vecContainsFragment(texts, fragment) {
				failures.add("%s:%d: fragment not found in Go sources: %q", r.File, r.Line, fragment)
			}
		}
	}
	failures.done(checked)
	if checked < 200 {
		t.Fatalf("only %d fragments checked", checked)
	}
	t.Logf("literals: %d fragments checked, %d exempted", checked, exempted)
}

// vecToolSourceFiles 是工具目录、读写工具、工具共用文字与提示词的 Go 源文件（不含测试），以及工具借用其显示函数的 writer_people.go。
func vecToolSourceFiles(t *testing.T) []string {
	t.Helper()
	matches, err := filepath.Glob("tools_*.go")
	if err != nil {
		t.Fatal(err)
	}
	// writer_people.go：读取工具借用它的 writePersonSummary 与 writeMemoryID / writePersonID（PersonTools.summary 等），
	// 与写入的拒绝说明共用同一份写法。
	files := []string{"catalog.go", "prompts.go", "tooltext.go", "tooltime.go", "writer_people.go"}
	for _, match := range matches {
		if !strings.HasSuffix(match, "_test.go") {
			files = append(files, match)
		}
	}
	sort.Strings(files)
	return files
}

// vecGoTexts 解析这些文件，返回其中所有能静态求出的文字段：单个字符串字面量，以及 `+` 相接的整段
// （包内字符串常量按值代入，其他操作数切断成两段）。
func vecGoTexts(t *testing.T, names []string) []string {
	t.Helper()
	fileSet := token.NewFileSet()
	var files []*ast.File
	for _, name := range names {
		source, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		file, err := parser.ParseFile(fileSet, name, source, 0)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, file)
	}
	// 包内的字符串常量（只看这些文件里的）。按需求值，允许常量引用常量。
	constants := map[string]ast.Expr{}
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
						constants[name.Name] = value.Values[i]
					}
				}
			}
		}
	}
	const cut = "\x00"
	var evaluate func(expression ast.Expr, depth int) string
	evaluate = func(expression ast.Expr, depth int) string {
		if depth > 32 {
			return cut
		}
		switch e := expression.(type) {
		case *ast.BasicLit:
			if e.Kind == token.STRING {
				if text, err := strconv.Unquote(e.Value); err == nil {
					return text
				}
			}
		case *ast.ParenExpr:
			return evaluate(e.X, depth+1)
		case *ast.Ident:
			if value, ok := constants[e.Name]; ok {
				return evaluate(value, depth+1)
			}
		case *ast.BinaryExpr:
			if e.Op == token.ADD {
				return evaluate(e.X, depth+1) + evaluate(e.Y, depth+1)
			}
		}
		return cut
	}
	var texts []string
	for _, file := range files {
		ast.Inspect(file, func(node ast.Node) bool {
			switch n := node.(type) {
			case *ast.BasicLit:
				if n.Kind == token.STRING {
					texts = append(texts, strings.Split(evaluate(n, 0), cut)...)
				}
			case *ast.BinaryExpr:
				if n.Op == token.ADD {
					texts = append(texts, strings.Split(evaluate(n, 0), cut)...)
				}
			}
			return true
		})
	}
	return texts
}

func vecContainsFragment(texts []string, fragment string) bool {
	for _, text := range texts {
		if strings.Contains(text, fragment) {
			return true
		}
	}
	return false
}
