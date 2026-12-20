package export

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 渲染：把主数据库的内容变成各个导出文件的字节，不写磁盘。
// 对应 AmaiMemoryMigration/MemoryExporter.swift 的 render() 及其后的全部私有函数。

// File 是渲染出的一个文件。
type File struct {
	// Path：相对导出目录，用 "/" 分隔（general.md、daily/2026-10-19.md）。
	Path string
	Data []byte
	// SHA256：Data 的 SHA-256（小写十六进制）。导出台账里记的就是它；Client 自己落盘时用它做冲突检测。
	SHA256 string
}

// Rendering 是一次渲染的结果：文件集合与数量。对应 MemoryExporter.Rendered。
type Rendering struct {
	// Files：按路径排序。
	Files []File
	// SuppressedBlocks：没能加上系统区块的文件，见 Report.SuppressedBlocks。
	SuppressedBlocks []string
	Memories         int
	Activities       int
	Notes            int
}

// File 按路径取一个文件；没有时为 nil。
func (r *Rendering) File(path string) *File {
	for i := range r.Files {
		if r.Files[i].Path == path {
			return &r.Files[i]
		}
	}
	return nil
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// Render 把主数据库的有效记忆、活动（空闲与隐私跳过的不写）与笔记渲染成导出文件，不写磁盘。
// 以用户本人的身份读取：导出的是用户自己的文件，包含全部等级的内容。
//
// target 是导出目标的标识（export_file.root）：往这个目标导出过的路径即使现在没有内容也会渲染出来
// （否则那个文件会停在旧内容上）。Client 取走文件集合自己落盘时，传它为这个目标选定的标识；没有时传空字符串。
func (e *Exporter) Render(ctx context.Context, target string) (*Rendering, error) {
	owner := domain.Owner()
	rendered := &Rendering{}
	files := map[string][]byte{}

	layouts := map[string]fileLayout{}
	imported, err := e.store.ImportedFiles(ctx, owner)
	if err != nil {
		return nil, err
	}
	for _, file := range imported {
		layouts[file.Path] = decodeLayout(file.Layout)
	}
	exported := map[string]bool{}
	if target != "" {
		paths, err := e.store.ExportedPaths(ctx, owner, target)
		if err != nil {
			return nil, err
		}
		for _, path := range paths {
			exported[path] = true
		}
	}
	providers, err := e.store.ImportedActivityProviders(ctx, owner)
	if err != nil {
		return nil, err
	}
	keysOf := func(path string) (map[string]string, error) {
		records, err := e.store.ImportRecords(ctx, owner, path)
		if err != nil {
			return nil, err
		}
		keys := make(map[string]string, len(records))
		for _, record := range records {
			keys[record.Key] = record.TargetID
		}
		return keys, nil
	}

	for _, category := range store.MemoryCategories() {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		path := categoryFile(category).relativePath()
		// 一个分区的全部记忆（含撤下与被合并的），按小节与小节内的顺序（MemoryMigrationFiles.memories）。
		memories, err := e.store.SearchMemories(ctx, owner, store.MemoryQuery{
			Categories: []string{category},
			Statuses:   []store.MemoryStatus{store.MemoryActive, store.MemoryRetired, store.MemoryMerged},
			Limit:      math.MaxInt32,
		})
		if err != nil {
			return nil, err
		}
		notes, err := e.store.Notes(ctx, owner, store.CategoryNotes(category))
		if err != nil {
			return nil, err
		}
		layout, hasLayout := layouts[path]
		shown, active := false, 0
		for _, memory := range memories {
			if memory.Status == store.MemoryActive {
				active++
			}
			if memory.Status == store.MemoryActive || isImportedHistory(memory) {
				shown = true
			}
		}
		if !hasLayout && !shown && len(notes) == 0 && !exported[path] {
			continue
		}
		keys, err := keysOf(path)
		if err != nil {
			return nil, err
		}
		var used *fileLayout
		if hasLayout {
			used = &layout
		}
		data, suppressed, err := e.renderCategory(category, used, keys, memories, notes)
		if err != nil {
			return nil, err
		}
		files[path] = data
		if suppressed {
			rendered.SuppressedBlocks = append(rendered.SuppressedBlocks, path)
		}
		rendered.Memories += active
		rendered.Notes += len(notes)
	}

	activities, err := e.store.SearchActivities(ctx, owner, store.ActivityQuery{Limit: math.MaxInt32})
	if err != nil {
		return nil, err
	}
	byDay := map[string][]store.ActivityRecord{}
	days := map[string]bool{}
	for _, activity := range activities {
		byDay[activity.Day] = append(byDay[activity.Day], activity)
		days[activity.Day] = true
	}
	for path := range layouts {
		if day, ok := dayOfDailyPath(path); ok {
			days[day] = true
		}
	}
	for path := range exported {
		if day, ok := dayOfDailyPath(path); ok {
			days[day] = true
		}
	}
	sortedDays := make([]string, 0, len(days))
	for day := range days {
		if isDay(day) {
			sortedDays = append(sortedDays, day)
		}
	}
	sort.Strings(sortedDays)
	for _, day := range sortedDays {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		path := dailyFile(day).relativePath()
		notes, err := e.store.Notes(ctx, owner, store.DayNotes(day))
		if err != nil {
			return nil, err
		}
		var segments []timelineSegment
		for _, activity := range byDay[day] {
			provider, ok := providers[activity.ID]
			if segment := segmentOf(activity, provider, ok); includesSegment(segment) {
				segments = append(segments, segment)
			}
		}
		sort.SliceStable(segments, func(i, j int) bool {
			if !segments[i].start.Equal(segments[j].start) {
				return segments[i].start.Before(segments[j].start)
			}
			return segments[i].id < segments[j].id
		})
		// 只有片段数据、没有 Markdown 的日子，导入时记下的版式是空的：按"没有导入过 Markdown"处理。
		var used *fileLayout
		if layout, ok := layouts[path]; ok && len(layout.parts) > 0 {
			used = &layout
		}
		// 没有可写的内容时不建文件。
		if used == nil && len(segments) == 0 && len(notes) == 0 && !exported[path] {
			continue
		}
		keys, err := keysOf(path)
		if err != nil {
			return nil, err
		}
		data, suppressed, err := e.renderDaily(day, used, keys, segments, notes)
		if err != nil {
			return nil, err
		}
		files[path] = data
		if suppressed {
			rendered.SuppressedBlocks = append(rendered.SuppressedBlocks, path)
		}
		rendered.Activities += len(segments)
		rendered.Notes += len(notes)
	}

	paths := make([]string, 0, len(files))
	for path := range files {
		paths = append(paths, path)
	}
	sort.Strings(paths)
	for _, path := range paths {
		rendered.Files = append(rendered.Files, File{Path: path, Data: files[path], SHA256: sha256Hex(files[path])})
	}
	return rendered, nil
}

// isImportedHistory 对应 MemoryExporter.isImportedHistory：导入时从"变更记录"带进来的旧记录——撤下的、所在小节是变更记录的记忆。
func isImportedHistory(memory store.MemoryRecord) bool {
	return memory.Status == store.MemoryRetired && isHistory(memory.Section)
}

var uuidShape = regexp.MustCompile(`^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$`)

// segmentOf 对应 MemoryExporter.segment：活动记录 → 时间线渲染要的片段。provider 在活动记录表里没有，
// 取迁移台账里记下的；没有时用活动的来源。没有置信度的活动按 1 写出，不加低置信标记。
func segmentOf(activity store.ActivityRecord, provider string, hasProvider bool) timelineSegment {
	// UUID(uuidString:) ?? UUID()：标识不是 UUID 时（存储层不会写出这样的活动）每次给一个新的。
	id := strings.ToUpper(activity.ID)
	if !uuidShape.MatchString(activity.ID) {
		id = randomUUID()
	}
	end := activity.End
	if end.Before(activity.Start) {
		end = activity.Start
	}
	// ActivityCategory(rawValue:) ?? .other：渲染只关心是不是 idle。
	confidence := 1.0
	if activity.Confidence != nil {
		// ActivitySegment.init 把置信度夹到 0…1。
		confidence = math.Min(1, math.Max(0, *activity.Confidence))
	}
	if !hasProvider {
		provider = activity.Origin
	}
	return timelineSegment{
		id: id, start: activity.Start, end: end, title: activity.Title, summary: activity.Summary,
		category: activity.Category, confidence: confidence, provider: provider,
	}
}

func randomUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return strings.ToUpper(fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]))
}

// noteShelf 对应 MemoryExporter.NoteShelf：取出版式里各条笔记的正文，并记下哪些笔记已经有了位置。
type noteShelf struct {
	bodies  map[string][]byte
	order   []string
	digests []string
	keys    map[string]string
	placed  map[string]bool
}

func newNoteShelf(notes []store.NoteRecord, keys map[string]string) *noteShelf {
	shelf := &noteShelf{bodies: map[string][]byte{}, keys: keys, placed: map[string]bool{}}
	sorted := append([]store.NoteRecord(nil), notes...)
	sort.SliceStable(sorted, func(i, j int) bool {
		if sorted[i].Position != sorted[j].Position {
			return sorted[i].Position < sorted[j].Position
		}
		return sorted[i].ID < sorted[j].ID
	})
	for _, note := range sorted {
		shelf.bodies[note.ID] = []byte(note.Body)
		shelf.order = append(shelf.order, note.ID)
		if note.IsDayDigest() {
			shelf.digests = append(shelf.digests, note.ID)
		}
	}
	return shelf
}

// takeDigest：还没有位置的日终摘要——版式里没有记下它时，按来源认出它。
func (s *noteShelf) takeDigest() ([]byte, bool) {
	for _, id := range s.digests {
		if !s.placed[id] {
			s.placed[id] = true
			return s.bodies[id], true
		}
	}
	return nil, false
}

func (s *noteShelf) take(key string) ([]byte, bool) {
	id, ok := s.keys[key]
	if !ok {
		return nil, false
	}
	body, ok := s.bodies[id]
	if !ok || s.placed[id] {
		return nil, false
	}
	s.placed[id] = true
	return body, true
}

// loose：版式里没有位置的笔记（导入之后新增的），按范围内的先后。
func (s *noteShelf) loose() [][]byte {
	var out [][]byte
	for _, id := range s.order {
		if !s.placed[id] {
			out = append(out, s.bodies[id])
		}
	}
	return out
}

// startParagraph 对应 MemoryExporter.startParagraph：在已有内容之后另起一段——前面不是以换行结束时先补上，再空一行。
func startParagraph(out *bytes.Buffer) {
	if out.Len() == 0 {
		return
	}
	if !endsWithNewline(out.Bytes()) {
		out.WriteByte('\n')
	}
	out.WriteByte('\n')
}

func appendLoose(shelf *noteShelf, out *bytes.Buffer) {
	for _, body := range shelf.loose() {
		startParagraph(out)
		out.Write(body)
	}
}

// blockData 对应 MemoryExporter.blockData：开始标记、正文、结束标记。
func (e *Exporter) blockData(name string, body []byte, trailingNewline bool) []byte {
	b := block(name, e.language)
	var out bytes.Buffer
	out.WriteString(b.beginMarker() + "\n")
	out.Write(body)
	if len(body) > 0 && !endsWithNewline(body) {
		out.WriteByte('\n')
	}
	out.WriteString(b.endMarker())
	if trailingNewline {
		out.WriteByte('\n')
	}
	return out.Bytes()
}

// decodeUTF8 对应 String(decoding:as: UTF8.self)：不合法的字节换成 U+FFFD。
func decodeUTF8(data []byte) string { return strings.ToValidUTF8(string(data), "�") }

// MARK: 分区文件

func hasShownMemory(memories []store.MemoryRecord) bool {
	for _, memory := range memories {
		if memory.Status == store.MemoryActive || isImportedHistory(memory) {
			return true
		}
	}
	return false
}

// renderCategory 对应 MemoryExporter.renderCategory。
func (e *Exporter) renderCategory(
	category string, layout *fileLayout, keys map[string]string, memories []store.MemoryRecord, notes []store.NoteRecord,
) (data []byte, suppressed bool, err error) {
	shelf := newNoteShelf(notes, keys)
	var out bytes.Buffer
	if layout == nil {
		// 没有导入过的分区：与旧的写入代码新建的文件相同（一级标题 + 区块小节 + 区块）。
		body := e.memoryBody(category, nil, keys, memories, shelf)
		text, err := block(memoryBlockName, e.language).splice(
			trimFunc(decodeUTF8(body), isNewlineSet), nil, categoryTitle(category, e.language), blockHeading(memoryBlockName, e.language))
		if err != nil {
			return nil, false, err
		}
		out.WriteString(text)
		appendLoose(shelf, &out)
		return out.Bytes(), false, nil
	}
	hasBlock := false
	for _, part := range layout.parts {
		switch part.kind {
		case partScaffold:
			out.Write(part.scaffold)
		case partNote:
			if body, ok := shelf.take(part.noteKey); ok {
				out.Write(body)
			}
		case partMemory:
			hasBlock = true
			body := e.memoryBody(category, &part.memory, keys, memories, shelf)
			out.Write(e.blockData(memoryBlockName, body, part.memory.endsWithNewline))
		}
	}
	if !hasBlock && hasShownMemory(memories) {
		// 原文件没有系统区块，导入之后有了记忆：在文末加上区块小节。
		body := e.memoryBody(category, nil, keys, memories, shelf)
		suppressed = !e.appendSection(memoryBlockName, body, &out, categoryFile(category))
	}
	appendLoose(shelf, &out)
	return out.Bytes(), suppressed, nil
}

// appendSection 对应 MemoryExporter.appendSection：在文末加上一个带小节标题的系统区块。
// 加之前先确认：加上之后，原有的每一段仍然被读成原来的样子，新区块也确实被读成区块。
// 用户内容里有这个区块的标记（比如只剩一条开始标记）或没有合上的代码块时不成立——那样就不加，返回 false。
func (e *Exporter) appendSection(name string, body []byte, out *bytes.Buffer, kind fileKind) bool {
	var candidate bytes.Buffer
	candidate.Write(out.Bytes())
	startParagraph(&candidate)
	candidate.WriteString(blockHeading(name, e.language) + "\n\n")
	candidate.Write(e.blockData(name, body, true))

	before := parseShape(out.Bytes(), kind)
	after := parseShape(candidate.Bytes(), kind)
	expected := append([][]byte(nil), before.users...)
	// 原来的最后一段没有以换行结束时，另起一段给它补了一个。
	if n := len(expected); n > 0 && len(after.users) > 0 && !endsWithNewline(expected[n-1]) {
		padded := append(append([]byte(nil), expected[n-1]...), '\n')
		if bytes.Equal(after.users[len(after.users)-1], padded) {
			expected[n-1] = padded
		}
	}
	if len(after.kinds) != len(before.kinds)+1 || after.kinds[len(after.kinds)-1] != name {
		return false
	}
	for i, kind := range before.kinds {
		if after.kinds[i] != kind {
			return false
		}
	}
	if len(after.users) != len(expected) {
		return false
	}
	for i := range expected {
		if !bytes.Equal(after.users[i], expected[i]) {
			return false
		}
	}
	out.Reset()
	out.Write(candidate.Bytes())
	return true
}

// memoryGroup 是要写出的一组记忆：没有小节的条目、一个小节、或导入带来的变更记录。
type memoryGroup struct {
	key     sectionKey
	records []store.MemoryRecord
}

// memoryBody 对应 MemoryExporter.memoryBody：记忆区块的正文——没有小节的条目在前，然后按小节，最后是导入带来的变更记录。
// 每行以换行结束。区块里原有的用户内容按版式放回它原来跟着的那一行之后；那一行已经不在时放到区块末尾。
func (e *Exporter) memoryBody(
	category string, layout *memoryBlockLayout, keys map[string]string, memories []store.MemoryRecord, shelf *noteShelf,
) []byte {
	groups := map[sectionKey][]store.MemoryRecord{}
	names := map[sectionKey]*string{}
	var appearance []sectionKey
	var history []store.MemoryRecord
	for _, memory := range memories {
		if isImportedHistory(memory) {
			history = append(history, memory)
		}
		if memory.Status != store.MemoryActive {
			continue
		}
		key := newSectionKey(memory.Section, category)
		if _, seen := groups[key]; !seen {
			appearance = append(appearance, key)
			names[key] = memory.Section
		}
		groups[key] = append(groups[key], memory)
	}

	// 小节顺序：导入时文件里的先后 → 推荐小节 → 其余（按出现的先后）。
	var order []sectionKey
	inOrder := map[sectionKey]bool{}
	meta := map[sectionKey]map[string]string{}
	add := func(key sectionKey) {
		if key.kind == sectionNone || key.kind == sectionHistory || inOrder[key] {
			return
		}
		if _, ok := groups[key]; ok {
			order = append(order, key)
			inOrder[key] = true
		}
	}
	if layout != nil {
		for _, section := range layout.sections {
			name := section.name
			key := newSectionKey(&name, category)
			if _, seen := meta[key]; !seen {
				meta[key] = section.meta
			}
			add(key)
		}
	}
	for _, section := range sectionList(category) {
		add(sectionKey{kind: sectionRecommended, value: section.key})
	}
	for _, key := range appearance {
		add(key)
	}

	// 要写出的各组：没有小节的条目在前，然后各个小节，最后是导入带来的变更记录。
	var sequence []memoryGroup
	none := sectionKey{kind: sectionNone}
	if loose, ok := groups[none]; ok {
		sequence = append(sequence, memoryGroup{key: none, records: loose})
	}
	for _, key := range order {
		sequence = append(sequence, memoryGroup{key: key, records: groups[key]})
	}
	if len(history) > 0 {
		sequence = append(sequence, memoryGroup{key: sectionKey{kind: sectionHistory}, records: history})
	}

	// 区块里原有的用户内容各归其位：每一组有"标题之后、每一条之后"这些位置。
	// 同一组里的各段保持导入时的先后（后面的段不会排到前面的段之前）。
	slots := make([][][][]byte, len(sequence))
	for i, group := range sequence {
		slots[i] = make([][][]byte, len(group.records)+1)
	}
	floor := make([]int, len(sequence))
	var atStart, atEnd [][]byte
	// place：group < 0 或 slot 给不出位置时放到区块末尾。
	place := func(body []byte, group int, slot func(count int) int) {
		wanted := -1
		if group >= 0 {
			wanted = slot(len(sequence[group].records))
		}
		if wanted < 0 {
			atEnd = append(atEnd, body)
			return
		}
		position := max(wanted, floor[group])
		floor[group] = position
		slots[group][position] = append(slots[group][position], body)
	}
	indexOf := func(key sectionKey) int {
		for i, group := range sequence {
			if group.key == key {
				return i
			}
		}
		return -1
	}
	first := func(int) int { return 0 }
	if layout != nil {
		for _, foreign := range layout.foreign {
			body, ok := shelf.take(foreign.noteKey)
			if !ok {
				continue
			}
			switch foreign.anchor.kind {
			case anchorStart:
				if group := indexOf(none); group >= 0 {
					place(body, group, first)
				} else {
					atStart = append(atStart, body)
				}
			case anchorSection:
				place(body, indexOf(newSectionKey(foreign.anchor.name, category)), first)
			case anchorSectionEnd:
				place(body, indexOf(newSectionKey(foreign.anchor.name, category)), func(count int) int { return count })
			case anchorItem:
				id, known := keys[*foreign.anchor.name]
				group, item := -1, -1
				if known {
					for g := range sequence {
						for i, record := range sequence[g].records {
							if record.ID == id {
								group, item = g, i
								break
							}
						}
						if group >= 0 {
							break
						}
					}
				}
				place(body, group, func(int) int { return item + 1 })
			case anchorActivity:
				atEnd = append(atEnd, body)
			}
		}
	}

	var out bytes.Buffer
	wroteSystemLine := false
	appendFragments := func(fragments [][]byte) {
		for _, fragment := range fragments {
			out.Write(fragment)
			if !endsWithNewline(fragment) {
				out.WriteByte('\n')
			}
		}
	}
	appendFragments(atStart)
	for g, group := range sequence {
		title := group.key.title(names[group.key], category, e.language)
		items := make([]memoryItem, 0, len(group.records))
		for _, memory := range group.records {
			attributes := make(map[string]string, len(memory.Attributes)+1)
			for key, value := range memory.Attributes {
				attributes[key] = value
			}
			attributes[identifierKey] = memory.ID
			// 条目占一行：换行会破坏区块结构（导入的条目里不会有，之后写入的可能有）。
			text := strings.Join(splitCharacters(memory.Text, isNewlineSet), " ")
			items = append(items, memoryItem{text: text, sources: memory.SourceDays, section: title, attributes: attributes})
		}
		// 小节标题与条目行的写法与旧的渲染代码相同。
		lines := splitSwiftLines(renderItems(items, title, meta[group.key]))
		if title != nil {
			// 小节之间空一行。
			if wroteSystemLine {
				out.WriteByte('\n')
			}
			out.WriteString(lines[0] + "\n")
			lines = lines[1:]
			wroteSystemLine = true
		}
		appendFragments(slots[g][0])
		for offset, line := range lines {
			if offset >= len(group.records) {
				break
			}
			out.WriteString(line + "\n")
			wroteSystemLine = true
			appendFragments(slots[g][offset+1])
		}
	}
	appendFragments(atEnd)
	return out.Bytes()
}

// MARK: daily

// renderDaily 对应 MemoryExporter.renderDaily。
func (e *Exporter) renderDaily(
	day string, layout *fileLayout, keys map[string]string, segments []timelineSegment, notes []store.NoteRecord,
) (data []byte, suppressed bool, err error) {
	shelf := newNoteShelf(notes, keys)
	var out bytes.Buffer
	if layout == nil {
		// 没有导入过的日期：与旧的写入代码新建的 daily 文件相同（有日终摘要时摘要在前）。
		var existing *string
		if digest, ok := shelf.takeDigest(); ok {
			text, err := block(digestBlockName, e.language).splice(
				trimFunc(decodeUTF8(digest), isNewlineSet), nil, day, blockHeading(digestBlockName, e.language))
			if err != nil {
				return nil, false, err
			}
			existing = &text
		}
		body := e.timelineBody(nil, segments, shelf)
		text, err := block(timelineBlockName, e.language).splice(
			trimFunc(decodeUTF8(body), isNewlineSet), existing, day, blockHeading(timelineBlockName, e.language))
		if err != nil {
			return nil, false, err
		}
		out.WriteString(text)
		appendLoose(shelf, &out)
		return out.Bytes(), false, nil
	}
	hasTimeline := false
	for _, part := range layout.parts {
		switch part.kind {
		case partScaffold:
			out.Write(part.scaffold)
		case partNote:
			if body, ok := shelf.take(part.noteKey); ok {
				out.Write(body)
			}
		case partDigest:
			var body []byte
			found := false
			if part.hasNoteKey {
				body, found = shelf.take(part.noteKey)
			}
			if !found {
				body, _ = shelf.takeDigest()
			}
			out.Write(e.blockData(digestBlockName, body, part.endsWithNewline))
		case partTimeline:
			hasTimeline = true
			body := e.timelineBody(&part.timeline, segments, shelf)
			out.Write(e.blockData(timelineBlockName, body, part.timeline.endsWithNewline))
		}
	}
	if !hasTimeline && len(segments) > 0 {
		body := e.timelineBody(nil, segments, shelf)
		suppressed = !e.appendSection(timelineBlockName, body, &out, dailyFile(day))
	}
	if digest, ok := shelf.takeDigest(); ok {
		// 原文件里没有摘要区块、导入之后才有的日终摘要：在文末加上摘要小节；加不了时正文照样写出，只是不带区块标记。
		if !e.appendSection(digestBlockName, digest, &out, dailyFile(day)) {
			suppressed = true
			startParagraph(&out)
			out.Write(digest)
		}
	}
	appendLoose(shelf, &out)
	return out.Bytes(), suppressed, nil
}

// segmentReference 对应 MemoryExporter.segmentReference。
var segmentReference = regexp.MustCompile(`seg:([0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})`)

// mentionedActivities 对应 MemoryExporter.mentionedActivities：一段用户内容里提到的活动标识（大写）。
func mentionedActivities(body []byte) []string {
	var out []string
	for _, match := range segmentReference.FindAllStringSubmatch(decodeUTF8(body), -1) {
		out = append(out, strings.ToUpper(match[1]))
	}
	return out
}

// timelineBody 对应 MemoryExporter.timelineBody：时间线区块的正文，每个活动一条，按开始时间排序。
// 区块里原有的用户内容放回它原来跟着的那个活动之后，各段之间保持导入时的先后。
func (e *Exporter) timelineBody(layout *timelineBlockLayout, segments []timelineSegment, shelf *noteShelf) []byte {
	slots := make([][][]byte, len(segments)+1)
	floor := 0
	var atEnd [][]byte
	indexOf := func(id string) int {
		for i, segment := range segments {
			if segment.id == id {
				return i
			}
		}
		return -1
	}
	if layout != nil {
		for _, foreign := range layout.foreign {
			body, ok := shelf.take(foreign.noteKey)
			if !ok {
				continue
			}
			wanted := -1
			switch foreign.anchor.kind {
			case anchorStart:
				wanted = 0
			case anchorActivity:
				// Swift 按字符串比较 uuidString 与版式里记下的标识（不转大小写）。
				if index := indexOf(*foreign.anchor.name); index >= 0 {
					wanted = index + 1
				}
			}
			if wanted < 0 {
				atEnd = append(atEnd, body)
				continue
			}
			// 片段里提到某个活动的标识时，放在那个活动之后：读回来时同一个标识先出现的才算条目。
			for _, id := range mentionedActivities(body) {
				if index := indexOf(id); index >= 0 {
					wanted = max(wanted, index+1)
				}
			}
			floor = max(floor, wanted)
			slots[floor] = append(slots[floor], body)
		}
	}
	var out bytes.Buffer
	afterEntry := false
	appendFragments := func(fragments [][]byte) {
		for _, fragment := range fragments {
			// 时间线里，条目行之后缩进的行会被读成它的摘要。紧跟在条目后面、以缩进开头的用户内容前面空一行。
			if afterEntry && bytes.HasPrefix(fragment, []byte("  ")) {
				out.WriteByte('\n')
			}
			out.Write(fragment)
			if !endsWithNewline(fragment) {
				out.WriteByte('\n')
			}
			afterEntry = false
		}
	}
	appendFragments(slots[0])
	for offset, segment := range segments {
		out.WriteString(renderTimelineLine(segment, e.location, e.language) + "\n")
		afterEntry = true
		appendFragments(slots[offset+1])
	}
	appendFragments(atEnd)
	return out.Bytes()
}
