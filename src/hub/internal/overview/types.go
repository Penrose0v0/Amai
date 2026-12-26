package overview

// Kind 是段的类别。取值与 Swift 的 `PerceptionOverview.Segment.Kind` 的 rawValue 相同。
type Kind string

const (
	// KindActivity 有采到内容的采集，且用户有输入。
	KindActivity Kind = "activity"
	// KindIdle 有采集，但用户没有输入。
	KindIdle Kind = "idle"
	// KindSkipped 被隐私策略跳过：只有原因，没有任何内容与应用信息。
	KindSkipped Kind = "skipped"
	// KindGap 没有采集数据；IsFiltered 时也可能是有数据但该主体无权看到。
	KindGap Kind = "gap"
)

// Overview 是感知概览的结构化结果。对应 Swift 的 `PerceptionOverview`（PerceptionOverview.swift:72）。
//
// 时间一律是 Unix 秒（float64），取值与 Swift 的 `Date.timeIntervalSince1970` 逐位相同（见 swiftDate）。
type Overview struct {
	From, To   float64
	Budget     Budget
	IsFiltered bool
	Segments   []Segment
	Statistics Statistics
	// ObservationLabels 是渲染时感知数据标识的写法：完整标识 → 短标识。没有的写完整标识。
	ObservationLabels map[string]string
	// Devices 是各设备自己的概览，只在有两台以上设备的数据时才有（见 BuildDevices）。这时 Segments 是各设备的段依次相接
	//（段号在各设备内从 1 起），Statistics 是合计：时长按时间的并集算，同一时刻只算一次。
	Devices []DeviceOverview
	// ParallelSeconds 是两台以上设备同时处于活动（有键鼠输入）的时长。只有一台设备时为 0。
	ParallelSeconds float64
}

// ObservationLabel 对应 `PerceptionOverview.observationLabel(_:)`。
func (o *Overview) ObservationLabel(id string) string {
	if label, ok := o.ObservationLabels[id]; ok {
		return label
	}
	return id
}

// Segment 对应 `PerceptionOverview.Segment`。字段含义见 Swift 源码的注释（PerceptionOverview.swift:73-124）。
type Segment struct {
	// ID 是段号，从 1 起。
	ID           int
	Kind         Kind
	Start, End   float64
	CaptureCount int
	// Contexts 是这一段里出现的窗口，按时长从多到少，至多前几个；总数见 ContextCount。
	Contexts       []ContextShare
	ContextCount   int
	SwitchCount    int
	ActiveSeconds  float64
	IdleSeconds    float64
	SkippedSeconds float64
	GapSeconds     float64
	SkipReasons    []string
	NewBlockCount  int
	// Excerpts 是新出现内容的摘录，按出现的先后。
	Excerpts []Excerpt
	// ObservationIDs 是可以继续读取的感知数据。
	ObservationIDs []string
	// GroupedByWindow：段里有不止一个窗口，窗口、时长、标识与摘录按窗口分组写在 Windows 里。
	GroupedByWindow bool
	Windows         []WindowExcerpts
	// BackgroundWindows 是窗口级采集里没有焦点、但这一段里出现了新文字的可见窗口。
	BackgroundWindows []BackgroundWindow
}

// Duration 对应 `Segment.duration`（`end.timeIntervalSince(start)`）。
func (s *Segment) Duration() float64 { return swiftInterval(s.End, s.Start) }

// AllExcerpts 是段内全部摘录（含后台窗口的那一行），按渲染的先后。对应 `Segment.allExcerpts`。
func (s *Segment) AllExcerpts() []Excerpt {
	all := append([]Excerpt(nil), s.Excerpts...)
	for _, window := range s.BackgroundWindows {
		if window.Excerpt != nil {
			all = append(all, *window.Excerpt)
		}
	}
	return all
}

// ContextShare 对应 `PerceptionOverview.ContextShare`。字段为 nil 表示缺失或对访问主体不可见（两者不可区分）。
type ContextShare struct {
	AppName      *string
	BundleID     *string
	WindowTitle  *string
	Seconds      float64
	CaptureCount int
}

// WindowExcerpts 是段里一个窗口的摘录与可以读取的感知数据。对应 `PerceptionOverview.WindowExcerpts`。
type WindowExcerpts struct {
	AppName        *string
	BundleID       *string
	WindowTitle    *string
	Seconds        float64
	ObservationIDs []string
	Excerpts       []Excerpt
}

// BackgroundWindow 对应 `PerceptionOverview.BackgroundWindow`。
type BackgroundWindow struct {
	AppName       *string
	BundleID      *string
	WindowTitle   *string
	ObservationID string
	NewBlockCount int
	// Excerpt 取不回文字时为 nil。
	Excerpt *Excerpt
}

// Excerpt 对应 `PerceptionOverview.Excerpt`。
type Excerpt struct {
	// BlockID 是稳定的内容块标识（来源关联可以引用它）；用了标签时是标签那个辅助功能块的标识。
	BlockID int64
	// ObservationID 是这行文字第一次出现时所在的感知数据。
	ObservationID string
	Time          float64
	// Text 过长时截断，以 "…" 结尾；换行与控制字符换成空格。
	Text string
	// IsDraft：这一行落在输入框里（尚未发送的草稿），写出来带 〔输入框〕。
	IsDraft bool
}

// AppShare 对应 `PerceptionOverview.AppShare`。
type AppShare struct {
	AppName      *string
	BundleID     *string
	Seconds      float64
	CaptureCount int
}

// Statistics 对应 `PerceptionOverview.Statistics`。
type Statistics struct {
	CaptureCount        int
	ActiveSeconds       float64
	IdleSeconds         float64
	SkippedSeconds      float64
	GapSeconds          float64
	Apps                []AppShare
	AppCount            int
	ContentSegmentCount int
	NewBlockCount       int
	ExcerptCount        int
}

// Parameters 是概览算法的参数。对应 Swift 的 `OverviewParameters`（PerceptionOverviewBuilder.swift:5-47），
// 取值逐一照抄；各项的含义见 Swift 源码的注释。零值没有意义，用 DefaultParameters。
type Parameters struct {
	IdleSeconds         float64
	MaxCaptureGap       float64
	SimilarityCut       float64
	MergeFloor          float64
	HeaderShare         float64
	MaxContextsShown    int
	MaxAppsShown        int
	MaxLineScalars      int
	ScoreCap            int
	WeightExponent      float64
	ReferenceEvery      int
	MinReferenceGain    int
	MaxObservationRefs  int
	ExcerptPerContext   bool
	MinWindowSeconds    float64
	CueBonus            int
	ReferencePerContext bool
	BackgroundShare     float64
	LabelExtraScalars   int
	LabelHeightMultiple float64
}

// DefaultParameters 是 Swift `OverviewParameters()` 的默认值。
func DefaultParameters() Parameters {
	return Parameters{
		IdleSeconds:         60.0,
		MaxCaptureGap:       120.0,
		SimilarityCut:       0.25,
		MergeFloor:          60.0,
		HeaderShare:         0.4,
		MaxContextsShown:    3,
		MaxAppsShown:        5,
		MaxLineScalars:      64,
		ScoreCap:            48,
		WeightExponent:      0.5,
		ReferenceEvery:      2,
		MinReferenceGain:    4,
		MaxObservationRefs:  12,
		ExcerptPerContext:   true,
		MinWindowSeconds:    2.0,
		CueBonus:            24,
		ReferencePerContext: true,
		BackgroundShare:     0.15,
		LabelExtraScalars:   LabelMaxExtraScalars,
		LabelHeightMultiple: LabelMaxHeightMultiple,
	}
}
