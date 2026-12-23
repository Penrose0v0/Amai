package privacy

import (
	"math"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 长文本分段定级（ADR-0024）。
//
// 分类器的提示词里每个条目最多 maxItemCharacters 个字符，超出的部分截掉；而等级用于整个条目。辅助功能的一个节点可以有
// 一万个字符：只看开头定级时，后面的敏感内容会按开头的等级交付给下游。这里在组批之前把长条目切成几段，每段各自成为一个
// 待评条目，**全部**段都有结果之后才写回，取其中最高的等级（判定类别时取各段的并集）；任何一段没有结果（失败、超时、漏项），整个条目保持未分类、不交付。
//
// 提示词与分类标准不变：模型看到的是相邻的几行，与其他内容块的写法相同。

const (
	// maxItemCharacters 是提示词里一个条目的字符数上限（字形簇）。分类器的缺省参数、分段、以及存储层"同一信息"
	// 的规则用同一个值，不会错开。
	maxItemCharacters = store.MaxRatedCharacters
	// segmentOverlap 是相邻两段重叠的字符数：不超过这么长的一句话至少在某一段里是完整的，不会因为正好被切开而看不出含义。
	segmentOverlap = 50
	// segmentBudgetFactor：一个上下文一次最多评多少个条目，是 MaxPendingBlocksPerContext 的倍数。
	// 块数的上限挡不住"120 个块、每块 40 段"。
	segmentBudgetFactor = 2
)

// segmentText 把超过 limit 个字符的文字切成几段，每段至多 limit 个字符，相邻两段重叠 overlap 个字符。
// 不超过时返回 nil。换行先换成空格（与 cleanText 相同），所以每段在提示词里都是完整的，不会再被截断。
func segmentText(text string, limit, overlap int) []string {
	flat := flattenText(text)
	if !characterCountExceeds(flat, limit) {
		return nil
	}
	// offsets[i] 是第 i 个字符开始的字节位置，最后一项是总长。
	offsets := []int{0}
	for rest, state := flat, -1; rest != ""; {
		_, rest, state = firstCharacter(rest, state)
		offsets = append(offsets, len(flat)-len(rest))
	}
	count := len(offsets) - 1
	var segments []string
	for start := 0; ; start += limit - overlap {
		end := min(start+limit, count)
		segments = append(segments, flat[offsets[start]:offsets[end]])
		if end == count {
			return segments
		}
	}
}

// segmentedItem 是一个被切开的条目：还差几段没有结果，已有结果合起来的等级或类别。
type segmentedItem struct {
	target    Target
	remaining int
	rating    rating
	// covers 见 store.PrivacyClassificationBlock.Covers。
	covers []int64
}

// rating 是一个条目的结果：定级给出等级，判定类别给出类别。
type rating struct {
	level  *domain.PrivacyLevel
	topics *domain.Topics
}

func ratingOf(result Result, target Target) (rating, bool) {
	var r rating
	if level, ok := result.Levels[target]; ok {
		r.level = &level
	}
	if topics, ok := result.Topics[target]; ok {
		r.topics = &topics
	}
	return r, r != rating{}
}

// join：等级取较高的，类别取并集。
func (r rating) join(other rating) rating {
	if r.level != nil && other.level != nil {
		r.level = domain.Level(max(*r.level, *other.level))
	} else if r.level == nil {
		r.level = other.level
	}
	if r.topics != nil && other.topics != nil {
		joined := *r.topics | *other.topics
		r.topics = &joined
	} else if r.topics == nil {
		r.topics = other.topics
	}
	return r
}

func (r rating) store(result Result, target Target) {
	if r.level != nil {
		result.Levels[target] = *r.level
	}
	if r.topics != nil {
		result.Topics[target] = *r.topics
	}
}

// segmenter 是一次分类里被切开的条目。段有自己的临时标识（负数，不与内容块的标识相撞），只在这次分类里有效，不写进数据库。
// 可以并发使用：同一个条目的几段可能落在不同的批次里。
type segmenter struct {
	mu   sync.Mutex
	next int64
	// parts：段的临时标识 → 条目。
	parts map[int64]*segmentedItem
	// heads：应用与标题的第一段仍然写在它们自己的位置上，按字段的目标记。
	heads map[Target]*segmentedItem
}

func newSegmenter() *segmenter {
	return &segmenter{next: math.MinInt64, parts: map[int64]*segmentedItem{}, heads: map[Target]*segmentedItem{}}
}

// expand 把一个窗口里过长的待分类条目换成几段。budget 是这个窗口最多评多少个条目：放不下的内容块这次不分
// （仍是未分类，下次读到时再分），但至少放进一个块，否则比上限还长的块永远分不了。
func (s *segmenter) expand(window Window, budget int) Window {
	s.mu.Lock()
	defer s.mu.Unlock()
	var blocks []Block
	items := 0
	pieces := func(item *segmentedItem, kind string, texts []string) {
		for _, text := range texts {
			s.parts[s.next] = item
			blocks = append(blocks, Block{ID: s.next, Kind: kind, Text: text, Pending: true})
			s.next++
			items++
		}
	}
	field := func(target Target, needed bool, text string) {
		if !needed {
			return
		}
		if segments := segmentText(text, maxItemCharacters, segmentOverlap); segments != nil {
			item := &segmentedItem{target: target, remaining: len(segments)}
			s.heads[target] = item
			pieces(item, "field", segments[1:])
		}
	}
	field(AppTarget(window.ContextID), window.NeedsApp, appLabel(window))
	if window.WindowTitle != nil {
		field(TitleTarget(window.ContextID), window.NeedsTitle, *window.WindowTitle)
	}
	taken := false
	for _, block := range window.Blocks {
		if !block.Pending {
			blocks = append(blocks, block)
			continue
		}
		segments := segmentText(block.Text, maxItemCharacters, segmentOverlap)
		if taken && items+max(1, len(segments)) > budget {
			window.RemainingPending++
			continue
		}
		taken = true
		if segments == nil {
			blocks = append(blocks, block)
			items++
			continue
		}
		pieces(&segmentedItem{target: BlockTarget(block.ID), remaining: len(segments), covers: block.Covers}, block.Kind, segments)
	}
	window.Blocks = blocks
	return window
}

// collect 收下一批的结果，返回可以写回的部分：没有被切开的条目照旧；段的结果记到所属的条目上，
// 最后一段到齐时，那个条目以合起来的结果出现在返回的批次里。每段只计一次。
func (s *segmenter) collect(batch Batch, result Result) (Batch, Result) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.parts) == 0 && len(s.heads) == 0 {
		return batch, result
	}
	merged := result
	merged.Levels, merged.Topics = map[Target]domain.PrivacyLevel{}, map[Target]domain.Topics{}
	out := Batch{Windows: make([]Window, 0, len(batch.Windows))}
	for _, window := range batch.Windows {
		var blocks []Block
		var completed []*segmentedItem
		add := func(item *segmentedItem, found rating) {
			item.rating = item.rating.join(found)
			if item.remaining--; item.remaining == 0 {
				completed = append(completed, item)
			}
		}
		field := func(target Target, needed *bool) {
			if !*needed {
				return
			}
			found, answered := ratingOf(result, target)
			item := s.heads[target]
			if item == nil {
				if answered {
					found.store(merged, target)
				}
				return
			}
			*needed = false
			if answered {
				delete(s.heads, target)
				add(item, found)
			}
		}
		field(AppTarget(window.ContextID), &window.NeedsApp)
		field(TitleTarget(window.ContextID), &window.NeedsTitle)
		for _, block := range window.Blocks {
			found, answered := ratingOf(result, BlockTarget(block.ID))
			if block.ID >= 0 || !block.Pending {
				blocks = append(blocks, block)
				if block.Pending && answered {
					found.store(merged, BlockTarget(block.ID))
				}
				continue
			}
			if item := s.parts[block.ID]; item != nil && answered {
				delete(s.parts, block.ID)
				add(item, found)
			}
		}
		for _, item := range completed {
			item.rating.store(merged, item.target)
			switch item.target.Kind {
			case TargetApp:
				window.NeedsApp = true
			case TargetTitle:
				window.NeedsTitle = true
			default:
				blocks = append(blocks, Block{ID: item.target.ID, Pending: true, Covers: item.covers})
			}
		}
		window.Blocks = blocks
		out.Windows = append(out.Windows, window)
	}
	return out, merged
}
