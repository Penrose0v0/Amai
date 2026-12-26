package memorygen

import (
	"strings"
	"time"

	"golang.org/x/text/unicode/norm"
)

// Policy 是 Writer 的全部阈值、上限与取值范围。对应 MemoryPolicy（MemoryPolicy.swift:12-73），每个值与 Swift 相同。
//
// 这里只有数值。判定逻辑在 text.go（文字度量与措辞模式）与 Writer（每条规则的检查顺序与拒绝说明）。
// 各值的出处与"沿用 / 新定（初值，待评测）"的区分见 Swift 源码的注释；迁移不改任何一个值。
type Policy struct {
	// 一条记忆的文字上限（字符）。超过时拒绝并说明上限，不截断。
	MaxMemoryTextLength int
	// 每个小节（Work 为每个项目）有效条目的上限。
	MaxItemsPerSection int
	// 一次运行最多新建几个 Work 项目。
	MaxNewProjectsPerRun int
	// Work 项目名的长度上限（字符）。
	MaxProjectNameLength int
	// 防大量丢失：某个分区已有不少于 LossGuardMinimumItems 条有效记忆时，一次运行撤下 / 合并掉之后剩下的不得少于这个比例。
	MinRetainedFraction   float64
	LossGuardMinimumItems int
	// 两段文字互相覆盖都达到这个比例视为同一条记忆。
	DuplicateCoverage float64

	// 一次运行撤下 / 合并掉的记忆总数上限（各分区合计）。
	MaxRemovalsPerRun int
	// 活动标题与摘要的长度上限（字符）。
	MaxActivityTitleLength   int
	MaxActivitySummaryLength int
	// 活动的时间范围可以早于本次运行的开始多久。
	ActivityLookback time.Duration
	// 新活动与某条已有活动的重叠时长，占两者中较短一方的比例达到这个值时，要对照两者是不是同一件事
	//（见 Writer.checkActivityDuplicate）。重叠本身不是拒绝的理由。
	ActivityOverlapFraction float64
	// 照抄判定：文字里"与证据原文逐字相同、连续不少于 VerbatimRunLength 个字符"的部分占全文的比例达到 VerbatimFraction 时拒绝。
	// 文字短于 VerbatimMinimumLength 时不检查。
	VerbatimRunLength     int
	VerbatimFraction      float64
	VerbatimMinimumLength int
	// 模型可以声明的等级范围（闭区间）：L0–L3。
	MinDeclarableLevel int
	MaxDeclarableLevel int
	// classify_content 一次调用最多处理的条数。
	MaxClassificationsPerCall int

	// 人物档案（ADR-0016）。
	// 名称与每个别名的最大长度（字符）。
	MaxPersonNameLength int
	// 一次调用最多给出的别名数。
	MaxPersonAliasesPerCall int
	// 每个属性（关系、机构、职务、所在地、备注）的最大长度。
	MaxPersonAttributeLength int
	// 一次运行最多新建的人物数。"识别人物"运行另给上限。
	MaxNewPeoplePerRun int
	// 合并建议的理由的最大长度。
	MaxMergeReasonLength int
	// link_person_memory 一次最多关联的记忆数。
	MaxPersonLinksPerCall int
}

// DefaultPolicy 给出 Swift 的 MemoryPolicy() 的全部默认值。
func DefaultPolicy() Policy {
	return Policy{
		MaxMemoryTextLength:       160,
		MaxItemsPerSection:        40,
		MaxNewProjectsPerRun:      3,
		MaxProjectNameLength:      40,
		MinRetainedFraction:       0.5,
		LossGuardMinimumItems:     4,
		DuplicateCoverage:         0.8,
		MaxRemovalsPerRun:         20,
		MaxActivityTitleLength:    80,
		MaxActivitySummaryLength:  600,
		ActivityLookback:          12 * time.Hour,
		ActivityOverlapFraction:   0.5,
		VerbatimRunLength:         12,
		VerbatimFraction:          0.7,
		VerbatimMinimumLength:     40,
		MinDeclarableLevel:        0,
		MaxDeclarableLevel:        3,
		MaxClassificationsPerCall: 50,
		MaxPersonNameLength:       60,
		MaxPersonAliasesPerCall:   8,
		MaxPersonAttributeLength:  80,
		MaxNewPeoplePerRun:        8,
		MaxMergeReasonLength:      200,
		MaxPersonLinksPerCall:     20,
	}
}

// Section 是一个推荐小节。对应 MemorySections.Section（MemoryPolicy.swift:81-104）。
type Section struct {
	// 稳定的键，不随语言变化。
	Key string
	// 三种语言的名称：简体中文、英文、日文。
	names [3]string
}

func section(key, zh, en, ja string) Section {
	return Section{Key: key, names: [3]string{zh, en, ja}}
}

// Name 是这个小节在某种语言里的名称。
func (s Section) Name(language Language) string {
	return language.Pick(s.names[0], s.names[1], s.names[2])
}

// AllNames 是三种语言的名称（去掉相同的写法）。
func (s Section) AllNames() []string {
	var result []string
	for _, name := range s.names {
		if !containsString(result, name) {
			result = append(result, name)
		}
	}
	return result
}

// Matches 报告模型写的小节名是否指这个小节：任一语言的名称或键，忽略首尾空白、`#` 与大小写。
// 对应 Section.matches（MemoryPolicy.swift:100-103）；Swift 的 String == 是规范等价比较。
func (s Section) Matches(raw string) bool {
	wanted := swiftLowercased(CleanSectionName(raw))
	if swiftStringEqual(wanted, s.Key) {
		return true
	}
	for _, name := range s.names {
		if swiftStringEqual(swiftLowercased(name), wanted) {
			return true
		}
	}
	return false
}

// MemoryCategories 是长期记忆的六个分区。对应 MemorySections.categories（MemoryPolicy.swift:107）。
var MemoryCategories = []string{"general", "work", "goals", "social", "health", "finance"}

// topicalCategories 是参与"跨分区重复"检查的分区；General 是汇总，不在其中（MemoryPolicy.swift:111）。
var topicalCategories = map[string]bool{"work": true, "goals": true, "social": true, "health": true, "finance": true}

// 各分区的推荐小节（MemoryPolicy.swift:114-151）。Work 没有固定小节，按项目分节。
var (
	generalSections = []Section{
		section("basics", "基本信息", "Basic information", "基本情報"),
		section("education", "教育背景", "Education", "学歴"),
		section("preferences", "个人偏好", "Preferences", "好み"),
		section("status", "当前状态", "Current status", "現在の状況"),
		section("work", "工作概况", "Work overview", "仕事の概要"),
		section("health", "健康概况", "Health overview", "健康の概要"),
		section("finance", "财务概况", "Finance overview", "財務の概要"),
		section("goals", "目标概况", "Goals overview", "目標の概要"),
		section("relationships", "重要关系", "Key relationships", "大切な人間関係"),
		section("other", "其他", "Other", "その他"),
	}
	goalsSections = []Section{
		section("long-term", "长期目标", "Long-term goals", "長期目標"),
		section("plans", "计划", "Plans", "計画"),
		section("done", "已完成", "Completed", "達成済み"),
		section("decisions", "决策", "Decisions", "決定"),
	}
	healthSections = []Section{
		section("metrics", "基本指标", "Basic metrics", "基本指標"),
		section("concerns", "健康关注", "Health concerns", "気になること"),
		section("exercise-diet", "运动与饮食", "Exercise and diet", "運動と食事"),
		section("changes", "重要变化", "Notable changes", "大きな変化"),
		section("diagnoses", "医学诊断", "Medical diagnoses", "医師の診断"),
	}
	financeSections = []Section{
		section("income", "收入", "Income", "収入"),
		section("expenses", "支出", "Expenses", "支出"),
		section("assets", "资产", "Assets", "資産"),
		section("investments", "投资", "Investments", "投資"),
		section("decisions", "财务决策", "Financial decisions", "お金の決定"),
	}
	socialSections = []Section{
		section("relationships", "关系", "Relationships", "人間関係"),
		section("conversations", "重要交流", "Key conversations", "重要なやりとり"),
		section("commitments", "约定", "Commitments", "約束"),
	}
)

// SectionsFor 是一个分区的推荐小节；Work 与不认识的分区返回 nil（MemoryPolicy.swift:154-163）。
func SectionsFor(category string) []Section {
	switch category {
	case "general":
		return generalSections
	case "goals":
		return goalsSections
	case "health":
		return healthSections
	case "finance":
		return financeSections
	case "social":
		return socialSections
	default:
		return nil
	}
}

// SectionNames 是给模型看的小节清单（当前记忆语言）；Work 返回 nil（MemoryPolicy.swift:166-168）。
func SectionNames(category string, language Language) []string {
	sections := SectionsFor(category)
	if sections == nil {
		return nil
	}
	names := make([]string, len(sections))
	for i, s := range sections {
		names[i] = s.Name(language)
	}
	return names
}

// historySectionNames 是旧实现的"变更记录"小节的名称；保留为不可用（MemoryPolicy.swift:172）。
var historySectionNames = map[string]bool{"变更记录": true, "Change history": true, "変更履歴": true}

// CleanSectionName 去掉首尾的空白与 Markdown 标题符号。对应 MemorySections.clean（MemoryPolicy.swift:175-177）：
// trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#")))，按 Unicode 标量从两端去掉。
func CleanSectionName(raw string) string {
	return strings.TrimFunc(raw, func(r rune) bool { return r == '#' || isFoundationWhitespaceOrNewline(r) })
}

// isFoundationWhitespace 对应 CharacterSet.whitespaces.contains：Zs、制表符，以及 U+200B
// （Foundation 的实际成员，实测表 foundationWhitespaceRanges）。
func isFoundationWhitespace(r rune) bool { return inRanges(r, foundationWhitespaceRanges) }

// isFoundationWhitespaceOrNewline 对应 CharacterSet.whitespacesAndNewlines.contains：上面这些加上 U+000A–U+000D、
// U+0085、U+2028、U+2029（实测表 foundationWhitespaceNewlineRanges）。
func isFoundationWhitespaceOrNewline(r rune) bool {
	return inRanges(r, foundationWhitespaceNewlineRanges)
}

// trimWhitespace 对应 trimmingCharacters(in: .whitespaces)。
func trimWhitespace(s string) string {
	return strings.TrimFunc(s, isFoundationWhitespace)
}

// swiftStringEqual 对应 Swift 的 String ==：按规范等价比较（两边的 NFD 相同）。
func swiftStringEqual(a, b string) bool {
	return a == b || canonicalKey(a) == canonicalKey(b)
}

// canonicalKey 是 Swift 的 String 作为 Set / Dictionary 的键时的等价类代表：规范等价的字符串得到同一个键。
func canonicalKey(s string) string { return norm.NFD.String(s) }

func containsString(list []string, value string) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}
