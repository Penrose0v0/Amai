package mcpserver

import (
	"bytes"
	"encoding/json"
	"math"
	"strconv"
	"strings"
	"time"
	"unicode"
)

// arguments 是 tools/call 的参数。来自外部客户端，任何形状都可能出现：解析失败时当作没有参数。
type arguments map[string]json.RawMessage

func parseArguments(raw json.RawMessage) arguments {
	var args arguments
	if len(raw) == 0 || json.Unmarshal(raw, &args) != nil {
		return arguments{}
	}
	return args
}

// string 对应 Swift 的 `args[key]?.stringValue`：只有 JSON 字符串算数，其他类型当作缺失。
func (a arguments) string(key string) (string, bool) {
	raw, ok := a[key]
	if !ok {
		return "", false
	}
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '"' {
		return "", false
	}
	var s string
	if json.Unmarshal(raw, &s) != nil {
		return "", false
	}
	return s, true
}

// limit 对应 AmaiMCPServer.limit（AmaiMCPServer.swift:230-234）：任何 JSON 数字都夹到 1…50 之内
// （1e300、2^63 这样超出整数范围的值也不出错）；缺失、类型不对、无穷时用默认值。小数向下取整。
func (a arguments) limit(key string, fallback int) int {
	raw, ok := a[key]
	if !ok {
		return fallback
	}
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || !(raw[0] == '-' || (raw[0] >= '0' && raw[0] <= '9')) {
		return fallback
	}
	value, err := strconv.ParseFloat(string(raw), 64)
	if err != nil || math.IsNaN(value) || math.IsInf(value, 0) {
		return fallback
	}
	return int(math.Min(math.Max(math.Floor(value), 1), maxSearchLimit))
}

// trimWhitespace 对应 `trimmingCharacters(in: .whitespaces)`：Unicode 的空格分隔符（Zs）与制表符，不含换行。
func trimWhitespace(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
}

// resolveDay 对应 AmaiMCPServer.resolveDay（AmaiMCPServer+Database.swift:325-346）：
// `YYYY-MM-DD`、`today`、`yesterday`（用户的时区，由 Host 注入）。不是真实日期的写法（2026-13-40、2026-1-5）返回 false。
func resolveDay(text string, now time.Time, location *time.Location) (string, bool) {
	value := strings.ToLower(trimWhitespace(text))
	local := now.In(location)
	switch value {
	case "today":
		return local.Format(time.DateOnly), true
	case "yesterday":
		y, m, d := local.Date()
		return time.Date(y, m, d-1, 12, 0, 0, 0, location).Format(time.DateOnly), true
	}
	// 往返一致才算数：存储里的日期只有补零的一种写法。
	if len(value) != len(time.DateOnly) {
		return "", false
	}
	for i, c := range []byte(value) {
		if i == 4 || i == 7 {
			if c != '-' {
				return "", false
			}
		} else if c < '0' || c > '9' {
			return "", false
		}
	}
	day, err := time.ParseInLocation(time.DateOnly, value, location)
	if err != nil || day.Format(time.DateOnly) != value {
		return "", false
	}
	return value, true
}

// parseTime 对应 AmaiMCPServer.parseTime：ISO 8601 的日期时间，带时区，可以带小数秒。
func parseTime(text string) (time.Time, bool) {
	t, err := time.Parse(time.RFC3339Nano, text)
	if err != nil {
		return time.Time{}, false
	}
	return t, true
}
