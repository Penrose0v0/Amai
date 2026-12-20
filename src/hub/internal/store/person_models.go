package store

import (
	"strings"
	"time"
	"unicode"

	"github.com/rivo/uniseg"
	"golang.org/x/text/cases"
	"golang.org/x/text/language"
	"golang.org/x/text/unicode/norm"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 人物（ADR-0016）：记忆系统里的一级对象。一个人有稳定的标识（UUID）、显示名称、别名与结构化属性；
// 关于这个人的事实仍然是长期记忆，经 person_memory 关联到人物——一条记忆可以关联多个人，任何分区的记忆都可以关联。
// 对应 AmaiStore/PersonModels.swift。

// PersonStatus 是档案的状态。
type PersonStatus string

const (
	PersonActive PersonStatus = "active"
	// PersonMerged：被并入另一份档案，MergedInto 指向保留的那份。行保留：撤销合并时原样恢复。
	PersonMerged PersonStatus = "merged"
)

// PersonWrite 是新建的一份人物档案。
type PersonWrite struct {
	DisplayName string
	Aliases     []string
	// Attributes：结构化属性。键是小写的短词；推荐的键见 RecommendedPersonAttributes，其余的键原样保存与显示。
	Attributes map[string]string
	// Privacy：Agent 只能用 InheritedPrivacy 声明 L0–L3（存储层再与来源证据的等级取高）；用户新建时可以直接给定。
	Privacy DerivedPrivacy
}

// PersonChange 是对一份人物档案的修改。没有给出的字段保持不变。
//
// 别名与属性各有两种给法：Aliases / Attributes 是修改后的完整内容（界面的编辑器用，非 nil 即整份替换）；
// AddAliases / MergeAttributes 是增量（Agent 用：遇到新的称呼加一个别名、补一个属性，不必先读出再整份写回）。
// 两种都给时先替换、再叠加增量。
type PersonChange struct {
	DisplayName *string
	// Aliases 为 nil 表示不变；非 nil（包括空的）表示整份替换。Attributes 同。
	Aliases    []string
	Attributes map[string]string
	// AddAliases：在现有别名之后追加（已有的不重复）。
	AddAliases []string
	// MergeAttributes：写入或覆盖这些键，其余的键不动；值为空表示去掉这个键。
	MergeAttributes map[string]string
	// Floor：非用户的改写并入档案的下限（等级只升不降）；用户自己的修改不改变等级。
	Floor PrivacyFloor
}

// 推荐的属性键。界面按这个顺序显示，并给出各语言的名称；其他键排在后面、原样显示。
const (
	// PersonAttributeRelationship：与用户的关系（"导师""同事""妹妹"）。
	PersonAttributeRelationship = "relationship"
	PersonAttributeOrganization = "organization"
	PersonAttributeRole         = "role"
	PersonAttributeLocation     = "location"
	PersonAttributeContact      = "contact"
	PersonAttributeNote         = "note"
)

// RecommendedPersonAttributes 返回推荐的属性键，按显示顺序。
func RecommendedPersonAttributes() []string {
	return []string{
		PersonAttributeRelationship, PersonAttributeOrganization, PersonAttributeRole,
		PersonAttributeLocation, PersonAttributeContact, PersonAttributeNote,
	}
}

// PersonRecord 是读出的一份档案。
type PersonRecord struct {
	// ID：稳定标识（UUID）。创建时生成，之后不变；被并入另一份档案之后仍然可以用它查到保留的那份。
	ID          string
	DisplayName string
	// Aliases：别名，不含显示名称。并入这份档案的旧档案的名称与别名也在这里。
	Aliases []string
	// Attributes：结构化属性。并入的旧档案里有而这份没有的键也在这里。
	Attributes map[string]string
	Status     PersonStatus
	MergedInto *string
	// MergedIDs：并入这份档案的旧档案的标识。
	MergedIDs    []string
	Origin       string
	UserEditedAt *time.Time
	// PrivacyLevel：读取时按来源此刻的等级算出的有效等级（不变式见 effectivePersonLevel）。
	PrivacyLevel *domain.PrivacyLevel
	PrivacyBasis *domain.PrivacyBasis
	CreatedAt    time.Time
	UpdatedAt    time.Time
}

// IsUserProtected：受用户修改保护：非用户的写入不能改写或删除这份档案（仍可以给它关联记忆、补充来源）。
func (p PersonRecord) IsUserProtected() bool { return p.Origin == "user" || p.UserEditedAt != nil }

// Names 返回显示名称与全部别名。
func (p PersonRecord) Names() []string { return append([]string{p.DisplayName}, p.Aliases...) }

// PersonRevision 是一次修改**之前**的档案。ChangedBy 与 ChangedAt 是把它替换掉的那次修改。
type PersonRevision struct {
	PersonID    string
	DisplayName string
	Aliases     []string
	Attributes  map[string]string
	ChangedBy   string
	ChangedAt   time.Time
}

// PersonQuery 是人物的检索条件。用 NewPersonQuery 取默认值（Limit 50）。
type PersonQuery struct {
	// Keywords：名称、别名或属性里的词；为空表示列出全部，最近有变化的在前。
	Keywords string
	Match    MatchMode
	Limit    int
	Offset   int
}

// NewPersonQuery 返回带默认值的查询（Limit 50，与 Swift 相同）。
func NewPersonQuery() PersonQuery { return PersonQuery{Limit: 50} }

// PersonOverview 是人物列表里的一行：档案加上关联记忆的概况（只数访问主体看得到的有效记忆）。
type PersonOverview struct {
	Person      PersonRecord
	MemoryCount int
	// LastMemoryAt：关联的记忆里最近一次变化的时间；没有关联记忆时为 nil。
	LastMemoryAt *time.Time
}

// PersonLinkOutcome 是关联一条记忆的结果。
type PersonLinkOutcome int

const (
	PersonLinked PersonLinkOutcome = iota + 1
	PersonAlreadyLinked
)

// PersonMergeStatus 是合并建议或合并记录的状态。
type PersonMergeStatus string

const (
	// PersonMergeProposed：Agent 提出、等用户确认。
	PersonMergeProposed PersonMergeStatus = "proposed"
	// PersonMergeMerged：已合并（用户确认或用户自己发起）。
	PersonMergeMerged PersonMergeStatus = "merged"
	// PersonMergeRejected：用户否决了这条建议：这两份档案是不同的人，之后不再提出。
	PersonMergeRejected PersonMergeStatus = "rejected"
	// PersonMergeUndone：合并之后被用户撤销：同样视为"不同的人"。
	PersonMergeUndone PersonMergeStatus = "undone"
)

func parsePersonMergeStatus(s string) PersonMergeStatus {
	switch st := PersonMergeStatus(s); st {
	case PersonMergeProposed, PersonMergeMerged, PersonMergeRejected, PersonMergeUndone:
		return st
	default:
		return PersonMergeProposed
	}
}

// PersonMergeRecord 是一条合并建议或合并记录。
type PersonMergeRecord struct {
	ID         int64
	KeptID     string
	MergedID   string
	Status     PersonMergeStatus
	ProposedBy string
	// Reason：提出的理由（Agent 写的一句话）。是内容：只有用户本人读得到。
	Reason     *string
	CreatedAt  time.Time
	ResolvedAt *time.Time
}

// MARK: 名称的比较
//
// 只用来**提示可能是同一个人**（新建时列出同名的已有档案、让写入方明确表态），以及记住用户删除过的名称；
// 从不据此自动合并或关联——同名不等于同一个人。对应 PersonName。

var lowerCaser = cases.Lower(language.Und)

// lowercased 对应 Swift 的 String.lowercased()（不依赖区域设置的完整小写映射）。
func lowercased(s string) string { return lowerCaser.String(s) }

// PersonNameKey 是比较用的键：兼容分解后再组合（NFKC）、不分大小写、去掉全部空白。
func PersonNameKey(name string) string {
	folded := lowercased(norm.NFKC.String(name))
	var b strings.Builder
	b.Grow(len(folded))
	for _, r := range folded {
		if !unicode.IsSpace(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// CleanPersonName 清理一个名称：去掉首尾空白，把中间连续的空白并成一个空格。
// 空白按字形簇判断（与 Swift 的 Character.isWhitespace 相同：看字形簇的第一个标量）。
func CleanPersonName(name string) string {
	var parts []string
	var current strings.Builder
	state := -1
	rest := name
	for len(rest) > 0 {
		var cluster string
		cluster, rest, _, state = uniseg.FirstGraphemeClusterInString(rest, state)
		first, _ := firstRune(cluster)
		if unicode.IsSpace(first) {
			if current.Len() > 0 {
				parts = append(parts, current.String())
				current.Reset()
			}
			continue
		}
		current.WriteString(cluster)
	}
	if current.Len() > 0 {
		parts = append(parts, current.String())
	}
	return strings.Join(parts, " ")
}

func firstRune(s string) (rune, bool) {
	for _, r := range s {
		return r, true
	}
	return 0, false
}

// CleanPersonAliases 清理一组别名：去掉空的、与显示名称相同的、彼此重复的（按 PersonNameKey 比较），保持顺序。
func CleanPersonAliases(aliases []string, displayName string) []string {
	seen := map[string]bool{PersonNameKey(displayName): true}
	out := []string{}
	for _, alias := range aliases {
		cleaned := CleanPersonName(alias)
		if cleaned == "" {
			continue
		}
		key := PersonNameKey(cleaned)
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, cleaned)
	}
	return out
}
