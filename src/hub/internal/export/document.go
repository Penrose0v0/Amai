package export

import (
	"bytes"
	"strings"
	"unicode/utf8"
)

// 把一个分区文件或 daily 文件切成段：系统骨架、用户内容、系统区块。导出在文末加一个系统区块之前用它核对
// "加上之后，原有的每一段仍然被读成原来的样子，新区块也确实被读成区块"（MemoryExporter.appendSection）。
//
// 对应 AmaiMemoryMigration/MemoryMigrationDocument.swift 的 MigrationDocument.parse。Swift 的那份解析同时服务导入
// （要逐条认出系统条目），Host 不导入，这里只移植导出用得到的部分：各段的种类与用户内容的字节。
// 区块内部只解析到"这是不是一个区块"为止——记忆区块里的小节标题读不出来、或同名小节的元数据不一致时，
// 整个区块不按区块处理（与 Swift 的 parseMemory 返回 nil 相同）；条目行本身是否规范不影响段的划分。

// documentShape 是一个文件的段的划分：依次出现的用户内容与系统区块（骨架不计）。
type documentShape struct {
	// kinds：每一段的种类，"user" 或区块名。
	kinds []string
	// users：各段用户内容的字节，按出现的先后。
	users [][]byte
}

type rawLine struct {
	// start：行首在文件里的偏移；contentEnd："\n" 的位置或文件结尾；end：下一行的行首。
	start, contentEnd, end int
	// text：去掉行尾的空格、制表符与回车之后的文字；valid 为 false 表示不是合法 UTF-8。
	text  string
	valid bool
}

func (l rawLine) isBlank() bool { return l.valid && l.text == "" }

type shapeParser struct {
	data  []byte
	kind  fileKind
	lines []rawLine
	shape documentShape
}

// parseShape 对应 MigrationDocument.parse(_:kind:timeZone:) 的段划分。
func parseShape(data []byte, kind fileKind) documentShape {
	parser := shapeParser{data: data, kind: kind}
	parser.splitLines()
	parser.run()
	return parser.shape
}

// splitLines 对应 Parser.splitLines。
func (p *shapeParser) splitLines() {
	start := 0
	for start < len(p.data) {
		contentEnd := len(p.data)
		if i := bytes.IndexByte(p.data[start:], '\n'); i >= 0 {
			contentEnd = start + i
		}
		end := min(contentEnd+1, len(p.data))
		trimmed := contentEnd
		if trimmed > start && p.data[trimmed-1] == '\r' {
			trimmed--
		}
		for trimmed > start && (p.data[trimmed-1] == ' ' || p.data[trimmed-1] == '\t' || p.data[trimmed-1] == '\r') {
			trimmed--
		}
		content := p.data[start:trimmed]
		p.lines = append(p.lines, rawLine{start: start, contentEnd: contentEnd, end: end, text: string(content), valid: utf8.Valid(content)})
		start = end
	}
}

// isBeginMarker 对应 Parser.isBeginMarker：开始标记独占一行（注释只在行尾结束）。
func isBeginMarker(text, name string) bool {
	if !swiftHasPrefix(text, "<!-- amai:"+name+":begin") || !swiftHasSuffix(text, "-->") {
		return false
	}
	first := foundationIndex(text, "-->")
	return first >= 0 && first+len("-->") == len(text)
}

// isEndMarker 对应 Parser.isEndMarker。
func isEndMarker(text, name string) bool { return text == "<!-- amai:"+name+":end -->" }

// run 对应 Parser.run。
func (p *shapeParser) run() {
	textStart, index := 0, 0
	fence := ""
	used := map[string]bool{}
	isFirstText := true
	for index < len(p.lines) {
		line := p.lines[index]
		if !line.valid {
			index++
			continue
		}
		// indent：行首的空格"字符"。与组合字符连在一起的空格不是空格字符，到它为止。
		indent := 0
		for indent < len(line.text) && line.text[indent] == ' ' && isGraphemeBoundary(line.text, indent+1) {
			indent++
		}
		unindented := line.text[indent:]
		if fence != "" {
			if indent <= 3 && swiftHasPrefix(unindented, fence) {
				fence = ""
			}
			index++
			continue
		}
		if indent <= 3 {
			opened := false
			for _, marker := range []string{"```", "~~~"} {
				if swiftHasPrefix(unindented, marker) {
					fence, opened = marker, true
					break
				}
			}
			if opened {
				index++
				continue
			}
		}
		name := ""
		for _, candidate := range p.kind.blockNames() {
			if !used[candidate] && isBeginMarker(line.text, candidate) {
				name = candidate
				break
			}
		}
		if name != "" {
			endIndex := -1
			for i := index + 1; i < len(p.lines); i++ {
				if p.lines[i].valid && isEndMarker(p.lines[i].text, name) {
					endIndex = i
					break
				}
			}
			if endIndex >= 0 && p.isBlock(name, index, endIndex) {
				p.appendText(textStart, index, isFirstText, name)
				isFirstText = false
				p.shape.kinds = append(p.shape.kinds, name)
				used[name] = true
				index = endIndex + 1
				textStart = endIndex + 1
				continue
			}
		}
		index++
	}
	p.appendText(textStart, len(p.lines), isFirstText, "")
}

func (p *shapeParser) bytesOf(first, last int) []byte {
	if first >= last {
		return []byte{}
	}
	return p.data[p.lines[first].start:p.lines[last-1].end]
}

// appendText 对应 Parser.appendText：区块之外的一段。开头的系统标题、结尾的区块小节标题、以及这一段首尾的空行是骨架；
// 从第一个非空行到最后一个非空行是用户内容。nextBlock 为空表示后面没有区块。
func (p *shapeParser) appendText(first, last int, isFirst bool, nextBlock string) {
	if first >= last {
		return
	}
	head := first
	if isFirst && p.lines[first].valid && swiftHasPrefix(p.lines[first].text, "# ") && p.isGeneratedTitle(p.lines[first].text[2:]) {
		head = first + 1
	}
	tail := last
	if nextBlock != "" {
		for i := last - 1; i >= head; i-- {
			if !p.lines[i].isBlank() {
				if p.lines[i].valid && isBlockHeading(nextBlock, p.lines[i].text) {
					tail = i
				}
				break
			}
		}
	}
	firstContent, lastContent := -1, -1
	for i := head; i < tail; i++ {
		if !p.lines[i].isBlank() {
			if firstContent < 0 {
				firstContent = i
			}
			lastContent = i
		}
	}
	if firstContent < 0 {
		return
	}
	p.shape.kinds = append(p.shape.kinds, "user")
	p.shape.users = append(p.shape.users, p.bytesOf(firstContent, lastContent+1))
}

func (p *shapeParser) isGeneratedTitle(title string) bool {
	if p.kind.daily {
		return swiftEqual(title, p.kind.name)
	}
	return isGeneratedTitle(title, p.kind.name)
}

// isBlock 对应 Parser.parseBlock 是否返回了一个区块。摘要与时间线总是；记忆区块要求每个小节标题都读得出来，
// 且同名小节的元数据一致（Parser.parseMemory）。
func (p *shapeParser) isBlock(name string, begin, end int) bool {
	if name != memoryBlockName {
		return true
	}
	sectionMeta := map[string]map[string]string{}
	for index := begin + 1; index < end; index++ {
		line := p.lines[index]
		if !line.valid {
			continue
		}
		trimmed := trimFunc(line.text, isWhitespaceSet)
		if !swiftHasPrefix(trimmed, "### ") {
			continue
		}
		header, ok := parseSectionHeader(trimmed)
		if !ok {
			return false
		}
		if known, seen := sectionMeta[header.name]; seen && !sameStringMap(known, header.meta) {
			return false
		}
		sectionMeta[header.name] = header.meta
	}
	return true
}

// endsWithNewline 对应 MemoryExporter.endsWithNewline：data 以换行结束。
func endsWithNewline(data []byte) bool { return len(data) > 0 && data[len(data)-1] == '\n' }

// joinKinds 只用于测试与诊断：段的种类，用逗号连接。
func (s documentShape) joinKinds() string { return strings.Join(s.kinds, ",") }
