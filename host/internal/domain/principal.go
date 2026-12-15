package domain

import "strings"

// PrincipalKind 是访问主体的种类。零值不是任何主体：没有给出主体的读取一律被拒绝。
type PrincipalKind int

const (
	principalNone PrincipalKind = iota
	PrincipalOwner
	PrincipalOnDevice
	PrincipalCloudEngine
	PrincipalExternal
	PrincipalAssistant
)

// Principal 是读取数据的主体。存储层的每个读取接口都要求传入它：访问权限由后端执行，不依赖调用方自觉（ADR-0015）。
// 对应 AmaiCore/PrivacyLevel.swift 的 AccessPrincipal。
//
//	owner                         全部
//	onDevice、cloudEngine（引擎）   L4 之外的全部，包括尚未分类的内容
//	external、assistant（下游）     已分类、且等级不超过授权上限的内容（上限最高 L2）
//
// 零值无效：不带主体构造出来的值读不到任何东西。
type Principal struct {
	kind PrincipalKind
	name string
}

// Owner 是用户本人（界面、用户自己运行的命令行）。可读全部数据。
func Owner() Principal { return Principal{kind: PrincipalOwner} }

// OnDevice 是 Amai 自己在本机运行的模型与任务。内容不离开设备。
func OnDevice(name string) Principal { return Principal{kind: PrincipalOnDevice, name: name} }

// CloudEngine 是用户选定的云端模型，作为 Amai 自己的记忆生成引擎。存储层要求有对应的授权记录。
func CloudEngine(name string) Principal { return Principal{kind: PrincipalCloudEngine, name: name} }

// External 是下游 Agent：MCP 客户端等不属于 Amai 自身的使用方。必须按范围授权。
func External(name string) Principal { return Principal{kind: PrincipalExternal, name: name} }

// Assistant 是 Amai 的内置助手。与下游 Agent 用同一套访问控制（2026-12-07 用户决定）。
func Assistant() Principal { return Principal{kind: PrincipalAssistant} }

// Kind 返回主体的种类。
func (p Principal) Kind() PrincipalKind { return p.kind }

// Name 返回主体的名称（owner 与 assistant 没有名称）。
func (p Principal) Name() string { return p.name }

// IsValid 报告这是不是一个真正的主体（零值不是）。
func (p Principal) IsValid() bool { return p.kind != principalNone }

// Identifier 是授权表里的主键。
func (p Principal) Identifier() string {
	switch p.kind {
	case PrincipalOwner:
		return "owner"
	case PrincipalOnDevice:
		return "device:" + p.name
	case PrincipalCloudEngine:
		return "engine:" + p.name
	case PrincipalExternal:
		return "external:" + p.name
	case PrincipalAssistant:
		return "assistant"
	default:
		return "none"
	}
}

// IsOwner 报告是否是用户本人。
func (p Principal) IsOwner() bool { return p.kind == PrincipalOwner }

// IsExternal 报告是否是外部的下游 Agent（external:…）。
func (p Principal) IsExternal() bool { return p.kind == PrincipalExternal }

// IsDownstream 报告是否按下游规则访问：外部 Agent 与内置助手。
func (p Principal) IsDownstream() bool {
	return p.kind == PrincipalExternal || p.kind == PrincipalAssistant
}

// SendsDataOffDevice 报告内容是否可能离开本机。助手可能用云端模型，按会离开处理。
func (p Principal) SendsDataOffDevice() bool {
	switch p.kind {
	case PrincipalCloudEngine, PrincipalExternal, PrincipalAssistant:
		return true
	default:
		return false
	}
}

// AccessScope 是授权的范围：每个主体在每个范围各有一个等级上限。可比较，可作 map 的键。
// 对应 AmaiCore/PrivacyLevel.swift 的 AccessScope。
type AccessScope struct {
	kind     scopeKind
	category string
}

type scopeKind int

const (
	scopeNone scopeKind = iota
	scopeObservation
	scopeActivity
	scopeMemory
	scopeEngine
)

var (
	// ScopeObservation 是感知数据。
	ScopeObservation = AccessScope{kind: scopeObservation}
	// ScopeActivity 是活动记录。
	ScopeActivity = AccessScope{kind: scopeActivity}
	// ScopeEngine 是云端引擎的整体授权（用户选择云端模型作为记忆生成引擎）。不分层。
	ScopeEngine = AccessScope{kind: scopeEngine}
)

// ScopeMemory 是长期记忆的一个分区（分区名，如 work）。
func ScopeMemory(category string) AccessScope {
	return AccessScope{kind: scopeMemory, category: category}
}

// StorageValue 是授权表里的写法。
func (s AccessScope) StorageValue() string {
	switch s.kind {
	case scopeEngine:
		return "engine"
	case scopeObservation:
		return "observation"
	case scopeActivity:
		return "activity"
	case scopeMemory:
		return "memory:" + s.category
	default:
		return ""
	}
}

// MemoryCategory 返回记忆分区名；不是记忆范围时 ok 为 false。
func (s AccessScope) MemoryCategory() (category string, ok bool) {
	return s.category, s.kind == scopeMemory
}

// ParseAccessScope 从授权表里的写法还原；认不出来（包括 memory: 后面为空）时返回 false。
func ParseAccessScope(value string) (AccessScope, bool) {
	switch value {
	case "engine":
		return ScopeEngine, true
	case "observation":
		return ScopeObservation, true
	case "activity":
		return ScopeActivity, true
	}
	if rest, ok := strings.CutPrefix(value, "memory:"); ok && rest != "" {
		return ScopeMemory(rest), true
	}
	return AccessScope{}, false
}

// WriteAuthor 是派生数据的写入者。对应 AmaiStore/DerivedModels.swift 的 WriteAuthor。
type WriteAuthor struct {
	kind authorKind
	name string
}

type authorKind int

const (
	authorNone authorKind = iota
	authorUser
	authorAgent
	authorImporter
	authorSystem
)

// AuthorUser 是用户本人（界面上的创建、编辑、删除）。
func AuthorUser() WriteAuthor { return WriteAuthor{kind: authorUser} }

// AuthorAgent 是某次 Agent 运行。
func AuthorAgent(run string) WriteAuthor { return WriteAuthor{kind: authorAgent, name: run} }

// AuthorImporter 是从旧的 Markdown 记忆导入。
func AuthorImporter() WriteAuthor { return WriteAuthor{kind: authorImporter} }

// AuthorSystem 是不经模型的代码路径，标识原样写入（rule:idle、fallback:overview 等）。
// 只用于活动记录与来源关联；长期记忆的来源只有用户、Agent 与导入。
func AuthorSystem(name string) WriteAuthor { return WriteAuthor{kind: authorSystem, name: name} }

// StorageValue 是写进 origin / created_by / changed_by 的值。
func (a WriteAuthor) StorageValue() string {
	switch a.kind {
	case authorUser:
		return "user"
	case authorAgent:
		return "agent:" + a.name
	case authorImporter:
		return "import"
	case authorSystem:
		return a.name
	default:
		return ""
	}
}

// IsUser 报告写入者是否是用户本人。
func (a WriteAuthor) IsUser() bool { return a.kind == authorUser }

// IsValid 报告这是不是一个真正的写入者（零值不是）。
func (a WriteAuthor) IsValid() bool { return a.kind != authorNone }
