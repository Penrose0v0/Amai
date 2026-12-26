package assistant

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// RecallSource 是助手检索记忆的来源。对应 Sources/AmaiAssistant/AssistantMemorySource.swift 的 AssistantMemorySource。
// 正式运行时是主数据库（DatabaseSource，ADR-0014 之后的唯一真相）；接口留着是为了测试与今后的其他来源。
// 实现返回的文字必须已经按助手的访问主体读取：它们会原样进入提示词。
type RecallSource interface {
	// Categories 是用户允许助手读的分区。
	Categories() retrieval.CategorySet
	// ReadsScreenHistory：用户是否允许助手读屏幕历史（感知数据）。只开放了屏幕历史、没有开放任何分区时，检索也要进行。
	ReadsScreenHistory() bool
	// Prepare 在面板唤出时调用：让索引与向量模型准备好，提交问题后检索就不用等。
	Prepare(ctx context.Context)
	// SearchForRecall 是混合检索（关键词 + 语义）。days 不为 nil 时只在这几天的活动里找，长期记忆不参与。按得分从高到低。
	SearchForRecall(ctx context.Context, query string, limit int, now time.Time, days *DayRange) ([]RecallHit, error)
	// Timeline 返回某一天的时间线（YYYY-MM-DD）。
	Timeline(ctx context.Context, date string) (DayTimeline, error)
	// Observations 返回屏幕上出现过、与问题相关的文字（感知数据）。没有感知数据的来源返回空。
	Observations(ctx context.Context, query string, days *DayRange, limit int) []RecalledObservation
}

// DayRange 是一段时间（含两端）。
type DayRange struct {
	From time.Time
	To   time.Time
}

// RecallHitKind 是检索结果的种类。
type RecallHitKind string

const (
	HitMemory   RecallHitKind = "memory"
	HitActivity RecallHitKind = "activity"
)

// RecallHit 是一条检索结果。对应 RecallHit。
type RecallHit struct {
	Kind RecallHitKind
	// ID 是主数据库里的标识。
	ID       string
	Category retrieval.Category
	// File 是记忆目录布局下对应的路径（界面据此打开来源），例如 `work.md`、`daily/2026-11-28.md`。
	File    string
	Section string
	Content string
	// Date 是内容对应的日期（YYYY-MM-DD）：活动为当天，长期记忆为最近的来源日期；没有时为空。
	Date    string
	Sources []string
	Score   float64
	// PrivacyLevel 是隐私等级（L0–L3）；未分类时为 nil。
	PrivacyLevel *domain.PrivacyLevel
	// Evidence 是这条记忆的依据（来源关联）：依据的活动的日期、时间与标题，最多几条。
	Evidence []string
}

// RecalledObservation 是屏幕上出现过的一段文字（感知数据的摘录）。对应 RecalledObservation。
type RecalledObservation struct {
	ID          string
	FirstSeen   time.Time
	LastSeen    time.Time
	App         string
	WindowTitle string
	Excerpt     string
}

// TimelineEntry 是时间线中的一个活动片段。对应 Sources/AmaiMemory/MemoryAPI.swift 的 TimelineEntry。
type TimelineEntry struct {
	Start         string
	End           string
	Title         string
	Summary       string
	Confidence    *float64
	LowConfidence bool
}

// DayTimeline 对应 DayTimeline。
type DayTimeline struct {
	Date string
	// Exists：当天是否有记录。
	Exists  bool
	Entries []TimelineEntry
	// Summary 是日终摘要（第二天凌晨整理后才有）；没有时为空。
	Summary string
	// UserNotes 是用户手写的内容。
	UserNotes string
	// Time 是这一天的活动一共占了多少时间（同时进行的只算一次）。
	Time store.ActivityTime
}

// RecalledMemory 是为一个问题准备好的记忆：放进提示词的文字，以及它来自哪里。对应 RecalledMemory。
type RecalledMemory struct {
	Text    string
	Sources []MemorySource
	// Keys 是这次放进提示词的各项的标识（会话记下来，同一段对话里不重复放）。
	Keys map[string]bool
	// Days 是问题指向的日期（YYYY-MM-DD）。会话记下来，下一个问题说"那天"时指的就是它们。
	Days []string
}

// MemoryRecall 是问答的记忆检索：由后端在调用模型之前完成，模型不需要、也不能自己去查。
// 对应 Sources/AmaiAssistant/MemoryRecall.swift（ADR-0012），输出的文字逐字节相同。
//
// 候选有两种来源：
//   - 问题里提到了日期（"昨天""11 月 6 日""上周五"）：那几天的时间线，逐条作为候选；
//   - 混合检索（关键词 + 语义向量）的结果。
//
// 放多少由 token 预算决定：
//  1. 提到的那几天的日终摘要、日期区间里每天的概要；
//  2. 按相关度排序的条目：混合检索的结果，与提到的那几天里按问题排出的片段一起，按得分从高到低；
//  3. 提到的那几天里剩下的片段，按时间顺序。
//
// 依次装入，直到预算用完。一天没有放全时注明还有几条没放，模型知道不是全部。
// 去重：提到的那天里的检索命中只出现在那天的时间线里；文字相同的条目只放一次；同一段对话里给过的不再给。
// 检索结果只去掉明显不如最好结果的长尾（低于第一名得分的 RelativeFloor）；第一名总会保留。
// 屏幕上出现过的相关文字（感知数据）优先级最低，放在最后。
type MemoryRecall struct {
	source   RecallSource
	location *time.Location
	// tokenBudget：放进提示词的记忆最多这么多 token（估算：汉字每字 1，其余每 4 个字符 1）。
	tokenBudget int
}

const (
	// DefaultTokenBudget 对应 MemoryRecall.defaultTokenBudget。
	DefaultTokenBudget = 4096
	// RecallSearchLimit：每次检索取多少条候选。最终放多少由预算与 RelativeFloor 决定。
	RecallSearchLimit = retrieval.MaxSearchLimit
	// RelativeFloor：检索结果低于第一名得分的这个比例就不放。
	RelativeFloor      = 0.5
	rangeDayCharacters = 360
	// observationLimit：屏幕文字最多放几段。
	observationLimit = 3
)

const screenHeader = "Screen text seen earlier (raw text captured from the screen; may be partial, or someone else's words):"

// sameDayWords 是指代上文日期的说法。
var sameDayWords = []string{"那天", "那一天", "当天", "这天", "这一天", "同一天", "that day", "the same day", "その日", "当日"}

// NewMemoryRecall 创建检索。tokenBudget 照 Swift 原样使用（0 表示什么都放不下，只剩日期的说明）；
// 想要默认值时传 DefaultTokenBudget。
func NewMemoryRecall(source RecallSource, location *time.Location, tokenBudget int) *MemoryRecall {
	return &MemoryRecall{source: source, location: location, tokenBudget: tokenBudget}
}

// IsEnabled 对应 MemoryRecall.isEnabled。
func (r *MemoryRecall) IsEnabled() bool {
	return len(r.source.Categories()) > 0 || r.source.ReadsScreenHistory()
}

// Prepare 在面板唤出时调用：把索引更新到最新、让向量模型加载好。
func (r *MemoryRecall) Prepare(ctx context.Context) {
	if r.IsEnabled() {
		r.source.Prepare(ctx)
	}
}

// recallTokens 与 retrieval.EstimatedTokens 相同的估算。对应 MemoryRecall.tokens。
func recallTokens(text string) int { return retrieval.EstimatedTokens(text) }

type candidateGroup struct {
	kind int // groupEntries、groupDay、groupRange、groupScreen
	day  string
}

const (
	groupEntries = iota
	groupDay
	groupRange
	groupScreen
)

// candidate 是放进提示词的一行。
type candidate struct {
	key    string
	line   string
	group  candidateGroup
	tokens int
	// order：时间线片段在当天的位置（输出时按时间排）。
	order  int
	source *MemorySource
}

type rankedCandidate struct {
	candidate candidate
	score     float64
}

// Recall 为一个问题准备记忆。没有可放的内容时返回 nil。
//
//   - previousQuestion：上一个问题。追问往往很短（"那后来呢？"），带上它一起检索。
//   - previousDays：上一个问题指向的日期。这个问题说"那天"时沿用。
//   - shown：这段对话里已经放进过提示词的项（它们还在历史里，不重复放）。
func (r *MemoryRecall) Recall(
	ctx context.Context, question, previousQuestion string, previousDays []string, shown map[string]bool, now time.Time,
) *RecalledMemory {
	if !r.IsEnabled() {
		return nil
	}
	loc := r.location
	categories := r.source.Categories()

	// 1. 提到的日期。
	dates := ParseDateMentions(question, now, loc)
	var notes []string
	if dates.IsEmpty() && len(previousDays) > 0 && containsAny(swiftLower(question), sameDayWords) {
		for _, name := range previousDays {
			if day, ok := parseDay(name, loc); ok {
				dates.Days = append(dates.Days, day)
			}
		}
		notes = append(notes, "\"That day\" in the question refers to "+strings.Join(previousDays, ", ")+", discussed earlier in this conversation.")
	}
	dayNames := make([]string, len(dates.Days))
	for i, day := range dates.Days {
		dayNames[i] = dayName(day, loc)
	}
	// 问题限定了日期时，检索结果也只保留那几天的：否则"那天做了什么决定"会被别的日子的决定带偏。
	var scope map[string]bool
	if !dates.IsEmpty() {
		scope = map[string]bool{}
		for _, name := range dayNames {
			scope[name] = true
		}
		if dates.HasRange {
			for day := dates.RangeFrom; !day.After(dates.RangeTo) && len(scope) < 40; day = day.AddDate(0, 0, 1) {
				scope[dayName(day, loc)] = true
			}
		}
	}
	query := question
	if previousQuestion != "" && characterCount(question) < 24 {
		query = previousQuestion + "\n" + question
	}

	// 2. 候选：混合检索。
	var ranked []rankedCandidate
	seenText := map[string]bool{}
	if results, err := r.source.SearchForRecall(ctx, query, RecallSearchLimit, now, nil); err == nil {
		var kept []RecallHit
		for _, result := range results {
			if scope != nil && !(result.Date != "" && scope[result.Date]) && !intersects(scope, result.Sources) {
				continue
			}
			kept = append(kept, result)
		}
		best := 0.0
		if len(kept) > 0 {
			best = kept[0].Score
		}
		for _, result := range kept {
			if result.Score < best*RelativeFloor {
				continue
			}
			// 提到的那天里的命中，交给那天的时间线（见下）。
			if result.Category == retrieval.Daily && result.Date != "" && contains(dayNames, result.Date) {
				continue
			}
			text := normalizeForMatching(result.Content)
			if seenText[text] {
				continue
			}
			seenText[text] = true
			line := formatHit(result)
			source := MemorySource{Category: result.Category, File: result.File, Date: result.Date}
			if result.Category != retrieval.Daily {
				source.Section = result.Section
			}
			key := result.File + "#" + result.Content
			if result.ID != "" {
				key = "id:" + result.ID
			}
			ranked = append(ranked, rankedCandidate{
				candidate{key: key, line: line, group: candidateGroup{kind: groupEntries}, tokens: recallTokens(line), source: &source},
				result.Score,
			})
		}
	}

	// 3. 候选：提到的那几天的时间线，逐条。
	var tiered, chronological []candidate
	type dayStatus struct {
		name   string
		exists bool
		total  int
	}
	var statuses []dayStatus
	if len(dayNames) > 0 {
		if categories[retrieval.Daily] {
			for i, name := range dayNames {
				day := dates.Days[i]
				timeline, err := r.source.Timeline(ctx, name)
				if err != nil {
					continue
				}
				entries := timeline.Entries
				statuses = append(statuses, dayStatus{name, timeline.Exists, len(entries)})
				var source *MemorySource
				if timeline.Exists {
					s := daySource(name)
					source = &s
				}
				if timeline.Time.Parallel >= time.Minute {
					notes = append(notes, fmt.Sprintf(
						"On %s some activities ran at the same time: together they cover %d minutes (%d of them with more than one activity). Do not add up the durations of single entries.",
						name, int(timeline.Time.Total.Round(time.Minute)/time.Minute), int(timeline.Time.Parallel.Round(time.Minute)/time.Minute)))
				}
				group := candidateGroup{kind: groupDay, day: name}
				if timeline.Summary != "" {
					line := "Summary: " + timeline.Summary
					tiered = append(tiered, candidate{key: "day:" + name + "#summary", line: line, group: group, tokens: recallTokens(line), order: -1, source: source})
				}
				// 这一天里按问题排出的片段，与检索结果一起按得分排。
				scores := map[int]float64{}
				if len(entries) > 1 {
					if hits, err := r.source.SearchForRecall(ctx, query, RecallSearchLimit, now, &DayRange{From: day, To: day}); err == nil {
						for _, hit := range hits {
							content := normalizeForMatching(hit.Content)
							for index, entry := range entries {
								if _, taken := scores[index]; taken {
									continue
								}
								if strings.Contains(content, normalizeForMatching(entry.Start+entry.End+entry.Title)) {
									scores[index] = hit.Score
									break
								}
							}
						}
					}
				}
				for index, entry := range entries {
					line := formatEntry(entry)
					c := candidate{
						key: "day:" + name + "#" + entry.Start + "–" + entry.End + " " + entry.Title, line: line, group: group,
						tokens: recallTokens(line), order: index, source: source,
					}
					if score, ok := scores[index]; ok {
						ranked = append(ranked, rankedCandidate{c, score})
					} else {
						chronological = append(chronological, c)
					}
				}
				if timeline.UserNotes != "" {
					line := "User's own notes: " + timeline.UserNotes
					chronological = append(chronological, candidate{key: "day:" + name + "#notes", line: line, group: group, tokens: recallTokens(line), order: len(entries), source: source})
				}
			}
		} else {
			notes = append(notes, "The question mentions a date, but the user has not allowed the assistant to read daily timelines (Amai Settings → Assistant).")
		}
	}
	rangeHeader := ""
	if dates.HasRange && categories[retrieval.Daily] {
		inRange := 0
		for day := dates.RangeTo; !day.Before(dates.RangeFrom) && inRange < maxRangeDays; day = day.AddDate(0, 0, -1) {
			name := dayName(day, loc)
			if timeline, err := r.source.Timeline(ctx, name); err == nil && timeline.Exists {
				line := briefTimeline(timeline)
				s := daySource(name)
				tiered = append(tiered, candidate{key: "range:" + name, line: line, group: candidateGroup{kind: groupRange}, tokens: recallTokens(line), source: &s})
				inRange++
			}
		}
		rangeHeader = "Daily records from " + dayName(dates.RangeFrom, loc) + " to " + dayName(dates.RangeTo, loc) + ", newest first:"
	}

	// 4. 候选：屏幕上出现过的相关文字（感知数据）。优先级最低。
	var screen []candidate
	var observationDays *DayRange
	if dates.HasRange {
		observationDays = &DayRange{From: dates.RangeFrom, To: dates.RangeTo.AddDate(0, 0, 1)}
	} else if len(dates.Days) > 0 {
		first, last := dates.Days[0], dates.Days[0]
		for _, day := range dates.Days {
			if day.Before(first) {
				first = day
			}
			if day.After(last) {
				last = day
			}
		}
		observationDays = &DayRange{From: first, To: last.AddDate(0, 0, 1)}
	}
	for index, seen := range r.source.Observations(ctx, query, observationDays, observationLimit) {
		line := formatObservation(seen, loc)
		screen = append(screen, candidate{key: "o:" + seen.ID, line: line, group: candidateGroup{kind: groupScreen}, tokens: recallTokens(line), order: index})
	}

	// 5. 按优先级装入预算。
	used := 0
	for _, note := range notes {
		used += recallTokens(note)
	}
	var selected []candidate
	keys := map[string]bool{}
	headers := map[string]bool{}
	header := func(group candidateGroup) (string, int) {
		switch group.kind {
		case groupEntries:
			return "entries", recallTokens("Entries found for this question, most relevant first:")
		case groupDay:
			return "day:" + group.day, recallTokens("Timeline for "+group.day+":") + 10
		case groupRange:
			return "range", recallTokens(rangeHeader)
		default:
			return "screen", recallTokens(screenHeader)
		}
	}
	take := func(c candidate) {
		if shown[c.key] || keys[c.key] {
			return
		}
		headerKey, headerTokens := header(c.group)
		cost := c.tokens
		if !headers[headerKey] {
			cost += headerTokens
		}
		if used+cost > r.tokenBudget {
			return
		}
		used += cost
		headers[headerKey] = true
		keys[c.key] = true
		selected = append(selected, c)
	}
	for _, c := range tiered {
		take(c)
	}
	sort.SliceStable(ranked, func(i, j int) bool { return ranked[i].score > ranked[j].score })
	for _, item := range ranked {
		take(item.candidate)
	}
	for _, c := range chronological {
		take(c)
	}
	for _, c := range screen {
		take(c)
	}

	// 6. 输出。
	pick := func(match func(candidateGroup) bool) []candidate {
		var out []candidate
		for _, c := range selected {
			if match(c.group) {
				out = append(out, c)
			}
		}
		return out
	}
	lines := func(list []candidate) string {
		out := make([]string, len(list))
		for i, c := range list {
			out[i] = c.line
		}
		return strings.Join(out, "\n")
	}
	var sections []string
	if entries := pick(func(g candidateGroup) bool { return g.kind == groupEntries }); len(entries) > 0 {
		sections = append(sections, "Entries found for this question, most relevant first:\n"+lines(entries))
	}
	for _, status := range statuses {
		mine := pick(func(g candidateGroup) bool { return g.kind == groupDay && g.day == status.name })
		sort.SliceStable(mine, func(i, j int) bool { return mine[i].order < mine[j].order })
		if !status.exists || (status.total == 0 && len(mine) == 0) {
			// 没有记录的日子照样说明：模型要知道这一天确实是空的，而不是没去查。
			sections = append(sections, "Timeline for "+status.name+": no record for this day.")
			continue
		}
		prefix := "day:" + status.name + "#"
		alreadyShown := 0
		for key := range shown {
			if shown[key] && strings.HasPrefix(key, prefix) && key != prefix+"summary" && key != prefix+"notes" {
				alreadyShown++
			}
		}
		given := 0
		for _, c := range mine {
			if c.order >= 0 && c.order < status.total {
				given++
			}
		}
		missing := status.total - given - alreadyShown
		if len(mine) == 0 && missing <= 0 {
			continue
		}
		block := []string{"Timeline for " + status.name + ":"}
		for _, c := range mine {
			block = append(block, c.line)
		}
		if alreadyShown > 0 {
			block = append(block, "("+strconv.Itoa(alreadyShown)+" entries of this day were shown earlier in this conversation.)")
		}
		if missing > 0 {
			block = append(block, "("+strconv.Itoa(missing)+" more entries of this day not shown.)")
		}
		sections = append(sections, strings.Join(block, "\n"))
	}
	if rangeHeader != "" {
		if rangeLines := pick(func(g candidateGroup) bool { return g.kind == groupRange }); len(rangeLines) == 0 {
			sections = append(sections, strings.ReplaceAll(rangeHeader, ", newest first:", ": none."))
		} else {
			sections = append(sections, rangeHeader+"\n"+lines(rangeLines))
		}
	}
	screenLines := pick(func(g candidateGroup) bool { return g.kind == groupScreen })
	sort.SliceStable(screenLines, func(i, j int) bool { return screenLines[i].order < screenLines[j].order })
	if len(screenLines) > 0 {
		sections = append(sections, screenHeader+"\n"+lines(screenLines))
	}

	var sources []MemorySource
	for _, c := range selected {
		if c.source != nil && !containsSource(sources, *c.source) {
			sources = append(sources, *c.source)
		}
	}
	if len(sections) == 0 {
		// 没有新的内容可放，但仍要把"那天"指的是哪天告诉模型，并让会话记住日期。
		if len(dayNames) == 0 {
			return nil
		}
		return &RecalledMemory{Text: strings.Join(notes, "\n"), Keys: map[string]bool{}, Days: dayNames}
	}
	return &RecalledMemory{Text: strings.Join(append(notes, sections...), "\n\n"), Sources: sources, Keys: keys, Days: dayNames}
}

// MARK: 格式

func daySource(day string) MemorySource {
	return MemorySource{Category: retrieval.Daily, File: retrieval.DailyFile(day), Date: day}
}

// formatHit：`- [work › Lumen, 2026-11-06] 放弃 CloudKit…` / `- [timeline 2026-11-07] 14:00–15:00 …`
// L2 / L3 的条目在标签里注明（sensitive / restricted），记忆后面附上依据的活动（来源关联）。对应 MemoryRecall.format(_: RecallHit)。
func formatHit(result RecallHit) string {
	var label string
	if result.Category == retrieval.Daily {
		label = "timeline"
		if result.Date != "" {
			label += " " + result.Date
		}
	} else {
		label = string(result.Category)
		if result.Section != "" {
			label += " › " + result.Section
		}
		if result.Date != "" {
			label += ", " + result.Date
		}
	}
	if result.PrivacyLevel != nil {
		switch *result.PrivacyLevel {
		case domain.Sensitive:
			label += ", sensitive"
		case domain.Restricted:
			label += ", restricted"
		}
	}
	line := "- [" + label + "] " + strings.ReplaceAll(result.Content, "\n", " ")
	if len(result.Evidence) > 0 {
		line += " (based on: " + strings.Join(result.Evidence, "; ") + ")"
	}
	return line
}

// formatObservation：`- [2026-11-28 14:05–14:20 · Safari — 标题] 摘录`。对应 MemoryRecall.format(_: RecalledObservation)。
func formatObservation(seen RecalledObservation, loc *time.Location) string {
	label := seen.FirstSeen.In(loc).Format("2006-01-02 15:04")
	if seen.LastSeen.Sub(seen.FirstSeen) >= 60*time.Second {
		label += "–" + seen.LastSeen.In(loc).Format("15:04")
	}
	var place []string
	for _, part := range []string{seen.App, seen.WindowTitle} {
		if part != "" {
			place = append(place, part)
		}
	}
	if len(place) > 0 {
		label += " · " + strings.Join(place, " — ")
	}
	return "- [" + label + "] " + strings.ReplaceAll(seen.Excerpt, "\n", " ")
}

// formatEntry 是时间线中的一个片段：`- 09:00–12:10 标题 — 摘要`。对应 MemoryRecall.format(_: TimelineEntry)。
func formatEntry(entry TimelineEntry) string {
	line := "- " + entry.Start + "–" + entry.End + " " + entry.Title
	if entry.Summary != "" {
		line += " — " + entry.Summary
	}
	if entry.LowConfidence {
		line += " (uncertain)"
	}
	return line
}

// briefTimeline 是一段时间里的一天：有日终摘要用摘要，否则列出各片段的标题。对应 MemoryRecall.brief。
func briefTimeline(timeline DayTimeline) string {
	var body string
	if timeline.Summary != "" {
		body = strings.ReplaceAll(timeline.Summary, "\n", " ")
	} else {
		titles := make([]string, len(timeline.Entries))
		for i, entry := range timeline.Entries {
			titles[i] = entry.Title
		}
		body = strings.Join(titles, "; ")
	}
	return "- " + timeline.Date + ": " + clip(body, rangeDayCharacters)
}

func containsAny(text string, words []string) bool {
	for _, word := range words {
		if strings.Contains(text, word) {
			return true
		}
	}
	return false
}

func contains(list []string, value string) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}

func intersects(set map[string]bool, values []string) bool {
	for _, value := range values {
		if set[value] {
			return true
		}
	}
	return false
}

func containsSource(list []MemorySource, value MemorySource) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}
