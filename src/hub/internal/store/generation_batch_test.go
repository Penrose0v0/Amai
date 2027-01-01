package store

import (
	"testing"
	"time"
)

// 记忆生成决定一批多大时用的两个只读量。

// 同样的内容再次出现不另算一份；第 limit+1 份新内容出现的时刻就是切断的地方。
func TestContentLimitTime_countsDifferentContents(t *testing.T) {
	s := openStore(t)
	for i, text := range []string{"甲", "乙", "甲", "乙", "丙", "丁"} {
		mustWrite(t, s, capture(float64(i*10), withText(text)))
	}
	limit := func(from, to float64, n int) *time.Time {
		t.Helper()
		v, err := s.ContentLimitTime(ctxBg, at(from), at(to), n)
		noError(t, err)
		return v
	}
	if v := limit(0, 100, 2); v == nil || !v.Equal(at(40)) {
		t.Fatalf("third content at %v, want %v", v, at(40))
	}
	// 正好到上限、范围的终点不含在内、没有内容：都不用切。
	for _, v := range []*time.Time{limit(0, 100, 4), limit(0, 40, 2), limit(200, 300, 1)} {
		if v != nil {
			t.Fatalf("unexpected limit at %v", v)
		}
	}
}

// 只看覆盖这一刻、因为超限而没做完的同类运行，取最短的一次；做完的、失败的、别的种类的不算。
func TestShortestExceededRun_coversTheMoment(t *testing.T) {
	s := openStore(t)
	run := func(id, mode string, from, to float64, status AgentRunStatus) {
		t.Helper()
		start, end := at(from), at(to)
		noError(t, s.BeginRun(ctxBg, AgentRunStart{ID: id, Mode: mode, RangeStart: &start, RangeEnd: &end, Executor: "native"}, at(to+1)))
		noError(t, s.FinishRun(ctxBg, id, AgentRunFinish{Status: status}, at(to+2)))
	}
	run("long", "incremental", 100, 900, RunBudget)
	run("short", "incremental", 100, 500, RunTimeout)
	run("steps", "incremental", 600, 800, RunMaxSteps)
	run("done", "incremental", 100, 110, RunCompleted)
	run("failed", "incremental", 100, 120, RunFailed)
	run("day", "day_close", 0, 130, RunBudget)
	for moment, want := range map[float64]time.Duration{
		50: 0, 100: 400 * time.Second, 499: 400 * time.Second, 500: 800 * time.Second,
		600: 200 * time.Second, 850: 800 * time.Second, 900: 0,
	} {
		got, err := s.ShortestExceededRun(ctxBg, "incremental", at(moment))
		noError(t, err)
		if (got - want).Abs() > time.Millisecond {
			t.Errorf("at %v: %v, want %v", moment, got, want)
		}
	}
}
