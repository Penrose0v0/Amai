package export

import (
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 条目行、小节标题与时间线条目的渲染，以及导出用得到的那一点解析。
// 对应 AmaiMemory/MemoryItems.swift（render / line / tags / sections / splitHeader / parseTags）与
// AmaiMemory/TimelineBlock.swift（includes / isLowConfidence / line / sanitize）。

// MARK: 记忆条目

// memoryItem 对应 MemoryItem：系统记忆的一条条目。
type memoryItem struct {
	text       string
	sources    []string
	section    *string
	attributes map[string]string
}

// identifierKey 对应 MigrationText.identifierKey：导出时写进条目注释的记忆标识。
const identifierKey = "id"

// legacyKindKey 对应 MemoryItems.legacyKindKey：早期版本记录依据类型的字段名，不再写出。
const legacyKindKey = "kind"

// isTagKey 对应 MemoryItems.isKey：非空，只有 ASCII 小写字母与下划线。
func isTagKey(key string) bool {
	if key == "" {
		return false
	}
	for i := 0; i < len(key); i++ {
		if c := key[i]; !(c >= 'a' && c <= 'z') && c != '_' {
			return false
		}
	}
	return true
}

// encodeTagValue 对应 MemoryItems.encode：值中的空白、% 与注释符号做百分号编码。逐"字符"判断：
// 与组合字符连在一起的空格、"\r\n" 都不是这里列出的字符，原样写出。
func encodeTagValue(value string) string {
	var out strings.Builder
	for _, character := range graphemes(value) {
		switch character {
		case "%":
			out.WriteString("%25")
		case " ":
			out.WriteString("%20")
		case "\n":
			out.WriteString("%0A")
		case ">":
			out.WriteString("%3E")
		case "\t":
			out.WriteString("%09")
		default:
			out.WriteString(character)
		}
	}
	return out.String()
}

// renderTags 对应 MemoryItems.tags：`键:值` 列表，按键排序；键不合法或值为空的不写。
func renderTags(fields map[string]string) string {
	keys := make([]string, 0, len(fields))
	for key, value := range fields {
		if isTagKey(key) && value != "" {
			keys = append(keys, key)
		}
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, key := range keys {
		parts = append(parts, key+":"+encodeTagValue(fields[key]))
	}
	return strings.Join(parts, " ")
}

// renderItemLine 对应 MemoryItems.line。
func renderItemLine(item memoryItem) string {
	fields := make(map[string]string, len(item.attributes))
	for key, value := range item.attributes {
		if key != "src" && key != legacyKindKey {
			fields[key] = value
		}
	}
	var parts []string
	if len(item.sources) > 0 {
		parts = append(parts, "src:"+strings.Join(item.sources, ","))
	}
	if rest := renderTags(fields); rest != "" {
		parts = append(parts, rest)
	}
	if len(parts) == 0 {
		return "- " + item.text
	}
	return "- " + item.text + " <!-- " + strings.Join(parts, " ") + " -->"
}

// renderSectionHeader 对应 MemoryItems.render 里的 header。
func renderSectionHeader(name string, meta map[string]string) string {
	if tags := renderTags(meta); tags != "" {
		return "### " + name + " <!-- " + tags + " -->"
	}
	return "### " + name
}

// renderItems 对应导出对 MemoryItems.render 的两种用法：
//   - section 不为 nil：MemoryItems.render(items, sections: [section], sectionMeta: [section: meta])——一个小节标题加它的条目；
//   - section 为 nil：MemoryItems.render(items)——不属于任何小节的条目，没有标题。
//
// items 为空时两种用法都得到空字符串。
func renderItems(items []memoryItem, section *string, meta map[string]string) string {
	if len(items) == 0 {
		return ""
	}
	lines := make([]string, 0, len(items)+1)
	if section != nil {
		lines = append(lines, renderSectionHeader(*section, meta))
	}
	for _, item := range items {
		lines = append(lines, renderItemLine(item))
	}
	return strings.Join(lines, "\n")
}

// icuSpace 是 NSRegularExpression（ICU）的 \s：[\t\n\f\r\p{Z}]。Go 的 \s 只有 ASCII。
const icuSpace = `[\t\n\f\r\p{Z}]`

// tagPattern 对应 MemoryItems.tagRegex：`<!--\s*([a-z_]+:[^>]*?)\s*-->\s*$`。
// ICU 的 `$`（非多行）在输入末尾、以及末尾的一个行结束符之前匹配。
var tagPattern = regexp.MustCompile(
	`<!--` + icuSpace + `*([a-z_]+:[^>]*?)` + icuSpace + `*-->` + icuSpace + `*(?:\r\n|[\n\r\x{85}\x{2028}\x{2029}])?\z`)

// parsedHeader 是一个小节标题行解析的结果。
type parsedHeader struct {
	name string
	meta map[string]string
}

// parseTagPairs 对应 MigrationText.tagPairs：注释里的 `键:值`。有不是 `键:值` 的内容、键重复、或值为空时 ok 为 false
// （这样的注释重新写出时会丢东西）。
func parseTagPairs(inner string) (fields map[string]string, ok bool) {
	fields = map[string]string{}
	for _, token := range splitCharacters(inner, isCharacterWhitespace) {
		colon := strings.IndexByte(token, ':')
		if colon < 0 {
			return nil, false
		}
		key, raw := token[:colon], token[colon+1:]
		if _, seen := fields[key]; !isTagKey(key) || seen {
			return nil, false
		}
		if raw == "" && key != "src" {
			return nil, false
		}
		value, decodable := removingPercentEncoding(raw)
		if !decodable {
			value = raw
		}
		fields[key] = value
	}
	return fields, true
}

// isPlainText 对应 MigrationText.isPlain：条目文字与小节名里不能有注释符号与 NUL。
func isPlainText(text string) bool {
	return foundationIndex(text, "<!--") < 0 && foundationIndex(text, "-->") < 0 && !strings.ContainsRune(text, 0)
}

// parseSectionHeader 对应 MigrationText.sectionHeader：小节标题行（已去掉首尾空白，以 "### " 开头）。
// 读不出来（注释里夹了别的文字、名字为空、名字里有注释符号）时 ok 为 false。
//
// Swift 里它先调用 MemoryItems.sections（宽松解析）再用 tagPairs（严格解析）核对两者一致；严格解析成功时两者的
// 字段必然相同，所以这里只做严格解析。
func parseSectionHeader(line string) (header parsedHeader, ok bool) {
	text := line[len("### "):]
	name, meta := trimFunc(text, isWhitespaceSet), map[string]string{}
	if match := tagPattern.FindStringSubmatchIndex(text); match != nil {
		fields, valid := parseTagPairs(text[match[2]:match[3]])
		if !valid {
			return parsedHeader{}, false
		}
		name, meta = trimFunc(text[:match[0]]+text[match[1]:], isWhitespaceSet), fields
	}
	if name == "" || !isPlainText(name) {
		return parsedHeader{}, false
	}
	return parsedHeader{name: name, meta: meta}, true
}

// sameStringMap 对应 MigrationText.identical([String: String], [String: String])：逐字节相同。
func sameStringMap(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for key, value := range a {
		if other, ok := b[key]; !ok || other != value {
			return false
		}
	}
	return true
}

// MARK: 时间线

// timelineSegment 是时间线渲染要的活动片段。对应 MemoryExporter.segment 构造的 ActivitySegment 里用得到的字段。
type timelineSegment struct {
	// id：大写的 UUID（UUID.uuidString）。
	id         string
	start      time.Time
	end        time.Time
	title      string
	summary    string
	category   string
	confidence float64
	provider   string
}

// lowConfidenceThreshold 对应 TimelineBlock.lowConfidenceThreshold。
const lowConfidenceThreshold = 0.5

// lowConfidenceTag 对应 TimelineBlock.lowConfidenceTag。
func lowConfidenceTag(language Language) string {
	return language.pick("〔低置信〕", "[low confidence] ", "〔低信頼度〕")
}

// includesSegment 对应 TimelineBlock.includes：空闲与隐私跳过的片段不写。
func includesSegment(segment timelineSegment) bool {
	if segment.category == "idle" {
		return false
	}
	return segment.provider != "rule:idle" && segment.provider != "rule:privacy"
}

// isLowConfidence 对应 TimelineBlock.isLowConfidence。
func isLowConfidence(segment timelineSegment) bool {
	return segment.confidence < lowConfidenceThreshold || swiftHasPrefix(segment.provider, "fallback")
}

// sanitizeTimelineText 对应 TimelineBlock.sanitize：标题与摘要里的换行、HTML 注释符号会破坏区块结构，写入前去掉；
// 再做一次凭据脱敏兜底。
func sanitizeTimelineText(text string) string {
	flattened := foundationReplaceAll(text, "\r", " ")
	flattened = foundationReplaceAll(flattened, "\n", " ")
	flattened = foundationReplaceAll(flattened, "<!--", "")
	flattened = foundationReplaceAll(flattened, "-->", "")
	redacted, _ := textrules.Redact(trimFunc(flattened, isWhitespaceSet))
	return redacted
}

func clock(t time.Time, location *time.Location) string {
	local := t.In(location)
	return fmt.Sprintf("%02d:%02d", local.Hour(), local.Minute())
}

// renderTimelineLine 对应 TimelineBlock.line(for:timeZone:language:)。
func renderTimelineLine(segment timelineSegment, location *time.Location, language Language) string {
	tag := ""
	if isLowConfidence(segment) {
		tag = lowConfidenceTag(language)
	}
	text := fmt.Sprintf("- %s–%s %s%s <!-- seg:%s conf:%.2f src:%s -->",
		clock(segment.start, location), clock(segment.end, location), tag, sanitizeTimelineText(segment.title),
		segment.id, segment.confidence, segment.provider)
	if summary := sanitizeTimelineText(segment.summary); summary != "" {
		text += "\n  " + summary
	}
	return text
}
