package memorygen

import "time"

// Language 是记忆语言。对应 AmaiCore 的 MemoryLanguage（Sources/AmaiCore/MemoryLanguage.swift:6-9）。
type Language string

const (
	LanguageZhHans Language = "zh-Hans"
	LanguageEn     Language = "en"
	LanguageJa     Language = "ja"
	// DefaultLanguage 对应 MemoryLanguage.default。
	DefaultLanguage = LanguageZhHans
)

// Languages 按 Swift 的 CaseIterable 顺序。
var Languages = []Language{LanguageZhHans, LanguageEn, LanguageJa}

// Pick 按语言取三种写法之一；不认识的语言按默认语言（简体中文）。对应 MemoryLanguage.pick。
func (l Language) Pick(zh, en, ja string) string {
	switch l {
	case LanguageEn:
		return en
	case LanguageJa:
		return ja
	default:
		return zh
	}
}

// Mode 是记忆生成的运行模式（ADR-0013）。对应 GenerationMode（GenerationPlanner.swift:4-11）。
// 前两种由定时计划安排，第三种由用户发起。
type Mode string

const (
	// 增量：处理最近一段时间的感知数据，主要维护活动记录；长期记忆只在有明确依据时写。
	ModeIncremental Mode = "incremental"
	// 日终：覆盖完整的一天，主要生成、更新与合并长期记忆。
	ModeDayClose Mode = "day_close"
	// 识别人物（ADR-0016）：不处理新的感知数据，把已有的长期记忆关联到人物档案。
	ModePeople Mode = "people"
)

// Modes 按 Swift 的 CaseIterable 顺序。
var Modes = []Mode{ModeIncremental, ModeDayClose, ModePeople}

// Run 是一次待执行的运行。对应 GenerationRun（GenerationPlanner.swift:14-24）。
type Run struct {
	Mode  Mode
	Start time.Time
	End   time.Time
}

// RunScope 是一次运行的范围：写入的作者、时间范围的边界、分类依据里的模型标识都取自它。
// 对应 RunScope（MemoryWriter.swift:44-60）。
type RunScope struct {
	// agent_run.id。必须已经 BeginRun：审计记录按它入库。
	ID    string
	Mode  Mode
	Start time.Time
	End   time.Time
	// 执行器所用模型的标识（agent.Executor.ModelIdentifier），写进 classify_content 的分类依据。
	Model string
}
