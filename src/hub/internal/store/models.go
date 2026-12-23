package store

import (
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 对应 AmaiStore/StoreModels.swift。可空的文本字段用 *string：NULL 与空字符串在库里是两回事
// （例如"没有标题"与"标题为空"），接管来的数据两种都可能出现。

// Str 返回指向字符串的指针，构造可空字段时用。
func Str(s string) *string { return &s }

// Box 是内容块的位置：相对所在面的图像，归一化，原点左上。对应 OCRBox。
type Box struct {
	X, Y, Width, Height float64
}

// Rect 是全局坐标（点）下的矩形。对应 CGRect。
type Rect struct {
	X, Y, Width, Height float64
}

// BlockWrite 是一个已经脱敏的内容块。主数据库只接受脱敏后的内容：未脱敏的文字不落盘（ADR-0015）。
type BlockWrite struct {
	// Kind：ocr_line | ax_node | vlm_paragraph；为空时按 ocr_line。
	Kind string
	Text string
	// Box 没有位置时为 nil。
	Box        *Box
	Confidence *float32
	// Privacy：Node 的本地检测为 L4 时在这里给出；nil 表示还没有做 L0–L3 的分类（常态）。
	Privacy *domain.PrivacyVerdict
	// CloudCheck：经过了哪个版本的本地 L4 检测。**为空时存储层把这个块按 L4 保存**（没检测过的内容不给任何模型）。
	CloudCheck string
	// Role：辅助功能节点的角色（标准角色名）。结构信息，不含内容；进入块的哈希。
	Role *string
	// storedHash：这个块是存储层按内容引用解析出来的（ResolveContent），沿用它已有的块哈希。
	// 不重新计算：落盘的坐标精度（万分之一）与哈希用的量化（千分之一）不同，从落盘的值重算可能差一个单位。
	storedHash []byte
}

// ContextWrite 是窗口元数据与它的字段级隐私等级。
type ContextWrite struct {
	AppName  *string
	BundleID *string
	// WindowTitle 已脱敏。
	WindowTitle  *string
	AppPrivacy   *domain.PrivacyVerdict
	TitlePrivacy *domain.PrivacyVerdict
	// CloudCheck：标题经过了哪个版本的本地 L4 检测。为空且有标题时，标题按 L4 保存。
	CloudCheck string
}

// AXFocusWrite 是一次辅助功能读取里有键盘焦点的元素。不含文字。
type AXFocusWrite struct {
	Role string
	// BlockOrdinal：焦点元素对应的内容块在 AXBlocks 里的位置；元素没有文字或对不上时为 nil。
	BlockOrdinal *int
}

// DeferredOCRWrite 是一条待事后识别的感知数据所需的信息（deferred_ocr 的一行）。只有位置与几何。
type DeferredOCRWrite struct {
	// Reason：deferred | backlog
	Reason string
	// RawRef：设备的原始缓冲里那一帧整屏画面的位置。
	RawRef string
	// Region：窗口画面在整屏图像上的范围（归一化，原点左上）。
	Region Box
	// VisibleParts：Region 里属于这个窗口的部分（相对 Region 归一化）；空表示整块。
	VisibleParts []Box
	// Coverage：Region 对应的全局坐标范围。
	Coverage Rect
	// SameAs：同一个窗口、画面相同的更早一条待识别的感知数据；那一条已经不在等待中时这一条自己排队。
	SameAs *string
}

// ObservationWrite 是一条感知数据（一个面）。
type ObservationWrite struct {
	ID        string
	Scope     string
	DisplayID *uint32
	WindowID  *uint32
	Context   ContextWrite
	IsFocused bool
	// Blocks：这一面的文字内容块，按阅读顺序。空表示没有文字。
	Blocks         []BlockWrite
	RedactionCount int
	Truncated      bool
	// OCRState：fresh | reused | empty | skipped:<原因> | failed | deferred（须同时给出 Deferred）
	OCRState         string
	RawRef           *string
	Deferred         *DeferredOCRWrite
	RedactionVersion int
	// 窗口级的面：窗口的完整范围、同一批里的前后次序、层级与可见比例。
	Frame           *Rect
	ZOrder          *int
	Layer           *int
	VisibleFraction *float64
	// AXBlocks：辅助功能读到的内容块（kind = ax_node），按文档顺序。
	AXBlocks         []BlockWrite
	AXRedactionCount int
	AXTruncated      bool
	// AXState：none | fresh | reused | empty | skipped:<原因> | unavailable:<原因> | failed；为空时按 none。
	AXState string
	AXFocus *AXFocusWrite
	// ContentRef、AXContentRef：沿用这台设备上报过的内容时，以内容哈希（content.hash，16 字节）代替内联的块。
	// 只在对应的块为空时使用；Hub 上找不到时 Write 返回 *UnknownContentError，什么都不写（见 ingest_support.go）。
	ContentRef   []byte
	AXContentRef []byte
}

// CaptureWrite 是一次感知（一个批次）。
type CaptureWrite struct {
	ID          string
	WallTime    time.Time
	MonoTime    uint64
	TriggerKind string
	// TriggerDetail、SkipReason 没有时为 nil。
	TriggerDetail  *string
	IdleSeconds    *float64
	KeyIdleSeconds *float64
	SkipReason     *string
	// Origin：数据从哪条路径进来（batch、legacy-spool）。
	Origin       string
	Observations []ObservationWrite
}

// StreamRef 是一条记录在设备发件流里的位置（ADR-0021 第 1 条）。零值表示不属于任何流（本机直接写入）。
type StreamRef struct {
	// DeviceID 由连接的认证得出，不由消息体声明；为空时是 LocalDeviceID。
	DeviceID string
	// StreamID 为空时不更新确认状态。
	StreamID string
	// Seq 是流内单调递增、不复用的序号，从 1 开始。
	Seq int64
}

// SealedBatch 是 Node 封装好的批次：已脱敏、每块带 L4 判定与规则版本，加上它在发件流里的位置。
type SealedBatch struct {
	Capture CaptureWrite
	Stream  StreamRef
	// DeviceTimeZone：设备时区（IANA 名称），不知道时为空。
	DeviceTimeZone string
	// ReceivedAt：Hub 接收时间；零值时取存储层的时钟。
	ReceivedAt time.Time
	// DeferAck：写入批次但暂不推进该流的确认状态。批次带图像时用：摄入层在图像附上之后再调 ConcludeRecord，
	// 这样"序号已有结论"意味着文字与图像都已落定——中途崩溃后水位没有越过这条记录，Node 会重发。
	DeferAck bool
}

// WriteResult 是一条记录的结论（ADR-0021 第 2 条的前三种；永久拒绝与稍后重试以错误返回）。
type WriteResult int

const (
	// Written：首次写入。
	Written WriteResult = iota + 1
	// Duplicate：这个批次已经写过（按批次标识幂等）。
	Duplicate
	// Tombstoned：落在已删除的时间段内，丢弃。
	Tombstoned
)

// WriteOutcome 对应 Swift 的 WriteOutcome，加上这次写入之后该流的确认水位。
type WriteOutcome struct {
	Result WriteResult
	// Observations、NewBlocks 只在 Written 时有值；NewBlocks 是这次新增的内容块数（其余命中了去重）。
	Observations int
	NewBlocks    int
	// Late：批次时间早于记忆生成已经处理到的位置，时间范围已记入待补做。
	Late bool
	// AckedSeq：该流的连续确认水位；批次不属于任何流时为 0。
	AckedSeq int64
}

// DeferredTextWrite 是事后识别的结果，填给一条待识别的感知数据。文字已经脱敏、做过 L4 检测。
type DeferredTextWrite struct {
	ObservationID string
	// OCRState：fresh | empty | failed:<原因> | skipped:<原因>
	OCRState       string
	Blocks         []BlockWrite
	RedactionCount int
	Truncated      bool
}

// DeferredCompletionOutcome 是一次补写的结果。
type DeferredCompletionOutcome struct {
	// Completed：填上了结果的感知数据条数。
	Completed int
	// Gone：已经不在等待中的条数：用户删除了、落在墓碑里、已经被填过。这些不写，不复活。
	Gone int
	// NewBlocks：新增的内容块数。
	NewBlocks int
	// AckedSeq：补写属于某个流时，该流的连续确认水位。
	AckedSeq int64
}

// DeferredTarget 是一个事后识别任务要填的一条感知数据，带它的上下文（标题已脱敏）：L4 检测按各自的上下文做。
type DeferredTarget struct {
	ObservationID string
	WallTime      time.Time
	AppName       *string
	BundleID      *string
	WindowTitle   *string
	// ContentBelongsToApp：窗口级的面为 true；整块显示器的面为 false。
	ContentBelongsToApp bool
}

// DeferredRecognitionTask 是一个事后识别任务：一帧画面里一个窗口的范围，识别一次，结果填给 Targets 里的每一条。
type DeferredRecognitionTask struct {
	ObservationID string
	WallTime      time.Time
	Reason        string
	RawRef        string
	Region        Box
	VisibleParts  []Box
	Coverage      Rect
	// Frame：窗口的完整范围（全局坐标）。识别出的坐标相对它归一化保存。
	Frame Rect
	// Attempts：已经失败过的次数。
	Attempts int
	// Targets：要识别的那一条在前，之后是指向它的各条（按时间）。
	Targets []DeferredTarget
}

// MatchMode 是关键词之间的关系。
type MatchMode int

const (
	// MatchAll：取交集（默认）。
	MatchAll MatchMode = iota
	// MatchAny：取并集。
	MatchAny
)

// ObservationQuery 是感知数据的检索条件。零值的 Limit 为 0，返回空结果：用 NewObservationQuery 取默认值。
type ObservationQuery struct {
	From      *time.Time
	To        *time.Time
	BundleIDs []string
	// AppName：应用名，子串匹配，不区分大小写。
	AppName string
	// WindowTitle：窗口标题，子串匹配，不区分大小写。
	WindowTitle string
	Keywords    string
	Match       MatchMode
	TriggerKind string
	Limit       int
	Offset      int
}

// NewObservationQuery 返回带默认值的查询（Limit 20，与 Swift 相同）。
func NewObservationQuery() ObservationQuery { return ObservationQuery{Limit: 20} }

// Disclosure 是一次读取向访问主体披露的内容的隐私概况。派生数据的等级继承据此计算：读到过什么由宿主记录。
type Disclosure struct {
	MaxLevel             *domain.PrivacyLevel
	IncludesUnclassified bool
}

// Include 并入一段被披露的内容的等级（nil 表示未分类）。
func (d *Disclosure) Include(level *domain.PrivacyLevel) {
	if level == nil {
		d.IncludesUnclassified = true
		return
	}
	if d.MaxLevel == nil || *level > *d.MaxLevel {
		l := *level
		d.MaxLevel = &l
	}
}

// Merge 并入另一份概况。
func (d *Disclosure) Merge(other Disclosure) {
	if other.MaxLevel != nil {
		d.Include(other.MaxLevel)
	}
	d.IncludesUnclassified = d.IncludesUnclassified || other.IncludesUnclassified
}

// ObservationHit 是一条检索结果：同一份内容在同一个上下文里**连续**出现多次时合并成一条。
// 所有字段都已按访问主体过滤：看不到的应用、标题为 nil，摘录只由看得到的内容块拼成。
type ObservationHit struct {
	// ID：这一组里最新的一条感知数据。
	ID          string
	FirstSeen   time.Time
	LastSeen    time.Time
	Count       int
	Scope       string
	AppName     *string
	BundleID    *string
	WindowTitle *string
	// Excerpt：命中处附近的摘录；没有关键词时是开头的一段。
	Excerpt string
	// VisibleBytes：访问主体可见的文字字节数。
	VisibleBytes int
	// IsPartial：这一组里有访问主体看不到的内容（内容块、应用或标题）。
	IsPartial  bool
	Disclosure Disclosure
}

// ObservationBlock 是读取时返回的内容块。
type ObservationBlock struct {
	// ID：稳定的块标识，来源关联引用它。
	ID           int64
	Kind         string
	Text         string
	Box          *Box
	Confidence   *float32
	PrivacyLevel *domain.PrivacyLevel
	PrivacyBasis *domain.PrivacyBasis
	// Topics：涉及的类别；nil 是还没有判定。
	Topics *domain.Topics
	Role   *string
}

var editableRoles = map[string]bool{"AXTextField": true, "AXTextArea": true, "AXComboBox": true, "AXSearchField": true}

// IsEditable 报告是否是可编辑的文字角色（输入框、文本区）。判断只用标准角色名。
func (b ObservationBlock) IsEditable() bool { return b.Role != nil && editableRoles[*b.Role] }

// ObservationFocus 是一条感知数据里有键盘焦点的元素（辅助功能报告）。
type ObservationFocus struct {
	Role string
	// BlockID：焦点元素的内容块，且访问主体可见；元素没有文字、对不上或不可见时为 nil。
	BlockID *int64
	// IsEmpty：焦点元素没有文字。不可见与没有文字区分开：不可见时为 false、BlockID 为 nil。
	IsEmpty bool
}

// IsEditable 报告焦点元素是否可编辑。
func (f ObservationFocus) IsEditable() bool { return editableRoles[f.Role] }

// ObservationDetail 是一条感知数据的完整读取结果，已按访问主体过滤。
type ObservationDetail struct {
	ID                string
	CaptureID         string
	DeviceID          string
	WallTime          time.Time
	TriggerKind       string
	IdleSeconds       *float64
	KeyIdleSeconds    *float64
	AXFocus           *ObservationFocus
	Scope             string
	DisplayID         *uint32
	WindowID          *uint32
	AppName           *string
	BundleID          *string
	WindowTitle       *string
	AppPrivacyLevel   *domain.PrivacyLevel
	TitlePrivacyLevel *domain.PrivacyLevel
	IsFocused         bool
	OCRState          string
	// Blocks：访问主体可见的文字识别内容块，按阅读顺序。
	Blocks  []ObservationBlock
	AXState string
	// AXBlocks：访问主体可见的辅助功能内容块，按文档顺序。
	AXBlocks        []ObservationBlock
	AXTruncated     bool
	Frame           *Rect
	ZOrder          *int
	Layer           *int
	VisibleFraction *float64
	// IsPartial：有内容因权限被略去（内容块、应用或标题）。
	IsPartial bool
	// RedactionCount、RawRef 只给用户本人（不变式 24）。
	RedactionCount   int
	Truncated        bool
	RawRef           *string
	RedactionVersion int
	Disclosure       Disclosure
}

// Text 返回可见内容块的文字，按行拼接；没有可见的块时 ok 为 false。
func (d ObservationDetail) Text() (text string, ok bool) { return joinBlockText(d.Blocks) }

// AXText 返回可见的辅助功能内容块的文字，每个节点一段。
func (d ObservationDetail) AXText() (text string, ok bool) { return joinBlockText(d.AXBlocks) }

func joinBlockText(blocks []ObservationBlock) (string, bool) {
	if len(blocks) == 0 {
		return "", false
	}
	n := len(blocks) - 1
	for _, b := range blocks {
		n += len(b.Text)
	}
	buf := make([]byte, 0, n)
	for i, b := range blocks {
		if i > 0 {
			buf = append(buf, '\n')
		}
		buf = append(buf, b.Text...)
	}
	return string(buf), true
}

// AccessGrant 是授权表里的一行。
type AccessGrant struct {
	Principal          string
	Scope              string
	MaxLevel           domain.PrivacyLevel
	SensitiveConfirmed bool
	AllowsImages       bool
}

// EraseReport 是一次删除里感知数据部分的数量。
type EraseReport struct {
	Captures     int
	Observations int
	// Blocks：随之删除的内容块（时间段外没有其他引用的那些）。
	Blocks int
}

// DerivedErasure 是派生数据受到的影响。由派生数据的钩子填写（见 hooks.go）；没有接入时全为 0。
// 对应 AmaiStore/DerivedModels.swift 的 DerivedErasure。
type DerivedErasure struct {
	// Links：状态被改为 source_deleted / source_expired 的关联数。
	Links             int
	DeletedActivities int
	DeletedMemories   int
	// RetainedActivities、RetainedMemories：失去了一部分证据但保留下来的活动与记忆。
	RetainedActivities int
	RetainedMemories   int
	DeletedPeople      int
}

// EraseOutcome 是 Erase 与 PurgeObservations 的结果。
type EraseOutcome struct {
	Report  EraseReport
	Derived DerivedErasure
	// TombstoneSeq：这次删除写下的墓碑编号；没有写墓碑（到期清理、范围全在未来）时为 0。
	TombstoneSeq int64
}

// ErasePreviewItem 是预览里的一条派生数据：标识与活动的标题或记忆的文字。
type ErasePreviewItem struct {
	ID   string
	Text string
}

// ErasePreview 是用户确认删除一个时间段之前看到的预览。与实际删除走同一段代码，结果一致。
// 派生数据的各项由派生数据的钩子填写。
type ErasePreview struct {
	Report             EraseReport
	DeletedActivities  []ErasePreviewItem
	DeletedMemories    []ErasePreviewItem
	RetainedActivities []ErasePreviewItem
	RetainedMemories   []ErasePreviewItem
	DeletedPeople      []ErasePreviewItem
}

// Statistics 是容量统计，供状态显示使用。只有数量与字节数。
// 图像相关的统计（images、imageBytes 等）由图像部分提供，不在这里。
type Statistics struct {
	Captures             int
	SkippedCaptures      int
	Observations         int
	ObservationsWithText int
	ObservationsWithAX   int
	Contexts             int
	// Contents：去重后的提取结果数；AXContents：其中辅助功能的。
	Contents   int
	AXContents int
	// Blocks、BlockBytes：去重后的内容块数与它们的文字字节数。
	Blocks     int
	BlockBytes int64
	// BlockReferences：内容到内容块的引用行数（去重前的块数）。
	BlockReferences    int
	AXBlocks           int
	AXBlockBytes       int64
	AXBlockReferences  int
	UnclassifiedBlocks int
	// BlocksByLevel：各等级的内容块数，下标即等级。
	BlocksByLevel [5]int
	// DeferredObservations：等待事后识别的感知数据条数；DeferredRecognitions：其中需要真正识别的条数。
	DeferredObservations int
	DeferredRecognitions int
	// IndexBytes：全文索引占用的字节数；取不到时为 nil。
	IndexBytes *int64
	// FileBytes：数据库文件（含 WAL）的字节数。
	FileBytes int64
	Earliest  *time.Time
	Latest    *time.Time
}
