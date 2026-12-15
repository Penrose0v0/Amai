package memorygen

import (
	"reflect"
	"strings"
	"testing"
)

// 移植自 Tests/AmaiMemoryAgentTests/MemoryTextTests.swift（EvidenceRefTests 3 个、MemoryTextTests 10 个）。
// 测试名保留 Swift 的套件名与测试名：TestEvidenceRef_<名字>、TestMemoryText_<名字>。

func mustParseEvidence(t *testing.T, raw string) EvidenceRef {
	t.Helper()
	ref, ok := ParseEvidenceRef(raw)
	if !ok {
		t.Fatalf("ParseEvidenceRef(%q) failed", raw)
	}
	return ref
}

// EvidenceRefTests.acceptsTheThreeKinds（MemoryTextTests.swift:7-15）
func TestEvidenceRef_acceptsTheThreeKinds(t *testing.T) {
	cases := []struct {
		raw  string
		want EvidenceRef
	}{
		{"b:123", EvidenceRef{Kind: EvidenceBlock, Block: 123}},
		{" [b:7] ", EvidenceRef{Kind: EvidenceBlock, Block: 7}},
		{"o:obs-build", EvidenceRef{Kind: EvidenceObservation, ID: "obs-build"}},
		{"o:1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071", EvidenceRef{Kind: EvidenceObservation, ID: "1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"}},
		// 活动的标识归一成大写的 UUID：大小写不同的写法指同一条。
		{"a:1f0c3a52-9b7e-4d0a-8f11-2c3d4e5f6071", EvidenceRef{Kind: EvidenceActivity, ID: "1F0C3A52-9B7E-4D0A-8F11-2C3D4E5F6071"}},
	}
	for _, c := range cases {
		if got := mustParseEvidence(t, c.raw); got != c.want {
			t.Errorf("ParseEvidenceRef(%q) = %+v, want %+v", c.raw, got, c.want)
		}
	}
	if got := (EvidenceRef{Kind: EvidenceBlock, Block: 5}).Label(); got != "b:5" {
		t.Errorf("Label = %q", got)
	}
}

// EvidenceRefTests.acceptsHarmlessSpellingVariants（MemoryTextTests.swift:18-23）：
// 不改变所指对象的写法差异（本机模型常见）：冒号后的空格、全角冒号、前缀大写、概览里的 `b123`。
func TestEvidenceRef_acceptsHarmlessSpellingVariants(t *testing.T) {
	for _, raw := range []string{"b: 12", "B:12", "b：12", "b12", "[ b:12 ]", "[b: 12]"} {
		if got := mustParseEvidence(t, raw); got != (EvidenceRef{Kind: EvidenceBlock, Block: 12}) {
			t.Errorf("ParseEvidenceRef(%q) = %+v", raw, got)
		}
	}
	if got := mustParseEvidence(t, "O: obs-build"); got != (EvidenceRef{Kind: EvidenceObservation, ID: "obs-build"}) {
		t.Errorf("O: obs-build = %+v", got)
	}
}

// EvidenceRefTests.rejectsAnythingElse（MemoryTextTests.swift:25-34）
func TestEvidenceRef_rejectsAnythingElse(t *testing.T) {
	for _, raw := range []string{
		"", "b:", "b:0", "b:-1", "b:+12", "b:12a", "b:１２", "b:1.5", "b:9999999999999999999",
		"123", "b", "b0x1", "x:12", "m:m-1a2b3c4d", "b:1; DROP TABLE block", "b:1 OR 1=1",
		"o:", "o:../../etc/passwd", "o:a b", "o:a'b", "o:a\"b", "o:a\x00b", "o:" + strings.Repeat("a", 65),
		"a:not-a-uuid", "a:", "a:1f0c3a52",
	} {
		if ref, ok := ParseEvidenceRef(raw); ok {
			t.Errorf("ParseEvidenceRef(%q) = %+v, want rejection", raw, ref)
		}
	}
}

// MemoryTextTests.flattenMakesOneLine（MemoryTextTests.swift:38-41）
func TestMemoryText_flattenMakesOneLine(t *testing.T) {
	if got := FlattenText("  - 决定用 SQLite\n作为主存储\t  "); got != "决定用 SQLite 作为主存储" {
		t.Errorf("FlattenText = %q", got)
	}
	if got := FlattenText("\n\n"); got != "" {
		t.Errorf("FlattenText(newlines) = %q", got)
	}
}

// MemoryTextTests.forbiddenCharacters（MemoryTextTests.swift:43-49）
func TestMemoryText_forbiddenCharacters(t *testing.T) {
	if HasForbiddenCharacters("普通的文字 with emoji 👩\U0000200D💻") {
		t.Error("ordinary text flagged")
	}
	for _, text := range []string{"含有\x00空字符", "响铃\x07", "abc\U0000202Edcba"} {
		// 方向覆盖符可以让显示出来的文字与保存的不一致。
		if !HasForbiddenCharacters(text) {
			t.Errorf("%+q not flagged", text)
		}
	}
}

// MemoryTextTests.secretsAreDetected（MemoryTextTests.swift:51-54）
func TestMemoryText_secretsAreDetected(t *testing.T) {
	if !ContainsSecret("API key 是 sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345") {
		t.Error("API key not detected")
	}
	if ContainsSecret("决定把 API key 放进钥匙串") {
		t.Error("plain sentence flagged as secret")
	}
}

// MemoryTextTests.coverageFollowsTheOldDefinition（MemoryTextTests.swift:57-63）：
// 覆盖率与旧实现同样的算法：英文 / 数字连写算一个单位，日期与"用户表示"不算内容。
func TestMemoryText_coverageFollowsTheOldDefinition(t *testing.T) {
	if got := TextCoverage("昨晚只睡了四个小时", "我昨晚只睡了四个小时，今天很困"); got != 1 {
		t.Errorf("coverage = %v", got)
	}
	if got := TextCoverage("用户表示昨晚只睡了四个小时", "我昨晚只睡了四个小时"); got != 1 {
		t.Errorf("framed coverage = %v", got)
	}
	if got := TextCoverage("长期失眠需要就医", "我昨晚只睡了四个小时"); got >= 0.2 {
		t.Errorf("unrelated coverage = %v", got)
	}
	// 一个共同的专名不足以把一句推测带过门槛。
	if got := TextCoverage("Orbit 项目预算严重超支", "今天继续做 Orbit"); got >= 0.4 {
		t.Errorf("shared name coverage = %v", got)
	}
}

// MemoryTextTests.nearlySameNeedsBothDirections（MemoryTextTests.swift:65-70）
func TestMemoryText_nearlySameNeedsBothDirections(t *testing.T) {
	if !NearlySameText("计划十二月去东京旅行", "计划十二月去东京旅行。", 0.8) {
		t.Error("same sentence not nearly same")
	}
	// 一句是另一句的一部分：单向覆盖很高，反向不够。
	if NearlySameText("计划十二月去东京旅行", "计划十二月去东京旅行，住在新宿，预算两万元，已经订好了往返机票", 0.8) {
		t.Error("one-directional coverage counted as nearly same")
	}
	if NearlySameText("计划十二月去东京旅行", "决定用 SQLite 作为主存储", 0.8) {
		t.Error("unrelated sentences nearly same")
	}
}

// MemoryTextTests.verbatimFractionSeesCopiedRuns（MemoryTextTests.swift:72-82）
func TestMemoryText_verbatimFractionSeesCopiedRuns(t *testing.T) {
	lines := []string{"重构方案第四节：感知数据独立于理解能力持久化", "迁移分三步进行，每一步都可以单独回滚到旧的结构"}
	// 两行首尾相接抄过来：按单个内容块看各占一半，合起来是全文照抄。
	copied := "重构方案第四节：感知数据独立于理解能力持久化 迁移分三步进行，每一步都可以单独回滚到旧的结构"
	if got := VerbatimFraction(copied, lines, 12); got <= 0.95 {
		t.Errorf("copied = %v", got)
	}
	paraphrase := "阅读重构方案的第四节，了解到数据迁移计划拆成三个可以各自回滚的步骤"
	if got := VerbatimFraction(paraphrase, lines, 12); got >= 0.3 {
		t.Errorf("paraphrase = %v", got)
	}
	if got := VerbatimFraction("短", lines, 12); got != 0 {
		t.Errorf("short = %v", got)
	}
	if got := VerbatimFraction(copied, nil, 12); got != 0 {
		t.Errorf("no sources = %v", got)
	}
}

// MemoryTextTests.socialJudgementsAreFlagged（MemoryTextTests.swift:84-91）
func TestMemoryText_socialJudgementsAreFlagged(t *testing.T) {
	contains := func(list []SocialJudgement, j SocialJudgement) bool {
		for _, item := range list {
			if item == j {
				return true
			}
		}
		return false
	}
	equal := func(text string, want ...SocialJudgement) {
		t.Helper()
		if got := SocialJudgements(text); !reflect.DeepEqual(got, want) {
			t.Errorf("SocialJudgements(%q) = %v, want %v", text, got, want)
		}
	}
	equal("李雷性格固执，很难沟通", JudgementPersonality)
	if !contains(SocialJudgements("韩梅梅这样做其实是为了讨好经理"), JudgementMotive) {
		t.Error("motive not flagged")
	}
	if !contains(SocialJudgements("王经理对用户很不满"), JudgementEmotion) {
		t.Error("emotion not flagged")
	}
	equal("用户和导师的关系很紧张", JudgementRapport)
	equal("Tom is arrogant and clearly dislikes the user", JudgementPersonality, JudgementRapport)
	equal("田中さんは不機嫌だった", JudgementEmotion)
}

// MemoryTextTests.socialFactsAndQuotesPass（MemoryTextTests.swift:93-100）
func TestMemoryText_socialFactsAndQuotesPass(t *testing.T) {
	for _, text := range []string{
		"李雷是用户的大学同学，现在在同一个项目组",
		"与韩梅梅约定 11 月 30 日前交换审稿意见",
		"Agreed with Tom to review the draft by Friday",
		// 引号里的内容是引述，不算模型的判断。
		"王经理在邮件里写道“我对这次延期很不满”",
	} {
		if got := SocialJudgements(text); len(got) != 0 {
			t.Errorf("SocialJudgements(%q) = %v, want none", text, got)
		}
	}
}

// MemoryTextTests.financeHelpers（MemoryTextTests.swift:102-109）
func TestMemoryText_financeHelpers(t *testing.T) {
	if got, ok := ParseAmount("12,000"); !ok || got != "12000" {
		t.Errorf("ParseAmount(12,000) = %q, %v", got, ok)
	}
	if _, ok := ParseAmount("一万二"); ok {
		t.Error("ParseAmount(一万二) accepted")
	}
	if !IsCurrencyCode("JPY") || IsCurrencyCode("jpy") || IsCurrencyCode("日元") {
		t.Error("IsCurrencyCode")
	}
	if !IsDateText("2026-10-19") || IsDateText("2026/10/19") {
		t.Error("IsDateText")
	}
	if !MentionsMoney("工资 12000 元") || MentionsMoney("开了一个新的储蓄账户") {
		t.Error("MentionsMoney")
	}
}

// MemoryTextTests.recommendedSectionsMatchAnyLanguageAndTheKey（MemoryTextTests.swift:111-119）
func TestMemoryText_recommendedSectionsMatchAnyLanguageAndTheKey(t *testing.T) {
	var plans *Section
	for i, s := range SectionsFor("goals") {
		if s.Key == "plans" {
			plans = &SectionsFor("goals")[i]
		}
	}
	if plans == nil {
		t.Fatal("goals has no plans section")
	}
	for _, raw := range []string{"计划", "Plans", "plans", "計画", " ## 计划 "} {
		if !plans.Matches(raw) {
			t.Errorf("plans does not match %q", raw)
		}
	}
	if plans.Matches("计划表") {
		t.Error("plans matches 计划表")
	}
	if SectionsFor("work") != nil {
		t.Error("work has fixed sections")
	}
	if got := SectionNames("social", LanguageEn); !reflect.DeepEqual(got, []string{"Relationships", "Key conversations", "Commitments"}) {
		t.Errorf("SectionNames(social, en) = %v", got)
	}
	// 与存储层的分区清单一致。
	if !reflect.DeepEqual(MemoryCategories, []string{"general", "work", "goals", "social", "health", "finance"}) {
		t.Errorf("MemoryCategories = %v", MemoryCategories)
	}
}
