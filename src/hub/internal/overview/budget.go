package overview

import "unicode/utf8"

// Unit 是预算的单位。对应 Swift 的 `OverviewBudget.Unit`（PerceptionOverview.swift:9）。
type Unit int

const (
	// UnitCharacters 按字符数（Unicode 标量数）计。
	UnitCharacters Unit = iota
	// UnitEstimatedTokens 按估算的 token 数计（见 EstimatedTokens）。
	UnitEstimatedTokens
)

func (u Unit) String() string {
	if u == UnitEstimatedTokens {
		return "estimatedTokens"
	}
	return "characters"
}

// Budget 是概览的长度预算：渲染后的文本（Overview.Render）不超过它。
// 对应 Swift 的 `OverviewBudget`（PerceptionOverview.swift:8-61）。
//
// 用 Characters / Tokens 构造时低于下限的按下限处理；直接写字面量可以绕过下限
// （Swift 里是模块内部的成员构造器，测试用它验证"放不下任何段时只是不给出段"）。
type Budget struct {
	Limit int
	Unit  Unit
}

// 低于下限的预算按下限处理：再小就放不下概览的开头几行与一个段。
const (
	MinimumCharacters = 800
	MinimumTokens     = 400
)

// Characters 对应 `OverviewBudget.characters(_:)`。
func Characters(limit int) Budget {
	return Budget{Limit: max(limit, MinimumCharacters), Unit: UnitCharacters}
}

// Tokens 对应 `OverviewBudget.tokens(_:)`。
func Tokens(limit int) Budget {
	return Budget{Limit: max(limit, MinimumTokens), Unit: UnitEstimatedTokens}
}

// Cost 是一段文本按这个预算的单位计是多少。对应 `OverviewBudget.cost(of:)`。
func (b Budget) Cost(text string) int {
	if b.Unit == UnitCharacters {
		return utf8.RuneCountInString(text)
	}
	return EstimatedTokens(text)
}

// EstimatedTokens 是不依赖分词器的粗略估算：中日韩文字与全角符号每个算 1 个 token，ASCII 字母与空格每 4 个算 1 个，
// 其余（数字、标点、其他字母）每 2 个算 1 个。对应 `OverviewBudget.estimatedTokens(in:)`。
func EstimatedTokens(text string) int {
	total := 0
	for _, r := range text {
		total += quarterTokens(r)
	}
	return (total + 3) / 4
}

// 内部一律用"细单位"记账，保证拼接后的开销等于各部分之和（估算 token 时细单位是四分之一个 token）。

// unitLimit 对应 `OverviewBudget.unitLimit`。
func (b Budget) unitLimit() int {
	if b.Unit == UnitCharacters {
		return b.Limit
	}
	return b.Limit * 4
}

// unitsOfRune 对应 `OverviewBudget.units(_: Unicode.Scalar)`。
func (b Budget) unitsOfRune(r rune) int {
	if b.Unit == UnitCharacters {
		return 1
	}
	return quarterTokens(r)
}

// unitsOf 对应 `OverviewBudget.units(of:)`。Swift 按 `unicodeScalars` 计，Go 按 rune 计。
func (b Budget) unitsOf(text string) int {
	if b.Unit == UnitCharacters {
		return utf8.RuneCountInString(text)
	}
	total := 0
	for _, r := range text {
		total += quarterTokens(r)
	}
	return total
}

// quarterTokens 对应 `OverviewBudget.quarterTokens`（PerceptionOverview.swift:55）。
func quarterTokens(r rune) int {
	if r >= 0x2E80 {
		return 4
	}
	if r == 0x20 || (r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A) {
		return 1
	}
	return 2
}
