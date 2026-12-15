package export

import "fmt"

// 导出文件的格式约定：记忆语言、系统区块、标题与推荐小节。全部照 Swift 的写法逐字抄录——导出的 Markdown 必须与
// Swift 的输出逐字节一致（docs/host-client-architecture.md §7）。
//
// 对应：AmaiCore/MemoryLanguage.swift、AmaiMemory/SystemBlock.swift、AmaiMemory/MemorySchema.swift、
// AmaiMemory/TimelineBlock.swift（区块与标题）、AmaiMemory/Consolidator.swift（digestBlock / digestHeading / memoryBlock）、
// AmaiMemoryMigration/MemoryMigrationDocument.swift（MigrationSchema、MigrationSectionKey）。

// Language 是记忆语言：导出文件里随语言变化的文字（标题、区块说明、推荐小节名、低置信标记）用它选。
// 对应 MemoryLanguage；取值即配置里的写法。
type Language string

const (
	LanguageZhHans Language = "zh-Hans"
	LanguageEn     Language = "en"
	LanguageJa     Language = "ja"
	// DefaultLanguage 对应 MemoryLanguage.default。
	DefaultLanguage = LanguageZhHans
)

// allLanguages 对应 MemoryLanguage.allCases（顺序有意义：按它逐个比对）。
var allLanguages = []Language{LanguageZhHans, LanguageEn, LanguageJa}

// ParseLanguage 把配置里的写法还原成记忆语言；认不出来的取值按默认语言处理（与 MemoryLanguage.init(from:) 相同）。
func ParseLanguage(raw string) Language {
	for _, language := range allLanguages {
		if string(language) == raw {
			return language
		}
	}
	return DefaultLanguage
}

// pick 对应 MemoryLanguage.pick：认不出来的取值按默认语言。
func (l Language) pick(zh, en, ja string) string {
	switch l {
	case LanguageEn:
		return en
	case LanguageJa:
		return ja
	default:
		return zh
	}
}

// MARK: 系统区块

// 区块名。对应 Consolidator.memoryBlock.name、Consolidator.digestBlock.name、TimelineBlock.block.name。
const (
	memoryBlockName   = "memory"
	digestBlockName   = "digest"
	timelineBlockName = "timeline"
)

// systemBlock 对应 SystemBlock：用两条 HTML 注释包住的、由系统维护的区块。
type systemBlock struct {
	name string
	note string
}

func (b systemBlock) beginPrefix() string { return "<!-- amai:" + b.name + ":begin" }
func (b systemBlock) beginMarker() string { return b.beginPrefix() + " · " + b.note + " -->" }
func (b systemBlock) endMarker() string   { return "<!-- amai:" + b.name + ":end -->" }

// block 对应 MigrationSchema.block(named:language:)：digest、timeline 之外的名字一律是记忆区块。
func block(name string, language Language) systemBlock {
	switch name {
	case digestBlockName:
		return systemBlock{name: digestBlockName, note: language.pick(
			"由 Amai 每日整理自动生成，区块内的修改会被覆盖",
			"Generated daily by Amai; edits inside this block will be overwritten",
			"Amai が毎日自動生成します。このブロック内の編集は上書きされます",
		)}
	case timelineBlockName:
		return systemBlock{name: timelineBlockName, note: language.pick(
			"由 Amai 根据屏幕活动自动维护，均为模型推断；区块内的修改会被覆盖，需要保留的内容请写在区块外",
			"Maintained by Amai from screen activity; all entries are model inferences. Edits inside this block are overwritten, so keep your own notes outside it",
			"Amai が画面の活動から自動で管理します。すべてモデルによる推測です。このブロック内の編集は上書きされるため、残したい内容はブロックの外に書いてください",
		)}
	default:
		return systemBlock{name: memoryBlockName, note: language.pick(
			"由 Amai 根据每日记录自动维护；区块内的修改会在下次整理时被覆盖，需要保留的内容请写在区块外",
			"Maintained by Amai from daily records; edits inside this block are overwritten at the next consolidation, so keep your own notes outside it",
			"Amai が日々の記録から自動で管理します。このブロック内の編集は次回の整理で上書きされるため、残したい内容はブロックの外に書いてください",
		)}
	}
}

// errMalformedMarkers 对应 SystemBlock.SpliceError.malformedMarkers：只有一条标记或顺序颠倒，拒绝写入。
type errMalformedMarkers struct{ block string }

func (e *errMalformedMarkers) Error() string {
	return fmt.Sprintf("export: malformed %s block markers", e.block)
}

// blockRange 对应 SystemBlock.blockRange：从开始标记所在行的行首到结束标记末尾。
func (b systemBlock) blockRange(text string) (start, end int, ok bool) {
	begin := foundationIndex(text, b.beginPrefix())
	endAt := foundationIndex(text, b.endMarker())
	if begin < 0 || endAt < 0 || begin >= endAt {
		return 0, 0, false
	}
	lineStart := 0
	if i := lastSwiftNewline(text[:begin]); i >= 0 {
		lineStart = i + 1
	}
	return lineStart, endAt + len(b.endMarker()), true
}

// splice 对应 SystemBlock.splice（导出只用到不带 insertBeforeHeading 的形式）：
//   - 文件为空：用 newFileTitle 生成新文件（一级标题 + heading + 区块）；
//   - 有完整区块：只替换区块；
//   - 没有区块：追加到文末，并带上 heading；
//   - 标记不完整：返回错误。
func (b systemBlock) splice(body string, existing *string, newFileTitle, heading string) (string, error) {
	rendered := b.beginMarker()
	if body != "" {
		rendered += "\n" + body
	}
	rendered += "\n" + b.endMarker()
	if existing == nil || trimFunc(*existing, isWhitespaceOrNewlineSet) == "" {
		return "# " + newFileTitle + "\n\n" + heading + "\n\n" + rendered + "\n", nil
	}
	if start, end, ok := b.blockRange(*existing); ok {
		return (*existing)[:start] + rendered + (*existing)[end:], nil
	}
	if foundationIndex(*existing, b.beginPrefix()) >= 0 || foundationIndex(*existing, b.endMarker()) >= 0 {
		return "", &errMalformedMarkers{block: b.name}
	}
	separator := "\n\n"
	if swiftHasSuffix(*existing, "\n") {
		separator = "\n"
	}
	return *existing + separator + heading + "\n\n" + rendered + "\n", nil
}

// MARK: 标题

// blockHeading 对应 MigrationSchema.heading(forBlock:language:)：区块所在小节的标题。
func blockHeading(name string, language Language) string {
	switch name {
	case digestBlockName:
		return language.pick("## 摘要", "## Summary", "## まとめ")
	case timelineBlockName:
		return language.pick("## 时间线", "## Timeline", "## タイムライン")
	default:
		return language.pick("## Amai 整理的记忆", "## Curated by Amai", "## Amai が整理した記憶")
	}
}

// isBlockHeading 对应 MigrationSchema.headings(forBlock:).contains：任一语言的写法都算。
func isBlockHeading(name, text string) bool {
	for _, language := range allLanguages {
		if swiftEqual(blockHeading(name, language), text) {
			return true
		}
	}
	return false
}

// knownCategoryNames 对应 MemoryCategory.documents 的 displayName（Schema v1 初版用它作一级标题）。social 不在其中。
var knownCategoryNames = map[string]string{
	"general": "General", "work": "Work", "health": "Health", "finance": "Finance", "goals": "Goals",
}

// categoryTitle 对应 MigrationSchema.title(for:language:)：分区文件的一级标题。
func categoryTitle(category string, language Language) string {
	switch category {
	case "general":
		return language.pick("综合", "General", "総合")
	case "work":
		return language.pick("工作", "Work", "仕事")
	case "health":
		return language.pick("健康", "Health", "健康")
	case "finance":
		return language.pick("财务", "Finance", "財務")
	case "goals":
		return language.pick("目标", "Goals", "目標")
	default:
		return language.pick("社交", "Social", "ソーシャル")
	}
}

// isGeneratedTitle 对应 MigrationSchema.isGeneratedTitle：系统生成的一级标题（任一语言，以及初版的英文名）。
func isGeneratedTitle(title, category string) bool {
	if name, ok := knownCategoryNames[category]; ok && swiftEqual(title, name) {
		return true
	}
	for _, language := range allLanguages {
		if swiftEqual(categoryTitle(category, language), title) {
			return true
		}
	}
	return false
}

// MARK: 变更记录与推荐小节

// historySection 对应 MemorySchema.historySection。
func historySection(language Language) string {
	return language.pick("变更记录", "Change history", "変更履歴")
}

// isHistory 对应 MemorySchema.isHistory。
func isHistory(section *string) bool {
	if section == nil {
		return false
	}
	for _, language := range allLanguages {
		if swiftEqual(historySection(language), *section) {
			return true
		}
	}
	return false
}

// recommendedSection 对应 MemorySchema.Section：稳定的键 + 三种语言的标题。
type recommendedSection struct {
	key        string
	zh, en, ja string
}

func (s recommendedSection) name(language Language) string { return language.pick(s.zh, s.en, s.ja) }

func (s recommendedSection) matches(title string) bool {
	return swiftEqual(s.zh, title) || swiftEqual(s.en, title) || swiftEqual(s.ja, title)
}

// 对应 MemorySchema.generalSectionList / goalsSectionList / healthSectionList / financeSectionList。
var (
	generalSections = []recommendedSection{
		{"basics", "基本信息", "Basic information", "基本情報"},
		{"education", "教育背景", "Education", "学歴"},
		{"preferences", "个人偏好", "Preferences", "好み"},
		{"status", "当前状态", "Current status", "現在の状況"},
		{"work", "工作概况", "Work overview", "仕事の概要"},
		{"health", "健康概况", "Health overview", "健康の概要"},
		{"finance", "财务概况", "Finance overview", "財務の概要"},
		{"goals", "目标概况", "Goals overview", "目標の概要"},
		{"relationships", "重要关系", "Key relationships", "大切な人間関係"},
		{"other", "其他", "Other", "その他"},
	}
	goalsSections = []recommendedSection{
		{"long-term", "长期目标", "Long-term goals", "長期目標"},
		{"plans", "计划", "Plans", "計画"},
		{"done", "已完成", "Completed", "達成済み"},
		{"decisions", "决策", "Decisions", "決定"},
	}
	healthSections = []recommendedSection{
		{"metrics", "基本指标", "Basic metrics", "基本指標"},
		{"concerns", "健康关注", "Health concerns", "気になること"},
		{"exercise-diet", "运动与饮食", "Exercise and diet", "運動と食事"},
		{"changes", "重要变化", "Notable changes", "大きな変化"},
		{"diagnoses", "医学诊断", "Medical diagnoses", "医師の診断"},
	}
	financeSections = []recommendedSection{
		{"income", "收入", "Income", "収入"},
		{"expenses", "支出", "Expenses", "支出"},
		{"assets", "资产", "Assets", "資産"},
		{"investments", "投资", "Investments", "投資"},
		{"decisions", "财务决策", "Financial decisions", "お金の決定"},
	}
)

// sectionList 对应 MigrationSchema.sectionList(for:)：分区的推荐小节；按项目分组的分区（Work）与没有推荐小节的分区为 nil。
func sectionList(category string) []recommendedSection {
	switch category {
	case "general":
		return generalSections
	case "goals":
		return goalsSections
	case "health":
		return healthSections
	case "finance":
		return financeSections
	default:
		return nil
	}
}

// sectionKind 是小节身份的种类。
type sectionKind int

const (
	sectionNone sectionKind = iota
	sectionHistory
	sectionRecommended
	sectionNamed
)

// sectionKey 对应 MigrationSectionKey：小节的身份。推荐小节与"变更记录"在三种语言里写法不同但是同一个小节；
// 其余小节按名字的字节区分。可比较，可作 map 的键。
type sectionKey struct {
	kind  sectionKind
	value string
}

// newSectionKey 对应 MigrationSectionKey.init(_:category:)。
func newSectionKey(name *string, category string) sectionKey {
	if name == nil {
		return sectionKey{kind: sectionNone}
	}
	if isHistory(name) {
		return sectionKey{kind: sectionHistory}
	}
	for _, section := range sectionList(category) {
		if section.matches(*name) {
			return sectionKey{kind: sectionRecommended, value: section.key}
		}
	}
	return sectionKey{kind: sectionNamed, value: *name}
}

// title 对应 MigrationSectionKey.title：写出时用的小节名。推荐小节与变更记录用给定语言的写法，其余用原名。
func (k sectionKey) title(original *string, category string, language Language) *string {
	switch k.kind {
	case sectionNone:
		return nil
	case sectionHistory:
		title := historySection(language)
		return &title
	case sectionRecommended:
		for _, section := range sectionList(category) {
			if section.key == k.value {
				title := section.name(language)
				return &title
			}
		}
		return original
	default:
		return original
	}
}

// MARK: 文件种类

// DailyDirectory 对应 MemoryDirectory.dailyDirectory。
const DailyDirectory = "daily"

// ConflictsDirectory 对应 MemoryExporter.conflictsDirectory：没有覆盖的文件，这次要写的内容放在这个目录下。
const ConflictsDirectory = ".conflicts"

// fileKind 对应 MigrationFileKind：六个分区文件与 daily/yyyy-MM-dd.md。
type fileKind struct {
	daily bool
	// name：分区名，或 yyyy-MM-dd。
	name string
}

func categoryFile(category string) fileKind { return fileKind{name: category} }
func dailyFile(day string) fileKind         { return fileKind{daily: true, name: day} }

func (k fileKind) relativePath() string {
	if k.daily {
		return DailyDirectory + "/" + k.name + ".md"
	}
	return k.name + ".md"
}

func (k fileKind) blockNames() []string {
	if k.daily {
		return []string{digestBlockName, timelineBlockName}
	}
	return []string{memoryBlockName}
}

// isDay 对应 MigrationSchema.isDay：yyyy-MM-dd（只看形状）。
func isDay(text string) bool {
	runes := []rune(text)
	if len(runes) != 10 {
		return false
	}
	for i, r := range runes {
		if i == 4 || i == 7 {
			if r != '-' {
				return false
			}
		} else if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// dayOfDailyPath 对应 MigrationFileKind.init(relativePath:) 的 daily 分支：daily/<yyyy-MM-dd>.md → 日期。
func dayOfDailyPath(path string) (string, bool) {
	const suffix = ".md"
	prefix := DailyDirectory + "/"
	if len(path) < len(suffix) || path[len(path)-len(suffix):] != suffix {
		return "", false
	}
	stem := path[:len(path)-len(suffix)]
	if len(stem) < len(prefix) || stem[:len(prefix)] != prefix {
		return "", false
	}
	day := stem[len(prefix):]
	if !isDay(day) {
		return "", false
	}
	return day, true
}
