package mcpserver

import (
	"encoding/json"
	"math"
	"testing"
	"time"
)

// 期望值是 Swift 的 JSONEncoder（.prettyPrinted, .sortedKeys, .withoutEscapingSlashes；日期 .iso8601）在本机
// （swift-foundation，2026-12-15）对同样的值的输出，逐字节抄下。
var tenth = 0.1

func TestSwiftJSON_MatchesTheSwiftEncoder(t *testing.T) {
	value := object{
		"b": []any{},
		"c": map[string]string{"Z": "1", "a": "2", "_x": "3", "é": "4", "B2": "5", "b10": "6", "b9": "7"},
		"e": tenth + 0.2, // 运行时相加（常量折叠会得到 0.3）
		"f": time.Unix(1_792_378_800, 750_000_000),
		"n": []any{[]any{}, []any{1}},
		"s": "a/b\"\\\n\t\x01\x7f\u2028中😀<>&'",
	}
	want := "{\n" +
		"  \"b\" : [\n\n  ],\n" +
		"  \"c\" : {\n    \"B2\" : \"5\",\n    \"Z\" : \"1\",\n    \"_x\" : \"3\",\n    \"a\" : \"2\",\n    \"b10\" : \"6\",\n    \"b9\" : \"7\",\n    \"é\" : \"4\"\n  },\n" +
		"  \"e\" : 0.30000000000000004,\n" +
		"  \"f\" : \"2026-10-19T03:00:00Z\",\n" +
		"  \"n\" : [\n    [\n\n    ],\n    [\n      1\n    ]\n  ],\n" +
		"  \"s\" : \"a/b\\\"\\\\\\n\\t\\u0001\x7f\u2028中😀<>&'\"\n" +
		"}"
	if got := encodeSwiftJSON(value); got != want {
		t.Fatalf("got:\n%s\nwant:\n%s", got, want)
	}
	if got := encodeSwiftJSON(object{"results": []object{}}); got != "{\n  \"results\" : [\n\n  ]\n}" {
		t.Fatalf("empty results: %q", got)
	}
	if got := encodeSwiftJSON(object{"x": map[string]string{}}); got != "{\n  \"x\" : {\n\n  }\n}" {
		t.Fatalf("empty object: %q", got)
	}
	if got := encodeSwiftJSON([]any{"\b\f\r\x1f\x1b\x00"}); got != "[\n  \"\\b\\f\\r\\u001f\\u001b\\u0000\"\n]" {
		t.Fatalf("control characters: %q", got)
	}
	dates := encodeSwiftJSON([]any{time.Unix(-2, 500_000_000), time.Unix(1_792_378_800, 999_900_000)})
	if dates != "[\n  \"1969-12-31T23:59:58Z\",\n  \"2026-10-19T03:00:00Z\"\n]" {
		t.Fatalf("dates: %q", dates)
	}
	numbers := []float64{1e-7, 1e21, 123456789012.5, 0.5, 1, 100, 1e16, 12345678901234567, 0.0001, 0.00001, 5e-324, 1e15, 9007199254740993, math.Copysign(0, -1), 0.1}
	want = "1e-07 1e+21 123456789012.5 0.5 1 100 1e+16 1.2345678901234568e+16 0.0001 1e-05 5e-324 1000000000000000 9007199254740992 -0 0.1"
	got := ""
	for i, n := range numbers {
		if i > 0 {
			got += " "
		}
		got += formatSwiftDouble(n)
	}
	if got != want {
		t.Fatalf("numbers:\n got  %s\n want %s", got, want)
	}
	// 输出始终是合法的 JSON。
	var decoded any
	if err := json.Unmarshal([]byte(encodeSwiftJSON(value)), &decoded); err != nil {
		t.Fatal(err)
	}
}
