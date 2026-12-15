// V3：凭据脱敏与 L4 规则的 Go 实现与 Swift 实现的差分比较。
//
//	gen <输出.jsonl> <数据集目录> <测试目录>
//	cmp <输入.jsonl> <swift 输出.jsonl>
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"amai.local/e18/textrules"
)

func gen(out, datasets, tests string) {
	f, _ := os.Create(out)
	defer f.Close()
	w := bufio.NewWriterSize(f, 1<<20)
	defer w.Flush()
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	n := 0
	emit := func(s string) { enc.Encode(s); n++ }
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
	a := n
	// 测试源码里的字符串字面量（含各种伪造的凭据样本）
	lit := regexp.MustCompile(`"((?:[^"\\\n]|\\.)*)"`)
	un := strings.NewReplacer(`\n`, "\n", `\t`, "\t", `\"`, `"`, `\\`, `\`, `\r`, "\r")
	filepath.Walk(tests, func(p string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() || !strings.HasSuffix(p, ".swift") {
			return nil
		}
		b, _ := os.ReadFile(p)
		for _, m := range lit.FindAllStringSubmatch(string(b), -1) {
			if len(m[1]) >= 8 {
				emit(un.Replace(m[1]))
			}
		}
		return nil
	})
	b := n
	// 随机拼接规则片段（固定种子）
	rng := rand.New(rand.NewSource(1803))
	alnum := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	randTok := func(k int, set string) string {
		r := make([]byte, k)
		for i := range r {
			r[i] = set[rng.Intn(len(set))]
		}
		return string(r)
	}
	frag := []func() string{
		func() string { return "sk-" }, func() string { return "Sk-" }, func() string { return "5k–ant–" }, func() string { return "sk-ant-" },
		func() string { return "sk-proj-" }, func() string { return "sk_live_" }, func() string { return "rk_test_" },
		func() string { return "ghp_" }, func() string { return "github_pat_" }, func() string { return "GITHUB_PAT_" }, func() string { return "glpat-" },
		func() string { return "hf_" }, func() string { return "npm_" }, func() string { return "AKIA" }, func() string { return "AK1A" }, func() string { return "AK|A" },
		func() string { return "AIza" }, func() string { return "Alza" }, func() string { return "eyJ" }, func() string { return "xoxb-" }, func() string { return "xoxp—" },
		func() string { return "hooks.slack.com/services/T" }, func() string { return "/B" }, func() string { return "/" },
		func() string { return "aws_secret_access_key" }, func() string { return "AWS_SECRET_KEY" }, func() string { return "SecretAccessKey" },
		func() string { return " = " }, func() string { return ": " }, func() string { return "=\"" }, func() string { return "'" },
		func() string { return "postgres://" }, func() string { return "mongodb+srv://" }, func() string { return "://" }, func() string { return "user:" }, func() string { return "@host" }, func() string { return "@" }, func() string { return ":" },
		func() string { return "-----BEGIN RSA PRIVATE KEY-----" }, func() string { return "-----begin private key-----" }, func() string { return "-----END RSA PRIVATE KEY-----" },
		func() string { return "Proc-Type: 4,ENCRYPTED" }, func() string { return "\n" }, func() string { return "\r\n" }, func() string { return " \n\t" }, func() string { return " " }, func() string { return "\u00a0" }, func() string { return "\u3000" },
		func() string { return "." }, func() string { return "-" }, func() string { return "–" }, func() string { return "−" }, func() string { return "_" },
		func() string { return "密码" }, func() string { return "卡号" }, func() string { return "数据库：" }, func() string { return "パスワード" }, func() string { return "验证码是" },
		func() string { return "password" }, func() string { return "Password:" }, func() string { return "passwordField" }, func() string { return "api_key" }, func() string { return "API-KEY" }, func() string { return "OPENAI_API_KEY" },
		func() string { return "otp" }, func() string { return "robots" }, func() string { return "2FA" }, func() string { return "one-time code" }, func() string { return "cvv" }, func() string { return "access token" }, func() string { return "seed phrase" },
		func() string { return "KELVIN\u212a" }, func() string { return "ſ" }, func() string { return "İ" },
		func() string { return "4111 1111 1111 1111" }, func() string { return "4111-1111-1111-1112" }, func() string { return "6222021234567890123" }, func() string { return "４１１１１１１１１１１１１１１１" },
		func() string { return randTok(1+rng.Intn(4), "0123456789") }, func() string { return randTok(4+rng.Intn(16), "0123456789") },
		func() string { return randTok(1+rng.Intn(6), alnum) }, func() string { return randTok(16+rng.Intn(30), alnum) }, func() string { return randTok(36, alnum) }, func() string { return randTok(40, alnum+"/+") },
		func() string { return randTok(20+rng.Intn(280), "abcdefghijklmnopqrstuvwxyz-_") }, func() string { return randTok(20+rng.Intn(40), alnum+"_-") },
		func() string { return randTok(16+rng.Intn(48), alnum+"+/=") },
		func() string { return "desk-" }, func() string { return "task-" }, func() string { return "中" }, func() string { return "の" },
	}
	for i := 0; i < 400000; i++ {
		k := 1 + rng.Intn(9)
		var sb strings.Builder
		for j := 0; j < k; j++ {
			sb.WriteString(frag[rng.Intn(len(frag))]())
		}
		emit(sb.String())
	}
	fmt.Printf("inputs: %d (datasets %d, test literals %d, fuzz %d)\n", n, a, b-a, n-b)
}

type ref struct {
	Text  string `json:"text"`
	Count int    `json:"count"`
	L4    bool   `json:"l4"`
}

func cmp(in, sw string) {
	fi, _ := os.Open(in)
	fs, _ := os.Open(sw)
	si := bufio.NewScanner(fi)
	ss := bufio.NewScanner(fs)
	si.Buffer(make([]byte, 1<<20), 1<<26)
	ss.Buffer(make([]byte, 1<<20), 1<<26)
	type stat struct{ text, count, l4, shown int }
	var A, B, Af, Bf stat // Af/Bf：输入含 İ(U+0130)、ſ(U+017F)、K(U+212A) 的部分，单独统计
	total, redacted, l4true, folded := 0, 0, 0, 0
	for si.Scan() && ss.Scan() {
		total++
		var text string
		json.Unmarshal(si.Bytes(), &text)
		var r ref
		json.Unmarshal(ss.Bytes(), &r)
		if r.Count > 0 {
			redacted++
		}
		if r.L4 {
			l4true++
		}
		check := func(name string, st *stat, red func(string) (string, int), l4 func(string) bool) {
			t, c := red(text)
			bad := false
			if t != r.Text {
				st.text++
				bad = true
			}
			if c != r.Count {
				st.count++
				bad = true
			}
			if l4(r.Text) != r.L4 {
				st.l4++
				bad = true
			}
			if bad && st.shown < 12 {
				st.shown++
				fmt.Printf("DIFF[%s] #%d in=%q\n  swift=%q (%d, l4=%v)\n  go   =%q (%d, l4=%v)\n", name, total, text, r.Text, r.Count, r.L4, t, c, l4(r.Text))
			}
		}
		if strings.ContainsAny(text, "\u0130\u017f\u212a") {
			folded++
			Af.shown, Bf.shown = 99, 99
			check("A", &Af, textrules.RedactA, textrules.L4A)
			check("B", &Bf, textrules.RedactB, textrules.L4B)
			continue
		}
		check("A", &A, textrules.RedactA, textrules.L4A)
		check("B", &B, textrules.RedactB, textrules.L4B)
	}
	fmt.Printf("total=%d  Swift 判定：有替换=%d  L4=%d\n", total, redacted, l4true)
	fmt.Printf("其中含特殊大小写折叠字符（İ ſ K）的输入=%d：A 文本/计数/L4 不一致=%d/%d/%d；B=%d/%d/%d\n", folded, Af.text, Af.count, Af.l4, Bf.text, Bf.count, Bf.l4)
	fmt.Println("以下为不含这三个字符的输入：")
	fmt.Printf("方式 A（regexp2 回溯引擎）: 文本不一致=%d 计数不一致=%d L4 不一致=%d\n", A.text, A.count, A.l4)
	fmt.Printf("方式 B（标准库 RE2 + 守卫）: 文本不一致=%d 计数不一致=%d L4 不一致=%d\n", B.text, B.count, B.l4)
}

func main() {
	switch os.Args[1] {
	case "gen":
		gen(os.Args[2], os.Args[3], os.Args[4])
	case "cmp":
		cmp(os.Args[2], os.Args[3])
	}
}
