package overview

import (
	"math"
	"slices"
)

// None 是"没有"的下标（Swift 里的 -1）。
const None = -1

// Timeline 是一段时间的采集，**已经按访问主体过滤**：只含该主体看得到的采集、窗口字段与内容块。
// 概览只由它算出来，所以看不到的东西不可能通过切分方式影响输出。
// 对应 Swift 的 `OverviewTimeline`（PerceptionOverviewBuilder.swift:51-118），字段一一对应（Swift 的 Int32 下标这里是 int）。
//
// 通常不直接填它，而是填 Source 再调 Assemble。
type Timeline struct {
	// Steps 是采集，按时间排序。
	Steps []Step
	// Contexts 是窗口元数据里可见的部分，互不相同。
	Contexts    []Context
	SkipReasons []string
	Blocks      []Block
	// Contents 是每份内容里可见的块（Blocks 的下标），按阅读顺序；同一行文字只留第一次出现。
	Contents [][]int
	// Background 是没有焦点、但有可见文字的窗口面，按 Step 排序。
	Background []Background
	// Drafts 是落在输入框里的行（尚未发送的草稿）：感知数据标识 → 内容块标识。
	Drafts map[string]map[int64]struct{}
	// Labels 是摘录时代替识别行的标签：感知数据标识 → 识别行的块标识 → 标签。
	Labels map[string]map[int64]Label
}

// Step 对应 `OverviewTimeline.Step`。用 NewStep 构造：下标的"没有"是 -1 而不是零值。
type Step struct {
	Time float64
	// SkipReason 不小于 0 时是被隐私策略跳过的采集，值为 SkipReasons 的下标。
	SkipReason int
	IsIdle     bool
	// Context 是 Contexts 的下标；没有窗口信息时为 -1。
	Context int
	// Content 是 Contents 的下标；没有可见的文字时为 -1。
	Content int
	// ObservationID 是这次采集的主感知数据；没有时为 nil。
	ObservationID *string
}

// NewStep 给出一个什么都没有的步（Swift 的 `Step(time:)`）。
func NewStep(time float64) Step {
	return Step{Time: time, SkipReason: None, Context: None, Content: None}
}

// Context 是窗口元数据里可见的部分。看不到的字段为 nil：只有不可见字段不同的两个窗口在这里是同一个。
// 对应 `OverviewTimeline.Context`。
type Context struct {
	AppName     *string
	BundleID    *string
	WindowTitle *string
}

// Block 对应 `OverviewTimeline.Block`。
type Block struct {
	ID int64
	// Key 是文字的指纹（Fingerprint）。跨窗口、跨位置相同。
	Key uint64
	// Scalars 是这一行文字的标量数（未截断；超过 Int32 时截到上限）。
	Scalars int
	// Units 是这一行按摘录写出来（截断之后）的开销。
	Units int
	// Cues 是 CueCount；没有计算时为 0。
	Cues int
}

// Background 是一次采集里没有焦点、但有可见文字的窗口（窗口级采集）。对应 `OverviewTimeline.Background`。
type Background struct {
	Step          int
	Context       int
	Content       int
	ObservationID string
}

// Label 是识别出的一行所在界面元素的辅助功能文字：它的内容块标识，与按摘录写出来（截断之后）的开销。
// 对应 `OverviewTimeline.Label`。
type Label struct {
	ID    int64
	Units int
}

// isDraft 对应 `OverviewTimeline.isDraft(_:in:)`。
func (t *Timeline) isDraft(block int, observation *string) bool {
	if observation == nil {
		return false
	}
	ids, ok := t.Drafts[*observation]
	if !ok {
		return false
	}
	_, found := ids[t.Blocks[block].ID]
	return found
}

// label 对应 `OverviewTimeline.label(_:in:)`。
func (t *Timeline) label(block int, observation *string) (Label, bool) {
	if observation == nil {
		return Label{}, false
	}
	found, ok := t.Labels[*observation]
	if !ok {
		return Label{}, false
	}
	label, ok := found[t.Blocks[block].ID]
	return label, ok
}

// Fingerprint 是文字的 64 位指纹（FNV-1a，按 UTF-8 字节）。只用来判断"这行文字是否出现过"。
// 对应 `AmaiDatabase.fingerprint(_:)`（AmaiDatabase+Overview.swift:365）。
func Fingerprint(text string) uint64 {
	hash := uint64(0xCBF2_9CE4_8422_2325)
	for i := 0; i < len(text); i++ {
		hash = (hash ^ uint64(text[i])) * 0x0000_0100_0000_01B3
	}
	return hash
}

// clampInt32 对应 Swift 的 `Int32(clamping:)`。
func clampInt32(value int) int {
	return min(max(value, math.MinInt32), math.MaxInt32)
}

// ---- 取数层交给算法层的输入 ----

// Source 是取数层读出来、**已经应用了访问可见性**的行。Assemble 把它变成 Timeline。
// 它对应 `AmaiDatabase.overviewTimeline`（AmaiDatabase+Overview.swift:87-295）里四条查询的结果；各字段怎么填见包文档。
type Source struct {
	// Captures 是时间范围 [from, to) 内的全部采集，按 (wall_time, capture.id) 排序。
	Captures []SourceCapture `json:"captures"`
	// Contexts 是采集与后台窗口引用到的上下文，按 context.id 升序。
	Contexts []SourceContext `json:"contexts,omitempty"`
	// Blocks 是引用到的内容里**访问主体可见**的块，按 block.id 升序。看不到的块不要放进来。
	Blocks []SourceBlock `json:"blocks,omitempty"`
	// Contents 是引用到的文字内容，按 content.id 升序。
	Contents []SourceContent `json:"contents,omitempty"`
	// Annotations 是算草稿与标签用的辅助功能内容：每一对不同的（辅助功能内容，文字内容）一项。
	Annotations []SourceAnnotation `json:"annotations,omitempty"`
	// UnclassifiedVisible：访问主体看得到没有隐私等级的记录（Swift 的 `visibility.allows(nil)`）。
	// 被隐私策略跳过的采集与没有任何面的采集没有等级，按它决定是否存在。
	UnclassifiedVisible bool `json:"unclassifiedVisible"`
}

// SourceCapture 是一次采集（capture 表的一行）与它的面。
type SourceCapture struct {
	// Time 是 capture.wall_time（Unix 秒）。
	Time float64 `json:"time"`
	// IdleSeconds 是 capture.idle_seconds；NULL 为 nil。
	IdleSeconds *float64 `json:"idleSeconds,omitempty"`
	// SkipReason 是 capture.skip_reason；NULL 为 nil。
	SkipReason *string `json:"skipReason,omitempty"`
	// Primary 是代表这次采集的面：有焦点的优先，窗口先于显示器，其余最后，再按 observation.id；没有任何面时为 nil。
	Primary *SourceSurface `json:"primary,omitempty"`
	// Background 是同一次采集里其余的面中 scope = 'window'、is_focused = 0、上下文与文字内容都不为 NULL 的那些，按同一个排序。
	Background []SourceSurface `json:"background,omitempty"`
}

// SourceSurface 是一条感知数据（observation 表的一行）。
type SourceSurface struct {
	// Observation 是 observation.id。
	Observation string `json:"observation"`
	// Context 是 observation.context_id；NULL 为 nil。
	Context *int64 `json:"context,omitempty"`
	// Content 是 observation.text_content_id；NULL 为 nil。
	Content *int64 `json:"content,omitempty"`
}

// SourceContext 是 context 表的一行。访问主体看不到的字段由取数层置为 nil；AppVisible / TitleVisible 是可见性判定的结果。
type SourceContext struct {
	ID          int64   `json:"id"`
	AppName     *string `json:"appName,omitempty"`
	BundleID    *string `json:"bundleId,omitempty"`
	WindowTitle *string `json:"windowTitle,omitempty"`
	// AppVisible 是 `visibility.allows(app_level)`。
	AppVisible bool `json:"appVisible"`
	// TitleVisible 是 `visibility.allows(title_level)`（标题为 NULL 时算不可见，Assemble 会处理）。
	TitleVisible bool `json:"titleVisible"`
}

// SourceBlock 是 block 表里一个可见的块。
type SourceBlock struct {
	ID   int64  `json:"id"`
	Text string `json:"text"`
}

// SourceContent 是一份文字内容由哪些块组成。
type SourceContent struct {
	ID int64 `json:"id"`
	// Blocks 是 content_block 里这份内容的 block_id，按 ordinal 排序。可以包含看不到的块的标识：不在 Source.Blocks 里的会被忽略。
	Blocks []int64 `json:"blocks"`
}

// SourceAnnotation 是一对（辅助功能内容，文字内容）与用到它的感知数据。
type SourceAnnotation struct {
	// Observations 是 ax_content_id 与 text_content_id 是这一对的感知数据的标识。
	Observations []string `json:"observations"`
	// Ax 是辅助功能内容里访问主体可见的块，按 ordinal 排序。
	Ax []ElementBlock `json:"ax"`
	// Text 是文字内容里访问主体可见的块，按 ordinal 排序；没有文字内容时为空。
	Text []ElementBlock `json:"text,omitempty"`
}

type contextKey struct {
	hasApp, hasBundle, hasTitle bool
	app, bundle, title          string
}

func keyOf(c Context) contextKey {
	var key contextKey
	if c.AppName != nil {
		key.hasApp, key.app = true, *c.AppName
	}
	if c.BundleID != nil {
		key.hasBundle, key.bundle = true, *c.BundleID
	}
	if c.WindowTitle != nil {
		key.hasTitle, key.title = true, *c.WindowTitle
	}
	return key
}

// Assemble 把取数层读出来的行投影成算法用的时间线。对应 `AmaiDatabase.overviewTimeline` 的第 2–5 步与
// `overviewAnnotations`（AmaiDatabase+Overview.swift:141-295、306-357）里 SQL 之外的全部逻辑：
// 上下文按可见的部分去重、算每个块的指纹 / 长度 / 开销 / 线索、每份内容里同一行文字只留第一次、
// 逐次采集判断是否存在、后台窗口跟着它所在的采集、草稿与标签。
//
// 预算与参数会影响时间线（开销按预算的单位算；BackgroundShare、CueBonus、LabelExtraScalars 为 0 时相应的部分不算），
// 所以要与之后 Build 用的相同。
func Assemble(src *Source, budget Budget, p Parameters) *Timeline {
	timeline := &Timeline{}
	withBackground := p.BackgroundShare > 0

	// 引用到的上下文与内容。被跳过的采集如果带着面，它的上下文与内容也算引用到（与 Swift 的查询一致）。
	contextIDs := map[int64]bool{}
	contentIDs := map[int64]bool{}
	for i := range src.Captures {
		capture := &src.Captures[i]
		if capture.Primary != nil {
			if capture.Primary.Context != nil {
				contextIDs[*capture.Primary.Context] = true
			}
			if capture.Primary.Content != nil {
				contentIDs[*capture.Primary.Content] = true
			}
		}
		if withBackground {
			for _, side := range capture.Background {
				if side.Context != nil && side.Content != nil {
					contextIDs[*side.Context] = true
					contentIDs[*side.Content] = true
				}
			}
		}
	}

	// 2. 窗口元数据。看不到的字段在这里置空，之后的分组与切分只认可见的部分。
	type contextInfo struct {
		index                    int
		appVisible, titleVisible bool
	}
	contexts := map[int64]contextInfo{}
	indexes := map[contextKey]int{}
	for _, row := range sortedByID(src.Contexts, func(c SourceContext) int64 { return c.ID }) {
		if !contextIDs[row.ID] {
			continue
		}
		titleVisible := row.WindowTitle != nil && row.TitleVisible
		var visible Context
		if row.AppVisible {
			visible.AppName, visible.BundleID = row.AppName, row.BundleID
		}
		if titleVisible {
			visible.WindowTitle = row.WindowTitle
		}
		index, ok := indexes[keyOf(visible)]
		if !ok {
			timeline.Contexts = append(timeline.Contexts, visible)
			index = len(timeline.Contexts) - 1
			indexes[keyOf(visible)] = index
		}
		contexts[row.ID] = contextInfo{index, row.AppVisible, titleVisible}
	}

	// 3. 可见的内容块：指纹、长度、写成摘录的开销。只取引用到的内容里的块。
	referenced := map[int64]bool{}
	sortedContents := sortedByID(src.Contents, func(c SourceContent) int64 { return c.ID })
	for _, content := range sortedContents {
		if contentIDs[content.ID] {
			for _, id := range content.Blocks {
				referenced[id] = true
			}
		}
	}
	blockIndex := map[int64]int{}
	// 同一行文字（滚动、换了位置）是不同的块、相同的指纹：线索只按指纹算一次。
	cues := map[uint64]int{}
	for _, row := range sortedByID(src.Blocks, func(b SourceBlock) int64 { return b.ID }) {
		if !referenced[row.ID] {
			continue
		}
		scalars, units := Measure(row.Text, p.MaxLineScalars, budget)
		key := Fingerprint(row.Text)
		cue := 0
		if p.CueBonus > 0 {
			cached, ok := cues[key]
			if !ok {
				cached = CueCount(row.Text)
			}
			cue = cached
			cues[key] = cue
		}
		blockIndex[row.ID] = len(timeline.Blocks)
		timeline.Blocks = append(timeline.Blocks, Block{
			ID: row.ID, Key: key, Scalars: clampInt32(scalars), Units: clampInt32(units), Cues: cue,
		})
	}

	// 4. 每份内容由哪些块组成。只留可见的块；同一行文字在一份内容里出现多次时留第一次。没有可见块的内容当作没有。
	contentIndex := map[int64]int{}
	for _, content := range sortedContents {
		if !contentIDs[content.ID] || content.ID < 0 {
			continue
		}
		var current []int
		keys := map[uint64]bool{}
		for _, id := range content.Blocks {
			index, ok := blockIndex[id]
			if !ok || keys[timeline.Blocks[index].Key] {
				continue
			}
			keys[timeline.Blocks[index].Key] = true
			current = append(current, index)
		}
		if len(current) == 0 {
			continue
		}
		contentIndex[content.ID] = len(timeline.Contents)
		timeline.Contents = append(timeline.Contents, current)
	}

	// 5. 逐次采集判断可见性：有可见的内容块、或应用可见、或标题可见。没有等级的记录按未分类处理。
	reasonIndex := map[string]int{}
	shown := map[string]bool{}
	for i := range src.Captures {
		capture := &src.Captures[i]
		step := NewStep(capture.Time)
		exists := true
		// `(item.idleSeconds ?? 0) >= parameters.idleSeconds`
		idleSeconds := 0.0
		if capture.IdleSeconds != nil {
			idleSeconds = *capture.IdleSeconds
		}
		idle := idleSeconds >= p.IdleSeconds
		var info contextInfo
		hasContext := false
		if capture.Primary != nil && capture.Primary.Context != nil {
			info, hasContext = contexts[*capture.Primary.Context]
		}
		switch {
		case capture.SkipReason != nil:
			if !src.UnclassifiedVisible {
				exists = false
				break
			}
			index, ok := reasonIndex[*capture.SkipReason]
			if !ok {
				timeline.SkipReasons = append(timeline.SkipReasons, *capture.SkipReason)
				index = len(timeline.SkipReasons) - 1
				reasonIndex[*capture.SkipReason] = index
			}
			step.SkipReason = index
		case hasContext:
			content, hasContent := None, false
			if capture.Primary.Content != nil {
				content, hasContent = contentIndex[*capture.Primary.Content]
			}
			if !hasContent && !info.appVisible && !info.titleVisible {
				exists = false
				break
			}
			observation := capture.Primary.Observation
			step.ObservationID = &observation
			step.Context = info.index
			if hasContent {
				step.Content = content
			}
			step.IsIdle = idle
		default:
			if !src.UnclassifiedVisible {
				exists = false
				break
			}
			step.IsIdle = idle
		}
		if exists {
			timeline.Steps = append(timeline.Steps, step)
			if step.ObservationID != nil {
				shown[*step.ObservationID] = true
			}
		}
		// 后台窗口跟着它所在的采集：采集对这个主体不存在时它们也不存在；没有可见文字的后台窗口不列。
		if !withBackground || !exists {
			continue
		}
		for _, side := range capture.Background {
			if side.Context == nil || side.Content == nil {
				continue
			}
			sideInfo, ok := contexts[*side.Context]
			if !ok {
				continue
			}
			content, ok := contentIndex[*side.Content]
			if !ok {
				continue
			}
			timeline.Background = append(timeline.Background, Background{
				Step: len(timeline.Steps) - 1, Context: sideInfo.index, Content: content, ObservationID: side.Observation,
			})
			shown[side.Observation] = true
		}
	}

	// 标注：只有出现在时间线上的感知数据需要。
	for i := range src.Annotations {
		entry := &src.Annotations[i]
		var computed *Annotation
		for _, observation := range entry.Observations {
			if !shown[observation] {
				continue
			}
			if computed == nil {
				annotation := Annotate(entry.Ax, entry.Text, budget, p)
				computed = &annotation
			}
			if len(computed.Drafts) > 0 {
				if timeline.Drafts == nil {
					timeline.Drafts = map[string]map[int64]struct{}{}
				}
				ids := timeline.Drafts[observation]
				if ids == nil {
					ids = map[int64]struct{}{}
					timeline.Drafts[observation] = ids
				}
				for id := range computed.Drafts {
					ids[id] = struct{}{}
				}
			}
			if len(computed.Labels) > 0 {
				if timeline.Labels == nil {
					timeline.Labels = map[string]map[int64]Label{}
				}
				timeline.Labels[observation] = computed.Labels
			}
		}
	}
	return timeline
}

// sortedByID 返回按标识升序的副本（稳定）：取数层本来就应当按标识给，这里不依赖它。
func sortedByID[T any](rows []T, id func(T) int64) []T {
	if slices.IsSortedFunc(rows, func(a, b T) int { return compareInt64(id(a), id(b)) }) {
		return rows
	}
	sorted := slices.Clone(rows)
	slices.SortStableFunc(sorted, func(a, b T) int { return compareInt64(id(a), id(b)) })
	return sorted
}

func compareInt64(a, b int64) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}
