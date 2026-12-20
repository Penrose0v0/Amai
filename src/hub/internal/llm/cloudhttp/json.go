// Package cloudhttp 是各云端模型客户端共用的部分：SSE 读取、HTTP 错误到 llm.CallError 的映射、
// 以及照 Foundation 的 JSONSerialization 行为写的 JSON 小工具。
//
// 对应 Sources/AmaiCloud/CloudChat.swift（SSE、CloudChat）与 CloudTextClient.swift（HTTPTransport.standardError）。
// 这里没有任何 Provider 的线上格式；它们在 anthropic、openaicompat、chatgptplan 各自的包里。
package cloudhttp

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"math"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// Swift 侧用 JSONSerialization 把 JSON 读成 [String: Any]，再用 `as? Int` / `as? String` 取值。
// 这里的表示：对象 map[string]any、数组 []any、字符串 string、布尔 bool、null 为 nil；
// 数字分成 int64（没有小数部分、且在 int64 范围内的数，`5.0`、`1e2` 也是）与 float64。
//
// 已知的、被接受的差异：解析用标准库 encoding/json，比 JSONSerialization 严格——结尾多一个逗号、
// 开头的 BOM 在这里是解析失败（Swift 接受）；重复的键这里取最后一个（Swift 取第一个）。
// 云端接口给出的 JSON 都是标准的，这几种写法实际不会出现。

// ParseObject 把一段 JSON 读成对象；不是对象或不是合法的 JSON 时返回 false。对应 SSE.json。
func ParseObject(text string) (map[string]any, bool) {
	value, ok := ParseTopLevel(text)
	if !ok {
		return nil, false
	}
	object, ok := value.(map[string]any)
	return object, ok
}

// ParseTopLevel 把一段 JSON 读成对象或数组。顶层是其他类型（字符串、数字等片段）时返回 false：
// 与不带 fragmentsAllowed 的 JSONSerialization.jsonObject 相同。
func ParseTopLevel(text string) (any, bool) {
	decoder := json.NewDecoder(strings.NewReader(text))
	decoder.UseNumber()
	var raw any
	if err := decoder.Decode(&raw); err != nil {
		return nil, false
	}
	if _, err := decoder.Token(); err != io.EOF {
		return nil, false
	}
	switch raw.(type) {
	case map[string]any, []any:
		return normalize(raw), true
	default:
		return nil, false
	}
}

func normalize(value any) any {
	switch v := value.(type) {
	case json.Number:
		return number(string(v))
	case map[string]any:
		for key, item := range v {
			v[key] = normalize(item)
		}
		return v
	case []any:
		for index, item := range v {
			v[index] = normalize(item)
		}
		return v
	default:
		return value
	}
}

func number(literal string) any {
	if i, err := strconv.ParseInt(literal, 10, 64); err == nil {
		return i
	}
	f, err := strconv.ParseFloat(literal, 64)
	if err != nil {
		// 超出 float64 范围的字面量：ParseFloat 仍给出 ±Inf，这里按 0 处理（不会出现在真实响应里）。
		return float64(0)
	}
	if i, ok := exactInt(f); ok && !(f == 0 && math.Signbit(f)) {
		return i
	}
	return f
}

func exactInt(f float64) (int64, bool) {
	if f != math.Trunc(f) || f < -9.223372036854775808e18 || f >= 9.223372036854775808e18 {
		return 0, false
	}
	return int64(f), true
}

// Object 取对象里的一个对象字段。对应 `dict[key] as? [String: Any]`。
func Object(object map[string]any, key string) (map[string]any, bool) {
	value, ok := object[key].(map[string]any)
	return value, ok
}

// String 取对象里的一个字符串字段。对应 `dict[key] as? String`。
func String(object map[string]any, key string) (string, bool) {
	value, ok := object[key].(string)
	return value, ok
}

// Int 取对象里的一个整数字段（含没有小数部分的数）。对应 `dict[key] as? Int`。
func Int(object map[string]any, key string) (int, bool) {
	switch value := object[key].(type) {
	case int64:
		return int(value), true
	case float64:
		if i, ok := exactInt(value); ok {
			return int(i), true
		}
	}
	return 0, false
}

// Objects 取对象里的一个"对象数组"字段；数组里有任何一个元素不是对象时返回 false。
// 对应 `dict[key] as? [[String: Any]]`。
func Objects(object map[string]any, key string) ([]map[string]any, bool) {
	return AsObjects(object[key])
}

// AsObjects 对应 `value as? [[String: Any]]`。
func AsObjects(value any) ([]map[string]any, bool) {
	items, ok := value.([]any)
	if !ok {
		return nil, false
	}
	objects := make([]map[string]any, len(items))
	for index, item := range items {
		object, ok := item.(map[string]any)
		if !ok {
			return nil, false
		}
		objects[index] = object
	}
	return objects, true
}

// Prefix 取前 n 个字符。Swift 的 String.prefix 按字形簇计，这里按码位计：只用于截断错误说明，差别不影响行为。
func Prefix(text string, n int) string {
	count := 0
	for index := range text {
		if count == n {
			return text[:index]
		}
		count++
	}
	return text
}

// Arguments 是工具调用解析后的参数；格式不对时为空对象。对应 ChatToolCall.arguments。
func Arguments(call llm.ToolCall) map[string]any {
	return ParseObjectOrEmpty(call.ArgumentsJSON)
}

// ParseObjectOrEmpty：空字符串按 `{}`，读不成对象时为空对象。
// 对应流式解析里的 `(try? JSONSerialization.jsonObject(with: raw.isEmpty ? "{}" : raw)) as? [String: Any] ?? [:]`。
func ParseObjectOrEmpty(text string) map[string]any {
	if object, ok := ParseObject(text); ok {
		return object
	}
	return map[string]any{}
}

// Schema 是工具参数的 JSON Schema；parametersJSON 读不出来时用一个空的 object schema。对应 CloudChat.schema。
func Schema(tool llm.ToolSpec) any {
	if schema, ok := ParseTopLevel(tool.ParametersJSON); ok {
		return schema
	}
	return map[string]any{"type": "object", "properties": map[string]any{}}
}

// DataURL 对应 CloudChat.dataURL。
func DataURL(image llm.Image) string {
	return "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(image.JPEG)
}

// Base64 对应 Data.base64EncodedString()。
func Base64(data []byte) string { return base64.StdEncoding.EncodeToString(data) }

// Marshal 把请求体序列化成 JSON。键的顺序与转义方式不影响服务端看到的值。
func Marshal(body any) ([]byte, error) {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(body); err != nil {
		return nil, err
	}
	return bytes.TrimRight(buffer.Bytes(), "\n"), nil
}

// JSONString 是键排好序的紧凑 JSON 文本：同一个值总是得到同样的字节。对应 CloudChat.jsonString
// （JSONSerialization 的 sortedKeys；`/` 被转义成 `\/`，非 ASCII 字符原样输出）。
//
// 工具调用的参数经它规范化之后进入对话历史，之后的每一轮原样发回服务端，所以输出必须稳定。
// 含有无法表示的值时得到 "{}"（与 Swift 相同：序列化失败）。
func JSONString(value any) string {
	var b strings.Builder
	if !writeJSON(&b, value) {
		return "{}"
	}
	return b.String()
}

func writeJSON(b *strings.Builder, value any) bool {
	switch v := value.(type) {
	case nil:
		b.WriteString("null")
	case bool:
		b.WriteString(strconv.FormatBool(v))
	case int:
		b.WriteString(strconv.Itoa(v))
	case int64:
		b.WriteString(strconv.FormatInt(v, 10))
	case float64:
		if math.IsInf(v, 0) || math.IsNaN(v) {
			return false
		}
		if v == 0 && math.Signbit(v) {
			// `-0.0` 在 Foundation 里保持为负零，写出来是 `-0`。
			b.WriteString("-0")
		} else if i, ok := exactInt(v); ok {
			b.WriteString(strconv.FormatInt(i, 10))
		} else {
			// Foundation 用 %.17g 写 Double。
			b.WriteString(strconv.FormatFloat(v, 'g', 17, 64))
		}
	case string:
		writeJSONString(b, v)
	case []any:
		b.WriteByte('[')
		for index, item := range v {
			if index > 0 {
				b.WriteByte(',')
			}
			if !writeJSON(b, item) {
				return false
			}
		}
		b.WriteByte(']')
	case []map[string]any:
		b.WriteByte('[')
		for index, item := range v {
			if index > 0 {
				b.WriteByte(',')
			}
			if !writeJSON(b, item) {
				return false
			}
		}
		b.WriteByte(']')
	case map[string]any:
		keys := make([]string, 0, len(v))
		for key := range v {
			keys = append(keys, key)
		}
		sort.Slice(keys, func(i, j int) bool { return lessKey(keys[i], keys[j]) })
		b.WriteByte('{')
		for index, key := range keys {
			if index > 0 {
				b.WriteByte(',')
			}
			writeJSONString(b, key)
			b.WriteByte(':')
			if !writeJSON(b, v[key]) {
				return false
			}
		}
		b.WriteByte('}')
	default:
		return false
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
		case '/':
			b.WriteString(`\/`)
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

// 键的先后。JSONSerialization 的 sortedKeys 不是按码位排的：它用本地化的比较（数字串按数值、不分大小写、
// 同名时小写在前、标点按排序规则表）。这里与 internal/toolloop 的 CanonicalJSON 用同一套照实测结果写的规则
// （testdata/spec/agent/json.jsonl；llm 不能反过来依赖 agent，所以各有一份）：
//  1. 逐个比较：标点 < 数字串（按数值）< 字母（不分大小写）；先结束的在前；
//  2. 都相同时，看第一个有差别的位置：字母是小写的在前，数字串是短的（前导零少的）在前；
//  3. 仍然相同时按字节比较。
//
// 已知的、被接受的差异：含非 ASCII 字符或控制字符的键按码位排在字母之后，与 Foundation 的排序规则表不一致。
// 工具参数的键都是 ASCII 标识符。

// ASCII 标点在 Foundation 排序里的先后：空格最前，然后是这些标点，再是数字、字母。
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
				tie = 1
				if x.length < y.length {
					tie = -1
				}
			}
			continue
		}
		if x.rank != y.rank {
			return x.rank < y.rank
		}
		if tie == 0 && x.upper != y.upper {
			tie = 1
			if !x.upper {
				tie = -1
			}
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
