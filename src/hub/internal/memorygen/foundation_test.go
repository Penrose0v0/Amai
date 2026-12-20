package memorygen

import (
	"testing"
	"time"
)

// 基础部分的冒烟测试。逐值的核对在参照向量（testdata/spec/memorygen）与移植的 Swift 测试里。

func TestFoundationSmoke(t *testing.T) {
	if got := FlattenText("- 第一行\n\t第二行  "); got != "第一行 第二行" {
		t.Errorf("FlattenText = %q", got)
	}
	if got := NormalizeText("Hello, 世界 42!"); got != "hello世界42" {
		t.Errorf("NormalizeText = %q", got)
	}
	if got := stripFraming("用户表示 the user said that 2026-10-19 当天开会"); got != "  开会" {
		t.Errorf("stripFraming = %q", got)
	}
	// 中文后面紧跟英文词：ICU 的 \b 在这里不是边界（两边都是词字符）。
	if got := SocialJudgements("他很selfish"); len(got) != 0 {
		t.Errorf("no boundary between CJK and Latin, got %v", got)
	}
	if got := SocialJudgements("he is selfish, 为人民服务"); len(got) != 1 || got[0] != JudgementPersonality {
		t.Errorf("SocialJudgements = %v", got)
	}
	if got := SocialJudgements("他说“我很生气”"); len(got) != 0 {
		t.Errorf("quoted text must not match, got %v", got)
	}
	if !HasDiagnosisWording("得了很重的胃病") || HasDiagnosisWording("今天去跑步") {
		t.Error("diagnosis pattern")
	}
	if !MentionsMoney("花了 3,000 日元") || !MentionsMoney("$5") || MentionsMoney("三千") {
		t.Error("money pattern")
	}
	if ref, ok := ParseEvidenceRef(" [B： 123] "); !ok || ref.Label() != "b:123" {
		t.Errorf("ParseEvidenceRef = %v %v", ref, ok)
	}
	if _, ok := ParseEvidenceRef("x:1"); ok {
		t.Error("unknown prefix must be rejected")
	}
	if CharacterCount("👨\U0000200D👩\U0000200D👧e\U00000301") != 2 {
		t.Error("CharacterCount counts grapheme clusters")
	}
}

func TestPlannerSmoke(t *testing.T) {
	utc := time.UTC
	planner := NewPlanner(utc)
	base := time.Date(2026, 10, 19, 3, 0, 0, 0, utc)
	next := base.Add(time.Minute)
	run := planner.NextRun(base.Add(time.Hour), &base, nil, base.Add(time.Hour), &next, &next)
	if run == nil || run.Mode != ModeIncremental || !run.Start.Equal(base) || !run.End.Equal(base.Add(57*time.Minute)) {
		t.Fatalf("NextRun = %+v", run)
	}
}
