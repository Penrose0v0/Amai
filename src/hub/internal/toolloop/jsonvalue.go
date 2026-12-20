package toolloop

import (
	"errors"
	"log/slog"
	"math"
	"math/big"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// 工具参数与 schema 使用的 JSON 值。对应 Sources/AmaiAgent/JSONValue.swift。
//
// 校验与执行用的是同一份解析结果，不会出现"校验的是一份、执行的是另一份"。
//
// Swift 版本建在 Foundation 的 JSONSerialization 上，这里的解析器与输出照它的行为写
// （testdata/spec/agent/json.jsonl 是参照输出）。与标准库 encoding/json 不同的地方：
//   - 数字分成整数与小数：没有小数部分、且在 int64 范围内的数是整数（`5.0`、`1e2` 也是）；
//   - 数组与对象允许结尾多一个逗号；重复的键取第一个；
//   - 嵌套超过 512 层、孤立的代理项转义、非法的 UTF-8 一律是解析失败，不做替换；
//   - 文本开头的一个 BOM 被跳过；字符串开头的一个 U+FEFF 被丢弃。
//
// 已知的、被接受的差异见 parseNumber 与 lessKey 的注释。

// Kind 是 JSON 值的类别。
type Kind int

const (
	KindNull Kind = iota
	KindBool
	// 没有小数部分、且在 int64 范围内的数。
	KindInteger
	KindNumber
	KindString
	KindArray
	KindObject
)

// Value 是一个 JSON 值。零值是 null。值不可变：不要修改 ArrayValue / ObjectValue 返回的容器。
type Value struct {
	kind Kind
	b    bool
	i    int64
	n    float64
	s    string
	a    []Value
	o    map[string]Value
}

func Null() Value                           { return Value{} }
func Bool(v bool) Value                     { return Value{kind: KindBool, b: v} }
func Integer(v int64) Value                 { return Value{kind: KindInteger, i: v} }
func Number(v float64) Value                { return Value{kind: KindNumber, n: v} }
func String(v string) Value                 { return Value{kind: KindString, s: v} }
func Array(items ...Value) Value            { return Value{kind: KindArray, a: items} }
func Object(m map[string]Value) Value       { return Value{kind: KindObject, o: m} }
func (v Value) Kind() Kind                  { return v.kind }
func (v Value) LogValue() slog.Value        { return slog.StringValue(redactedLogValue) }
func (v Value) StringValue() (string, bool) { return v.s, v.kind == KindString }
func (v Value) BoolValue() (bool, bool)     { return v.b, v.kind == KindBool }

// 内容类型在日志里的固定占位。
const redactedLogValue = "[content]"

// IntValue 是整数，或没有小数部分的数（`5.0`）。
func (v Value) IntValue() (int64, bool) {
	switch v.kind {
	case KindInteger:
		return v.i, true
	case KindNumber:
		return exactInt(v.n)
	default:
		return 0, false
	}
}

// DoubleValue 是任何数。
func (v Value) DoubleValue() (float64, bool) {
	switch v.kind {
	case KindInteger:
		return float64(v.i), true
	case KindNumber:
		return v.n, true
	default:
		return 0, false
	}
}

func (v Value) ArrayValue() ([]Value, bool) { return v.a, v.kind == KindArray }

func (v Value) ObjectValue() (map[string]Value, bool) { return v.o, v.kind == KindObject }

// exactInt 对应 Swift 的 Int(exactly: Double)。
func exactInt(f float64) (int64, bool) {
	if f != math.Trunc(f) || f < -9223372036854775808.0 || f >= 9223372036854775808.0 {
		return 0, false
	}
	return int64(f), true
}

// sameString 对应 Swift 的 String ==：按 Unicode 规范等价比较（"é" 的两种写法相等）。
func sameString(a, b string) bool {
	return a == b || norm.NFC.String(a) == norm.NFC.String(b)
}

// Equal 对应 Swift 合成的 ==：类别相同且内容相等（整数 1 与小数 1.0 不相等）。
func (v Value) Equal(o Value) bool {
	if v.kind != o.kind {
		return false
	}
	switch v.kind {
	case KindNull:
		return true
	case KindBool:
		return v.b == o.b
	case KindInteger:
		return v.i == o.i
	case KindNumber:
		return v.n == o.n
	case KindString:
		return sameString(v.s, o.s)
	case KindArray:
		if len(v.a) != len(o.a) {
			return false
		}
		for i := range v.a {
			if !v.a[i].Equal(o.a[i]) {
				return false
			}
		}
		return true
	default:
		if len(v.o) != len(o.o) {
			return false
		}
		for key, member := range v.o {
			other, ok := o.o[key]
			if !ok || !member.Equal(other) {
				return false
			}
		}
		return true
	}
}

// isSameJSON 按 JSON 的语义比较：`1` 与 `1.0` 相等。用于 enum 校验。
func (v Value) isSameJSON(o Value) bool {
	if a, ok := v.DoubleValue(); ok {
		if b, ok := o.DoubleValue(); ok {
			return a == b
		}
	}
	return v.Equal(o)
}

// ErrInvalidJSON 对应 JSONValue.ParseError.invalidJSON。
var ErrInvalidJSON = errors.New("agent: invalid JSON")

// ParseJSON 解析一段 JSON 文本（允许顶层是任意 JSON 值）。
func ParseJSON(text string) (Value, error) {
	if !utf8.ValidString(text) {
		return Value{}, ErrInvalidJSON
	}
	p := jsonParser{s: strings.TrimPrefix(text, byteOrderMark)}
	p.skipSpace()
	value, ok := p.value(0)
	if !ok {
		return Value{}, ErrInvalidJSON
	}
	p.skipSpace()
	if p.pos != len(p.s) {
		return Value{}, ErrInvalidJSON
	}
	return value, nil
}

// U+FEFF。
const byteOrderMark = "\xEF\xBB\xBF"

// 值所在的嵌套深度上限（顶层是 0）。
const maxJSONDepth = 512

type jsonParser struct {
	s   string
	pos int
}

func (p *jsonParser) skipSpace() {
	for p.pos < len(p.s) {
		switch p.s[p.pos] {
		case ' ', '\t', '\n', '\r':
			p.pos++
		default:
			return
		}
	}
}

func (p *jsonParser) literal(word string) bool {
	if strings.HasPrefix(p.s[p.pos:], word) {
		p.pos += len(word)
		return true
	}
	return false
}

func (p *jsonParser) value(depth int) (Value, bool) {
	if depth > maxJSONDepth || p.pos >= len(p.s) {
		return Value{}, false
	}
	switch c := p.s[p.pos]; {
	case c == '{':
		return p.object(depth)
	case c == '[':
		return p.array(depth)
	case c == '"':
		s, ok := p.str()
		return String(s), ok
	case c == 't':
		return Bool(true), p.literal("true")
	case c == 'f':
		return Bool(false), p.literal("false")
	case c == 'n':
		return Null(), p.literal("null")
	case c == '-' || (c >= '0' && c <= '9'):
		return p.number()
	default:
		return Value{}, false
	}
}

func (p *jsonParser) array(depth int) (Value, bool) {
	p.pos++ // [
	items := []Value{}
	for {
		p.skipSpace()
		if p.pos >= len(p.s) {
			return Value{}, false
		}
		// 空数组，或结尾多出的一个逗号之后。
		if p.s[p.pos] == ']' {
			p.pos++
			return Array(items...), true
		}
		item, ok := p.value(depth + 1)
		if !ok {
			return Value{}, false
		}
		items = append(items, item)
		p.skipSpace()
		if p.pos >= len(p.s) {
			return Value{}, false
		}
		switch p.s[p.pos] {
		case ',':
			p.pos++
		case ']':
			p.pos++
			return Array(items...), true
		default:
			return Value{}, false
		}
	}
}

func (p *jsonParser) object(depth int) (Value, bool) {
	p.pos++ // {
	members := map[string]Value{}
	for {
		p.skipSpace()
		if p.pos >= len(p.s) {
			return Value{}, false
		}
		if p.s[p.pos] == '}' {
			p.pos++
			return Object(members), true
		}
		if p.s[p.pos] != '"' {
			return Value{}, false
		}
		key, ok := p.str()
		if !ok {
			return Value{}, false
		}
		p.skipSpace()
		if p.pos >= len(p.s) || p.s[p.pos] != ':' {
			return Value{}, false
		}
		p.pos++
		p.skipSpace()
		member, ok := p.value(depth + 1)
		if !ok {
			return Value{}, false
		}
		// Swift 的字典按规范等价认键（"é" 的两种写法是同一个键）：这里把键规范化成 NFC，查找与校验因此与 Swift 一致。
		// 重复的键取第一个。
		key = norm.NFC.String(key)
		if _, exists := members[key]; !exists {
			members[key] = member
		}
		p.skipSpace()
		if p.pos >= len(p.s) {
			return Value{}, false
		}
		switch p.s[p.pos] {
		case ',':
			p.pos++
		case '}':
			p.pos++
			return Object(members), true
		default:
			return Value{}, false
		}
	}
}

func (p *jsonParser) hex4() (rune, bool) {
	if p.pos+4 > len(p.s) {
		return 0, false
	}
	var r rune
	for _, c := range []byte(p.s[p.pos : p.pos+4]) {
		switch {
		case c >= '0' && c <= '9':
			r = r<<4 | rune(c-'0')
		case c >= 'a' && c <= 'f':
			r = r<<4 | rune(c-'a'+10)
		case c >= 'A' && c <= 'F':
			r = r<<4 | rune(c-'A'+10)
		default:
			return 0, false
		}
	}
	p.pos += 4
	return r, true
}

func (p *jsonParser) str() (string, bool) {
	p.pos++ // "
	var b strings.Builder
	for {
		if p.pos >= len(p.s) {
			return "", false
		}
		c := p.s[p.pos]
		switch {
		case c == '"':
			p.pos++
			// Foundation 从字节建字符串时丢掉开头的一个 BOM。
			return strings.TrimPrefix(b.String(), byteOrderMark), true
		case c < 0x20:
			return "", false
		case c != '\\':
			b.WriteByte(c)
			p.pos++
		default:
			p.pos++
			if p.pos >= len(p.s) {
				return "", false
			}
			escape := p.s[p.pos]
			p.pos++
			switch escape {
			case '"', '\\', '/':
				b.WriteByte(escape)
			case 'b':
				b.WriteByte('\b')
			case 'f':
				b.WriteByte('\f')
			case 'n':
				b.WriteByte('\n')
			case 'r':
				b.WriteByte('\r')
			case 't':
				b.WriteByte('\t')
			case 'u':
				r, ok := p.hex4()
				if !ok {
					return "", false
				}
				switch {
				case r >= 0xD800 && r <= 0xDBFF:
					if !strings.HasPrefix(p.s[p.pos:], `\u`) {
						return "", false
					}
					p.pos += 2
					low, ok := p.hex4()
					if !ok || low < 0xDC00 || low > 0xDFFF {
						return "", false
					}
					r = 0x10000 + (r-0xD800)<<10 + (low - 0xDC00)
				case r >= 0xDC00 && r <= 0xDFFF:
					return "", false
				}
				b.WriteRune(r)
			default:
				return "", false
			}
		}
	}
}

// number 解析一个数字字面量，并按 Foundation 的方式分成整数与小数。
//
// 已知的、被接受的差异：整数部分与小数部分合计超过 17 个字符、又不是 int64 / uint64 范围内的纯整数的字面量，
// Foundation 走 NSDecimalNumber，那条路径有不少不成章法的结果（`12345678901234567.5` 得到整数
// 12345678901234567；转成 Double 时可能差一个 ulp）。这里对这类字面量做精确的十进制判断：
// 数值是整数且在 int64 范围内就是整数，否则取最接近的 float64；只保留"十进制指数超出 −128…127 时解析失败"这一条。
// 工具参数里的标识都是字符串，这么长的数字字面量实际不会出现；向量测试对这一类单独计数。
func (p *jsonParser) number() (Value, bool) {
	start := p.pos
	digits := func() int {
		begin := p.pos
		for p.pos < len(p.s) && p.s[p.pos] >= '0' && p.s[p.pos] <= '9' {
			p.pos++
		}
		return p.pos - begin
	}
	negative := p.s[p.pos] == '-'
	if negative {
		p.pos++
	}
	intStart := p.pos
	if digits() == 0 || (p.s[intStart] == '0' && p.pos-intStart > 1) {
		return Value{}, false
	}
	intDigits := p.s[intStart:p.pos]
	fraction := ""
	if p.pos < len(p.s) && p.s[p.pos] == '.' {
		p.pos++
		fractionStart := p.pos
		if digits() == 0 {
			return Value{}, false
		}
		fraction = p.s[fractionStart:p.pos]
	}
	mantissaEnd := p.pos
	exponent := ""
	if p.pos < len(p.s) && (p.s[p.pos] == 'e' || p.s[p.pos] == 'E') {
		p.pos++
		exponentStart := p.pos
		if p.pos < len(p.s) && (p.s[p.pos] == '+' || p.s[p.pos] == '-') {
			p.pos++
		}
		if digits() == 0 {
			return Value{}, false
		}
		exponent = p.s[exponentStart:p.pos]
	}
	literal := p.s[start:p.pos]
	digitCount := mantissaEnd - start

	if fraction == "" && exponent == "" {
		if negative && digitCount <= 19 {
			if v, err := strconv.ParseInt(literal, 10, 64); err == nil {
				return Integer(v), true
			}
		} else if !negative && digitCount <= 20 {
			if v, err := strconv.ParseUint(literal, 10, 64); err == nil {
				if v <= math.MaxInt64 {
					return Integer(int64(v)), true
				}
				return Number(float64(v)), true
			}
		}
	}

	if digitCount > 17 {
		return parseLongNumber(literal, negative, intDigits, fraction, exponent)
	}
	f, err := strconv.ParseFloat(literal, 64)
	if (err != nil && !errors.Is(err, strconv.ErrRange)) || math.IsInf(f, 0) || math.IsNaN(f) {
		return Value{}, false
	}
	if i, ok := exactInt(f); ok {
		return Integer(i), true
	}
	return Number(f), true
}

// parseLongNumber 处理超过 17 个字符的字面量：精确的十进制判断（见 number 的注释）。
func parseLongNumber(literal string, negative bool, intDigits, fraction, exponent string) (Value, bool) {
	exp := int64(0)
	if exponent != "" {
		parsed, err := strconv.ParseInt(exponent, 10, 64)
		if err != nil {
			return Value{}, false
		}
		exp = parsed
	}
	mantissaDigits := strings.TrimLeft(intDigits+fraction, "0")
	exp10 := exp - int64(len(fraction))
	// Decimal 的尾数最多 38 位，多出的位数并进指数。
	if extra := len(mantissaDigits) - 38; extra > 0 {
		exp10 += int64(extra)
	}
	if mantissaDigits != "" && (exp10 > 127 || exp10 < -128) {
		return Value{}, false
	}
	if mantissaDigits == "" {
		return Integer(0), true
	}
	mantissa, _ := new(big.Int).SetString(mantissaDigits, 10)
	scale := exp - int64(len(fraction))
	integral := true
	if scale >= 0 {
		mantissa.Mul(mantissa, new(big.Int).Exp(big.NewInt(10), big.NewInt(scale), nil))
	} else {
		divisor := new(big.Int).Exp(big.NewInt(10), big.NewInt(-scale), nil)
		quotient, remainder := new(big.Int).QuoRem(mantissa, divisor, new(big.Int))
		if remainder.Sign() == 0 {
			mantissa = quotient
		} else {
			integral = false
		}
	}
	if integral {
		if negative {
			mantissa.Neg(mantissa)
		}
		if mantissa.IsInt64() {
			return Integer(mantissa.Int64()), true
		}
	}
	f, err := strconv.ParseFloat(literal, 64)
	if (err != nil && !errors.Is(err, strconv.ErrRange)) || math.IsInf(f, 0) {
		return Value{}, false
	}
	return Number(f), true
}

// CanonicalJSON 是键排好序的紧凑 JSON 文本：同一个值总是得到同样的字节，用于摘要。
// 对应 JSONValue.canonicalJSON（JSONSerialization 的 sortedKeys + withoutEscapingSlashes）。
// 含有非有限的数时得到 "null"（与 Swift 相同：序列化失败）。
func (v Value) CanonicalJSON() string {
	var b strings.Builder
	if !v.writeCanonical(&b) {
		return "null"
	}
	return b.String()
}

func (v Value) writeCanonical(b *strings.Builder) bool {
	switch v.kind {
	case KindNull:
		b.WriteString("null")
	case KindBool:
		b.WriteString(strconv.FormatBool(v.b))
	case KindInteger:
		b.WriteString(strconv.FormatInt(v.i, 10))
	case KindNumber:
		if math.IsInf(v.n, 0) || math.IsNaN(v.n) {
			return false
		}
		// Foundation 用 %.17g 写 Double。
		b.WriteString(strconv.FormatFloat(v.n, 'g', 17, 64))
	case KindString:
		writeJSONString(b, v.s)
	case KindArray:
		b.WriteByte('[')
		for i, item := range v.a {
			if i > 0 {
				b.WriteByte(',')
			}
			if !item.writeCanonical(b) {
				return false
			}
		}
		b.WriteByte(']')
	case KindObject:
		keys := make([]string, 0, len(v.o))
		for key := range v.o {
			keys = append(keys, key)
		}
		sort.Slice(keys, func(i, j int) bool { return lessKey(keys[i], keys[j]) })
		b.WriteByte('{')
		for i, key := range keys {
			if i > 0 {
				b.WriteByte(',')
			}
			writeJSONString(b, key)
			b.WriteByte(':')
			if !v.o[key].writeCanonical(b) {
				return false
			}
		}
		b.WriteByte('}')
	}
	return true
}

func writeJSONString(b *strings.Builder, s string) {
	const hex = "0123456789abcdef"
	b.WriteByte('"')
	for i := 0; i < len(s); i++ {
		switch c := s[i]; c {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if c < 0x20 {
				b.WriteString(`\u00`)
				b.WriteByte(hex[c>>4])
				b.WriteByte(hex[c&0xF])
			} else {
				b.WriteByte(c)
			}
		}
	}
	b.WriteByte('"')
}

// ASCII 标点在 Foundation 排序里的先后（实测，testdata/spec/agent/json.jsonl）：空格最前，然后是这些标点，再是数字、字母。
const keyPunctuationOrder = " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$"

type keyToken struct {
	// 0：标点；1：一串数字；2：字母；3：其他（非 ASCII）。
	class int
	// 标点的名次、字母的序号（不分大小写）或码位。
	rank int
	// 数字串去掉前导零之后的部分。
	digits string
	// 决胜用：字母是否大写；数字串的原始长度。
	upper  bool
	length int
}

func keyTokens(key string) []keyToken {
	var tokens []keyToken
	for i := 0; i < len(key); {
		c := key[i]
		switch {
		case c >= '0' && c <= '9':
			j := i
			for j < len(key) && key[j] >= '0' && key[j] <= '9' {
				j++
			}
			tokens = append(tokens, keyToken{class: 1, digits: strings.TrimLeft(key[i:j], "0"), length: j - i})
			i = j
			continue
		case c >= 'a' && c <= 'z':
			tokens = append(tokens, keyToken{class: 2, rank: int(c - 'a')})
		case c >= 'A' && c <= 'Z':
			tokens = append(tokens, keyToken{class: 2, rank: int(c - 'A'), upper: true})
		case c < 0x80:
			if rank := strings.IndexByte(keyPunctuationOrder, c); rank >= 0 {
				tokens = append(tokens, keyToken{class: 0, rank: rank})
			}
			// 控制字符在排序里可忽略。
		default:
			r, size := utf8.DecodeRuneInString(key[i:])
			tokens = append(tokens, keyToken{class: 3, rank: int(r)})
			i += size
			continue
		}
		i++
	}
	return tokens
}

// lessKey 是对象的键在 CanonicalJSON 里的先后。
//
// JSONSerialization 的 sortedKeys 不是按码位排的：它用本地化的比较（数字串按数值、不分大小写、同名时小写在前、
// 标点按排序规则表）。这里对 ASCII 的键照实测结果实现：
//  1. 逐个比较：标点 < 数字串（按数值）< 字母（不分大小写）；先结束的在前；
//  2. 都相同时，看第一个有差别的位置：字母是小写的在前，数字串是短的（前导零少的）在前；
//  3. 仍然相同时按字节比较。
//
// 已知的、被接受的差异：含非 ASCII 字符或控制字符的键，这里按码位排在字母之后，与 Foundation 的排序规则表不一致。
// 工具定义里的键都是 ASCII 标识符；向量测试对这一类单独计数。
func lessKey(a, b string) bool {
	ta, tb := keyTokens(a), keyTokens(b)
	tie := 0
	for i := 0; i < len(ta) && i < len(tb); i++ {
		x, y := ta[i], tb[i]
		if x.class != y.class {
			return x.class < y.class
		}
		if x.class == 1 {
			if len(x.digits) != len(y.digits) {
				return len(x.digits) < len(y.digits)
			}
			if x.digits != y.digits {
				return x.digits < y.digits
			}
			if tie == 0 && x.length != y.length {
				tie = map[bool]int{true: -1, false: 1}[x.length < y.length]
			}
			continue
		}
		if x.rank != y.rank {
			return x.rank < y.rank
		}
		if tie == 0 && x.upper != y.upper {
			tie = map[bool]int{true: -1, false: 1}[!x.upper]
		}
	}
	if len(ta) != len(tb) {
		return len(ta) < len(tb)
	}
	if tie != 0 {
		return tie < 0
	}
	return a < b
}

// Arguments 是通过了 schema 校验的工具参数（一个 JSON 对象）。对应 ToolArguments。
type Arguments struct {
	values map[string]Value
}

// NewArguments 包住一组成员。不复制 values，调用方之后不得修改它。
func NewArguments(values map[string]Value) Arguments { return Arguments{values: values} }

// LogValue 不输出参数内容。
func (Arguments) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Values 返回全部成员。不要修改返回的 map。
func (a Arguments) Values() map[string]Value { return a.values }

// Get 对应下标访问。
func (a Arguments) Get(key string) (Value, bool) {
	v, ok := a.values[key]
	return v, ok
}

func (a Arguments) String(key string) (string, bool) {
	v, ok := a.values[key]
	if !ok {
		return "", false
	}
	return v.StringValue()
}

func (a Arguments) Int(key string) (int64, bool) {
	v, ok := a.values[key]
	if !ok {
		return 0, false
	}
	return v.IntValue()
}

func (a Arguments) Double(key string) (float64, bool) {
	v, ok := a.values[key]
	if !ok {
		return 0, false
	}
	return v.DoubleValue()
}

func (a Arguments) Bool(key string) (bool, bool) {
	v, ok := a.values[key]
	if !ok {
		return false, false
	}
	return v.BoolValue()
}

// Strings 是字符串数组；有任何一个元素不是字符串时返回 false。
func (a Arguments) Strings(key string) ([]string, bool) {
	v, ok := a.values[key]
	if !ok {
		return nil, false
	}
	items, ok := v.ArrayValue()
	if !ok {
		return nil, false
	}
	strs := make([]string, 0, len(items))
	for _, item := range items {
		s, ok := item.StringValue()
		if !ok {
			return nil, false
		}
		strs = append(strs, s)
	}
	return strs, true
}

// Equal 按内容比较。
func (a Arguments) Equal(o Arguments) bool { return Object(a.values).Equal(Object(o.values)) }

// CanonicalJSON 对应 ToolArguments.canonicalJSON。
func (a Arguments) CanonicalJSON() string {
	if a.values == nil {
		return "{}"
	}
	return Object(a.values).CanonicalJSON()
}
