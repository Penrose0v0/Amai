package claudecode

import (
	"crypto/rand"
	"encoding/hex"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/rivo/uniseg"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// `--output-format stream-json` 的解析。对应 ClaudeCodeExecutor.StreamParser（ClaudeCodeExecutor.swift:229-385）。
//
// 同一条 assistant 消息可能分成几行（每个内容块一行），按消息 id 合并；用量取这条消息最后报告的值。
// Anthropic 的 input_tokens 不含缓存部分：输入合计 = input + cache_creation + cache_read。
//
// 诊断事件只有结构（事件种类、工具名、子类型、状态码）。工具出错时，错误文字里只有白名单里的词
// （工具的参数名与校验类别，见 diagnosticWords）可以进时间线，其余一律不记。

type streamEventKind int

const (
	// 开始了一条新的 assistant 消息（算一步）。
	eventNewMessage streamEventKind = iota
	// 模型说的一段文字（内容，只用作运行结果里的 summary）。
	eventText
	// 收到了 result 行。
	eventResult
	// CLI 还在等某个工具的结果（每隔一段时间报告一次）。不进时间线，免得淹没其他事件。
	eventToolProgress
	// 只用于诊断的结构信息。
	eventTrace
)

type streamEvent struct {
	kind   streamEventKind
	text   string // eventText
	trace  string // eventTrace：事件名
	detail string // eventTrace
}

// streamParser 不是并发安全的：只由读取输出的那个 goroutine 使用。
type streamParser struct {
	// 可以进时间线的词（已转成小写）。
	allowedWords map[string]bool

	hasCurrent   bool
	currentID    string
	currentUsage *llm.Usage
	committed    *llm.Usage
	// result 行的 subtype；hasResult 为 false 表示没有收到 result 行或它没有 subtype。
	resultSubtype string
	hasResult     bool
}

func newStreamParser(allowedWords map[string]bool) *streamParser {
	lowered := make(map[string]bool, len(allowedWords))
	for word := range allowedWords {
		lowered[strings.ToLower(word)] = true
	}
	return &streamParser{allowedWords: lowered}
}

func object(v toolloop.Value, key string) (map[string]toolloop.Value, bool) {
	members, ok := v.ObjectValue()
	if !ok {
		return nil, false
	}
	inner, ok := members[key]
	if !ok {
		return nil, false
	}
	return inner.ObjectValue()
}

func stringField(members map[string]toolloop.Value, key string) (string, bool) {
	v, ok := members[key]
	if !ok {
		return "", false
	}
	return v.StringValue()
}

func intField(members map[string]toolloop.Value, key string) (int, bool) {
	v, ok := members[key]
	if !ok {
		return 0, false
	}
	n, ok := v.IntValue()
	return int(n), ok
}

func boolField(members map[string]toolloop.Value, key string) bool {
	v, ok := members[key]
	if !ok {
		return false
	}
	b, ok := v.BoolValue()
	return ok && b
}

// objects 对应 `as? [[String: Any]]`：不是数组、或数组里只要有一个元素不是对象，整个转换失败（返回 nil）。
// 空数组返回非 nil 的空切片。
func objects(v toolloop.Value, present bool) []map[string]toolloop.Value {
	if !present {
		return nil
	}
	items, ok := v.ArrayValue()
	if !ok {
		return nil
	}
	out := make([]map[string]toolloop.Value, 0, len(items))
	for _, item := range items {
		members, ok := item.ObjectValue()
		if !ok {
			return nil
		}
		out = append(out, members)
	}
	return out
}

// consume 处理输出里的一行。不是 JSON 对象、或没有 type 的行被忽略。
func (p *streamParser) consume(line string) []streamEvent {
	value, err := toolloop.ParseJSON(line)
	if err != nil {
		return nil
	}
	root, ok := value.ObjectValue()
	if !ok {
		return nil
	}
	kind, ok := stringField(root, "type")
	if !ok {
		return nil
	}
	switch kind {
	case "assistant":
		message, ok := object(value, "message")
		if !ok {
			return nil
		}
		var events []streamEvent
		id, ok := stringField(message, "id")
		if !ok {
			id = randomID()
		}
		if !p.hasCurrent || id != p.currentID {
			if p.currentUsage != nil {
				p.committed = p.currentUsage
			}
			p.hasCurrent, p.currentID, p.currentUsage = true, id, nil
			events = append(events, streamEvent{kind: eventNewMessage})
		}
		if usage, ok := object(toolloop.Object(message), "usage"); ok {
			u := usageOf(usage)
			p.currentUsage = &u
		}
		var blocks []string
		content, present := message["content"]
		for _, block := range objects(content, present) {
			blockType, ok := stringField(block, "type")
			if !ok {
				blockType = "?"
			}
			if blockType == "text" {
				if text, ok := stringField(block, "text"); ok && text != "" {
					events = append(events, streamEvent{kind: eventText, text: text})
				}
			}
			// 工具名来自目录（mcp__amai__<工具>），不是模型自由输出的内容；其他块只记类型。
			if name, ok := stringField(block, "name"); ok && blockType == "tool_use" {
				blocks = append(blocks, "tool_use:"+diagnosticToolName(name))
			} else {
				blocks = append(blocks, blockType)
			}
		}
		detail := "msg=" + characterSuffix(id, 6) + " " + strings.Join(blocks, ",")
		if stopReason, ok := stringField(message, "stop_reason"); ok {
			detail += " stop=" + stopReason
		}
		return append(events, streamEvent{kind: eventTrace, trace: "stream.assistant", detail: detail})

	case "user":
		// CLI 把工具结果作为 user 消息回传给模型：说明 CLI 收到了内部 MCP 入口的回复。
		var content []map[string]toolloop.Value
		if message, ok := object(value, "message"); ok {
			raw, present := message["content"]
			content = objects(raw, present)
		}
		results, failed := 0, []map[string]toolloop.Value(nil)
		for _, block := range content {
			if blockType, _ := stringField(block, "type"); blockType != "tool_result" {
				continue
			}
			results++
			if boolField(block, "is_error") {
				failed = append(failed, block)
			}
		}
		detail := "tool_results=" + strconv.Itoa(results) + " errors=" + strconv.Itoa(len(failed))
		// 出错的原因（多半是 CLI 自己按 schema 拒绝了参数，调用没有到达 Amai）：只取白名单里的词。
		var words []string
		for _, block := range failed {
			words = append(words, allowedWordsIn(contentText(block), p.allowedWords)...)
		}
		if len(words) > 0 {
			detail += " reason=" + strings.Join(words, ",")
		}
		// 错误文字的形状：白名单里的词原样，其余的词、数字、文字都换成占位符，只留标点与结构。
		if len(failed) > 0 {
			detail += " shape=" + shapeOf(contentText(failed[0]), p.allowedWords)
		}
		return []streamEvent{{kind: eventTrace, trace: "stream.user", detail: detail}}

	case "system":
		subtype, ok := stringField(root, "subtype")
		if !ok {
			subtype = "?"
		}
		parts := []string{"subtype=" + subtype}
		// api_retry：CLI 正在重试 API 请求（过载、限流、鉴权、网络）。只记次数、状态码与错误类别。
		for _, key := range []string{"attempt", "max_retries", "retry_delay_ms", "error_status"} {
			if n, ok := intField(root, key); ok {
				parts = append(parts, key+"="+strconv.Itoa(n))
			}
		}
		if text, ok := stringField(root, "error"); ok && uniseg.GraphemeClusterCount(text) <= 48 {
			parts = append(parts, "error="+text)
		}
		if subtype == "init" {
			raw, present := root["mcp_servers"]
			// objects 在转换失败时返回 nil（空数组得到的是空切片，照样记下 `mcp=`）。
			if servers := objects(raw, present); servers != nil {
				names := make([]string, len(servers))
				for i, server := range servers {
					name, ok := stringField(server, "name")
					if !ok {
						name = "?"
					}
					status, ok := stringField(server, "status")
					if !ok {
						status = "?"
					}
					names[i] = name + ":" + status
				}
				parts = append(parts, "mcp="+strings.Join(names, ","))
			}
		}
		return []streamEvent{{kind: eventTrace, trace: "stream.system", detail: strings.Join(parts, " ")}}

	case "result":
		p.resultSubtype, p.hasResult = stringField(root, "subtype")
		subtype := "?"
		if p.hasResult {
			subtype = p.resultSubtype
		}
		detail := "subtype=" + subtype + " is_error=" + strconv.FormatBool(boolField(root, "is_error"))
		if turns, ok := intField(root, "num_turns"); ok {
			detail += " turns=" + strconv.Itoa(turns)
		}
		return []streamEvent{{kind: eventResult}, {kind: eventTrace, trace: "stream.result", detail: detail}}

	case "tool_progress":
		return []streamEvent{{kind: eventToolProgress}}

	default:
		return []streamEvent{{kind: eventTrace, trace: "stream.other", detail: characterPrefix(kind, 32)}}
	}
}

// takeCommittedUsage 取走上一条已经结束的消息的用量（没有时为 nil）。
func (p *streamParser) takeCommittedUsage() *llm.Usage {
	usage := p.committed
	p.committed = nil
	return usage
}

// takeFinalUsage 取走最后一条消息的用量。
func (p *streamParser) takeFinalUsage() *llm.Usage {
	usage := p.currentUsage
	p.currentUsage = nil
	return usage
}

func usageOf(members map[string]toolloop.Value) llm.Usage {
	input, _ := intField(members, "input_tokens")
	creation, _ := intField(members, "cache_creation_input_tokens")
	read, _ := intField(members, "cache_read_input_tokens")
	output, _ := intField(members, "output_tokens")
	return llm.Usage{InputTokens: input + creation + read, OutputTokens: output, CachedInputTokens: read}
}

// contentText：tool_result 的 content 可以是字符串，也可以是内容块的数组（取各块的 text，用空格连接）。
func contentText(block map[string]toolloop.Value) string {
	raw, present := block["content"]
	if !present {
		return ""
	}
	if text, ok := raw.StringValue(); ok {
		return text
	}
	var texts []string
	for _, item := range objects(raw, true) {
		if text, ok := stringField(item, "text"); ok {
			texts = append(texts, text)
		}
	}
	return strings.Join(texts, " ")
}

// 下面几个函数按字形簇处理文字，对应 Swift 按 Character 的写法。只用于诊断，用 uniseg 的切分即可
// （没有 agent 包里为了逐字节一致补上的 GB9c；差别只会出现在印度系文字的合字上，影响的是占位符的个数）。

func isASCIICluster(cluster string) bool {
	return len(cluster) == 1 || cluster == "\r\n"
}

func isASCIILetterCluster(cluster string) bool {
	if len(cluster) != 1 {
		return false
	}
	c := cluster[0]
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// allowedWordsIn 按出现顺序取出白名单里的词（不分大小写，记成小写；去重，最多 16 个）。allowed 的键是小写。
func allowedWordsIn(text string, allowed map[string]bool) []string {
	var seen []string
	var token strings.Builder
	finish := func() bool {
		if token.Len() == 0 {
			return false
		}
		word := strings.ToLower(token.String())
		token.Reset()
		if allowed[word] {
			duplicate := false
			for _, existing := range seen {
				if existing == word {
					duplicate = true
					break
				}
			}
			if !duplicate {
				seen = append(seen, word)
			}
		}
		return len(seen) >= 16
	}
	graphemes := uniseg.NewGraphemes(text)
	for graphemes.Next() {
		cluster := graphemes.Str()
		if isASCIILetterCluster(cluster) || cluster == "_" {
			token.WriteString(cluster)
			continue
		}
		if finish() {
			return seen
		}
	}
	finish()
	return seen
}

// shapeOf 是错误文字的形状（前 300 个字符）：白名单里的词原样保留（小写），其他 ASCII 词记为 `w`，数字串记为 `9`，
// 其他文字（中日文等）每串记为 `字`，空白压成一个空格，标点保留。看得出错误的结构，看不出内容。
func shapeOf(text string, allowed map[string]bool) string {
	var out, word strings.Builder
	kind := 0 // 0 无，1 ASCII 词，2 数字，3 其他文字
	flush := func() {
		switch kind {
		case 1:
			if lowered := strings.ToLower(word.String()); allowed[lowered] {
				out.WriteString(lowered)
			} else {
				out.WriteString("w")
			}
		case 2:
			out.WriteString("9")
		case 3:
			out.WriteString("字")
		}
		word.Reset()
		kind = 0
	}
	graphemes := uniseg.NewGraphemes(text)
	for count := 0; count < 300 && graphemes.Next(); count++ {
		cluster := graphemes.Str()
		first, _ := utf8.DecodeRuneInString(cluster)
		ascii := isASCIICluster(cluster)
		var next int
		switch {
		case isASCIILetterCluster(cluster) || cluster == "_":
			next = 1
		case ascii && first >= '0' && first <= '9':
			if kind == 1 {
				next = 1
			} else {
				next = 2
			}
		case !ascii && (unicode.IsLetter(first) || unicode.IsNumber(first)):
			next = 3
		default:
			next = 0
		}
		if next != kind {
			flush()
		}
		if next == 0 {
			if cluster == "\r\n" || unicode.IsSpace(first) {
				if !strings.HasSuffix(out.String(), " ") {
					out.WriteString(" ")
				}
			} else {
				out.WriteString(cluster)
			}
		} else {
			kind = next
			word.WriteString(cluster)
		}
	}
	flush()
	return strings.ReplaceAll(out.String(), "\n", " ")
}

// diagnosticToolName：`mcp__amai__get_overview` → `get_overview`。只保留小写字母、数字与下划线
// （目录里的工具名都是这种形式），其他的记为占位名，免得模型编造的名称带出内容。
func diagnosticToolName(name string) string {
	bare := strings.TrimPrefix(name, "mcp__"+serverName+"__")
	if len(bare) < 1 || len(bare) > 48 {
		return toolloop.UnknownToolName
	}
	for i := 0; i < len(bare); i++ {
		c := bare[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
			return toolloop.UnknownToolName
		}
	}
	return bare
}

// characterSuffix 是最后 n 个字形簇（Swift 的 String.suffix）。
func characterSuffix(s string, n int) string {
	total := uniseg.GraphemeClusterCount(s)
	if total <= n {
		return s
	}
	graphemes := uniseg.NewGraphemes(s)
	for skip := total - n; skip > 0 && graphemes.Next(); skip-- {
	}
	_, to := graphemes.Positions()
	return s[to:]
}

// characterPrefix 是前 n 个字形簇（Swift 的 String.prefix）。
func characterPrefix(s string, n int) string {
	graphemes := uniseg.NewGraphemes(s)
	end := 0
	for ; n > 0 && graphemes.Next(); n-- {
		_, end = graphemes.Positions()
	}
	return s[:end]
}

// randomID 代替 Swift 里的 UUID().uuidString：没有 id 的 assistant 消息各算一条新消息。
func randomID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// 校验错误里常见的类别词。对应 ClaudeCodeExecutor.validationWords。
var validationWords = []string{
	"InputValidationError", "required", "too_big", "too_small", "invalid_type", "invalid_enum_value", "invalid_string",
	"maxItems", "minItems", "maxLength", "minLength", "maximum", "minimum", "enum", "expected", "received",
	"string", "number", "integer", "array", "object", "boolean", "undefined", "null", "unrecognized_keys",
	"missing", "invalid", "unexpected", "type", "format", "length", "items", "long", "short", "exceeds",
	// CLI 解析工具参数失败时的说明（"JSON parse failed"，模型给的参数不是合法的 JSON）。
	"json", "parse", "parsed", "failed", "valid", "you", "sent", "first", "bytes",
}

// diagnosticWords 是可以进时间线的词：校验类别，加上这次运行全部工具的名称与参数名。
// 对应 ClaudeCodeExecutor.diagnosticWords。
func diagnosticWords(catalog toolloop.Catalog) map[string]bool {
	words := make(map[string]bool, len(validationWords))
	for _, word := range validationWords {
		words[word] = true
	}
	for _, tool := range catalog.Tools() {
		words[tool.Name()] = true
		schema, err := toolloop.ParseJSON(tool.ParametersJSON())
		if err != nil {
			continue
		}
		properties, ok := object(schema, "properties")
		if !ok {
			continue
		}
		for key := range properties {
			words[key] = true
		}
	}
	return words
}
