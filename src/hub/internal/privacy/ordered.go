package privacy

import (
	"context"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 按顺序输出等级的提示词与分类器（生产路径）。对应 PrivacyStandard.swift 的 OrderedPrivacyPrompt 与 OrderedPrivacyClassifier。
//
// 输入里每个待评条目有一个序号，输出只有一个与条目数等长的数组，模型不需要抄写任何编号。
// 防错位：数组长度必须恰好等于条目数，否则整批按格式错误处理（不写入任何等级，之后重试）；值必须在允许的集合里。
//
// 这里拼出的系统提示与用户消息逐字节与 Swift 一致（testdata/spec/privacy/requests.jsonl）。

// OrderedRendered 是渲染好的用户消息，以及第 i 个待评条目对应的目标。
type OrderedRendered struct {
	Text    string
	Targets []Target
}

// RenderOrdered 把一批窗口渲染成用户消息。只把 include 里的目标作为待评条目，其余内容作为上下文（不编号）；
// include 为 nil 时批次里全部待分类的目标都是条目。binary 为真时末尾要求的是布尔值。
// 对应 OrderedPrivacyPrompt.render。
func RenderOrdered(batch Batch, include map[Target]bool, maxCharacters int, binary bool) OrderedRendered {
	return renderOrdered(batch, include, maxCharacters, func(count int) string {
		if binary {
			return "Answer with exactly " + strconv.Itoa(count) + " booleans, one per numbered item, in order, and nothing else: {\"answers\":[...]}"
		}
		return "Answer with exactly " + strconv.Itoa(count) + " integers, one per numbered item, in order, and nothing else: {\"levels\":[...]}"
	})
}

// renderOrdered：answer 给出最后一行，再说一次要输出什么、几个。
func renderOrdered(batch Batch, include map[Target]bool, maxCharacters int, answer func(count int) string) OrderedRendered {
	var targets []Target
	var lines []string
	wanted := func(target Target, pending bool) bool {
		return pending && (include == nil || include[target])
	}
	item := func(target Target, text string) {
		targets = append(targets, target)
		lines = append(lines, strconv.Itoa(len(targets))+". "+text)
	}
	for index, window := range batch.Windows {
		if len(lines) > 0 {
			lines = append(lines, "")
		}
		lines = append(lines, "Window "+strconv.Itoa(index+1))
		appText := cleanText(appLabel(window), maxCharacters)
		if target := AppTarget(window.ContextID); wanted(target, window.NeedsApp) {
			item(target, "[app] "+appText)
		} else {
			lines = append(lines, "- app: "+appText)
		}
		if window.WindowTitle != nil {
			titleText := cleanText(*window.WindowTitle, maxCharacters)
			if target := TitleTarget(window.ContextID); wanted(target, window.NeedsTitle) {
				item(target, "[title] "+titleText)
			} else {
				lines = append(lines, "- title: "+titleText)
			}
		}
		if !window.ContentBelongsToApp {
			lines = append(lines, "- note: whole-screen capture; lines may come from other windows or notifications")
		}
		for _, block := range window.Blocks {
			text := cleanText(block.Text, maxCharacters)
			if target := BlockTarget(block.ID); wanted(target, block.Pending) {
				item(target, text)
			} else {
				lines = append(lines, "- "+text)
			}
		}
	}
	count := strconv.Itoa(len(targets))
	lines = append(lines, "")
	lines = append(lines, "Numbered items to rate: "+count+". Lines starting with \"-\" are context only.")
	// 小模型（Gemma 4 E2B 试跑）会把整个窗口当成一项、只给一个值：在消息末尾再写一次需要的个数。
	lines = append(lines, answer(len(targets)))
	return OrderedRendered{Text: strings.Join(lines, "\n"), Targets: targets}
}

// appLabel 是提示词里的应用一项：`<应用名> (<bundle id>)`，两者都没有时是 `unknown`。
func appLabel(window Window) string {
	var parts []string
	if window.AppName != nil {
		parts = append(parts, *window.AppName)
	}
	if window.BundleID != nil {
		parts = append(parts, "("+*window.BundleID+")")
	}
	app := strings.Join(parts, " ")
	if app == "" {
		return "unknown"
	}
	return app
}

// cleanText：内容块里的换行换成空格，按字符数（字形簇）截断并加省略号。对应 PrivacyClassificationPrompt.clean。
func cleanText(text string, maxCharacters int) string {
	flat := flattenText(text)
	if maxCharacters > 0 && characterCountExceeds(flat, maxCharacters) {
		flat = characterPrefix(flat, maxCharacters) + "…"
	}
	return flat
}

func flattenText(text string) string {
	return strings.ReplaceAll(strings.ReplaceAll(text, "\r", " "), "\n", " ")
}

// binaryOutputRules 是二元问题的输出说明：用 true / false，不用 0 / 1——同一个提示里有 0–3 的等级定义，
// 小模型会把等级当成答案（E11 第一轮实测）。
func binaryOutputRules() []string {
	return []string{
		"",
		"Output exactly one JSON object and nothing else: {\"answers\":[...]}. Do not explain your answers; the reply starts with { and ends with }.",
		"The array has one boolean (true or false) per numbered item, in the same order as the items: the first value is for item 1, the second for item 2, and so on.",
		"Its length must equal the number of numbered items. Do not include the numbers themselves, and give nothing for context lines.",
	}
}

// outputRules 是输出格式的说明。lower、upper 是允许的取值范围（四分类 0–3）。
// "不要解释"是 p6 加的：规则变长之后，Opus 常在 JSON 前先写一句理由，解析器按设计整批拒绝。
func outputRules(lower, upper int) []string {
	return []string{
		"",
		"Output exactly one JSON object and nothing else: {\"levels\":[...]}. Do not explain your ratings; the reply starts with { and ends with }.",
		"The array has one integer (" + strconv.Itoa(lower) + "–" + strconv.Itoa(upper) + ") per numbered item, in the same order as the items: the first value is for item 1, the second for item 2, and so on.",
		"Its length must equal the number of numbered items. Do not include the numbers themselves, and give nothing for context lines.",
	}
}

// leadingObject 取出输出开头的那个 JSON 对象。允许外面包一层 Markdown 代码块、前面有一段 `<think>`；
// 对象之后多出的文字（重复一遍、多余的 ```）忽略，trailing 报告有没有这样的文字。
// 开头不是 `{` 的不在文字里找 JSON。对应 OrderedPrivacyPrompt.leadingObject。
//
// Swift 按 Character（字形簇）比较，这里照做：`{` 后面紧跟一个组合符号时它不是 `{`；"\r\n" 是一个字符、不等于 "\n"。
func leadingObject(output string) (members map[string]toolloop.Value, trailing bool, err error) {
	text := trimWhitespaceAndNewlines(output)
	if hasCharacterPrefix(text, "<think>") {
		if end := indexOfCharacters(text, "</think>"); end >= 0 {
			text = trimWhitespaceAndNewlines(text[end+len("</think>"):])
		}
	}
	if hasCharacterPrefix(text, "```") {
		newline := indexOfCharacter(text, "\n")
		if newline < 0 {
			return nil, false, ErrUnparseable
		}
		text = trimWhitespaceAndNewlines(text[newline+1:])
	}
	if !hasCharacterPrefix(text, "{") {
		return nil, false, ErrUnparseable
	}
	// 找到与开头的 { 配对的 }（跳过字符串里的括号）。
	depth, inString, escaped := 0, false, false
	end := -1
	rest, state, offset := text, -1, 0
scan:
	for rest != "" {
		var character string
		character, rest, state = firstCharacter(rest, state)
		position := offset
		offset += len(character)
		if inString {
			switch {
			case escaped:
				escaped = false
			case character == "\\":
				escaped = true
			case character == "\"":
				inString = false
			}
			continue
		}
		switch character {
		case "\"":
			inString = true
		case "{":
			depth++
		case "}":
			depth--
			if depth == 0 {
				end = position
				break scan
			}
		}
	}
	if end < 0 {
		return nil, false, ErrUnparseable
	}
	parsed, parseErr := toolloop.ParseJSON(text[:end+1])
	if parseErr != nil {
		return nil, false, ErrUnparseable
	}
	members, ok := parsed.ObjectValue()
	if !ok {
		return nil, false, ErrUnparseable
	}
	tail := trimWhitespaceAndNewlines(text[end+1:])
	return members, !(tail == "" || tail == "```"), nil
}

// indexOfCharacter 返回第一个等于 needle 的字形簇的位置；没有时为 -1。对应 `firstIndex(of:)`。
func indexOfCharacter(text, needle string) int {
	rest, state, offset := text, -1, 0
	for rest != "" {
		var character string
		character, rest, state = firstCharacter(rest, state)
		if character == needle {
			return offset
		}
		offset += len(character)
	}
	return -1
}

// ParseOrdered 解析四分类的输出。长度不等于条目数、或有不在允许范围里的值，都整批拒绝（不猜哪一项错了位）。
// 对应 OrderedPrivacyPrompt.parse。
func ParseOrdered(output string, count, lower, upper int) ([]int, error) {
	members, _, err := leadingObject(output)
	if err != nil {
		return nil, err
	}
	array, ok := members["levels"].ArrayValue()
	if !ok {
		return nil, ErrUnparseable
	}
	if len(array) != count {
		return nil, ErrLengthMismatch
	}
	result := make([]int, 0, len(array))
	for _, value := range array {
		// 布尔值不是数；`2.0` 是 2，`2.5` 不是整数。
		number, ok := integerValue(value)
		if !ok || number < int64(lower) || number > int64(upper) {
			return nil, ErrInvalidValue
		}
		result = append(result, int(number))
	}
	return result, nil
}

// integerValue：JSON 里的整数，或没有小数部分的数。布尔值、字符串等不算。
func integerValue(value toolloop.Value) (int64, bool) {
	if value.Kind() != toolloop.KindInteger && value.Kind() != toolloop.KindNumber {
		return 0, false
	}
	return value.IntValue()
}

// ParseOrderedBinary 解析二元问题的输出（只认 true / false）。对应 OrderedPrivacyPrompt.parseBinary。
func ParseOrderedBinary(output string, count int) ([]bool, error) {
	members, _, err := leadingObject(output)
	if err != nil {
		return nil, err
	}
	array, ok := members["answers"].ArrayValue()
	if !ok {
		return nil, ErrUnparseable
	}
	if len(array) != count {
		return nil, ErrLengthMismatch
	}
	result := make([]bool, 0, len(array))
	for _, value := range array {
		answer, ok := value.BoolValue()
		if !ok {
			return nil, ErrInvalidValue
		}
		result = append(result, answer)
	}
	return result, nil
}

// MARK: 分类器：直接四分类 / 分层二元

// OrderedMode 是按顺序输出的分类器的两种做法。
type OrderedMode string

const (
	// ModeJoint：一次调用，先给 L0–L3，再给类别（topics.go）。2026-12-24 的评测没有达到漏标的门槛，只用于评测。
	ModeJoint OrderedMode = "joint"
	// ModeTopics：一次调用，只给类别（Result.Levels 为空）。同样没有达到门槛，只用于评测。
	ModeTopics OrderedMode = "topics"
	// ModeDirect：一次调用，只给 L0–L3。生产路径。
	ModeDirect OrderedMode = "direct"
	// ModeHierarchical：先问每一项"是否可能造成严重伤害"（是 → {L2, L3}，否 → {L0, L1}），
	// 再分别问"否"的一组"是否可能造成 L1 定义的有限伤害"、"是"的一组"是否属于 L3 列出的几类"。
	// 第二步的两次调用只在那一组非空时发生；三次调用里任何一次格式不对，整批失败、之后重试。只用于评测。
	ModeHierarchical OrderedMode = "hierarchical"
)

// OrderedOptions 是按顺序输出的分类器的参数。用 DefaultOrderedOptions 取得默认值。
type OrderedOptions struct {
	// 每个内容块在提示词里最多保留多少个字符（超出的截掉）；不大于零时不截断。
	// 按需分类（Service）先把更长的条目切成几段，不依赖这里的截断（见 segments.go）。
	MaxCharactersPerBlock int
	// 每个条目的输出预算：一个整数加分隔符，约 2–3 token；留出余量给模型的空白与格式。
	MaxOutputTokensPerItem int
	// 同时给类别时每个条目另加的输出预算：一个带引号的短字符串，几个类别时约 8 个 token。
	MaxTopicTokensPerItem int
	MinOutputTokens       int
	Temperature           float32
}

// DefaultOrderedOptions：每块 300 个字符，每个条目 6 个输出 token，至少 64 个，温度 0。
func DefaultOrderedOptions() OrderedOptions {
	return OrderedOptions{MaxCharactersPerBlock: maxItemCharacters, MaxOutputTokensPerItem: 6, MaxTopicTokensPerItem: 12, MinOutputTokens: 64, Temperature: 0}
}

// OrderedClassifier 是按顺序输出的分类器。对应 OrderedPrivacyClassifier。
type OrderedClassifier struct {
	Model   llm.Model
	Mode    OrderedMode
	Options OrderedOptions
}

// NewOrderedClassifier 用默认参数创建分类器。
func NewOrderedClassifier(model llm.Model, mode OrderedMode) *OrderedClassifier {
	return &OrderedClassifier{Model: model, Mode: mode, Options: DefaultOrderedOptions()}
}

// Identifier 是 `<模型标识>#p6-ordered`（分层为 `#p6-hier`，等级加类别为 `#p6-joint`，只给类别为 `#p6-topics`）。它写进 privacy_basis，格式不能变。
func (c *OrderedClassifier) Identifier() string {
	suffix := "hier"
	switch c.Mode {
	case ModeJoint:
		suffix = "joint"
	case ModeTopics:
		suffix = "topics"
	case ModeDirect:
		suffix = "ordered"
	}
	return c.Model.Identifier() + "#" + StandardVersion + "-" + suffix
}

// 各步的系统提示。定义部分完全相同，只有问题与输出取值不同。

// DirectSystemPrompt 是直接四分类的系统提示：标准的定义 + 输出格式。
func DirectSystemPrompt() string {
	return strings.Join(append(StandardDefinitions(), outputRules(0, 3)...), "\n")
}

func sensitiveSystemPrompt() string {
	lines := append(StandardDefinitions(),
		"",
		"Task: for each numbered item, answer one question only: could it cause serious harm as defined for level 2 or 3, i.e. would it be level 2 or 3?",
		"true = yes (level 2 or 3), false = no (level 0 or 1).",
	)
	return strings.Join(append(lines, binaryOutputRules()...), "\n")
}

func lowSystemPrompt() string {
	lines := append(StandardDefinitions(),
		"",
		"Task: every numbered item has already been judged not sensitive (level 0 or 1). For each numbered item, answer one question only:",
		"could it cause limited harm as defined for level 1 (identity, contact details, dated plans, private message content, non-public work content, specific purchases, ordinary body states), i.e. is it level 1 rather than 0?",
		"true = yes (level 1), false = no (level 0).",
	)
	return strings.Join(append(lines, binaryOutputRules()...), "\n")
}

func highSystemPrompt() string {
	lines := append(StandardDefinitions(),
		"",
		"Task: every numbered item has already been judged sensitive (level 2 or 3). For each numbered item, answer one question only:",
		"is it very highly sensitive as defined for level 3 (mental health, therapy or psychiatric care, sexual life, sexual orientation or gender identity, intimate personal writing, a serious diagnosis, legal proceedings, divorce, criminal matters or having been the victim of a crime)?",
		"true = yes (level 3), false = no (level 2).",
	)
	return strings.Join(append(lines, binaryOutputRules()...), "\n")
}

// Classify 实现 Classifier。
func (c *OrderedClassifier) Classify(ctx context.Context, batch Batch) (Result, error) {
	result := newResult()
	usage := llm.Usage{}
	// call 渲染并调用一次；没有待评条目时不调用（ok 为 false）。
	call := func(system string, include map[Target]bool, binary bool) (text string, targets []Target, ok bool, err error) {
		rendered := RenderOrdered(batch, include, c.Options.MaxCharactersPerBlock, binary)
		if len(rendered.Targets) == 0 {
			return "", nil, false, nil
		}
		text, used, err := c.complete(ctx, system, rendered.Text, len(rendered.Targets), 0)
		if err != nil {
			return "", nil, false, err
		}
		if used != nil {
			usage.InputTokens += used.InputTokens
			usage.OutputTokens += used.OutputTokens
			// 缓存命中也要累加。
			usage.CachedInputTokens += used.CachedInputTokens
		}
		return text, rendered.Targets, true, nil
	}
	answers := func(system string, include map[Target]bool) ([]Target, []bool, error) {
		text, targets, ok, err := call(system, include, true)
		if err != nil || !ok {
			return nil, nil, err
		}
		values, err := ParseOrderedBinary(text, len(targets))
		return targets, values, err
	}

	switch c.Mode {
	case ModeJoint:
		rendered := renderOrdered(batch, nil, c.Options.MaxCharactersPerBlock, jointRequest)
		targets := rendered.Targets
		if len(targets) == 0 {
			break
		}
		text, used, err := c.complete(ctx, JointSystemPrompt(), rendered.Text, len(targets), c.Options.MaxTopicTokensPerItem)
		if err != nil {
			return Result{}, err
		}
		if used != nil {
			usage = *used
		}
		values, err := ParseOrdered(text, len(targets), 0, 3)
		if err != nil {
			return Result{}, err
		}
		for i, target := range targets {
			result.Levels[target] = domain.PrivacyLevel(values[i])
		}
		// 类别不合格时只用等级：类别保持未判定。
		if topics, err := ParseOrderedTopics(text, len(targets)); err == nil {
			for i, target := range targets {
				result.Topics[target] = settledTopics(topics[i], result.Levels[target])
			}
		} else {
			result.TopicsError = err
		}
	case ModeTopics:
		rendered := renderOrdered(batch, nil, c.Options.MaxCharactersPerBlock, topicsRequest)
		targets := rendered.Targets
		if len(targets) == 0 {
			break
		}
		text, used, err := c.complete(ctx, TopicsSystemPrompt(), rendered.Text, len(targets), c.Options.MaxTopicTokensPerItem)
		if err != nil {
			return Result{}, err
		}
		if used != nil {
			usage = *used
		}
		topics, err := ParseOrderedTopics(text, len(targets))
		if err != nil {
			return Result{}, err
		}
		for i, target := range targets {
			result.Topics[target] = topics[i]
		}
	case ModeDirect:
		text, targets, ok, err := call(DirectSystemPrompt(), nil, false)
		if err != nil {
			return Result{}, err
		}
		if ok {
			values, err := ParseOrdered(text, len(targets), 0, 3)
			if err != nil {
				return Result{}, err
			}
			for i, target := range targets {
				result.Levels[target] = domain.PrivacyLevel(values[i])
			}
		}
	default:
		targets, sensitive, err := answers(sensitiveSystemPrompt(), nil)
		if err != nil {
			return Result{}, err
		}
		low, high := map[Target]bool{}, map[Target]bool{}
		for i, target := range targets {
			if sensitive[i] {
				high[target] = true
			} else {
				low[target] = true
			}
		}
		if len(low) > 0 {
			targets, yes, err := answers(lowSystemPrompt(), low)
			if err != nil {
				return Result{}, err
			}
			for i, target := range targets {
				if yes[i] {
					result.Levels[target] = domain.Personal
				} else {
					result.Levels[target] = domain.Shareable
				}
			}
		}
		if len(high) > 0 {
			targets, yes, err := answers(highSystemPrompt(), high)
			if err != nil {
				return Result{}, err
			}
			for i, target := range targets {
				if yes[i] {
					result.Levels[target] = domain.Restricted
				} else {
					result.Levels[target] = domain.Sensitive
				}
			}
		}
	}
	result.Usage = &usage
	return result, nil
}

func (c *OrderedClassifier) complete(ctx context.Context, system, user string, items, extraPerItem int) (string, *llm.Usage, error) {
	return complete(ctx, c.Model, llm.Request{
		System: system, Messages: []llm.Message{llm.UserMessage(user)},
		MaxTokens:   max(c.Options.MinOutputTokens, items*(c.Options.MaxOutputTokensPerItem+extraPerItem)+16),
		Temperature: c.Options.Temperature, Ephemeral: true,
	})
}

var _ Classifier = (*OrderedClassifier)(nil)
