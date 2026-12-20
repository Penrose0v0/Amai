package memorygen

import (
	"regexp"
	"testing"
)

// vecTimeTwoDigitYearQuirk：Foundation 把 12000–12099 年当成两位年份（"12026-10-19T03:04:05Z" 解析为 2026 年，
// 12099 年解析为 1999 年；11999、12100 年都正常）。这是 Apple 实现里的怪癖，结果还随当前日期的世纪窗口变化，
// 模型也不会写五位数的年份：不模仿，按条豁免并计数。
var vecTimeTwoDigitYearQuirk = regexp.MustCompile(`^\s*120[0-9]{2}\D`)

// TestVectorsTime：工具里的时间解析与格式（ObservationTools.parse / format），testdata/spec/memorygen/time.jsonl。
//   - parse：ISO 8601（ISO8601DateFormatter 的默认选项）、三种本地格式与只给日期；endOfDay 时只给日期取次日 0 点；
//     含夏令时切换前后、非法日期、多余空白等输入。解析不了时 out 为 null。
//   - format：本地时间到秒（小数秒舍去）。
func TestVectorsTime(t *testing.T) {
	type row struct {
		Op       string  `json:"op"`
		Text     string  `json:"text"`
		TimeZone string  `json:"tz"`
		EndOfDay bool    `json:"endOfDay"`
		T        float64 `json:"t"`
		Out      any     `json:"out"`
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "time.jsonl")
	counts := map[string]int{}
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		counts[r.Op]++
		location := vecLocation(t, r.TimeZone)
		switch r.Op {
		case "parse":
			if vecTimeTwoDigitYearQuirk.MatchString(r.Text) {
				counts["exempted"]++
				continue
			}
			got, ok := ParseToolTime(r.Text, location, r.EndOfDay)
			switch want := r.Out.(type) {
			case nil:
				if ok {
					failures.add("parse(%q, %s, endOfDay=%v) = %v, want nil", r.Text, r.TimeZone, r.EndOfDay, vecSeconds(got))
				}
			case float64:
				if !ok || vecSeconds(got) != want {
					failures.add("parse(%q, %s, endOfDay=%v) = %v (%v), want %v", r.Text, r.TimeZone, r.EndOfDay, vecSeconds(got), ok, want)
				}
			default:
				t.Fatalf("unexpected out %v", r.Out)
			}
		case "format":
			want, _ := r.Out.(string)
			if got := FormatToolTime(vecTime(r.T), location); got != want {
				failures.add("format(%v, %s) = %q, want %q", r.T, r.TimeZone, got, want)
			}
		default:
			t.Fatalf("unknown op %q", r.Op)
		}
	}
	failures.done(len(lines))
	if counts["exempted"] > 8 {
		t.Errorf("%d parse vectors exempted, expected at most 8", counts["exempted"])
	}
	t.Logf("time: %v", counts)
}
