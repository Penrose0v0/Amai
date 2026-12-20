package memorygen

import "testing"

// TestVectorsPlanner：GenerationPlanner.nextRun（默认配置，日历按 tz 字段的时区），testdata/spec/memorygen/planner.jsonl。
// 向量围绕各时区的日界与夏令时切换（含午夜切换、半小时切换的时区）把每个条件推到边界两侧，另加随机组合。
func TestVectorsPlanner(t *testing.T) {
	type out struct {
		Mode  string  `json:"mode"`
		Start float64 `json:"start"`
		End   float64 `json:"end"`
	}
	type row struct {
		TZ       string   `json:"tz"`
		Now      float64  `json:"now"`
		Inc      *float64 `json:"inc"`
		DC       *float64 `json:"dc"`
		Ingested float64  `json:"ingested"`
		NextInc  *float64 `json:"nextInc"`
		NextDC   *float64 `json:"nextDc"`
		Out      *out     `json:"out"`
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "planner.jsonl")
	kinds := map[string]int{}
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		planner := NewPlanner(vecLocation(t, r.TZ))
		run := planner.NextRun(vecTime(r.Now), vecOptionalTime(r.Inc), vecOptionalTime(r.DC), vecTime(r.Ingested),
			vecOptionalTime(r.NextInc), vecOptionalTime(r.NextDC))
		var got *out
		if run != nil {
			got = &out{Mode: string(run.Mode), Start: vecSeconds(run.Start), End: vecSeconds(run.End)}
		}
		switch {
		case got == nil && r.Out == nil:
			kinds["nil"]++
		case got != nil && r.Out != nil && *got == *r.Out:
			kinds[got.Mode]++
		default:
			failures.add("NextRun(%s) = %+v, want %+v", line, got, r.Out)
		}
	}
	failures.done(len(lines))
	t.Logf("planner: %d cases %v", len(lines), kinds)
}
