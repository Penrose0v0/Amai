package overview

import (
	"math"
	"slices"
	"sort"
	"strconv"
	"time"
)

// TextSource 按内容块标识取回文字（摘录要写出来的那些块）。取不到的块不放进结果：那一行摘录就不给。
// 取数层应当在这里再带一次访问条件，不依赖前面的步骤没有出错。
type TextSource func(blockIDs []int64) (map[int64]string, error)

// Build 由过滤后的时间线算出概览。纯函数：没有数据库访问（摘录的文字由 texts 按块标识取回），没有随机性，
// 所有"取最大 / 最小"在并列时取最靠前的一个。对应 Swift 的 `OverviewBuilder.build`（PerceptionOverviewBuilder.swift:131-158）。
//
// 步骤：
//  1. 把采集切成原子段：空档、跳过与空闲的起止、窗口变化、同一窗口里内容集合的相似度骤降。
//  2. 自底向上合并相邻的段：每次合并代价最小的边界，直到没有低于下限的边界、且段头的总开销不超过预算的一部分。
//  3. 把余下的预算分给各段：先保证每个有新内容的段一行摘录，再按权重加深；段内的行按窗口分配，
//     窗口内在新增内容的先后顺序上分层，每层取得分最高的一行。
//
// from、to 是 Unix 秒。label 是感知数据标识的写法（短标识），为 nil 时写完整标识。错误只来自 texts。
func Build(
	timeline *Timeline, from, to float64, budget Budget, isFiltered bool, p Parameters,
	label func(string) string, texts TextSource,
) (Overview, error) {
	if label == nil {
		label = func(id string) string { return id }
	}
	w := newWork(timeline, from, to, budget, isFiltered, p, label)
	w.findNovelBlocks()
	w.cutIntoAtoms()
	w.merge()
	plans := w.allocate()
	var wanted []int64
	for i := range plans {
		for _, line := range plans[i].lines {
			id, _ := w.shownLine(line)
			wanted = append(wanted, id)
		}
		for _, item := range plans[i].background {
			id, _ := w.shownBackground(item.line)
			wanted = append(wanted, id)
		}
	}
	found, err := texts(wanted)
	if err != nil {
		return Overview{}, err
	}
	overview := w.assemble(plans, found)
	// 开销是逐行累加的，正常情况下这里不会超；仍然以渲染结果为准再核一遍，保证"不超过预算"是无条件成立的。
	if budget.unitsOf(overview.Render(time.UTC)) > budget.unitLimit() {
		reduced := make([]plan, len(plans))
		for i := range plans {
			reduced[i] = plan{piece: plans[i].piece, references: plans[i].references[:min(1, len(plans[i].references))]}
		}
		overview = w.assemble(reduced, nil)
		if budget.unitsOf(overview.Render(time.UTC)) > budget.unitLimit() {
			overview = w.assemble(nil, nil)
		}
	}
	return overview, nil
}

// plan 对应 `OverviewBuilder.Plan`。
type plan struct {
	piece int
	// novel 的下标。
	lines []int
	// 步的下标：它们的主感知数据作为这一段的检索入口。
	references []int
	// 列出的后台窗口。
	background []backgroundItem
}

// backgroundItem：backgroundNovel 的下标（这个窗口在段内得分最高的一行）与它在段内新增的行数。
type backgroundItem struct{ line, count int }

// 段内部的类别，下标即 piece.seconds / piece.captures 的位置。对应 `OverviewBuilder.Kind`。
const (
	kindActivity = iota
	kindIdle
	kindSkipped
	kindGap
)

// contextTally 对应 `OverviewBuilder.ContextTally`。
type contextTally struct {
	seconds  float64
	captures int
	first    int
}

// piece 是一个段：时间线上连续的一段采集（空档没有采集）。原子段与合并后的段是同一个结构。对应 `OverviewBuilder.Piece`。
type piece struct {
	lo, hi        int
	start, end    float64
	seconds       [4]float64
	captures      [4]int
	contexts      map[int]contextTally
	reasons       map[int]contextTally
	switches      int
	firstObserved int
	lastObserved  int
	firstContent  int
	lastContent   int
	previous      int
	next          int
	headerUnits   int
	// 与下一个段合并的代价。
	cost float64
}

func newPiece(lo, hi int, start, end float64) piece {
	return piece{
		lo: lo, hi: hi, start: start, end: end,
		firstObserved: None, lastObserved: None, firstContent: None, lastContent: None, previous: None, next: None,
		cost: math.Inf(1),
	}
}

func (p *piece) duration() float64 { return p.end - p.start }

// observedSeconds 是有采集内容的时长（活动与空闲）。
func (p *piece) observedSeconds() float64 { return p.seconds[kindActivity] + p.seconds[kindIdle] }

// kind：段的类别按"里面有什么"定，而不是按哪一类占的时间最长。对应 `Piece.kind`。
func (p *piece) kind() int {
	if p.captures[kindActivity]+p.captures[kindIdle] > 0 {
		// 元组比较 (seconds[idle], captures[idle]) > (seconds[activity], captures[activity])
		idleLonger := p.captures[kindIdle] > p.captures[kindActivity]
		if p.seconds[kindIdle] != p.seconds[kindActivity] {
			idleLonger = p.seconds[kindIdle] > p.seconds[kindActivity]
		}
		if idleLonger {
			return kindIdle
		}
		return kindActivity
	}
	if p.captures[kindSkipped] > 0 {
		return kindSkipped
	}
	return kindGap
}

// swiftMin / swiftMax 是 Swift 标准库的 `min(x, y)` / `max(x, y)` 对浮点数的写法（并列时 min 取前者、max 取后者）。
func swiftMin(x, y float64) float64 {
	if y < x {
		return y
	}
	return x
}

func swiftMax(x, y float64) float64 {
	if y >= x {
		return y
	}
	return x
}

type novelEntry struct{ block, step int }

type backgroundNovelEntry struct{ block, surface int }

// work 对应 `OverviewBuilder.Work`。
type work struct {
	timeline   *Timeline
	from, to   float64
	budget     Budget
	isFiltered bool
	p          Parameters
	style      style
	// 感知数据标识的写法（短标识）。
	label func(string) string

	// 每一步到下一步的时长；后面是空档或范围结束时为 0。
	dwell []float64
	// 在这个时间范围内第一次出现的文字，按出现的先后。
	novel []novelEntry
	// novel[novelStart[i]:novelStart[i+1]] 是第 i 步带来的新文字。
	novelStart []int
	// 后台窗口里新出现的文字：主感知数据里（到这一步为止）没出现过、后台窗口里也是第一次出现。
	backgroundNovel []backgroundNovelEntry
	backgroundStart []int
	sortedKeys      [][]uint64
	pieces          []piece
	head            int
	atomCount       int
}

func newWork(timeline *Timeline, from, to float64, budget Budget, isFiltered bool, p Parameters, label func(string) string) *work {
	w := &work{
		timeline: timeline, from: swiftDate(from), to: swiftDate(to), budget: budget, isFiltered: isFiltered, p: p, label: label, head: None,
	}
	w.style = newStyle(w.from, w.to, time.UTC)
	steps := timeline.Steps
	w.dwell = make([]float64, len(steps))
	for index := range steps {
		if index+1 >= len(steps) {
			continue
		}
		gap := steps[index+1].Time - steps[index].Time
		if !(gap > p.MaxCaptureGap) {
			w.dwell[index] = gap
		}
	}
	w.sortedKeys = make([][]uint64, len(timeline.Contents))
	for i, content := range timeline.Contents {
		keys := make([]uint64, len(content))
		for j, block := range content {
			keys[j] = timeline.Blocks[block].Key
		}
		slices.Sort(keys)
		w.sortedKeys[i] = keys
	}
	return w
}

// MARK: 1. 新内容与原子段

// findNovelBlocks 对应 `Work.findNovelBlocks`。
func (w *work) findNovelBlocks() {
	t := w.timeline
	seen := map[uint64]struct{}{}
	processed := make([]bool, len(t.Contents))
	backgroundSeen := map[uint64]struct{}{}
	backgroundProcessed := map[int]struct{}{}
	surface := 0
	for index := range t.Steps {
		step := &t.Steps[index]
		w.novelStart = append(w.novelStart, len(w.novel))
		w.backgroundStart = append(w.backgroundStart, len(w.backgroundNovel))
		// 一份内容处理过一次之后，里面的文字都已经见过：画面不变的那些采集在这里直接跳过。
		if step.Content >= 0 && !processed[step.Content] {
			processed[step.Content] = true
			for _, block := range t.Contents[step.Content] {
				key := t.Blocks[block].Key
				if _, ok := seen[key]; !ok {
					seen[key] = struct{}{}
					w.novel = append(w.novel, novelEntry{block, index})
				}
			}
		}
		for surface < len(t.Background) && t.Background[surface].Step < index {
			surface++
		}
		for surface < len(t.Background) && t.Background[surface].Step == index {
			content := t.Background[surface].Content
			if _, ok := backgroundProcessed[content]; !ok {
				backgroundProcessed[content] = struct{}{}
				for _, block := range t.Contents[content] {
					key := t.Blocks[block].Key
					if _, ok := seen[key]; ok {
						continue
					}
					if _, ok := backgroundSeen[key]; ok {
						continue
					}
					backgroundSeen[key] = struct{}{}
					w.backgroundNovel = append(w.backgroundNovel, backgroundNovelEntry{block, surface})
				}
			}
			surface++
		}
	}
	w.novelStart = append(w.novelStart, len(w.novel))
	w.backgroundStart = append(w.backgroundStart, len(w.backgroundNovel))
}

func (w *work) kindOfStep(index int) int {
	step := &w.timeline.Steps[index]
	if step.SkipReason >= 0 {
		return kindSkipped
	}
	if step.IsIdle {
		return kindIdle
	}
	return kindActivity
}

// similarity 是两份内容的文字集合的 Jaccard 相似度。
func (w *work) similarity(a, b int) float64 {
	if a == b {
		return 1
	}
	x, y := w.sortedKeys[a], w.sortedKeys[b]
	i, j, shared := 0, 0, 0
	for i < len(x) && j < len(y) {
		switch {
		case x[i] == y[j]:
			shared++
			i++
			j++
		case x[i] < y[j]:
			i++
		default:
			j++
		}
	}
	union := len(x) + len(y) - shared
	if union == 0 {
		return 1
	}
	return float64(shared) / float64(union)
}

func gapPiece(start, end float64, before int) piece {
	p := newPiece(before, before, start, end)
	p.seconds[kindGap] = end - start
	return p
}

func addTally(tallies *map[int]contextTally, key, first int, seconds float64) {
	if *tallies == nil {
		*tallies = map[int]contextTally{}
	}
	tally, ok := (*tallies)[key]
	if !ok {
		tally = contextTally{first: first}
	}
	tally.seconds += seconds
	tally.captures++
	(*tallies)[key] = tally
}

// cutIntoAtoms 对应 `Work.cutIntoAtoms`。
func (w *work) cutIntoAtoms() {
	steps := w.timeline.Steps
	lower, upper := w.from, w.to
	if len(steps) == 0 {
		if upper > lower {
			w.pieces = append(w.pieces, gapPiece(lower, upper, 0))
		}
		w.atomCount = len(w.pieces)
		w.link()
		return
	}
	if steps[0].Time-lower > w.p.MaxCaptureGap {
		w.pieces = append(w.pieces, gapPiece(lower, steps[0].Time, 0))
	}
	var current *piece
	for index := range steps {
		step := &steps[index]
		stepKind := w.kindOfStep(index)
		if current != nil {
			open := current
			previous := &steps[index-1]
			gapBefore := step.Time-previous.Time > w.p.MaxCaptureGap
			cut := gapBefore || stepKind != w.kindOfStep(index-1)
			if !cut {
				if stepKind == kindSkipped {
					cut = step.SkipReason != previous.SkipReason
				} else if step.Context != previous.Context {
					cut = true
				} else if step.Content >= 0 && open.lastContent >= 0 {
					cut = w.similarity(open.lastContent, step.Content) < w.p.SimilarityCut
				}
			}
			if cut {
				open.hi = index
				if gapBefore {
					open.end = previous.Time
				} else {
					open.end = step.Time
				}
				w.pieces = append(w.pieces, *open)
				if gapBefore {
					w.pieces = append(w.pieces, gapPiece(previous.Time, step.Time, index))
				}
				current = nil
			} else if step.Context != previous.Context {
				open.switches++
			}
		}
		if current == nil {
			fresh := newPiece(index, index+1, step.Time, step.Time)
			current = &fresh
		}
		open := current
		open.seconds[stepKind] += w.dwell[index]
		open.captures[stepKind]++
		if stepKind == kindSkipped {
			addTally(&open.reasons, step.SkipReason, index, w.dwell[index])
		} else {
			addTally(&open.contexts, step.Context, index, w.dwell[index])
			if open.firstObserved < 0 {
				open.firstObserved = index
			}
			open.lastObserved = index
			if step.Content >= 0 {
				if open.firstContent < 0 {
					open.firstContent = step.Content
				}
				open.lastContent = step.Content
			}
		}
	}
	if current != nil {
		current.hi = len(steps)
		current.end = steps[len(steps)-1].Time
		w.pieces = append(w.pieces, *current)
	}
	if upper-steps[len(steps)-1].Time > w.p.MaxCaptureGap {
		w.pieces = append(w.pieces, gapPiece(steps[len(steps)-1].Time, upper, len(steps)))
	}
	w.atomCount = len(w.pieces)
	w.link()
}

func (w *work) link() {
	w.head = None
	if len(w.pieces) > 0 {
		w.head = 0
	}
	for index := range w.pieces {
		w.pieces[index].previous = index - 1
		if index+1 < len(w.pieces) {
			w.pieces[index].next = index + 1
		} else {
			w.pieces[index].next = None
		}
		w.pieces[index].headerUnits = w.headerUnits(&w.pieces[index], 999)
	}
	for index := range w.pieces {
		w.pieces[index].cost = w.mergeCost(index)
	}
}

// MARK: 2. 合并

func sameOptional(a, b *string) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}

// contextFactor 是窗口的不同带来的边界强度：同一个窗口时取内容的不相似度，同一个应用的不同窗口其次，不同应用最强。
func (w *work) contextFactor(a, b *piece) float64 {
	if a.lastObserved < 0 || b.firstObserved < 0 {
		return 3
	}
	left, right := w.timeline.Steps[a.lastObserved].Context, w.timeline.Steps[b.firstObserved].Context
	if left == right {
		// 窗口与内容都没变（中间隔着一次被并掉的跳过或空闲）：没有理由分开。
		if a.lastContent < 0 || b.firstContent < 0 {
			return 0.25
		}
		return 1 - w.similarity(a.lastContent, b.firstContent)
	}
	if left < 0 || right < 0 {
		return 3
	}
	x, y := &w.timeline.Contexts[left], &w.timeline.Contexts[right]
	if sameOptional(x.AppName, y.AppName) && sameOptional(x.BundleID, y.BundleID) {
		return 1.5
	}
	return 3
}

// mergeCost 是把这个段与下一个段合并的代价。对应 `Work.mergeCost`。
func (w *work) mergeCost(index int) float64 {
	a := &w.pieces[index]
	if a.next < 0 {
		return math.Inf(1)
	}
	b := &w.pieces[a.next]
	x, y := a.kind(), b.kind()
	switch {
	case x == kindActivity && y == kindActivity:
		return w.contextFactor(a, b) * swiftMin(a.observedSeconds(), b.observedSeconds())
	case x == kindActivity:
		return 2 * b.duration()
	case y == kindActivity:
		return 2 * a.duration()
	case x == kindIdle && y == kindIdle:
		return w.contextFactor(a, b) * swiftMin(a.duration(), b.duration())
	case x == y:
		return 1 * swiftMin(a.duration(), b.duration())
	default:
		return 2 * swiftMin(a.duration(), b.duration())
	}
}

// merge 对应 `Work.merge`。
func (w *work) merge() {
	total := 0
	for i := range w.pieces {
		total += w.pieces[i].headerUnits
	}
	allowance := int(float64(w.budget.unitLimit()) * w.p.HeaderShare)
	for {
		best := None
		for index := w.head; index >= 0; index = w.pieces[index].next {
			limit := math.Inf(1)
			if best >= 0 {
				limit = w.pieces[best].cost
			}
			if w.pieces[index].cost < limit {
				best = index
			}
		}
		if best < 0 || !(w.pieces[best].cost < w.p.MergeFloor || total > allowance) {
			break
		}
		other := w.pieces[best].next
		total -= w.pieces[best].headerUnits + w.pieces[other].headerUnits
		w.absorb(other, best)
		w.pieces[best].headerUnits = w.headerUnits(&w.pieces[best], 999)
		total += w.pieces[best].headerUnits
		w.pieces[best].cost = w.mergeCost(best)
		if previous := w.pieces[best].previous; previous >= 0 {
			w.pieces[previous].cost = w.mergeCost(previous)
		}
	}
}

func mergeTallies(into *map[int]contextTally, from map[int]contextTally) {
	for key, other := range from {
		if *into == nil {
			*into = map[int]contextTally{}
		}
		if existing, ok := (*into)[key]; ok {
			(*into)[key] = contextTally{
				seconds: existing.seconds + other.seconds, captures: existing.captures + other.captures, first: min(existing.first, other.first),
			}
		} else {
			(*into)[key] = other
		}
	}
}

func (w *work) absorb(other, index int) {
	b := &w.pieces[other]
	a := &w.pieces[index]
	if a.lastObserved >= 0 && b.firstObserved >= 0 &&
		w.timeline.Steps[a.lastObserved].Context != w.timeline.Steps[b.firstObserved].Context {
		a.switches++
	}
	a.switches += b.switches
	a.hi = b.hi
	a.end = b.end
	for kind := 0; kind < 4; kind++ {
		a.seconds[kind] += b.seconds[kind]
		a.captures[kind] += b.captures[kind]
	}
	mergeTallies(&a.contexts, b.contexts)
	mergeTallies(&a.reasons, b.reasons)
	if a.firstObserved < 0 {
		a.firstObserved = b.firstObserved
	}
	if b.lastObserved >= 0 {
		a.lastObserved = b.lastObserved
	}
	if a.firstContent < 0 {
		a.firstContent = b.firstContent
	}
	if b.lastContent >= 0 {
		a.lastContent = b.lastContent
	}
	a.next = b.next
	if b.next >= 0 {
		w.pieces[b.next].previous = index
	}
}

// MARK: 段的对外形式

type tallyEntry struct {
	key   int
	value contextTally
}

// tallyBefore 是 Swift 的元组比较 `(seconds, captures, -first) > (seconds, captures, -first)`。
func tallyBefore(a, b contextTally) bool {
	if a.seconds != b.seconds {
		return a.seconds > b.seconds
	}
	if a.captures != b.captures {
		return a.captures > b.captures
	}
	return a.first < b.first
}

// ordered 按时长从多到少排。对应 `Work.ordered`。Swift 排的是字典的条目，结果确定是因为 first（第一次出现的那一步）
// 在同一个字典里互不相同，比较是全序；这里再用键兜底，不依赖 map 的遍历顺序。
func ordered(tallies map[int]contextTally) []tallyEntry {
	entries := make([]tallyEntry, 0, len(tallies))
	for key, value := range tallies {
		entries = append(entries, tallyEntry{key, value})
	}
	sort.Slice(entries, func(i, j int) bool {
		if tallyBefore(entries[i].value, entries[j].value) {
			return true
		}
		if tallyBefore(entries[j].value, entries[i].value) {
			return false
		}
		return entries[i].key < entries[j].key
	})
	return entries
}

func (w *work) context(index int) Context {
	if index >= 0 {
		return w.timeline.Contexts[index]
	}
	return Context{}
}

// segment 对应 `Work.segment(_:id:excerpts:observationIds:)`。
func (w *work) segment(p *piece, id int, excerpts []Excerpt, observationIDs []string) Segment {
	contexts := ordered(p.contexts)
	kind := [...]Kind{KindActivity, KindIdle, KindSkipped, KindGap}[p.kind()]
	shares := make([]ContextShare, 0, min(len(contexts), max(w.p.MaxContextsShown, 0)))
	for rank, entry := range contexts {
		if rank >= w.p.MaxContextsShown {
			break
		}
		context := w.context(entry.key)
		shares = append(shares, ContextShare{
			AppName: context.AppName, BundleID: context.BundleID, WindowTitle: context.WindowTitle,
			Seconds: entry.value.seconds, CaptureCount: entry.value.captures,
		})
	}
	reasons := make([]string, 0, len(p.reasons))
	for _, entry := range ordered(p.reasons) {
		reasons = append(reasons, w.timeline.SkipReasons[entry.key])
	}
	return Segment{
		ID: id, Kind: kind,
		Start: swiftDate(p.start), End: swiftDate(p.end),
		CaptureCount: p.captures[0] + p.captures[1] + p.captures[2] + p.captures[3],
		Contexts:     shares, ContextCount: len(contexts),
		SwitchCount:   p.switches,
		ActiveSeconds: p.seconds[kindActivity], IdleSeconds: p.seconds[kindIdle],
		SkippedSeconds: p.seconds[kindSkipped], GapSeconds: p.seconds[kindGap],
		SkipReasons:   reasons,
		NewBlockCount: w.novelStart[p.hi] - w.novelStart[p.lo],
		Excerpts:      excerpts, ObservationIDs: observationIDs, GroupedByWindow: grouped(p),
	}
}

// headerUnits 是段头加上必给的一个感知数据标识（分组的段还有各窗口的一行）的开销。合并过程中段号还不知道，按三位数估；
// 分配摘录之前会用实际的值重算。
func (w *work) headerUnits(p *piece, id int) int {
	var reference []int
	if p.firstObserved >= 0 && w.timeline.Steps[p.firstObserved].ObservationID != nil {
		reference = []int{p.firstObserved}
	}
	return w.headerLineUnits(p, id) + w.bodyUnitsOf(p, &plan{piece: None, references: reference})
}

// headerLineUnits 是段头这一行的开销。
func (w *work) headerLineUnits(p *piece, id int) int {
	segment := w.segment(p, id, nil, nil)
	return w.budget.unitsOf(headerText(&segment, w.isFiltered, w.style))
}

// grouped：段里有不止一个窗口，段头只写窗口数，窗口、标识与摘录按窗口分组写出。
func grouped(p *piece) bool { return len(p.contexts) > 1 }

type windowGroup struct {
	context    int
	seconds    float64
	references []int
	lines      []int
}

// groups 把一个段的摘录与标识按窗口分组：窗口按在段里的时长排，组内的标识按给出的先后、摘录按出现的先后。
// 时长最长的几个窗口（与不分组时段头列出的一样多）总是列出，其余的有标识或摘录时列出。
func (w *work) groups(p *piece, pl *plan) []windowGroup {
	var result []windowGroup
	for rank, entry := range ordered(p.contexts) {
		var references, lines []int
		for _, step := range pl.references {
			if w.timeline.Steps[step].Context == entry.key {
				references = append(references, step)
			}
		}
		for _, line := range pl.lines {
			if w.timeline.Steps[w.novel[line].step].Context == entry.key {
				lines = append(lines, line)
			}
		}
		if !(rank < w.p.MaxContextsShown || len(references) > 0 || len(lines) > 0) {
			continue
		}
		result = append(result, windowGroup{entry.key, entry.value.seconds, references, lines})
	}
	return result
}

func (w *work) observationIDs(steps []int) []string {
	ids := make([]string, 0, len(steps))
	for _, step := range steps {
		if id := w.timeline.Steps[step].ObservationID; id != nil {
			ids = append(ids, *id)
		}
	}
	return ids
}

func (w *work) windowExcerpts(group *windowGroup, excerpts []Excerpt) WindowExcerpts {
	window := w.context(group.context)
	return WindowExcerpts{
		AppName: window.AppName, BundleID: window.BundleID, WindowTitle: window.WindowTitle, Seconds: group.seconds,
		ObservationIDs: w.observationIDs(group.references), Excerpts: excerpts,
	}
}

func (w *work) labels(steps []int) []string {
	ids := w.observationIDs(steps)
	for i, id := range ids {
		ids[i] = w.label(id)
	}
	return ids
}

// bodyUnits 是段头之下的部分（标识与摘录）写出来的开销，与 Overview.Render 的写法一致。
func (w *work) bodyUnits(pl *plan) int { return w.bodyUnitsOf(&w.pieces[pl.piece], pl) }

func (w *work) bodyUnitsOf(p *piece, pl *plan) int {
	if !grouped(p) {
		total := 0
		if refs := w.labels(pl.references); len(refs) > 0 {
			total = w.budget.unitsOf(observationLine(refs))
		}
		for _, line := range pl.lines {
			total += w.lineUnits(line)
		}
		return total
	}
	total := 0
	for _, group := range w.groups(p, pl) {
		window := w.windowExcerpts(&group, nil)
		total += w.budget.unitsOf(windowLine(&window, w.labels(group.references)))
		for _, line := range group.lines {
			total += w.lineUnits(line)
		}
	}
	return total
}

// MARK: 3. 分配摘录

type pickerContent struct{ content, step int }

// referencePicker 逐个给出一个段里"还能多覆盖最多新增内容"的那次采集。对应 `Work.ReferencePicker`。
// Swift 里它是值类型（复制之后互不影响），这里要复制时用 clone。
type referencePicker struct {
	uncovered map[uint64]struct{}
	// 段内出现过的不同内容，与它第一次出现的那一步。
	contents    []pickerContent
	fallback    int
	hasFallback bool
	// 先覆盖还没有标识的窗口：已经有标识的窗口在这里。
	perContext      bool
	coveredContexts map[int]struct{}
}

func (pk *referencePicker) clone() referencePicker {
	copied := *pk
	copied.uncovered = make(map[uint64]struct{}, len(pk.uncovered))
	for key := range pk.uncovered {
		copied.uncovered[key] = struct{}{}
	}
	copied.coveredContexts = make(map[int]struct{}, len(pk.coveredContexts))
	for key := range pk.coveredContexts {
		copied.coveredContexts[key] = struct{}{}
	}
	return copied
}

func (pk *referencePicker) gain(t *Timeline, content int) int {
	gain := 0
	for _, block := range t.Contents[content] {
		if _, ok := pk.uncovered[t.Blocks[block].Key]; ok {
			gain++
		}
	}
	return gain
}

// next 对应 `ReferencePicker.next(_:)`。没有还能多覆盖的采集时给一次 fallback（给过就没有了）。
func (pk *referencePicker) next(t *Timeline) (step, gain int, ok bool) {
	bestStep, bestGain, bestFresh, found := 0, 0, false, false
	for _, entry := range pk.contents {
		gain := pk.gain(t, entry.content)
		if gain <= 0 {
			continue
		}
		fresh := false
		if pk.perContext {
			_, covered := pk.coveredContexts[t.Steps[entry.step].Context]
			fresh = !covered
		}
		// 元组比较 (fresh ? 1 : 0, gain) > (best.fresh ? 1 : 0, best.gain)
		better := gain > bestGain
		if fresh != bestFresh {
			better = fresh
		}
		if !found || better {
			bestStep, bestGain, bestFresh, found = entry.step, gain, fresh, true
		}
	}
	if found {
		return bestStep, bestGain, true
	}
	if pk.hasFallback {
		pk.hasFallback = false
		return pk.fallback, 0, true
	}
	return 0, 0, false
}

// nextIn 给出某个窗口里还能多覆盖最多新增内容的那次采集（并列取先出现的）。都覆盖过了也给一个。对应 `ReferencePicker.next(in:_:)`。
func (pk *referencePicker) nextIn(context int, t *Timeline) (step int, ok bool) {
	bestStep, bestGain, found := 0, 0, false
	for _, entry := range pk.contents {
		if t.Steps[entry.step].Context != context {
			continue
		}
		gain := pk.gain(t, entry.content)
		if !found || gain > bestGain {
			bestStep, bestGain, found = entry.step, gain, true
		}
	}
	return bestStep, found
}

func (pk *referencePicker) take(step int, t *Timeline) {
	pk.coveredContexts[t.Steps[step].Context] = struct{}{}
	content := t.Steps[step].Content
	if content < 0 {
		return
	}
	for _, block := range t.Contents[content] {
		delete(pk.uncovered, t.Blocks[block].Key)
	}
}

func (w *work) referencePicker(p *piece) referencePicker {
	t := w.timeline
	picker := referencePicker{uncovered: map[uint64]struct{}{}, coveredContexts: map[int]struct{}{}, perContext: w.p.ReferencePerContext}
	seen := map[int]struct{}{}
	for index := p.lo; index < p.hi; index++ {
		content := t.Steps[index].Content
		if content >= 0 && t.Steps[index].ObservationID != nil {
			if _, ok := seen[content]; !ok {
				seen[content] = struct{}{}
				picker.contents = append(picker.contents, pickerContent{content, index})
			}
		}
	}
	for _, entry := range w.novel[w.novelStart[p.lo]:w.novelStart[p.hi]] {
		picker.uncovered[t.Blocks[entry.block].Key] = struct{}{}
	}
	for index := p.lo; index < p.hi; index++ {
		if t.Steps[index].SkipReason < 0 && t.Steps[index].ObservationID != nil {
			picker.fallback, picker.hasFallback = index, true
			break
		}
	}
	return picker
}

// score 是一行文字作为摘录的价值：长度（不到 4 个字符的按钮、菜单项为 0，超过 ScoreCap 的不再增加），
// 加上每类线索 CueBonus（时间、请求与约定；见 CueCount）。
func (w *work) score(index int) int {
	return w.blockScore(&w.timeline.Blocks[w.novel[index].block], w.isDraftLine(index))
}

// blockScore：草稿不加线索分——输入框里的"明天 10 点前发你"还没有发出，不是约定。
func (w *work) blockScore(block *Block, draft bool) int {
	if block.Scalars < 4 {
		return 0
	}
	score := min(block.Scalars, w.p.ScoreCap)
	if !draft {
		score += block.Cues * w.p.CueBonus
	}
	return score
}

func (w *work) isDraftLine(index int) bool {
	entry := w.novel[index]
	return w.timeline.isDraft(entry.block, w.timeline.Steps[entry.step].ObservationID)
}

func (w *work) isBackgroundDraft(index int) bool {
	entry := w.backgroundNovel[index]
	return w.timeline.isDraft(entry.block, &w.timeline.Background[entry.surface].ObservationID)
}

func (w *work) draftUnits() int { return w.budget.unitsOf(draftMarkText) }

// shownLine：这一行写出来时用哪个内容块的文字、开销多少——有标签时是标签，否则是识别出的这一行本身。对应 `Work.shown(line:)`。
func (w *work) shownLine(index int) (id int64, units int) {
	entry := w.novel[index]
	if label, ok := w.timeline.label(entry.block, w.timeline.Steps[entry.step].ObservationID); ok {
		return label.ID, label.Units
	}
	block := &w.timeline.Blocks[entry.block]
	return block.ID, block.Units
}

// shownBackground 对应 `Work.shown(background:)`。
func (w *work) shownBackground(index int) (id int64, units int) {
	entry := w.backgroundNovel[index]
	if label, ok := w.timeline.label(entry.block, &w.timeline.Background[entry.surface].ObservationID); ok {
		return label.ID, label.Units
	}
	block := &w.timeline.Blocks[entry.block]
	return block.ID, block.Units
}

// windowLinesEntry 是段内一个窗口的新增内容与它的权重。只算有得分的内容；一行有得分的都没有的窗口不列。
type windowLinesEntry struct {
	context int
	// novel 的下标，按出现的先后。
	lines  []int
	weight float64
}

// windowLines 对应 `Work.windowLines`。
func (w *work) windowLines(p *piece) []windowLinesEntry {
	type entry struct {
		lines []int
		mass  int
	}
	entries := map[int]*entry{}
	var order []int
	for index := w.novelStart[p.lo]; index < w.novelStart[p.hi]; index++ {
		context := w.timeline.Steps[w.novel[index].step].Context
		found := entries[context]
		if found == nil {
			found = &entry{}
			entries[context] = found
			order = append(order, context)
		}
		found.lines = append(found.lines, index)
		found.mass += w.score(index)
	}
	var windows []windowLinesEntry
	for _, context := range order {
		found := entries[context]
		if found.mass <= 0 {
			continue
		}
		seconds := swiftMax(p.contexts[context].seconds, w.p.MinWindowSeconds)
		product := seconds * float64(found.mass)
		windows = append(windows, windowLinesEntry{context, found.lines, math.Sqrt(product / float64(w.p.ScoreCap))})
	}
	// 权重从大到小；并列时先出现的在前（order 本来就按出现的先后）。
	sort.SliceStable(windows, func(i, j int) bool { return windows[i].weight > windows[j].weight })
	return windows
}

// pick 在段内取 count 行（novel 的下标，按出现的先后）。有得分的行不够时返回的少于 count。对应 `Work.pick`。
func (w *work) pick(count int, p *piece) []int {
	if !w.p.ExcerptPerContext {
		all := make([]int, 0, w.novelStart[p.hi]-w.novelStart[p.lo])
		for index := w.novelStart[p.lo]; index < w.novelStart[p.hi]; index++ {
			all = append(all, index)
		}
		return w.layered(count, all)
	}
	windows := w.windowLines(p)
	take := make([]int, len(windows))
	remaining := count
	// 每个窗口先一行，按权重的先后；之后按 权重 / (2 × 已得行数 + 1) 轮流加深。
	for index := range windows {
		if remaining <= 0 {
			break
		}
		take[index] = 1
		remaining--
	}
	for remaining > 0 {
		best := None
		priority := 0.0
		for index := range windows {
			if take[index] >= len(windows[index].lines) {
				continue
			}
			candidate := windows[index].weight / float64(2*take[index]+1)
			if best < 0 || candidate > priority {
				best = index
				priority = candidate
			}
		}
		if best < 0 {
			break
		}
		take[best]++
		remaining--
	}
	var result []int
	for index := range windows {
		result = append(result, w.layered(take[index], windows[index].lines)...)
	}
	sort.Ints(result)
	return result
}

// layered 在 lines（按出现的先后）里取 count 行：按先后分成 count 层，每层取得分最高的一行（并列取最早的）。
// 层的边界按得分的累计值均分而不是按行数。对应 `Work.layered`。
func (w *work) layered(count int, lines []int) []int {
	if count <= 0 {
		return nil
	}
	if count >= len(lines) {
		return lines
	}
	total := 0
	for _, line := range lines {
		total += w.score(line)
	}
	bounds := []int{0}
	position := 0
	mass := 0
	for layer := 1; layer < count; layer++ {
		if total == 0 {
			position = layer * len(lines) / count
		} else {
			for position < len(lines) && mass < total*layer/count {
				mass += w.score(lines[position])
				position++
			}
		}
		// 每层至少一行，并给后面的层各留一行。
		bounds = append(bounds, min(max(position, bounds[layer-1]+1), len(lines)-(count-layer)))
	}
	bounds = append(bounds, len(lines))
	result := make([]int, count)
	for layer := 0; layer < count; layer++ {
		best := bounds[layer]
		for candidate := bounds[layer]; candidate < bounds[layer+1]; candidate++ {
			if w.score(lines[candidate]) > w.score(lines[best]) {
				best = candidate
			}
		}
		result[layer] = lines[best]
	}
	return result
}

func (w *work) backgroundScore(index int) int {
	return w.blockScore(&w.timeline.Blocks[w.backgroundNovel[index].block], w.isBackgroundDraft(index))
}

// backgroundWindows 是段内的后台窗口：每个窗口一项，带它在段内得分最高的那一行与新增的行数。
// 按窗口第一次有新内容的先后排。这一段里有过焦点的窗口不列：它们的内容在主时间线上。对应 `Work.backgroundWindows`。
func (w *work) backgroundWindows(p *piece) []backgroundItem {
	if !(w.p.BackgroundShare > 0) || len(w.backgroundStart) == 0 {
		return nil
	}
	entries := map[int]*backgroundItem{}
	var order []int
	for index := w.backgroundStart[p.lo]; index < w.backgroundStart[p.hi]; index++ {
		context := w.timeline.Background[w.backgroundNovel[index].surface].Context
		if _, focused := p.contexts[context]; focused {
			continue
		}
		score := w.backgroundScore(index)
		if score <= 0 {
			continue
		}
		if entry := entries[context]; entry != nil {
			entry.count++
			if score > w.backgroundScore(entry.line) {
				entry.line = index
			}
		} else {
			entries[context] = &backgroundItem{index, 1}
			order = append(order, context)
		}
	}
	result := make([]backgroundItem, len(order))
	for i, context := range order {
		result[i] = *entries[context]
	}
	return result
}

func (w *work) backgroundWindow(entry backgroundItem, texts map[int64]string) BackgroundWindow {
	item := w.backgroundNovel[entry.line]
	surface := &w.timeline.Background[item.surface]
	shownID, _ := w.shownBackground(entry.line)
	context := w.context(surface.Context)
	var excerpt *Excerpt
	if text, ok := texts[shownID]; ok {
		excerpt = &Excerpt{
			BlockID: shownID, ObservationID: surface.ObservationID,
			Time: swiftDate(w.timeline.Steps[surface.Step].Time),
			Text: clipped(text, w.p.MaxLineScalars), IsDraft: w.isBackgroundDraft(entry.line),
		}
	}
	return BackgroundWindow{
		AppName: context.AppName, BundleID: context.BundleID, WindowTitle: context.WindowTitle,
		ObservationID: surface.ObservationID, NewBlockCount: entry.count, Excerpt: excerpt,
	}
}

// backgroundUnits 是一项后台窗口写出来的开销（含那一行摘录）。
func (w *work) backgroundUnits(entry backgroundItem) int {
	item := w.backgroundNovel[entry.line]
	surface := &w.timeline.Background[item.surface]
	context := w.context(surface.Context)
	window := BackgroundWindow{
		AppName: context.AppName, BundleID: context.BundleID, WindowTitle: context.WindowTitle,
		ObservationID: surface.ObservationID, NewBlockCount: entry.count,
	}
	shownID, shownUnits := w.shownBackground(entry.line)
	prefix := excerptPrefix(swiftDate(w.timeline.Steps[surface.Step].Time), shownID, w.style)
	units := w.budget.unitsOf(backgroundLine(&window, w.label(surface.ObservationID))) + w.budget.unitsOf(prefix) + shownUnits + w.budget.unitsOf("\n")
	if w.isBackgroundDraft(entry.line) {
		units += w.draftUnits()
	}
	return units
}

func (w *work) lineUnits(index int) int {
	entry := w.novel[index]
	shownID, shownUnits := w.shownLine(index)
	prefix := excerptPrefix(swiftDate(w.timeline.Steps[entry.step].Time), shownID, w.style)
	units := w.budget.unitsOf(prefix) + shownUnits + w.budget.unitsOf("\n")
	if w.isDraftLine(index) {
		units += w.draftUnits()
	}
	return units
}

func (w *work) alive() []int {
	var result []int
	for index := w.head; index >= 0; index = w.pieces[index].next {
		result = append(result, index)
	}
	return result
}

func (w *work) lineContext(line int) int {
	return w.timeline.Steps[w.novel[line].step].Context
}

func (w *work) hasReferenceIn(references []int, context int) bool {
	for _, step := range references {
		if w.timeline.Steps[step].Context == context {
			return true
		}
	}
	return false
}

// allocate 对应 `Work.allocate`。
func (w *work) allocate() []plan {
	t := w.timeline
	order := w.alive()
	plans := make([]plan, len(order))
	pickers := make([]referencePicker, len(order))
	for position, index := range order {
		plans[position] = plan{piece: index}
		pickers[position] = w.referencePicker(&w.pieces[index])
	}
	// 开头几行的开销按摘录数的上界算（数字只会更短）。
	statistics := w.statistics(order)
	statistics.ExcerptCount = statistics.NewBlockCount
	preamble := Overview{From: w.from, To: w.to, Budget: w.budget, IsFiltered: w.isFiltered, Statistics: statistics}
	used := w.budget.unitsOf(preambleText(&preamble, w.style)) + w.budget.unitsOf(strconv.Itoa(len(order)))
	for position := range order {
		// 段里有几个窗口时，第一个标识给权重最高的窗口（它的摘录最先写出）。
		p := &w.pieces[order[position]]
		assigned := false
		if grouped(p) && w.p.ExcerptPerContext {
			if windows := w.windowLines(p); len(windows) > 0 {
				if step, ok := pickers[position].nextIn(windows[0].context, t); ok && t.Steps[step].ObservationID != nil {
					plans[position].references = []int{step}
					pickers[position].take(step, t)
					assigned = true
				}
			}
		}
		if !assigned {
			if step, _, ok := pickers[position].next(t); ok {
				plans[position].references = []int{step}
				pickers[position].take(step, t)
			}
		}
		used += w.headerLineUnits(p, position+1) + w.bodyUnits(&plans[position])
	}
	// 后台窗口在加深摘录之前列出（它们很少，且只有在这里才会出现），总开销不超过预算的 BackgroundShare。
	// 得分高的先列，并列按时间。
	if w.p.BackgroundShare > 0 {
		type candidate struct {
			position int
			entry    backgroundItem
			score    int
		}
		var candidates []candidate
		for position := range order {
			for _, entry := range w.backgroundWindows(&w.pieces[order[position]]) {
				candidates = append(candidates, candidate{position, entry, w.backgroundScore(entry.line)})
			}
		}
		// 元组比较 (score, -line) > (score, -line)；line 互不相同，是全序。
		sort.SliceStable(candidates, func(i, j int) bool {
			if candidates[i].score != candidates[j].score {
				return candidates[i].score > candidates[j].score
			}
			return candidates[i].entry.line < candidates[j].entry.line
		})
		allowance := int(float64(w.budget.unitLimit()) * w.p.BackgroundShare)
		for _, candidate := range candidates {
			cost := w.backgroundUnits(candidate.entry)
			if !(cost <= allowance && used+cost <= w.budget.unitLimit()) {
				continue
			}
			allowance -= cost
			used += cost
			plans[candidate.position].background = append(plans[candidate.position].background, candidate.entry)
		}
		for position := range plans {
			sort.SliceStable(plans[position].background, func(i, j int) bool {
				return plans[position].background[i].line < plans[position].background[j].line
			})
		}
	}

	type state struct {
		weight float64
		grants int
		// 这一段段头之下的部分（标识与摘录）目前的开销。
		bodyUnits int
		isFull    bool
	}
	states := make([]state, len(order))
	for position := range order {
		p := &w.pieces[order[position]]
		candidates := w.novelStart[p.hi] - w.novelStart[p.lo]
		seconds := swiftMax(p.seconds[kindActivity], 10)
		product := seconds * float64(candidates)
		states[position] = state{
			weight: math.Pow(product, w.p.WeightExponent), bodyUnits: w.bodyUnits(&plans[position]), isFull: candidates == 0,
		}
	}
	limit := w.budget.unitLimit()
	for {
		// 还没有摘录的段优先（按权重），之后按 权重 / (2 × 已得次数 + 1) 轮流加深。
		chosen := None
		chosenFirst, chosenPriority := 0, 0.0
		for position := range states {
			st := &states[position]
			if st.isFull {
				continue
			}
			first, priority := 0, st.weight/float64(2*st.grants+1)
			if st.grants == 0 {
				first, priority = 1, st.weight
			}
			// 元组比较 (first, priority) > (chosenFirst, chosenPriority)
			better := priority > chosenPriority
			if first != chosenFirst {
				better = first > chosenFirst
			}
			if chosen < 0 || better {
				chosen = position
				chosenFirst, chosenPriority = first, priority
			}
		}
		if chosen < 0 {
			break
		}
		p := &w.pieces[order[chosen]]
		// 试着用新的方案替换这一段的：放得下就采用，开销按整段重新算（分组写出时多一个窗口就多一行窗口）。
		adopt := func(candidate plan, picker referencePicker) bool {
			cost := w.bodyUnits(&candidate)
			if used-states[chosen].bodyUnits+cost > limit {
				return false
			}
			used += cost - states[chosen].bodyUnits
			states[chosen].bodyUnits = cost
			states[chosen].grants++
			plans[chosen] = candidate
			pickers[chosen] = picker
			return true
		}
		if states[chosen].grants%w.p.ReferenceEvery == w.p.ReferenceEvery-1 &&
			len(plans[chosen].references) < w.p.MaxObservationRefs {
			if step, gain, ok := w.extraReference(&plans[chosen], &pickers[chosen]); ok && gain >= w.p.MinReferenceGain &&
				t.Steps[step].ObservationID != nil {
				candidate := plans[chosen]
				candidate.references = append(slices.Clone(candidate.references), step)
				picker := pickers[chosen].clone()
				picker.take(step, t)
				if adopt(candidate, picker) {
					continue
				}
			}
		}
		lines := w.pick(len(plans[chosen].lines)+1, p)
		if len(lines) <= len(plans[chosen].lines) {
			states[chosen].isFull = true
			continue
		}
		candidate := plans[chosen]
		candidate.references = slices.Clone(candidate.references)
		picker := pickers[chosen].clone()
		candidate.lines = lines
		// 分到摘录的窗口要有自己的标识：模型据此去读那个窗口，而不是同一段里别的窗口。
		windows := make([]int, 0, len(lines))
		for _, line := range lines {
			windows = append(windows, w.lineContext(line))
		}
		sort.Ints(windows)
		windows = slices.Compact(windows)
		for _, window := range windows {
			if w.hasReferenceIn(candidate.references, window) {
				continue
			}
			if step, ok := picker.nextIn(window, t); ok && t.Steps[step].ObservationID != nil {
				candidate.references = append(candidate.references, step)
				picker.take(step, t)
			}
		}
		if !adopt(candidate, picker) {
			states[chosen].isFull = true
		}
	}
	return plans
}

// extraReference 是多给的标识：分组写出的段里只给已经有摘录的窗口（只有标识的窗口要多占一行窗口行），其余的段在整段里挑。
// 对应 `allocate` 里的局部函数 `extraReference`。不分组时会用掉 picker 的 fallback（与 Swift 相同）。
func (w *work) extraReference(pl *plan, picker *referencePicker) (step, gain int, ok bool) {
	t := w.timeline
	if !grouped(&w.pieces[pl.piece]) {
		return picker.next(t)
	}
	windows := map[int]struct{}{}
	for _, line := range pl.lines {
		windows[w.lineContext(line)] = struct{}{}
	}
	// 只读的副本：next 在这里不改 uncovered，不需要深拷贝。
	limited := *picker
	limited.contents = nil
	for _, entry := range picker.contents {
		if _, ok := windows[t.Steps[entry.step].Context]; ok {
			limited.contents = append(limited.contents, entry)
		}
	}
	limited.hasFallback = false
	return limited.next(t)
}

// MARK: 结果

type appKey struct {
	hasApp, hasBundle bool
	app, bundle       string
}

// statistics 对应 `Work.statistics`。
func (w *work) statistics(order []int) Statistics {
	t := w.timeline
	var result Statistics
	result.CaptureCount = len(t.Steps)
	for _, index := range order {
		result.ActiveSeconds += w.pieces[index].seconds[kindActivity]
		result.IdleSeconds += w.pieces[index].seconds[kindIdle]
		result.SkippedSeconds += w.pieces[index].seconds[kindSkipped]
		result.GapSeconds += w.pieces[index].seconds[kindGap]
	}
	// 应用按活动时长排；应用不可见的窗口都落在同一个"未知应用"里。
	type appEntry struct {
		context Context
		tally   contextTally
	}
	apps := map[appKey]*appEntry{}
	for index := range t.Steps {
		step := &t.Steps[index]
		if step.SkipReason >= 0 {
			continue
		}
		context := w.context(step.Context)
		var key appKey
		if context.AppName != nil {
			key.hasApp, key.app = true, *context.AppName
		}
		if context.BundleID != nil {
			key.hasBundle, key.bundle = true, *context.BundleID
		}
		entry := apps[key]
		if entry == nil {
			entry = &appEntry{context: Context{AppName: context.AppName, BundleID: context.BundleID}, tally: contextTally{first: index}}
			apps[key] = entry
		}
		entry.tally.captures++
		if !step.IsIdle {
			entry.tally.seconds += w.dwell[index]
		}
	}
	ranked := make([]*appEntry, 0, len(apps))
	for _, entry := range apps {
		ranked = append(ranked, entry)
	}
	// first（应用第一次出现的那一步）互不相同，比较是全序：结果不依赖 map 的遍历顺序。
	sort.Slice(ranked, func(i, j int) bool { return tallyBefore(ranked[i].tally, ranked[j].tally) })
	for rank, entry := range ranked {
		if rank >= w.p.MaxAppsShown {
			break
		}
		result.Apps = append(result.Apps, AppShare{
			AppName: entry.context.AppName, BundleID: entry.context.BundleID, Seconds: entry.tally.seconds, CaptureCount: entry.tally.captures,
		})
	}
	result.AppCount = len(ranked)
	result.ContentSegmentCount = w.atomCount
	result.NewBlockCount = len(w.novel)
	return result
}

// assemble 对应 `Work.assemble`。
func (w *work) assemble(plans []plan, texts map[int64]string) Overview {
	t := w.timeline
	order := make([]int, len(plans))
	for i := range plans {
		order[i] = plans[i].piece
	}
	if len(plans) == 0 {
		order = w.alive()
	}
	statistics := w.statistics(order)
	segments := make([]Segment, 0, len(plans))
	for position := range plans {
		pl := &plans[position]
		p := &w.pieces[pl.piece]
		byIndex := map[int]Excerpt{}
		excerpts := make([]Excerpt, 0, len(pl.lines))
		for _, index := range pl.lines {
			entry := w.novel[index]
			shownID, _ := w.shownLine(index)
			step := &t.Steps[entry.step]
			text, ok := texts[shownID]
			if !ok || step.ObservationID == nil {
				continue
			}
			excerpt := Excerpt{
				BlockID: shownID, ObservationID: *step.ObservationID, Time: swiftDate(step.Time),
				Text: clipped(text, w.p.MaxLineScalars), IsDraft: w.isDraftLine(index),
			}
			byIndex[index] = excerpt
			excerpts = append(excerpts, excerpt)
		}
		result := w.segment(p, position+1, excerpts, w.observationIDs(pl.references))
		if grouped(p) {
			for _, group := range w.groups(p, pl) {
				groupExcerpts := make([]Excerpt, 0, len(group.lines))
				for _, line := range group.lines {
					if excerpt, ok := byIndex[line]; ok {
						groupExcerpts = append(groupExcerpts, excerpt)
					}
				}
				result.Windows = append(result.Windows, w.windowExcerpts(&group, groupExcerpts))
			}
		}
		for _, item := range pl.background {
			result.BackgroundWindows = append(result.BackgroundWindows, w.backgroundWindow(item, texts))
		}
		segments = append(segments, result)
	}
	for i := range segments {
		statistics.ExcerptCount += len(segments[i].Excerpts)
	}
	overview := Overview{
		From: w.from, To: w.to, Budget: w.budget, IsFiltered: w.isFiltered, Segments: segments, Statistics: statistics,
		ObservationLabels: map[string]string{},
	}
	for i := range segments {
		segment := &segments[i]
		for _, id := range segment.ObservationIDs {
			if _, ok := overview.ObservationLabels[id]; !ok {
				overview.ObservationLabels[id] = w.label(id)
			}
		}
		for j := range segment.BackgroundWindows {
			id := segment.BackgroundWindows[j].ObservationID
			if _, ok := overview.ObservationLabels[id]; !ok {
				overview.ObservationLabels[id] = w.label(id)
			}
		}
	}
	return overview
}
