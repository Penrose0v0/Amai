package textrules

// 方式 A：用支持环视与原子组的回溯引擎（github.com/dlclark/regexp2），规则几乎逐字照搬 Swift 的 NSRegularExpression 写法。
// 唯一的改写：占有量词 X{0,256}+ 写成原子组 (?>X{0,256})。

import (
	"fmt"
	"strings"

	"github.com/dlclark/regexp2"
)

const Placeholder = "[已脱敏]"

const (
	dash        = `[\-\u2010-\u2015\u2212]`
	body        = `[A-Za-z0-9_\-\u2010-\u2015\u2212]`
	bodyNonDig  = `[A-Za-z_\-\u2010-\u2015\u2212]`
	start       = `(?<![A-Za-z0-9])`
	skWindow    = 256
	schemeMaxLn = 32
)

type ruleA struct {
	re       *regexp2.Regexp
	template string
}

func mk(p string, ci bool, tmpl string) ruleA {
	opt := regexp2.None
	if ci {
		opt = regexp2.IgnoreCase
	}
	re := regexp2.MustCompile(p, regexp2.RegexOptions(opt))
	if tmpl == "" {
		tmpl = Placeholder
	}
	return ruleA{re, tmpl}
}

var rulesA = []ruleA{
	mk(`-----BEGIN [A-Z ]*PRIVATE KEY-----(?:\s*?\n[ \t]*(?:[A-Za-z0-9+/=]{16,}|[A-Za-z][A-Za-z\-]*:[^\n]*))*(?:\s*?\n[ \t]*-----END [A-Z ]*PRIVATE KEY-----)?`, true, ""),
	mk(start+`[sS5][kK]`+dash+`[aA@][nN][tT]`+dash+body+`{16,}`, false, ""),
	mk(start+`[sS]k`+dash+`(?:proj`+dash+`)?(?=(?>`+bodyNonDig+fmt.Sprintf(`{0,%d}`, skWindow)+`)[0-9])`+body+`{20,}`, false, ""),
	mk(start+`[sSrR]k_(?:live|test)_[A-Za-z0-9]{16,}`, false, ""),
	mk(start+`[gG]h[pousr]_[A-Za-z0-9]{20,}`, false, ""),
	mk(start+`github_pat_[A-Za-z0-9_]{20,}`, true, ""),
	mk(start+`glpat-[A-Za-z0-9_\-]{20,}`, false, ""),
	mk(start+`hf_[A-Za-z0-9]{30,}`, false, ""),
	mk(start+`npm_[A-Za-z0-9]{36}(?![A-Za-z0-9])`, false, ""),
	mk(start+`AK[I1l|]A[0-9A-Z]{16}`, false, ""),
	mk(`((?:aws_?)?secret_?access_?key|aws_?secret_?key)(["']?\s*[:=]\s*["']?)[A-Za-z0-9/+]{40}(?![A-Za-z0-9/+])`, true, "$1$2"+Placeholder),
	mk(start+`[xX]ox[abprs]`+dash+`[A-Za-z0-9\-\u2010-\u2015\u2212]{10,}`, false, ""),
	mk(`hooks\.slack\.com/services/T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]{16,}`, false, ""),
	mk(start+`A[I1l|]za[0-9A-Za-z_\-]{35}`, false, ""),
	mk(start+`[eE]y[Jj][A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}`, false, ""),
	mk(`(`+start+`[A-Za-z][A-Za-z0-9+.\-]{0,`+fmt.Sprint(schemeMaxLn-1)+`}://[^\s:/@]+:)[^\s/@]+(@)`, false, "$1"+Placeholder+"$2"),
}

var cardA = regexp2.MustCompile(`(?<![A-Za-z0-9])(?:\d[ \-]?){12,18}\d(?![A-Za-z0-9])`, regexp2.None)

var credentialA = regexp2.MustCompile(`密码|口令|验证码|校验码|动态码|助记词|私钥|パスワード|暗証番号|認証コード|秘密鍵|(?<![A-Za-z0-9])(?:pass(?:word|wd|phrase|code)|pwd|otp|2fa|one[- ]time (?:code|password)|verification code|security code|recovery (?:code|key|phrase)|seed phrase|private[_ ]key|secret[_ ]key|api[_ -]?key|access[_ -]?token|client[_ -]?secret|cvv|cvc)(?![A-Za-z0-9])`, regexp2.IgnoreCase)

func countA(re *regexp2.Regexp, s string) int {
	n := 0
	m, _ := re.FindStringMatch(s)
	for m != nil {
		n++
		m, _ = re.FindNextMatch(m)
	}
	return n
}

// RedactA 对应 SecretRedactor.redact。
func RedactA(text string) (string, int) {
	result, count := text, 0
	for _, r := range rulesA {
		if n := countA(r.re, result); n > 0 {
			out, err := r.re.Replace(result, r.template, -1, -1)
			if err == nil {
				result = out
			}
			count += n
		}
	}
	// 银行卡号：从后往前替换通过 Luhn 校验的候选。
	type span struct{ a, b int }
	var spans []span
	rs := []rune(result)
	m, _ := cardA.FindStringMatch(result)
	for m != nil {
		spans = append(spans, span{m.Index, m.Index + m.Length})
		m, _ = cardA.FindNextMatch(m)
	}
	for i := len(spans) - 1; i >= 0; i-- {
		seg := rs[spans[i].a:spans[i].b]
		var digits []int
		for _, c := range seg {
			if d, ok := digitValue(c); ok {
				digits = append(digits, d)
			}
		}
		if len(digits) >= 13 && luhn(digits) {
			rs = append(append(append([]rune{}, rs[:spans[i].a]...), []rune(Placeholder)...), rs[spans[i].b:]...)
			count++
		}
	}
	return string(rs), count
}

func L4A(text string) bool {
	ok, _ := credentialA.MatchString(text)
	return ok
}

func luhn(d []int) bool {
	sum := 0
	for i := 0; i < len(d); i++ {
		v := d[len(d)-1-i]
		if i%2 == 1 {
			v *= 2
			if v > 9 {
				v -= 9
			}
		}
		sum += v
	}
	return sum%10 == 0
}

var _ = strings.Builder{}
