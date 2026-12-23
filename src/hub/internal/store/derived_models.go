package store

import (
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 派生数据（活动记录、长期记忆）、用户笔记、来源关联与运行记录的数据契约。
// 对应 AmaiStore/DerivedModels.swift。感知数据的契约在 models.go。

// MARK: 写入者

// NoteAuthor 是笔记的写入者。Agent 不能写笔记，所以没有这个选项（不变式 42）。
// 对应 DerivedModels.swift 的 NoteAuthor；取值即写进 note.origin 的值。
type NoteAuthor string

const (
	NoteAuthorUser     NoteAuthor = "user"
	NoteAuthorImporter NoteAuthor = "import"
	// NoteAuthorImportedDigest 是导入的日终摘要：旧 daily 文件里 amai:digest 区块的正文。它由系统生成，不是用户写下的内容，
	// 只能放在某一天的范围里。读取方用 NoteRecord.IsDayDigest 把它与当天的用户笔记分开。
	NoteAuthorImportedDigest NoteAuthor = "import:digest"
)

// digestOriginSuffix：日终摘要的 origin 是 digest，或以 :digest 结尾。
const digestOriginSuffix = "digest"

// IsDigestOrigin 报告这个 origin 是不是日终摘要。
func IsDigestOrigin(origin string) bool {
	return origin == digestOriginSuffix || strings.HasSuffix(origin, ":"+digestOriginSuffix)
}

func (a NoteAuthor) valid() bool {
	return a == NoteAuthorUser || a == NoteAuthorImporter || a == NoteAuthorImportedDigest
}

// MARK: 隐私等级

// PrivacyFloor 是写入方给出的等级：记忆生成的模型为它写下的活动或记忆声明的 L0–L3 分类。
// 存储层把它存为下限，再与关键证据里已有的等级取高，所以最终的等级不会低于它，也不会低于证据。
type PrivacyFloor struct {
	// Level：声明的等级（L0–L3）；没有声明时为 nil。
	Level *domain.PrivacyLevel
	// Unclassified：保留字段，不再起作用（只原样记进运行记录的 read_unclassified）。
	Unclassified bool
}

// Floor 构造一个声明了等级的下限。
func Floor(level domain.PrivacyLevel) PrivacyFloor { return PrivacyFloor{Level: &level} }

// DerivedPrivacy 是写入一条派生数据时它的等级从哪里来。零值是"继承、没有声明等级"。
// 对应 DerivedModels.swift 的 DerivedPrivacy。
type DerivedPrivacy struct {
	fixed *domain.PrivacyVerdict
	floor PrivacyFloor
}

// InheritedPrivacy：等级 = 下限与全部有效关键证据的最高者，由存储层在写入时算出，并在来源的等级变化时重新计算。
// Agent 的写入只能用这一种：调用方给出的是模型声明的等级（作为下限），存储层再与证据取高，所以无法写出比证据更低的等级。
func InheritedPrivacy(floor PrivacyFloor) DerivedPrivacy { return DerivedPrivacy{floor: floor} }

// FixedPrivacy：明确给定，不随来源变化：导入时按规则给的初值（rule:migration）、用户新建时自己选的（user）。
func FixedPrivacy(verdict domain.PrivacyVerdict) DerivedPrivacy {
	v := verdict
	if v.Level != nil {
		l := *v.Level
		v.Level = &l
	}
	return DerivedPrivacy{fixed: &v}
}

// MARK: 活动记录

// ActivityStatus 是活动的状态。
type ActivityStatus string

const (
	// ActivityOpen：还在进行，后续的运行可以延续它（改时间范围、标题、摘要），标识不变。
	ActivityOpen   ActivityStatus = "open"
	ActivityClosed ActivityStatus = "closed"
)

// ActivityWrite 是要写入的一条活动。
type ActivityWrite struct {
	// ID：稳定标识（UUID）。nil 表示新建并由存储层生成；导入旧片段时传入原 UUID。
	ID *string
	// Day：所属的日期（yyyy-MM-dd）。跨时区与跨午夜怎么归属由调用方决定。
	Day      string
	Start    time.Time
	End      time.Time
	Title    string
	Summary  string
	Category string
	// Apps：涉及的应用 bundle id，按首次出现顺序。
	Apps       []string
	Confidence *float64
	// Status 为空时按 closed。
	Status ActivityStatus
	// Privacy：新建时生效；非用户的更新只会并入下限，不会让等级降低；用户自己的更新不改变等级。
	Privacy DerivedPrivacy
}

// ActivityOutcomeKind 是 UpsertActivity 的结论。
type ActivityOutcomeKind int

const (
	ActivityCreated ActivityOutcomeKind = iota + 1
	ActivityUpdated
	// ActivityUnchanged：与已有的记录完全相同，没有任何改动。
	ActivityUnchanged
	// ActivityUserEditKept：这条活动被用户修改过：只接受了时间范围的延长与新的来源关联，标题、摘要等保持用户的版本。
	ActivityUserEditKept
	// ActivityTombstoned：时间范围与用户已删除的时间段重叠，没有写入。
	ActivityTombstoned
)

// ActivityWriteOutcome 对应 Swift 的 ActivityWriteOutcome。
type ActivityWriteOutcome struct {
	Kind ActivityOutcomeKind
	// ID：写入（或保留）的活动的标识；被墓碑挡下时为空。
	ID string
	// Reason：ActivityUserEditKept 的说明，可以原样回给模型。
	Reason string
}

// ActivityQuery 是活动的检索条件。用 NewActivityQuery 取默认值（Limit 50）。
type ActivityQuery struct {
	// From、To：与 [From, To] 有重叠的活动。
	From *time.Time
	To   *time.Time
	// Day 为 nil 表示不限。
	Day        *string
	Categories []string
	Keywords   string
	Match      MatchMode
	Limit      int
	Offset     int
}

// NewActivityQuery 返回带默认值的查询（Limit 50，与 Swift 相同）。
func NewActivityQuery() ActivityQuery { return ActivityQuery{Limit: 50} }

// ActivityRecord 是读出的一条活动。
type ActivityRecord struct {
	ID           string
	Day          string
	Start        time.Time
	End          time.Time
	Title        string
	Summary      string
	Category     string
	Apps         []string
	Confidence   *float64
	Origin       string
	Status       ActivityStatus
	UserEditedAt *time.Time
	PrivacyLevel *domain.PrivacyLevel
	PrivacyBasis *domain.PrivacyBasis
	// Topics：涉及的类别，nil 是还没有判定；TopicsByUser：由用户设定。
	Topics       *domain.Topics
	TopicsByUser bool
	// Partial：这个主体读不到其中一些句子，Summary 只有读得到的。只供 Hub 内部使用，不向客户端说明。
	Partial   bool
	CreatedAt time.Time
	UpdatedAt time.Time
}

// MARK: 长期记忆

// MemoryStatus 是记忆的状态。
type MemoryStatus string

const (
	MemoryActive MemoryStatus = "active"
	// MemoryRetired：撤下，不再有效，行保留。
	MemoryRetired MemoryStatus = "retired"
	// MemoryMerged：被合并进另一条，MergedInto 指向保留的那条。
	MemoryMerged MemoryStatus = "merged"
)

// MemoryCategories 是长期记忆的分区（不变式 43）。
var memoryCategories = []string{"general", "work", "goals", "social", "health", "finance"}

// MemoryCategories 返回长期记忆的分区名。
func MemoryCategories() []string { return append([]string(nil), memoryCategories...) }

func isMemoryCategory(name string) bool {
	for _, c := range memoryCategories {
		if c == name {
			return true
		}
	}
	return false
}

// MemoryWrite 是要新建的一条记忆。
type MemoryWrite struct {
	// Category：分区名：general | work | goals | social | health | finance。
	Category string
	Section  *string
	Text     string
	// Attributes：结构化字段（如财务的金额与币种）。
	Attributes map[string]string
	// SourceDays：旧数据只有来源日期，没有可解析的来源关联。
	SourceDays []string
	Privacy    DerivedPrivacy
}

// MemoryCreation 是 CreateMemory 的结果。
type MemoryCreation struct {
	ID string
	// AlreadyExisted：同一分区里已经有一条文字完全相同的有效记忆：没有新建，返回的是它的标识，新的来源已并入。
	AlreadyExisted bool
}

// MemoryChange 是对一条记忆的修改。没有给出的字段保持不变。
type MemoryChange struct {
	Text *string
	// MoveSection 为 true 时移到 Section（nil 表示不属于任何小节），排在该小节的末尾。
	MoveSection bool
	Section     *string
	// Attributes 为 nil 表示不变；非 nil（包括空的）表示整份替换。
	Attributes map[string]string
	// Floor：非用户的改写并入这条记忆的下限（等级只升不降）；用户自己的修改不改变等级。
	Floor PrivacyFloor
}

// MemoryOrder 是不带关键词时结果的顺序。带关键词时一律按相关度。
type MemoryOrder int

const (
	// MemoryOrderStructure：按分区、小节与小节内的顺序（默认）。
	MemoryOrderStructure MemoryOrder = iota
	// MemoryOrderRecentlyUpdated：按最近一次内容变化的时间，新的在前。
	MemoryOrderRecentlyUpdated
)

// MemoryQuery 是记忆的检索条件。用 NewMemoryQuery 取默认值（只查有效的，Limit 50）。
type MemoryQuery struct {
	// Categories：空表示全部分区。下游 Agent 只会得到有授权的分区；一个都没有授权时返回 domain.ErrAccessDenied。
	Categories []string
	// Section：小节名，精确匹配；nil 表示不限。
	Section *string
	// Statuses 为空时没有结果。
	Statuses []MemoryStatus
	Keywords string
	Match    MatchMode
	Order    MemoryOrder
	Limit    int
	Offset   int
}

// NewMemoryQuery 返回带默认值的查询（与 Swift 相同：只查有效的，Limit 50）。
func NewMemoryQuery() MemoryQuery {
	return MemoryQuery{Statuses: []MemoryStatus{MemoryActive}, Limit: 50}
}

// MemoryRecord 是读出的一条记忆。
type MemoryRecord struct {
	ID           string
	Category     string
	Section      *string
	Text         string
	Attributes   map[string]string
	SourceDays   []string
	Position     int
	Status       MemoryStatus
	MergedInto   *string
	Origin       string
	ConfirmedAt  *time.Time
	UserEditedAt *time.Time
	PrivacyLevel *domain.PrivacyLevel
	PrivacyBasis *domain.PrivacyBasis
	CreatedAt    time.Time
	UpdatedAt    time.Time
}

// IsUserProtected：受用户修改保护：非用户的写入不能改写、撤下、删除或合并它（不变式 34）。
func (m MemoryRecord) IsUserProtected() bool {
	return m.Origin == "user" || m.UserEditedAt != nil || m.ConfirmedAt != nil
}

// MemoryRevision 是一次修改**之前**的版本。ChangedBy 与 ChangedAt 是把它替换掉的那次修改。
type MemoryRevision struct {
	MemoryID   string
	Text       string
	Attributes map[string]string
	Section    *string
	Status     MemoryStatus
	ChangedBy  string
	ChangedAt  time.Time
}

// MARK: 笔记

// NoteScope 是笔记所在的位置：某个分区，或某一天。访问范围与所在位置相同
// （分区的笔记按该分区授权，某一天的按活动记录授权）。可比较。
type NoteScope struct {
	day  bool
	name string
}

// CategoryNotes 是某个分区的笔记范围。
func CategoryNotes(category string) NoteScope { return NoteScope{name: category} }

// DayNotes 是某一天（yyyy-MM-dd）的笔记范围。
func DayNotes(day string) NoteScope { return NoteScope{day: true, name: day} }

// IsDay 报告是否是某一天的范围。
func (n NoteScope) IsDay() bool { return n.day }

// Name 返回分区名或日期。
func (n NoteScope) Name() string { return n.name }

// StorageValue 是写进 note.scope 的值。
func (n NoteScope) StorageValue() string {
	if n.day {
		return "daily:" + n.name
	}
	return n.name
}

// ParseNoteScope 从存储的写法还原；空字符串不是范围。
func ParseNoteScope(value string) (NoteScope, bool) {
	if rest, ok := strings.CutPrefix(value, "daily:"); ok {
		return DayNotes(rest), true
	}
	if value != "" {
		return CategoryNotes(value), true
	}
	return NoteScope{}, false
}

func (n NoteScope) accessScope() domain.AccessScope {
	if n.day {
		return domain.ScopeActivity
	}
	return domain.ScopeMemory(n.name)
}

// NoteRecord 是读出的一条笔记。
type NoteRecord struct {
	ID    string
	Scope NoteScope
	// Body：用户写下的原文，逐字节保存。
	Body         string
	Position     int
	Origin       string
	PrivacyLevel *domain.PrivacyLevel
	PrivacyBasis *domain.PrivacyBasis
	// Topics：每天的笔记涉及的类别，nil 是还没有判定；分区笔记不判定。
	Topics    *domain.Topics
	CreatedAt time.Time
	UpdatedAt time.Time
}

// IsDayDigest：这条笔记是某一天的日终摘要，不是用户手写的内容。只凭主数据库里的 scope 与 origin 判断。
func (n NoteRecord) IsDayDigest() bool { return n.Scope.day && IsDigestOrigin(n.Origin) }

// MARK: 来源关联

// LinkRole 是关联的角色。
type LinkRole string

const (
	// LinkKey：Agent 明确引用的关键证据。决定派生数据的等级，也决定来源被用户删除时它是否一并删除。
	LinkKey LinkRole = "key"
	// LinkCoverage：由代码按"时间范围 + 窗口"解析出的覆盖范围。
	LinkCoverage LinkRole = "coverage"
)

// LinkState 是关联的状态（三态）。
type LinkState string

const (
	LinkValid LinkState = "valid"
	// LinkSourceDeleted：来源被用户主动删除。
	LinkSourceDeleted LinkState = "source_deleted"
	// LinkSourceExpired：来源到了保留期限。
	LinkSourceExpired LinkState = "source_expired"
)

func parseLinkRole(s string) (LinkRole, bool) {
	r := LinkRole(s)
	return r, r == LinkKey || r == LinkCoverage
}

func parseLinkState(s string) (LinkState, bool) {
	st := LinkState(s)
	return st, st == LinkValid || st == LinkSourceDeleted || st == LinkSourceExpired
}

// DerivedRef 是关联的起点：一条派生数据。可比较，可作 map 的键。
type DerivedRef struct {
	kind string
	id   string
}

// MemoryRef 指一条记忆。
func MemoryRef(id string) DerivedRef { return DerivedRef{kind: "memory", id: id} }

// ActivityRef 指一条活动。
func ActivityRef(id string) DerivedRef { return DerivedRef{kind: "activity", id: id} }

// Kind 返回 memory 或 activity。
func (r DerivedRef) Kind() string { return r.kind }

// ID 返回标识。
func (r DerivedRef) ID() string { return r.id }

// IsMemory 报告是否指向记忆。
func (r DerivedRef) IsMemory() bool { return r.kind == "memory" }

// IsActivity 报告是否指向活动。
func (r DerivedRef) IsActivity() bool { return r.kind == "activity" }

// EvidenceTarget 是关联的终点：证据。允许的方向只有 记忆 → 活动、记忆 → 感知数据 / 内容块、活动 → 感知数据 / 内容块。
// 可比较，可作 map 的键。
type EvidenceTarget struct {
	kind  string
	id    string
	block int64
}

// ActivityTarget 指一条活动。
func ActivityTarget(id string) EvidenceTarget { return EvidenceTarget{kind: "activity", id: id} }

// ObservationTarget 指一条感知数据（observation.id）。
func ObservationTarget(id string) EvidenceTarget { return EvidenceTarget{kind: "observation", id: id} }

// BlockTarget 指一个内容块（block.id）。
func BlockTarget(id int64) EvidenceTarget { return EvidenceTarget{kind: "block", block: id} }

// Kind 返回 activity、observation 或 block。
func (t EvidenceTarget) Kind() string { return t.kind }

// StorageID 是写进 link.to_id 的值。
func (t EvidenceTarget) StorageID() string {
	if t.kind == "block" {
		return strconv.FormatInt(t.block, 10)
	}
	return t.id
}

// BlockID 返回内容块的标识；不是内容块时 ok 为 false。
func (t EvidenceTarget) BlockID() (id int64, ok bool) { return t.block, t.kind == "block" }

// ParseEvidenceTarget 从存储的写法还原；认不出来时返回 false。
func ParseEvidenceTarget(kind, storageID string) (EvidenceTarget, bool) {
	switch kind {
	case "activity":
		return ActivityTarget(storageID), true
	case "observation":
		return ObservationTarget(storageID), true
	case "block":
		id, ok := parseSwiftInt64(storageID)
		if !ok {
			return EvidenceTarget{}, false
		}
		return BlockTarget(id), true
	default:
		return EvidenceTarget{}, false
	}
}

// parseSwiftInt64 对应 Swift 的 Int64(String)：可选的正负号加十进制数字，没有空白。
func parseSwiftInt64(s string) (int64, bool) {
	if s == "" {
		return 0, false
	}
	digits := s
	if s[0] == '+' || s[0] == '-' {
		digits = s[1:]
	}
	if digits == "" {
		return 0, false
	}
	for i := 0; i < len(digits); i++ {
		if digits[i] < '0' || digits[i] > '9' {
			return 0, false
		}
	}
	v, err := strconv.ParseInt(s, 10, 64)
	return v, err == nil
}

// LinkWrite 是要写入的一条来源关联。Role 为空时按关键证据。
type LinkWrite struct {
	Target EvidenceTarget
	Role   LinkRole
}

// KeyLink 是一条关键证据的关联。
func KeyLink(target EvidenceTarget) LinkWrite { return LinkWrite{Target: target, Role: LinkKey} }

// CoverageLink 是一条覆盖范围的关联。
func CoverageLink(target EvidenceTarget) LinkWrite {
	return LinkWrite{Target: target, Role: LinkCoverage}
}

// EvidenceLink 是读出的一条关联。
type EvidenceLink struct {
	Target    EvidenceTarget
	Role      LinkRole
	State     LinkState
	CreatedBy string
	CreatedAt time.Time
}

// EvidenceList 是一条记忆或活动的证据。
type EvidenceList struct {
	// Links：访问主体可以看到的证据：关键证据在前。
	Links []EvidenceLink
	// HiddenCount：还有多少条证据因权限没有返回。只告诉用户本人与 Amai 自己的引擎；
	// 对下游 Agent 为 nil，不透露还有多少看不到的东西（不变式 25）。
	HiddenCount *int
}

// DerivedReference 是反向查询的一条结果：谁引用了某个证据。
type DerivedReference struct {
	Source DerivedRef
	// Target：它实际指向的终点。查询一条感知数据时，也会返回指向其中某个内容块的关联。
	Target EvidenceTarget
	Role   LinkRole
	State  LinkState
}

// BlockEvidence 是一个内容块作为证据时的样子：块的文字与等级，以及最近一次出现在哪条感知数据里。
// 对应 AmaiDatabase+MemoryManagement.swift 的 BlockEvidence。
type BlockEvidence struct {
	BlockID      int64
	Text         string
	PrivacyLevel *domain.PrivacyLevel
	// ObservationID：引用这个块的感知数据里最近的一条；块已经没有任何感知数据引用时为 nil。
	ObservationID *string
	WallTime      *time.Time
	AppName       *string
	WindowTitle   *string
}

// MARK: 运行记录

// AgentRunStatus 是一次运行的状态。
type AgentRunStatus string

const (
	RunRunning   AgentRunStatus = "running"
	RunCompleted AgentRunStatus = "completed"
	RunMaxSteps  AgentRunStatus = "max_steps"
	RunBudget    AgentRunStatus = "budget"
	RunTimeout   AgentRunStatus = "timeout"
	RunCancelled AgentRunStatus = "cancelled"
	RunFailed    AgentRunStatus = "failed"
)

func parseRunStatus(s string) AgentRunStatus {
	switch st := AgentRunStatus(s); st {
	case RunRunning, RunCompleted, RunMaxSteps, RunBudget, RunTimeout, RunCancelled, RunFailed:
		return st
	default:
		// 认不出来的状态按失败（与 Swift 相同）。
		return RunFailed
	}
}

// AgentRunStart 是一次运行的开始。
type AgentRunStart struct {
	ID string
	// Mode：运行模式，如 incremental | daily。
	Mode         string
	RangeStart   *time.Time
	RangeEnd     *time.Time
	Executor     string
	Model        *string
	PromptDigest *string
	ToolsDigest  *string
}

// AgentRunFinish 是一次运行的结束。
type AgentRunFinish struct {
	Status       AgentRunStatus
	Steps        int
	InputTokens  int
	OutputTokens int
	// Read：这次运行读到过的内容的最高等级（只用于审计，不再决定派生数据的等级）。不记录读到的内容本身。
	Read PrivacyFloor
	// Error：失败的类别或状态说明。不得包含屏幕文字、记忆内容或模型输出。
	Error *string
	// Diagnostics：诊断记录（JSON）：逐步用量、工具调用与执行器事件的时间线，以及重试次数等诊断字段。
	// 与 Error 相同，不得包含内容。新增的诊断字段只放进这份 JSON，不改表结构。
	Diagnostics *string
}

// AgentRunRecord 是读出的一次运行。
type AgentRunRecord struct {
	ID           string
	Mode         string
	RangeStart   *time.Time
	RangeEnd     *time.Time
	Executor     string
	Model        *string
	PromptDigest *string
	ToolsDigest  *string
	Status       AgentRunStatus
	Steps        int
	InputTokens  int
	OutputTokens int
	Read         PrivacyFloor
	StartedAt    time.Time
	FinishedAt   *time.Time
	Error        *string
	Diagnostics  *string
}

// AgentRunWrite 是一次写入类操作的结果：接受了，还是被拒绝以及原因。
type AgentRunWrite struct {
	// TargetKind：memory | activity | link
	TargetKind string
	// TargetID：被拒绝的新建没有标识。
	TargetID *string
	// Operation：create | update | retire | delete | merge | link …
	Operation string
	Accepted  bool
	// RejectReason：拒绝的原因（规则名与标识）。不得包含被拒绝的内容本身：删除时间段时这里不会被清理。
	RejectReason *string
}

// MARK: 统计

// DerivedStatistics 是派生数据的数量统计。只有数量。
type DerivedStatistics struct {
	Activities int
	// ActiveMemoriesByCategory：各分区有效（active）的记忆数。
	ActiveMemoriesByCategory map[string]int
	// Memories：全部状态的记忆行数（含撤下与被合并的）。
	Memories           int
	Notes              int
	Links              int
	ValidLinks         int
	SourceDeletedLinks int
	SourceExpiredLinks int
	// UnclassifiedActivities、UnclassifiedMemories：没有等级的派生数据：对下游 Agent 不可见。
	UnclassifiedActivities int
	UnclassifiedMemories   int
	// People、PersonLinks：有效的人物档案数，与它们同记忆之间的有效关联数。
	People      int
	PersonLinks int
}
