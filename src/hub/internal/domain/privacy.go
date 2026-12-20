// Package domain 定义 Host 各包共用的类型：隐私等级、访问主体、授权范围、写入者与错误类别。
// 纯逻辑，不依赖任何其他内部包。
package domain

import "strings"

// PrivacyLevel 是三层数据（感知数据、活动记录、长期记忆）共用的隐私等级（ADR-0015）。
// 对应 AmaiCore/PrivacyLevel.swift 的 PrivacyLevel。
//
// 两件事分开看：
//   - L4（CloudProhibited）回答"能不能发给云端模型"，由本地规则检测或用户手动设定，只有用户本人可读；
//   - L0–L3 回答"哪些下游 Agent 可以读"，由模型或用户给出。
//
// "没有等级"用 *PrivacyLevel 为 nil 表示：还没有做 L0–L3 的分类。这样的内容不向下游 Agent 开放，
// 但 Amai 自己的引擎可以处理它（它已经通过了本地的 L4 检查）。
type PrivacyLevel int

const (
	Shareable       PrivacyLevel = 0
	Personal        PrivacyLevel = 1
	Sensitive       PrivacyLevel = 2
	Restricted      PrivacyLevel = 3
	CloudProhibited PrivacyLevel = 4
)

const (
	// MaxDelegated 是可以授予下游 Agent 的最高等级：L3 与 L4 不对任何下游 Agent 开放。
	MaxDelegated = Sensitive
	// DefaultExternalCeiling 是下游 Agent 的默认上限。读取 L2 需要用户的额外授权。
	DefaultExternalCeiling = Personal
	// MaxEngineReadable 是 Amai 自己的记忆生成引擎能读到的最高等级：L4 之外的全部。
	MaxEngineReadable = Restricted
)

// Valid 报告取值是否在 L0–L4 之内。
func (l PrivacyLevel) Valid() bool { return l >= Shareable && l <= CloudProhibited }

// IsSemantic 报告是否属于语义分类的取值范围 L0–L3。L4 只来自本地检测与用户手动设定。
func (l PrivacyLevel) IsSemantic() bool { return l >= Shareable && l <= Restricted }

// LevelFromInt 对应 PrivacyLevel(rawValue:)：范围之外的值不是等级。
func LevelFromInt(v int64) (PrivacyLevel, bool) {
	l := PrivacyLevel(v)
	return l, l.Valid()
}

// Level 返回指向等级的指针，写可空等级时用。
func Level(l PrivacyLevel) *PrivacyLevel { return &l }

// PrivacyBasis 是等级的由来，取值即存储的写法（user、inherited、auto:<版本>、rule:<名称>）。
// 用户设定的等级不被自动流程覆盖。
type PrivacyBasis string

const (
	BasisUser      PrivacyBasis = "user"
	BasisInherited PrivacyBasis = "inherited"
)

// BasisAuto 是自动分类；带分类器版本，升级后可以重新分类。
func BasisAuto(version string) PrivacyBasis { return PrivacyBasis("auto:" + version) }

// BasisRule 是明确的规则（例如迁移时按分区给初值）。
func BasisRule(name string) PrivacyBasis { return PrivacyBasis("rule:" + name) }

// BasisCloudCheck 是本地 L4 检测给出的等级的由来。
func BasisCloudCheck(version string) PrivacyBasis { return BasisAuto("l4-" + version) }

// BasisModel 是模型给出的 L0–L3 分类的由来。
func BasisModel(identifier string) PrivacyBasis { return BasisAuto("llm:" + identifier) }

// ParsePrivacyBasis 对应 PrivacyBasis(storageValue:)：认不出来的写法返回 false。
func ParsePrivacyBasis(s string) (PrivacyBasis, bool) {
	if s == "user" || s == "inherited" || strings.HasPrefix(s, "auto:") || strings.HasPrefix(s, "rule:") {
		return PrivacyBasis(s), true
	}
	return "", false
}

// StorageValue 是写进数据库的值。
func (b PrivacyBasis) StorageValue() string { return string(b) }

// IsUser 报告这个等级是否由用户设定。
func (b PrivacyBasis) IsUser() bool { return b == BasisUser }

// IsCloudCheck 报告这个等级是否来自本地的 L4 检测（重新检查时只改写这一类）。
func (b PrivacyBasis) IsCloudCheck() bool { return strings.HasPrefix(string(b), "auto:l4-") }

// IsModel 报告这个等级是否由模型给出。模型只能做首次分类与升级，不能降级（2026-11-27 确认）。
func (b PrivacyBasis) IsModel() bool { return strings.HasPrefix(string(b), "auto:llm:") }

// PrivacyVerdict 是一次分级的结果：等级与它的由来。Level 为 nil 表示没有等级（未分类）。
type PrivacyVerdict struct {
	Level *PrivacyLevel
	Basis PrivacyBasis
}

// Verdict 构造一个有等级的结论。
func Verdict(level PrivacyLevel, basis PrivacyBasis) *PrivacyVerdict {
	return &PrivacyVerdict{Level: &level, Basis: basis}
}
