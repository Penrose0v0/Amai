package memorygen

import (
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// TestVectorsPrompts：提示词与 Swift 逐字节相同（testdata/spec/memorygen/prompts.jsonl）。
//   - 固定的片段（版本、等级含义、等级例子、两条定级规则、时间格式提示、两段参数 schema）；
//   - 三种语言 × 是否自动定级的完整系统提示，以及"实际系统提示"的 SHA-256（运行记录里的 promptDigest）；
//   - 三种模式 × 各时区各时间范围的任务说明。
func TestVectorsPrompts(t *testing.T) {
	type row struct {
		Kind string `json:"kind"`
		// constants
		Version                  string `json:"version"`
		LevelMeaning             string `json:"levelMeaning"`
		LevelExamples            string `json:"levelExamples"`
		ManualClassificationRule string `json:"manualClassificationRule"`
		AutoClassificationRule   string `json:"autoClassificationRule"`
		TimeFormatHint           string `json:"timeFormatHint"`
		TimeDescription          string `json:"timeDescription"`
		PrivacyLevelProperty     string `json:"privacyLevelProperty"`
		EvidenceProperty         string `json:"evidenceProperty"`
		// system
		Language        string `json:"language"`
		Auto            bool   `json:"auto"`
		Text            string `json:"text"`
		EffectiveLength int    `json:"effectiveLength"`
		PromptDigest    string `json:"promptDigest"`
		// task
		Mode     string  `json:"mode"`
		Start    float64 `json:"start"`
		End      float64 `json:"end"`
		TimeZone string  `json:"timeZone"`
	}
	counts := map[string]int{}
	// 覆盖面：每种语言 × 是否自动定级各一条系统提示，每种模式都有任务说明。
	covered := map[string]bool{}
	failures := vecFailures{t: t}
	lines := vecLines(t, "prompts.jsonl")
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		counts[r.Kind]++
		switch r.Kind {
		case "constants":
			for _, pair := range [][3]string{
				{"version", PromptVersion, r.Version},
				{"levelMeaning", levelMeaning, r.LevelMeaning},
				{"levelExamples", levelExamples(), r.LevelExamples},
				{"manualClassificationRule", manualClassificationRule, r.ManualClassificationRule},
				{"autoClassificationRule", autoClassificationRule, r.AutoClassificationRule},
				{"timeFormatHint", timeFormatHint, r.TimeFormatHint},
				{"timeDescription", timeDescription, r.TimeDescription},
				{"privacyLevelProperty", privacyLevelProperty, r.PrivacyLevelProperty},
				{"evidenceProperty", evidenceProperty("内容块 b:…"), r.EvidenceProperty},
			} {
				if pair[1] != pair[2] {
					failures.add("%s:\n got %q\nwant %q", pair[0], pair[1], pair[2])
				}
			}
		case "system":
			covered[r.Language+"/"+map[bool]string{false: "manual", true: "auto"}[r.Auto]] = true
			got := SystemPrompt(Language(r.Language), r.Auto)
			if got != r.Text {
				failures.add("SystemPrompt(%s, %v) differs from Swift:\n got %q\nwant %q", r.Language, r.Auto, got, r.Text)
			}
			effective := toolloop.RunRequest{SystemPrompt: got}.EffectiveSystemPrompt()
			if len(effective) != r.EffectiveLength {
				failures.add("effective system prompt (%s, %v): %d bytes, want %d", r.Language, r.Auto, len(effective), r.EffectiveLength)
			}
			if digest := sha256Hex(effective); digest != r.PromptDigest {
				failures.add("promptDigest(%s, %v) = %s, want %s", r.Language, r.Auto, digest, r.PromptDigest)
			}
		case "task":
			covered["mode/"+r.Mode] = true
			run := Run{Mode: Mode(r.Mode), Start: vecTime(r.Start), End: vecTime(r.End)}
			if got := TaskPrompt(run, vecLocation(t, r.TimeZone)); got != r.Text {
				failures.add("TaskPrompt(%s, %v–%v, %s):\n got %q\nwant %q", r.Mode, r.Start, r.End, r.TimeZone, got, r.Text)
			}
		default:
			t.Fatalf("unknown kind %q", r.Kind)
		}
	}
	failures.done(len(lines))
	if counts["constants"] != 1 || counts["system"] != 6 || counts["task"] < 100 {
		t.Fatalf("unexpected vector counts: %v", counts)
	}
	for _, language := range Languages {
		for _, auto := range []string{"manual", "auto"} {
			if !covered[string(language)+"/"+auto] {
				t.Errorf("no system prompt vector for %s/%s", language, auto)
			}
		}
	}
	for _, mode := range Modes {
		if !covered["mode/"+string(mode)] {
			t.Errorf("no task prompt vector for mode %s", mode)
		}
	}
	t.Logf("prompts: %d system prompts, %d task prompts", counts["system"], counts["task"])
}
