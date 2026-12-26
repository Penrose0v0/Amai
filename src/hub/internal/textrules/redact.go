package textrules

// 凭据脱敏（RedactionVersion）与凭据字样的判定（L4 规则的文字部分，见 l4.go）。只用标准库的 regexp（RE2，没有环视、没有占有量词）。
// 环视改写成"守卫"：规则 = 锚定的 RE2 主体 + 前一个字符不属于某类 + 后一个字符不属于某类。
// 逐个起点尝试锚定匹配，等价于回溯引擎"第一个能匹配的起点"的语义。
// sk- 规则的"前 256 个字符内出现数字"与银行卡规则的回溯，用几行手写代码表达。

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	// Placeholder 是凭据被替换成的占位符。
	Placeholder = "[已脱敏]"
	skWindow    = 256
	ws          = `\t\n\f\r\p{Z}` // ICU 的 \s
	dashB       = `[\-\x{2010}-\x{2015}\x{2212}]`
	bodyB       = `[A-Za-z0-9_\-\x{2010}-\x{2015}\x{2212}]`
)

func isAlnum(r rune) bool {
	return r < 128 && (r >= '0' && r <= '9' || r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z')
}

// 不区分大小写的规则里，ICU 让字符类 [A-Za-z0-9] 也匹配折叠到 ASCII 字母的 ſ(U+017F) 与 K(U+212A)。
func isAlnumFold(r rune) bool { return isAlnum(r) || r == 0x17f || r == 0x212a }

func isBody(r rune) bool {
	return isAlnum(r) || r == '_' || r == '-' || (r >= 0x2010 && r <= 0x2015) || r == 0x2212
}

type ruleB struct {
	re         *regexp.Regexp // 以 ^ 锚定
	startGuard func(rune) bool
	endGuard   func(rune) bool
	keep       []int // 模板里保留的捕获组（在秘密之前）与之后的捕获组；nil 表示整段替换
	keepAfter  []int
	custom     func(s string) int // 非 nil 时由它在起点处给出匹配长度（-1 表示不匹配）
}

func rb(p string, ci bool, start bool) ruleB {
	flags := ""
	if ci {
		flags = "(?i)"
	}
	r := ruleB{re: regexp.MustCompile(`^` + flags + `(?:` + p + `)`)}
	if start {
		if ci {
			r.startGuard = isAlnumFold
		} else {
			r.startGuard = isAlnum
		}
	}
	return r
}

var skPrefix = regexp.MustCompile(`^[sS]k` + dashB)
var projPrefix = regexp.MustCompile(`^proj` + dashB)

func skMatch(s string) int {
	loc := skPrefix.FindStringIndex(s)
	if loc == nil {
		return -1
	}
	try := func(p int) int {
		// 前瞻：占有地跳过至多 256 个非数字的主体字符，随后必须是数字。
		q, n := p, 0
		for q < len(s) && n < skWindow {
			r, size := utf8.DecodeRuneInString(s[q:])
			if !isBody(r) || (r >= '0' && r <= '9') {
				break
			}
			q += size
			n++
		}
		if q >= len(s) || s[q] < '0' || s[q] > '9' {
			return -1
		}
		// 主体 {20,}
		q, n = p, 0
		for q < len(s) {
			r, size := utf8.DecodeRuneInString(s[q:])
			if !isBody(r) {
				break
			}
			q += size
			n++
		}
		if n < 20 {
			return -1
		}
		return q
	}
	p := loc[1]
	if pl := projPrefix.FindStringIndex(s[p:]); pl != nil {
		if e := try(p + pl[1]); e >= 0 {
			return e
		}
	}
	return try(p)
}

var rulesB = func() []ruleB {
	aws := rb(`((?:aws_?)?secret_?access_?key|aws_?secret_?key)(["']?[`+ws+`]*[:=][`+ws+`]*["']?)[A-Za-z0-9/+]{40}`, true, false)
	aws.endGuard = func(r rune) bool { return isAlnumFold(r) || r == '/' || r == '+' }
	aws.keep = []int{1, 2}
	npm := rb(`npm_[A-Za-z0-9]{36}`, false, true)
	npm.endGuard = isAlnum
	conn := rb(`([A-Za-z][A-Za-z0-9+.\-]{0,31}://[^`+ws+`:/@]+:)[^`+ws+`/@]+(@)`, false, true)
	conn.keep, conn.keepAfter = []int{1}, []int{2}
	sk := ruleB{startGuard: isAlnum, custom: skMatch}
	return []ruleB{
		rb(`-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[`+ws+`]*?\n[ \t]*(?:[A-Za-z0-9+/=]{16,}|[A-Za-z][A-Za-z\-]*:[^\n]*))*(?:[`+ws+`]*?\n[ \t]*-----END [A-Z ]*PRIVATE KEY-----)?`, true, false),
		rb(`[sS5][kK]`+dashB+`[aA@][nN][tT]`+dashB+bodyB+`{16,}`, false, true),
		sk,
		rb(`[sSrR]k_(?:live|test)_[A-Za-z0-9]{16,}`, false, true),
		rb(`[gG]h[pousr]_[A-Za-z0-9]{20,}`, false, true),
		rb(`github_pat_[A-Za-z0-9_]{20,}`, true, true),
		rb(`glpat-[A-Za-z0-9_\-]{20,}`, false, true),
		rb(`hf_[A-Za-z0-9]{30,}`, false, true),
		npm,
		rb(`AK[I1l|]A[0-9A-Z]{16}`, false, true),
		aws,
		rb(`[xX]ox[abprs]`+dashB+`[A-Za-z0-9\-\x{2010}-\x{2015}\x{2212}]{10,}`, false, true),
		rb(`hooks\.slack\.com/services/T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]{16,}`, false, false),
		rb(`A[I1l|]za[0-9A-Za-z_\-]{35}`, false, true),
		rb(`[eE]y[Jj][A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}`, false, true),
		conn,
	}
}()

func (r ruleB) apply(s string) (string, int) {
	var out strings.Builder
	count, last := 0, 0
	prev := rune(-1)
	for i := 0; i < len(s); {
		cur, size := utf8.DecodeRuneInString(s[i:])
		if r.startGuard == nil || prev < 0 || !r.startGuard(prev) {
			end, sub := -1, []int(nil)
			if r.custom != nil {
				if e := r.custom(s[i:]); e > 0 {
					end = i + e
				}
			} else if loc := r.re.FindStringSubmatchIndex(s[i:]); loc != nil && loc[1] > 0 {
				end, sub = i+loc[1], loc
			}
			if end > i && r.endGuard != nil && end < len(s) {
				if nx, _ := utf8.DecodeRuneInString(s[end:]); r.endGuard(nx) {
					end = -1
				}
			}
			if end > i {
				out.WriteString(s[last:i])
				for _, g := range r.keep {
					out.WriteString(s[i+sub[2*g] : i+sub[2*g+1]])
				}
				out.WriteString(Placeholder)
				for _, g := range r.keepAfter {
					out.WriteString(s[i+sub[2*g] : i+sub[2*g+1]])
				}
				count++
				last = end
				prev, _ = utf8.DecodeLastRuneInString(s[:end])
				i = end
				continue
			}
		}
		prev = cur
		i += size
	}
	if count == 0 {
		return s, 0
	}
	out.WriteString(s[last:])
	return out.String(), count
}

// 银行卡候选：(?<![A-Za-z0-9])(?:\d[ \-]?){12,18}\d(?![A-Za-z0-9])，按回溯引擎的尝试顺序手写。
func cardMatch(rs []rune, pos int) int {
	isD := func(i int) bool { return i < len(rs) && unicode.Is(unicode.Nd, rs[i]) }
	var rec func(p, reps int) int
	rec = func(p, reps int) int {
		if reps < 18 && isD(p) {
			if p+1 < len(rs) && (rs[p+1] == ' ' || rs[p+1] == '-') {
				if e := rec(p+2, reps+1); e >= 0 {
					return e
				}
			}
			if e := rec(p+1, reps+1); e >= 0 {
				return e
			}
		}
		if reps >= 12 && isD(p) && (p+1 >= len(rs) || !isAlnum(rs[p+1])) {
			return p + 1
		}
		return -1
	}
	return rec(pos, 0)
}

// Redact 返回脱敏后的文本与替换次数。与 Swift 的 SecretRedactor.redact 逐字节一致（src/proto/conformance/textrules/redaction.jsonl）。
func Redact(text string) (string, int) {
	result, count := text, 0
	for _, r := range rulesB {
		out, n := r.apply(result)
		result = out
		count += n
	}
	rs := []rune(result)
	type span struct{ a, b int }
	var spans []span
	for i := 0; i < len(rs); {
		if i > 0 && isAlnum(rs[i-1]) {
			i++
			continue
		}
		if e := cardMatch(rs, i); e >= 0 {
			spans = append(spans, span{i, e})
			i = e
			continue
		}
		i++
	}
	for i := len(spans) - 1; i >= 0; i-- {
		var digits []int
		for _, c := range rs[spans[i].a:spans[i].b] {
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

var cjkCred = regexp.MustCompile(`密码|口令|验证码|校验码|动态码|助记词|私钥|パスワード|暗証番号|認証コード|秘密鍵`)
var enCred = regexp.MustCompile(`^(?i)(?:pass(?:word|wd|phrase|code)|pwd|otp|2fa|one[- ]time (?:code|password)|verification code|security code|recovery (?:code|key|phrase)|seed phrase|private[_ ]key|secret[_ ]key|api[_ -]?key|access[_ -]?token|client[_ -]?secret|cvv|cvc)`)

// IsCredentialText 报告文字是否命中 L4 的凭据字样（不含"所在应用"这一依据）。输入应当是脱敏后的文字。
func IsCredentialText(text string) bool {
	if cjkCred.MatchString(text) {
		return true
	}
	prev := rune(-1)
	for i := 0; i < len(text); {
		cur, size := utf8.DecodeRuneInString(text[i:])
		if prev < 0 || !isAlnumFold(prev) {
			if loc := enCred.FindStringIndex(text[i:]); loc != nil {
				end := i + loc[1]
				nx := rune(-1)
				if end < len(text) {
					nx, _ = utf8.DecodeRuneInString(text[end:])
				}
				if nx < 0 || !isAlnumFold(nx) {
					return true
				}
			}
		}
		prev = cur
		i += size
	}
	return false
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
