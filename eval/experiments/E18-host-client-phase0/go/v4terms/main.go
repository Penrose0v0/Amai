// V4：检索分词的 Go 移植与 Swift 实现的差分比较。
//
//	gen <输出.jsonl> <数据集目录>   生成输入
//	cmp <输入.jsonl> <swift 输出.jsonl>   比较
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"reflect"
	"unicode"
	"unicode/utf8"

	"amai.local/e18/textrules"
)

func gen(out, datasets string) {
	f, _ := os.Create(out)
	defer f.Close()
	w := bufio.NewWriterSize(f, 1<<20)
	defer w.Flush()
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	n := 0
	emit := func(s string) { enc.Encode(s); n++ }
	// 1. 每个 Unicode 标量：单独、夹在拉丁与汉字之间、成对
	for r := rune(0); r <= unicode.MaxRune; r++ {
		if r >= 0xD800 && r <= 0xDFFF {
			continue
		}
		c := string(r)
		emit("ab" + c + "cd 中文" + c + "字" + c + c + " カタ" + c + "ひら")
	}
	// 2. 数据集里的每个字符串值
	var walk func(v any)
	walk = func(v any) {
		switch x := v.(type) {
		case string:
			emit(x)
		case []any:
			for _, e := range x {
				walk(e)
			}
		case map[string]any:
			for _, e := range x {
				walk(e)
			}
		}
	}
	files, _ := filepath.Glob(filepath.Join(datasets, "*.json"))
	for _, p := range files {
		b, _ := os.ReadFile(p)
		var v any
		if json.Unmarshal(b, &v) == nil {
			walk(v)
		}
	}
	// 3. 随机混排（固定种子）
	rng := rand.New(rand.NewSource(18))
	pool := []rune("abcXYZ019_-. ，。的了是在我什么为什么怎么项目会议数据库ひらがなのテストカタカナーｱｲｳﾞＡＢＣ１２３①Ⅳ½éÉßİıΣσςǅ가각한글עבריתالعربيةไทย゙́‍🙂\n\t")
	for i := 0; i < 300000; i++ {
		k := 1 + rng.Intn(24)
		b := make([]rune, k)
		for j := range b {
			b[j] = pool[rng.Intn(len(pool))]
		}
		emit(string(b))
	}
	fmt.Println("inputs:", n)
}

type ref struct {
	Index   []string   `json:"index"`
	Phrases [][]string `json:"phrases"`
	Query   []string   `json:"query"`
}

func cmp(in, sw string) {
	fi, _ := os.Open(in)
	fs, _ := os.Open(sw)
	si := bufio.NewScanner(fi)
	ss := bufio.NewScanner(fs)
	si.Buffer(make([]byte, 1<<20), 1<<26)
	ss.Buffer(make([]byte, 1<<20), 1<<26)
	total, dIndex, dPhr, dQuery, invalid := 0, 0, 0, 0, 0
	shown := 0
	for si.Scan() && ss.Scan() {
		total++
		var text string
		json.Unmarshal(si.Bytes(), &text)
		if !utf8.ValidString(text) {
			invalid++
		}
		var r ref
		if err := json.Unmarshal(ss.Bytes(), &r); err != nil {
			fmt.Println("bad swift line", total, err)
			continue
		}
		gi, gp, gq := textrules.IndexTerms(text), textrules.QueryPhrases(text), textrules.QueryTerms(text)
		bad := false
		if !reflect.DeepEqual(gi, r.Index) {
			dIndex++
			bad = true
		}
		if !reflect.DeepEqual(gp, r.Phrases) {
			dPhr++
			bad = true
		}
		if !reflect.DeepEqual(gq, r.Query) {
			dQuery++
			bad = true
		}
		if os.Getenv("ONLY_INDEX") != "" {
			bad = !reflect.DeepEqual(gi, r.Index)
		}
		if bad && shown < 60 {
			shown++
			fmt.Printf("DIFF #%d %q\n  swift index=%q\n  go    index=%q\n  swift query=%q\n  go    query=%q\n", total, text, r.Index, gi, r.Query, gq)
		}
	}
	fmt.Printf("total=%d  indexTerms 不一致=%d  queryPhrases 不一致=%d  queryTerms 不一致=%d\n", total, dIndex, dPhr, dQuery)
}

func main() {
	switch os.Args[1] {
	case "gen":
		gen(os.Args[2], os.Args[3])
	case "cmp":
		cmp(os.Args[2], os.Args[3])
	}
}
