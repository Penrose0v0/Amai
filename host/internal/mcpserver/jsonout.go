package mcpserver

import (
	"math"
	"sort"
	"strconv"
	"strings"
	"time"
)

// 工具结果的 JSON 文本与 Swift 的 JSONEncoder 逐字节一致（AmaiMCPServer.swift:400-405：
// `.prettyPrinted, .sortedKeys, .withoutEscapingSlashes`，日期 `.iso8601`）。外部 Agent 的提示词与解析可能依赖这个格式。
//
// 实测的 Swift 写法（macOS 上的 swift-foundation）：
//   - 缩进两个空格，键值之间是 " : "；空数组是 "[\n\n<缩进>]"，空对象是 "{\n\n<缩进>}"。
//   - 键按 UTF-8 字节序排序。
//   - 字符串只转义 `"`、`\`、\b、\f、\n、\r、\t 与其余控制字符（\u00xx，小写十六进制）；`/` 与非 ASCII 字符原样输出。
//   - 日期是 UTC、精确到秒（向下取整），形如 2026-10-19T03:00:00Z。
//   - 浮点数取最短的往返表示；绝对值小于 1e-4 或不小于 1e16 时用指数形式（1e-05、1e+16）。
//   - Optional 为 nil 的字段不出现（合成的 Encodable 用 encodeIfPresent）——这里由调用方不放进对象表达。

// object 是一个 JSON 对象。值只能是本文件支持的类型。
type object map[string]any

// encodeSwiftJSON 按 Swift 的格式编码。支持 object、[]any、[]object、[]string、string、int、int64、float64、bool、time.Time。
func encodeSwiftJSON(v any) string {
	var b strings.Builder
	writeValue(&b, v, 0)
	return b.String()
}

func writeValue(b *strings.Builder, v any, depth int) {
	switch value := v.(type) {
	case object:
		keys := make([]string, 0, len(value))
		for key := range value {
			keys = append(keys, key)
		}
		sort.Strings(keys) // Go 的字符串比较就是字节序
		writeContainer(b, '{', '}', len(keys), depth, func(i int) {
			writeString(b, keys[i])
			b.WriteString(" : ")
			writeValue(b, value[keys[i]], depth+1)
		})
	case []any:
		writeContainer(b, '[', ']', len(value), depth, func(i int) { writeValue(b, value[i], depth+1) })
	case []object:
		writeContainer(b, '[', ']', len(value), depth, func(i int) { writeValue(b, value[i], depth+1) })
	case []string:
		writeContainer(b, '[', ']', len(value), depth, func(i int) { writeString(b, value[i]) })
	case map[string]string:
		converted := make(object, len(value))
		for key, text := range value {
			converted[key] = text
		}
		writeValue(b, converted, depth)
	case string:
		writeString(b, value)
	case int:
		b.WriteString(strconv.Itoa(value))
	case int64:
		b.WriteString(strconv.FormatInt(value, 10))
	case float64:
		b.WriteString(formatSwiftDouble(value))
	case bool:
		b.WriteString(strconv.FormatBool(value))
	case time.Time:
		writeString(b, formatSwiftDate(value))
	default:
		// 只有本包的代码构造这些值；出现别的类型是编程错误。
		panic("mcpserver: unsupported JSON value")
	}
}

func writeContainer(b *strings.Builder, open, close byte, n, depth int, item func(int)) {
	b.WriteByte(open)
	b.WriteByte('\n')
	if n == 0 {
		b.WriteByte('\n')
	}
	for i := range n {
		b.WriteString(strings.Repeat("  ", depth+1))
		item(i)
		if i < n-1 {
			b.WriteByte(',')
		}
		b.WriteByte('\n')
	}
	b.WriteString(strings.Repeat("  ", depth))
	b.WriteByte(close)
}

const hexDigits = "0123456789abcdef"

func writeString(b *strings.Builder, s string) {
	b.WriteByte('"')
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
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
				b.WriteByte(hexDigits[c>>4])
				b.WriteByte(hexDigits[c&0xf])
			} else {
				b.WriteByte(c)
			}
		}
	}
	b.WriteByte('"')
}

func formatSwiftDouble(v float64) string {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		// Swift 的 JSONEncoder 遇到它们会抛错；这里的数值（置信度）来自数据库，不会出现。
		return "0"
	}
	abs := math.Abs(v)
	if abs != 0 && (abs < 1e-4 || abs >= 1e16) {
		return strconv.FormatFloat(v, 'e', -1, 64)
	}
	return strconv.FormatFloat(v, 'f', -1, 64)
}

func formatSwiftDate(t time.Time) string {
	// 向下取整到秒（time.Unix 的秒数对负的小数部分也是向下取整的）。
	return time.Unix(t.Unix(), 0).UTC().Format("2006-01-02T15:04:05Z")
}
