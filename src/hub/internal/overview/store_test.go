package overview

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"math"
	"sort"
	"strings"
	"testing"
)

// 测试用的"取数层"替身：模仿主数据库的去重与标识分配（上下文、内容块、内容各自按第一次写入的先后编号），
// 并按访问主体把一段时间的采集投影成 Source。Swift 的测试经由真实的数据库构造数据；这里把同样的构造逻辑
// 落到 Source 上，再同时交给 Go 实现与 Swift 参照实现（见 vectors_test.go）。

// baseTime 是测试的起点：2026-10-19 03:00 UTC（Tests/AmaiStoreTests/StoreTests.swift:7）。
const baseTime = 1_792_378_800.0

func at(seconds float64) float64 { return baseTime + seconds }

// 隐私等级；unclassified 是 Swift 里的 nil。
const (
	unclassified    = -1
	shareable       = 0
	personal        = 1
	sensitive       = 2
	restricted      = 3
	cloudProhibited = 4
)

// visibility 对应 Swift 的 `Visibility`（AmaiDatabase+Access.swift:6-34）。
type visibility struct {
	kind    int // 0 用户本人；1 Amai 自己的引擎；2 下游 Agent
	ceiling int
}

var (
	ownerPrincipal  = visibility{kind: 0}
	enginePrincipal = visibility{kind: 1}
)

func externalPrincipal(ceiling int) visibility { return visibility{kind: 2, ceiling: ceiling} }

func (v visibility) allows(level int) bool {
	switch v.kind {
	case 0:
		return true
	case 1:
		return level == unclassified || level <= restricted
	default:
		return level != unclassified && level <= v.ceiling
	}
}

func (v visibility) filtered() bool { return v.kind != 0 }

type blockWrite struct {
	text  string
	box   *Box
	level int
	role  string // 辅助功能节点的角色；识别文字为空
}

type surfaceWrite struct {
	id                   string
	scope                string
	app, bundle, title   *string
	appLevel, titleLevel int
	focused              bool
	blocks               []blockWrite
	// ax 不为 nil 时这条感知数据有辅助功能内容。
	ax []blockWrite
}

type captureWrite struct {
	time     float64
	idle     *float64
	skip     *string
	surfaces []surfaceWrite
}

type storedBlock struct {
	id    int64
	text  string
	box   *Box
	level int
	role  string
}

type storedContext struct {
	id                   int64
	app, bundle, title   *string
	appLevel, titleLevel int
}

type storedSurface struct {
	id      string
	scope   string
	focused bool
	context int64
	text    *int64
	ax      *int64
}

type storedCapture struct {
	time     float64
	idle     *float64
	skip     *string
	surfaces []storedSurface
}

type fakeStore struct {
	captures   []storedCapture
	contexts   []storedContext
	contextIDs map[string]int64
	blocks     []storedBlock
	blockIDs   map[string]int64
	contents   [][]int64
	contentIDs map[string]int64
}

func newStore() *fakeStore {
	return &fakeStore{contextIDs: map[string]int64{}, blockIDs: map[string]int64{}, contentIDs: map[string]int64{}}
}

func optKey(s *string) string {
	if s == nil {
		return "<nil>"
	}
	return fmt.Sprintf("%q", *s)
}

func (s *fakeStore) context(w *surfaceWrite) int64 {
	key := strings.Join([]string{optKey(w.app), optKey(w.bundle), optKey(w.title), fmt.Sprint(w.appLevel, w.titleLevel)}, "|")
	if id, ok := s.contextIDs[key]; ok {
		return id
	}
	id := int64(len(s.contexts) + 1)
	s.contexts = append(s.contexts, storedContext{id, w.app, w.bundle, w.title, w.appLevel, w.titleLevel})
	s.contextIDs[key] = id
	return id
}

func (s *fakeStore) content(blocks []blockWrite) *int64 {
	if len(blocks) == 0 {
		return nil
	}
	ids := make([]int64, len(blocks))
	for i, b := range blocks {
		key := fmt.Sprintf("%q|%q|%v|%d", b.role, b.text, b.box, b.level)
		if b.box != nil {
			// 坐标在库里以万分之一为单位存成整数，读出来再除回去（AmaiDatabase+Observations.swift:213、487-491）。
			quantized := Box{X: quantize(b.box.X), Y: quantize(b.box.Y), Width: quantize(b.box.Width), Height: quantize(b.box.Height)}
			b.box = &quantized
			key = fmt.Sprintf("%q|%q|%v|%d", b.role, b.text, quantized, b.level)
		}
		id, ok := s.blockIDs[key]
		if !ok {
			id = int64(len(s.blocks) + 1)
			s.blocks = append(s.blocks, storedBlock{id, b.text, b.box, b.level, b.role})
			s.blockIDs[key] = id
		}
		ids[i] = id
	}
	key := fmt.Sprint(ids)
	id, ok := s.contentIDs[key]
	if !ok {
		id = int64(len(s.contents) + 1)
		s.contents = append(s.contents, ids)
		s.contentIDs[key] = id
	}
	return &id
}

func quantize(value float64) float64 {
	scaled := value * 10_000
	return math.Round(scaled) / 10_000
}

func (s *fakeStore) write(c captureWrite) {
	stored := storedCapture{time: c.time, idle: c.idle, skip: c.skip}
	for i := range c.surfaces {
		w := &c.surfaces[i]
		surface := storedSurface{id: w.id, scope: w.scope, focused: w.focused, context: s.context(w)}
		surface.text = s.content(w.blocks)
		if w.ax != nil {
			surface.ax = s.content(w.ax)
		}
		stored.surfaces = append(stored.surfaces, surface)
	}
	s.captures = append(s.captures, stored)
}

func scopeRank(scope string) int {
	switch scope {
	case "window":
		return 0
	case "display":
		return 1
	}
	return 2
}

// source 是 `AmaiDatabase.overviewTimeline` 里四条查询（加标注的查询）对这个主体读出来的东西。
func (s *fakeStore) source(from, to float64, v visibility) Source {
	src := Source{UnclassifiedVisible: v.allows(unclassified)}
	if !(from < to) {
		return src
	}
	var captures []storedCapture
	for _, c := range s.captures {
		if c.time >= from && c.time < to {
			captures = append(captures, c)
		}
	}
	sort.SliceStable(captures, func(i, j int) bool { return captures[i].time < captures[j].time })
	contextIDs := map[int64]bool{}
	contentIDs := map[int64]bool{}
	type pair struct {
		ax      int64
		text    int64
		hasText bool
	}
	pairIndex := map[pair]int{}
	for _, c := range captures {
		// 有焦点的优先，窗口先于显示器，只有应用信息的排最后，再按标识。
		surfaces := append([]storedSurface(nil), c.surfaces...)
		sort.SliceStable(surfaces, func(i, j int) bool {
			a, b := surfaces[i], surfaces[j]
			if a.focused != b.focused {
				return a.focused
			}
			if scopeRank(a.scope) != scopeRank(b.scope) {
				return scopeRank(a.scope) < scopeRank(b.scope)
			}
			return a.id < b.id
		})
		out := SourceCapture{Time: c.time, IdleSeconds: c.idle, SkipReason: c.skip}
		for i, surface := range surfaces {
			context := surface.context
			item := SourceSurface{Observation: surface.id, Context: &context, Content: surface.text}
			if i == 0 {
				out.Primary = &item
			} else if surface.scope == "window" && !surface.focused && surface.text != nil {
				out.Background = append(out.Background, item)
			} else {
				continue
			}
			contextIDs[context] = true
			if surface.text != nil {
				contentIDs[*surface.text] = true
			}
			if surface.ax != nil {
				key := pair{ax: *surface.ax}
				if surface.text != nil {
					key.text, key.hasText = *surface.text, true
				}
				index, ok := pairIndex[key]
				if !ok {
					index = len(src.Annotations)
					pairIndex[key] = index
					entry := SourceAnnotation{Ax: s.elements(*surface.ax, v)}
					if surface.text != nil {
						entry.Text = s.elements(*surface.text, v)
					}
					src.Annotations = append(src.Annotations, entry)
				}
				if !containsString(src.Annotations[index].Observations, surface.id) {
					src.Annotations[index].Observations = append(src.Annotations[index].Observations, surface.id)
				}
			}
		}
		src.Captures = append(src.Captures, out)
	}
	for _, c := range s.contexts {
		if !contextIDs[c.id] {
			continue
		}
		row := SourceContext{ID: c.id, AppVisible: v.allows(c.appLevel), TitleVisible: v.allows(c.titleLevel)}
		if row.AppVisible {
			row.AppName, row.BundleID = c.app, c.bundle
		}
		if row.TitleVisible {
			row.WindowTitle = c.title
		}
		src.Contexts = append(src.Contexts, row)
	}
	blockIDs := map[int64]bool{}
	for index, blocks := range s.contents {
		id := int64(index + 1)
		if !contentIDs[id] {
			continue
		}
		src.Contents = append(src.Contents, SourceContent{ID: id, Blocks: blocks})
		for _, block := range blocks {
			blockIDs[block] = true
		}
	}
	for _, b := range s.blocks {
		if blockIDs[b.id] && v.allows(b.level) {
			src.Blocks = append(src.Blocks, SourceBlock{ID: b.id, Text: b.text})
		}
	}
	return src
}

func containsString(list []string, value string) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}

// elements 是一份内容里这个主体可见的块。
func (s *fakeStore) elements(content int64, v visibility) []ElementBlock {
	out := []ElementBlock{}
	for _, id := range s.contents[content-1] {
		b := s.blocks[id-1]
		if !v.allows(b.level) {
			continue
		}
		element := ElementBlock{ID: b.id, Text: b.text, Box: b.box}
		if b.role != "" {
			role := b.role
			element.Role = &role
		}
		out = append(out, element)
	}
	return out
}

// observation 模仿 `observation(id:as:)`：这条感知数据里该主体可见的文字块与辅助功能块；不存在或什么都看不到时 ok 为 false。
func (s *fakeStore) observation(id string, v visibility) (time float64, text, ax []ElementBlock, ok bool) {
	for _, c := range s.captures {
		for _, surface := range c.surfaces {
			if surface.id != id {
				continue
			}
			if surface.text != nil {
				text = s.elements(*surface.text, v)
			}
			if surface.ax != nil {
				ax = s.elements(*surface.ax, v)
			}
			context := s.contexts[surface.context-1]
			visible := len(text) > 0 || len(ax) > 0 || v.allows(context.appLevel) || (context.title != nil && v.allows(context.titleLevel))
			return c.time, text, ax, visible
		}
	}
	return 0, nil, nil, false
}

// sourceTexts 是取回摘录文字用的全集：Source 里出现的全部（已经可见的）内容块。
func sourceTexts(src *Source) map[int64]string {
	texts := map[int64]string{}
	for _, b := range src.Blocks {
		texts[b.ID] = b.Text
	}
	for _, a := range src.Annotations {
		for _, b := range a.Ax {
			texts[b.ID] = b.Text
		}
		for _, b := range a.Text {
			texts[b.ID] = b.Text
		}
	}
	return texts
}

func textSource(texts map[int64]string) TextSource {
	return func(ids []int64) (map[int64]string, error) {
		found := map[int64]string{}
		for _, id := range ids {
			if text, ok := texts[id]; ok {
				found[id] = text
			}
		}
		return found, nil
	}
}

// ---- 用例与语料 ----

// paramOverrides 是对默认参数的改动；JSON 的键与 Swift 的 `OverviewParameters` 的字段名相同。
type paramOverrides struct {
	IdleSeconds         *float64 `json:"idleSeconds,omitempty"`
	MaxCaptureGap       *float64 `json:"maxCaptureGap,omitempty"`
	SimilarityCut       *float64 `json:"similarityCut,omitempty"`
	MergeFloor          *float64 `json:"mergeFloor,omitempty"`
	HeaderShare         *float64 `json:"headerShare,omitempty"`
	MaxContextsShown    *int     `json:"maxContextsShown,omitempty"`
	MaxAppsShown        *int     `json:"maxAppsShown,omitempty"`
	MaxLineScalars      *int     `json:"maxLineScalars,omitempty"`
	ScoreCap            *int     `json:"scoreCap,omitempty"`
	WeightExponent      *float64 `json:"weightExponent,omitempty"`
	ReferenceEvery      *int     `json:"referenceEvery,omitempty"`
	MinReferenceGain    *int     `json:"minReferenceGain,omitempty"`
	MaxObservationRefs  *int     `json:"maxObservationRefs,omitempty"`
	ExcerptPerContext   *bool    `json:"excerptPerContext,omitempty"`
	MinWindowSeconds    *float64 `json:"minWindowSeconds,omitempty"`
	CueBonus            *int     `json:"cueBonus,omitempty"`
	ReferencePerContext *bool    `json:"referencePerContext,omitempty"`
	BackgroundShare     *float64 `json:"backgroundShare,omitempty"`
	LabelExtraScalars   *int     `json:"labelExtraScalars,omitempty"`
	LabelHeightMultiple *float64 `json:"labelHeightMultiple,omitempty"`
}

func ptr[T any](v T) *T { return &v }

func set[T any](target *T, value *T) {
	if value != nil {
		*target = *value
	}
}

func (o *paramOverrides) parameters() Parameters {
	p := DefaultParameters()
	if o == nil {
		return p
	}
	set(&p.IdleSeconds, o.IdleSeconds)
	set(&p.MaxCaptureGap, o.MaxCaptureGap)
	set(&p.SimilarityCut, o.SimilarityCut)
	set(&p.MergeFloor, o.MergeFloor)
	set(&p.HeaderShare, o.HeaderShare)
	set(&p.MaxContextsShown, o.MaxContextsShown)
	set(&p.MaxAppsShown, o.MaxAppsShown)
	set(&p.MaxLineScalars, o.MaxLineScalars)
	set(&p.ScoreCap, o.ScoreCap)
	set(&p.WeightExponent, o.WeightExponent)
	set(&p.ReferenceEvery, o.ReferenceEvery)
	set(&p.MinReferenceGain, o.MinReferenceGain)
	set(&p.MaxObservationRefs, o.MaxObservationRefs)
	set(&p.ExcerptPerContext, o.ExcerptPerContext)
	set(&p.MinWindowSeconds, o.MinWindowSeconds)
	set(&p.CueBonus, o.CueBonus)
	set(&p.ReferencePerContext, o.ReferencePerContext)
	set(&p.BackgroundShare, o.BackgroundShare)
	set(&p.LabelExtraScalars, o.LabelExtraScalars)
	set(&p.LabelHeightMultiple, o.LabelHeightMultiple)
	return p
}

type caseBudget struct {
	Unit  string `json:"unit"`
	Limit int    `json:"limit"`
}

func (b caseBudget) budget() Budget {
	if b.Unit == "estimatedTokens" {
		return Budget{Limit: b.Limit, Unit: UnitEstimatedTokens}
	}
	return Budget{Limit: b.Limit, Unit: UnitCharacters}
}

// buildCase 是一个构建用例：testdata/spec/overview/build.jsonl 里每行的 "in"。
type buildCase struct {
	Name       string          `json:"name"`
	Source     string          `json:"source"`
	From       float64         `json:"from"`
	To         float64         `json:"to"`
	Budget     caseBudget      `json:"budget"`
	Filtered   bool            `json:"filtered"`
	Parameters *paramOverrides `json:"parameters,omitempty"`
	TimeZones  []string        `json:"timeZones"`
	// DropTexts 是取不回文字的内容块。
	DropTexts []int64 `json:"dropTexts,omitempty"`
	// LabelScalars：感知数据的短标识取完整标识的前这么多个标量；0 时写完整标识。
	LabelScalars int `json:"labelScalars,omitempty"`
}

type namedSource struct {
	Name   string  `json:"name"`
	Source *Source `json:"source"`
}

// corpus 收集用例与它们的输入，写成向量的输入部分。
type corpus struct {
	sources     []namedSource
	sourceNames map[[32]byte]string
	cases       []buildCase
	caseNames   map[string]bool
}

func newCorpus() *corpus {
	return &corpus{sourceNames: map[[32]byte]string{}, caseNames: map[string]bool{}}
}

func marshal(value any) []byte {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		panic(err)
	}
	return bytes.TrimRight(buffer.Bytes(), "\n")
}

// addSource 登记一份输入，内容相同的只留一份；返回它的名字。
func (c *corpus) addSource(hint string, src *Source) string {
	digest := sha256.Sum256(marshal(src))
	if name, ok := c.sourceNames[digest]; ok {
		return name
	}
	name := fmt.Sprintf("%s#%d", hint, len(c.sources)+1)
	c.sourceNames[digest] = name
	c.sources = append(c.sources, namedSource{name, src})
	return name
}

func (c *corpus) addCase(vc buildCase) {
	if c.caseNames[vc.Name] {
		panic("duplicate case name " + vc.Name)
	}
	c.caseNames[vc.Name] = true
	c.cases = append(c.cases, vc)
}

func unitName(u Unit) string { return u.String() }

// runCase 用 Go 实现算一个用例。
func runCase(src *Source, vc *buildCase) (*Timeline, *Overview) {
	p := vc.Parameters.parameters()
	budget := vc.Budget.budget()
	timeline := Assemble(src, budget, p)
	texts := sourceTexts(src)
	for _, id := range vc.DropTexts {
		delete(texts, id)
	}
	var label func(string) string
	if vc.LabelScalars > 0 {
		label = func(id string) string {
			runes := []rune(id)
			return string(runes[:min(len(runes), vc.LabelScalars)])
		}
	}
	overview, err := Build(timeline, vc.From, vc.To, budget, vc.Filtered, p, label, textSource(texts))
	if err != nil {
		panic(err)
	}
	return timeline, &overview
}

// harness 是移植过来的测试用的工具：算概览，并把输入登记到语料里（有语料时）。
type harness struct {
	t      testing.TB
	name   string
	corpus *corpus
	count  int
}

var defaultTimeZones = []string{"UTC", "Asia/Kolkata"}

func (h *harness) overview(store *fakeStore, from, to float64, budget Budget, who visibility, overrides *paramOverrides) *Overview {
	h.t.Helper()
	src := store.source(at(from), at(to), who)
	return h.build(&src, at(from), at(to), budget, who.filtered(), overrides)
}

func (h *harness) build(src *Source, from, to float64, budget Budget, filtered bool, overrides *paramOverrides) *Overview {
	h.t.Helper()
	h.count++
	vc := buildCase{
		Name: fmt.Sprintf("%s/%d", h.name, h.count), From: from, To: to,
		Budget: caseBudget{unitName(budget.Unit), budget.Limit}, Filtered: filtered, Parameters: overrides, TimeZones: defaultTimeZones,
	}
	if h.corpus != nil {
		vc.Source = h.corpus.addSource(h.name, src)
		h.corpus.addCase(vc)
	}
	_, overview := runCase(src, &vc)
	return overview
}
