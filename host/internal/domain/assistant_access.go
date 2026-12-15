package domain

import (
	"encoding/json"
	"slices"
)

// MemoryCategories 是长期记忆的六个分区，顺序固定（对应 AmaiDatabase.memoryCategories）。
var MemoryCategories = []string{"general", "work", "goals", "social", "health", "finance"}

// AssistantAccess 是内置助手的访问授权：每个范围一个等级上限，没有上限就是禁止访问
// （2026-12-07 用户决定）。对应 AmaiStore/AssistantAccess.swift。
//
// 与外部 Agent 是同一套机制：存储层按主体 assistant 执行——未分类、L3、L4 的内容读不到，上限最高 L2。
// 这里只规定助手可以授权的范围与上限，不改变记忆生成引擎的权限。零值可用（什么都不开放）。
type AssistantAccess struct {
	ceilings map[AccessScope]PrivacyLevel
}

// AssistantScopes 是助手可以授权的范围：六个记忆主题、活动记录、屏幕历史（感知数据）。
func AssistantScopes() []AccessScope {
	scopes := make([]AccessScope, 0, len(MemoryCategories)+2)
	for _, c := range MemoryCategories {
		scopes = append(scopes, ScopeMemory(c))
	}
	return append(scopes, ScopeActivity, ScopeObservation)
}

// AssistantSelectableLevels 是界面上可以选的上限：L0、L1、L2（L2 要在界面上确认）。
var AssistantSelectableLevels = []PrivacyLevel{Shareable, Personal, Sensitive}

// NewAssistantAccess 由一组上限构造；不是助手的范围忽略，高于 L2 的按 L2。
func NewAssistantAccess(ceilings map[AccessScope]PrivacyLevel) AssistantAccess {
	var a AssistantAccess
	for scope, level := range ceilings {
		a.Set(scope, &level)
	}
	return a
}

// DefaultAssistantAccess 是新安装的默认值：综合、工作、目标、活动记录、屏幕历史开放到 L1；社交、健康、财务禁止访问。
func DefaultAssistantAccess() AssistantAccess {
	return NewAssistantAccess(map[AccessScope]PrivacyLevel{
		ScopeMemory("general"): Personal, ScopeMemory("work"): Personal, ScopeMemory("goals"): Personal,
		ScopeActivity: Personal, ScopeObservation: Personal,
	})
}

// MigrateAssistantAccess 从旧版的分区勾选迁移：勾选的分区开放到 L1，daily 对应活动记录；
// 旧版助手总能检索屏幕历史，屏幕历史开放到 L1。不勾的分区禁止访问。
//
// 不会扩大可读范围；一个分区都没勾（或勾的都不认识）时，迁移后同样什么都不开放。
func MigrateAssistantAccess(legacyCategories []string) AssistantAccess {
	var a AssistantAccess
	personal := Personal
	for _, name := range legacyCategories {
		if name == "daily" {
			a.Set(ScopeActivity, &personal)
		} else if slices.Contains(MemoryCategories, name) {
			a.Set(ScopeMemory(name), &personal)
		}
	}
	if len(a.ceilings) > 0 {
		a.Set(ScopeObservation, &personal)
	}
	return a
}

// Ceilings 返回各范围上限的副本。
func (a AssistantAccess) Ceilings() map[AccessScope]PrivacyLevel {
	out := make(map[AccessScope]PrivacyLevel, len(a.ceilings))
	for k, v := range a.ceilings {
		out[k] = v
	}
	return out
}

// Ceiling 返回一个范围的上限；没有授权时 ok 为 false。
func (a AssistantAccess) Ceiling(scope AccessScope) (level PrivacyLevel, ok bool) {
	level, ok = a.ceilings[scope]
	return level, ok
}

// Set 设一个范围的上限；nil 表示禁止访问。不是助手的范围忽略；高于 L2 的按 L2。
func (a *AssistantAccess) Set(scope AccessScope, level *PrivacyLevel) {
	if !slices.Contains(AssistantScopes(), scope) {
		return
	}
	if level == nil {
		delete(a.ceilings, scope)
		return
	}
	if a.ceilings == nil {
		a.ceilings = map[AccessScope]PrivacyLevel{}
	}
	a.ceilings[scope] = min(*level, MaxDelegated)
}

// GrantedMemoryCategories 返回有授权的记忆主题（按 MemoryCategories 的顺序）。
func (a AssistantAccess) GrantedMemoryCategories() []string {
	var out []string
	for _, c := range MemoryCategories {
		if _, ok := a.ceilings[ScopeMemory(c)]; ok {
			out = append(out, c)
		}
	}
	return out
}

// GrantsActivity 报告活动记录是否有授权。
func (a AssistantAccess) GrantsActivity() bool {
	_, ok := a.ceilings[ScopeActivity]
	return ok
}

// GrantsSensitive 报告是否有任何范围开放到了 L2。
func (a AssistantAccess) GrantsSensitive() bool {
	for _, level := range a.ceilings {
		if level > DefaultExternalCeiling {
			return true
		}
	}
	return false
}

// Widens 报告与 other 相比，是否有范围新开放或上限变高（云端助手要据此重新确认发送范围）。
func (a AssistantAccess) Widens(other AssistantAccess) bool {
	for scope, level := range a.ceilings {
		if before, ok := other.ceilings[scope]; !ok || level > before {
			return true
		}
	}
	return false
}

// Equal 报告两份授权是否相同。
func (a AssistantAccess) Equal(other AssistantAccess) bool {
	if len(a.ceilings) != len(other.ceilings) {
		return false
	}
	for scope, level := range a.ceilings {
		if before, ok := other.ceilings[scope]; !ok || before != level {
			return false
		}
	}
	return true
}

// MarshalJSON 保存为 {"memory:work": 1, "activity": 1, …}：没有出现的范围禁止访问。
func (a AssistantAccess) MarshalJSON() ([]byte, error) {
	raw := make(map[string]int, len(a.ceilings))
	for scope, level := range a.ceilings {
		raw[scope.StorageValue()] = int(level)
	}
	return json.Marshal(raw)
}

// UnmarshalJSON 读取同样的格式。不认识的范围与等级忽略。
func (a *AssistantAccess) UnmarshalJSON(data []byte) error {
	var raw map[string]int
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	var out AssistantAccess
	for key, value := range raw {
		scope, ok := ParseAccessScope(key)
		if !ok {
			continue
		}
		level, ok := LevelFromInt(int64(value))
		if !ok {
			continue
		}
		out.Set(scope, &level)
	}
	*a = out
	return nil
}
