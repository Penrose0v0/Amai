package toolloop

import (
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

// 工具参数的 JSON Schema 校验。对应 Sources/AmaiAgent/ToolSchema.swift。
//
// 只实现工具定义用得到的子集；**不认识的关键字在定义工具时报错**，而不是在运行时被悄悄忽略——
// 这样"给模型看的 schema"与"宿主实际执行的约束"不会不一致。
//
// 支持范围：
//
//	通用    type（单个或数组；object / array / string / integer / number / boolean / null）、enum
//	object  properties、required、additionalProperties（只接受布尔值）
//	string  minLength、maxLength（按 Unicode 码位计）
//	数值    minimum、maximum、exclusiveMinimum、exclusiveMaximum（数值形式）
//	array   items（单个 schema）、minItems、maxItems
//	注解    description、title、default、examples（不参与校验）
//
// 与标准 JSON Schema 的差异：
//   - 根必须是 `"type": "object"`。
//   - 没有写 `additionalProperties` 时按 false 处理：未知字段会被拒绝并告诉模型有哪些字段可用。
//     只有显式写 `"additionalProperties": true` 才放行（放行的字段不做任何校验）。
//   - 类型转换只有一种：顶层的"短字符串的数组"字段收到一个字符串时切成数组（见 coerced）。其余不转换：
//     `"5"` 不会被当成整数 5，模型会收到说明并自行改正。
//   - 不支持 $ref、oneOf / anyOf / allOf / not、pattern、format、const、patternProperties、uniqueItems 等。
//
// 校验给出的问题说明会进入模型的上下文，文字与 Swift 逐字一致（testdata/spec/agent/schema.jsonl）。

// DefinitionErrorKind 是工具定义不合格的类别。
type DefinitionErrorKind int

const (
	// 名称必须是 1–64 个字母、数字、下划线或连字符（各 Provider 的共同约束）。
	InvalidName DefinitionErrorKind = iota
	DuplicateName
	SchemaIsNotJSON
	// 根 schema 必须是 `"type": "object"`。
	SchemaRootIsNotObject
	UnsupportedKeyword
	InvalidKeywordValue
)

// DefinitionError 表示工具定义不合格。在构造 Tool / Catalog 时返回，属于编程错误，不会在运行中出现。
// 对应 ToolDefinitionError。可以用 == 比较。
type DefinitionError struct {
	Kind DefinitionErrorKind
	// 工具名（InvalidName、DuplicateName 时是那个名称本身）。
	Tool    string
	Path    string
	Keyword string
}

func (e DefinitionError) Error() string {
	switch e.Kind {
	case InvalidName:
		return "工具名不合法：" + e.Tool
	case DuplicateName:
		return "工具名重复：" + e.Tool
	case SchemaIsNotJSON:
		return "工具 " + e.Tool + " 的参数 schema 不是合法的 JSON"
	case SchemaRootIsNotObject:
		return "工具 " + e.Tool + " 的参数 schema 的根必须是 type: object"
	case UnsupportedKeyword:
		return "工具 " + e.Tool + " 的参数 schema 在 " + e.Path + " 使用了不支持的关键字 " + e.Keyword
	default:
		return "工具 " + e.Tool + " 的参数 schema 在 " + e.Path + " 的 " + e.Keyword + " 取值不合法"
	}
}

// jsonType 对应 JSONType。
type jsonType string

const (
	typeObject  jsonType = "object"
	typeArray   jsonType = "array"
	typeString  jsonType = "string"
	typeInteger jsonType = "integer"
	typeNumber  jsonType = "number"
	typeBoolean jsonType = "boolean"
	typeNull    jsonType = "null"
)

func parseJSONType(name string) (jsonType, bool) {
	switch t := jsonType(name); t {
	case typeObject, typeArray, typeString, typeInteger, typeNumber, typeBoolean, typeNull:
		return t, true
	}
	return "", false
}

func (t jsonType) accepts(v Value) bool {
	switch t {
	case typeObject:
		return v.kind == KindObject
	case typeArray:
		return v.kind == KindArray
	case typeString:
		return v.kind == KindString
	case typeBoolean:
		return v.kind == KindBool
	case typeNull:
		return v.kind == KindNull
	case typeNumber:
		return v.kind == KindInteger || v.kind == KindNumber
	case typeInteger:
		if v.kind == KindInteger {
			return true
		}
		// JSON Schema：没有小数部分的数也是 integer。
		if v.kind == KindNumber {
			_, ok := exactInt(v.n)
			return ok
		}
	}
	return false
}

// typeName 对应 JSONType.name(of:)。
func typeName(v Value) string {
	switch v.kind {
	case KindNull:
		return "null"
	case KindBool:
		return "boolean"
	case KindInteger:
		return "integer"
	case KindNumber:
		return "number"
	case KindString:
		return "string"
	case KindArray:
		return "array"
	default:
		return "object"
	}
}

// schemaNode 对应 ToolSchema.Node。
type schemaNode struct {
	types               []jsonType // nil：没有写 type
	enumeration         []Value    // nil：没有写 enum
	properties          map[string]*schemaNode
	required            []string
	allowsUnknownFields bool
	items               *schemaNode
	minimum             *float64
	maximum             *float64
	exclusiveMinimum    *float64
	exclusiveMaximum    *float64
	minLength           *int64
	maxLength           *int64
	minItems            *int64
	maxItems            *int64
}

var supportedKeywords = map[string]bool{
	"type": true, "enum": true, "properties": true, "required": true, "additionalProperties": true, "items": true,
	"minimum": true, "maximum": true, "exclusiveMinimum": true, "exclusiveMaximum": true,
	"minLength": true, "maxLength": true, "minItems": true, "maxItems": true,
	"description": true, "title": true, "default": true, "examples": true,
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

func newSchemaNode(schema map[string]Value, tool, path string) (*schemaNode, error) {
	invalid := func(keyword string) error {
		return DefinitionError{Kind: InvalidKeywordValue, Tool: tool, Path: path, Keyword: keyword}
	}
	for _, keyword := range sortedKeys(schema) {
		if !supportedKeywords[keyword] {
			return nil, DefinitionError{Kind: UnsupportedKeyword, Tool: tool, Path: path, Keyword: keyword}
		}
	}
	node := &schemaNode{properties: map[string]*schemaNode{}}

	if value, ok := schema["type"]; ok {
		switch value.kind {
		case KindString:
			t, ok := parseJSONType(value.s)
			if !ok {
				return nil, invalid("type")
			}
			node.types = []jsonType{t}
		case KindArray:
			for _, name := range value.a {
				t, ok := parseJSONType(name.s)
				if name.kind != KindString || !ok {
					return nil, invalid("type")
				}
				node.types = append(node.types, t)
			}
			if len(node.types) == 0 {
				return nil, invalid("type")
			}
		default:
			return nil, invalid("type")
		}
	}

	if value, ok := schema["enum"]; ok {
		if value.kind != KindArray || len(value.a) == 0 {
			return nil, invalid("enum")
		}
		node.enumeration = value.a
	}

	if value, ok := schema["properties"]; ok {
		if value.kind != KindObject {
			return nil, invalid("properties")
		}
		for _, name := range sortedKeys(value.o) {
			child := value.o[name]
			if child.kind != KindObject {
				return nil, invalid("properties")
			}
			childPath := name
			if path != "#" {
				childPath = path + "." + name
			}
			compiled, err := newSchemaNode(child.o, tool, childPath)
			if err != nil {
				return nil, err
			}
			node.properties[name] = compiled
		}
	}

	if value, ok := schema["required"]; ok {
		if value.kind != KindArray {
			return nil, invalid("required")
		}
		for _, name := range value.a {
			// 必填字段必须在 properties 里声明，否则它永远通不过"未知字段"检查。
			if name.kind != KindString || node.properties[name.s] == nil {
				return nil, invalid("required")
			}
			node.required = append(node.required, name.s)
		}
	}

	if value, ok := schema["additionalProperties"]; ok {
		if value.kind != KindBool {
			return nil, invalid("additionalProperties")
		}
		node.allowsUnknownFields = value.b
	}

	if value, ok := schema["items"]; ok {
		if value.kind != KindObject {
			return nil, invalid("items")
		}
		compiled, err := newSchemaNode(value.o, tool, path+"[]")
		if err != nil {
			return nil, err
		}
		node.items = compiled
	}

	number := func(keyword string) (*float64, error) {
		value, ok := schema[keyword]
		if !ok {
			return nil, nil
		}
		double, ok := value.DoubleValue()
		if !ok {
			return nil, invalid(keyword)
		}
		return &double, nil
	}
	count := func(keyword string) (*int64, error) {
		value, ok := schema[keyword]
		if !ok {
			return nil, nil
		}
		integer, ok := value.IntValue()
		if !ok || integer < 0 {
			return nil, invalid(keyword)
		}
		return &integer, nil
	}
	var err error
	for _, entry := range []struct {
		keyword string
		target  **float64
	}{
		{"minimum", &node.minimum}, {"maximum", &node.maximum},
		{"exclusiveMinimum", &node.exclusiveMinimum}, {"exclusiveMaximum", &node.exclusiveMaximum},
	} {
		if *entry.target, err = number(entry.keyword); err != nil {
			return nil, err
		}
	}
	for _, entry := range []struct {
		keyword string
		target  **int64
	}{
		{"minLength", &node.minLength}, {"maxLength", &node.maxLength},
		{"minItems", &node.minItems}, {"maxItems", &node.maxItems},
	} {
		if *entry.target, err = count(entry.keyword); err != nil {
			return nil, err
		}
	}
	return node, nil
}

// toolSchema 是编译后的 schema。只读、可在 goroutine 之间共享。对应 ToolSchema。
type toolSchema struct {
	root *schemaNode
	// 键排序后的 schema 文本，用于工具目录的摘要。
	canonicalJSON string
}

func newToolSchema(json, tool string) (*toolSchema, error) {
	value, err := ParseJSON(json)
	if err != nil {
		return nil, DefinitionError{Kind: SchemaIsNotJSON, Tool: tool}
	}
	if value.kind != KindObject || !value.o["type"].Equal(String("object")) {
		return nil, DefinitionError{Kind: SchemaRootIsNotObject, Tool: tool}
	}
	root, err := newSchemaNode(value.o, tool, "#")
	if err != nil {
		return nil, err
	}
	return &toolSchema{root: root, canonicalJSON: value.CanonicalJSON()}, nil
}

// 放宽的对象是"元素长度上限不超过它的字符串数组"。
const coercibleItemLength = 80

// 一次校验最多报告的问题数：够模型改正即可，不让一份很糟的参数占满上下文。
const maxReportedProblems = 8

// ICU 的 \s 是 [\t\n\f\r\p{Z}]（Go 的 \s 只有 ASCII）。
var prefixColonSpace = regexp.MustCompile(`([A-Za-z])[\t\n\f\r\p{Z}]*[:：][\t\n\f\r\p{Z}]+`)

// coercionSeparators 是把字符串切成数组时的分隔符。Swift 按 Character 比较，所以这里也按字形簇：
// 后面跟着组合字符的逗号、"\r\n" 都不是分隔符。
var coercionSeparators = map[string]bool{",": true, "，": true, "、": true, ";": true, "；": true, "\n": true, "\t": true, " ": true}

// coerced 在校验之前对一类常见的模型错误放宽：顶层字段声明为"短字符串的数组"（元素有不超过 coercibleItemLength 的
// maxLength），模型却给了一个字符串。本机模型经常这样做（把 `["b:1","b:2"]` 写成 `"b:1, b:2"` 或 `"[\"b:1\"]"`）。
// 字符串是 JSON 数组时按数组解析；否则按逗号、分号、换行与空白切开。只放宽这一种情况，其余照常严格校验。
// 对应 ToolSchema.coerced。
func (s *toolSchema) coerced(arguments map[string]Value) map[string]Value {
	result := make(map[string]Value, len(arguments))
	for name, value := range arguments {
		result[name] = value
		node := s.root.properties[name]
		if value.kind != KindString || node == nil || len(node.types) != 1 || node.types[0] != typeArray || node.items == nil ||
			len(node.items.types) != 1 || node.items.types[0] != typeString ||
			node.items.maxLength == nil || *node.items.maxLength > coercibleItemLength {
			continue
		}
		trimmed := trimWhitespace(value.s)
		if strings.HasPrefix(trimmed, "[") {
			if parsed, err := ParseJSON(trimmed); err == nil && parsed.kind == KindArray {
				result[name] = parsed
				continue
			}
		}
		// 先把"前缀 + 冒号 + 空格"粘回去（`b: 123`），再切：否则会切成 `b:` 和 `123` 两段。
		joined := prefixColonSpace.ReplaceAllString(trimmed, "${1}:")
		parts := []Value{}
		var current strings.Builder
		flush := func() {
			if current.Len() > 0 {
				parts = append(parts, String(current.String()))
				current.Reset()
			}
		}
		for _, character := range characters(joined) {
			if coercionSeparators[character] {
				flush()
			} else {
				current.WriteString(character)
			}
		}
		flush()
		result[name] = Array(parts...)
	}
	return result
}

// validate 校验参数。返回可读的问题列表；为空表示合格。
// 问题描述只引用 schema 里的字段名与取值（由 Amai 定义，可信），不回显模型给出的值。对应 ToolSchema.validate。
func (s *toolSchema) validate(arguments map[string]Value) []string {
	var problems []string
	checkValue(Object(arguments), s.root, "", &problems)
	if len(problems) > maxReportedProblems {
		problems = append(problems[:maxReportedProblems:maxReportedProblems], "（还有其他问题，先改正以上各项）")
	}
	return problems
}

func checkValue(value Value, node *schemaNode, path string, problems *[]string) {
	if len(*problems) > maxReportedProblems {
		return
	}
	add := func(problem string) { *problems = append(*problems, problem) }
	subject := "参数"
	if path != "" {
		subject = "字段 " + path
	}

	if node.types != nil {
		accepted := false
		names := make([]string, len(node.types))
		for i, t := range node.types {
			accepted = accepted || t.accepts(value)
			names[i] = string(t)
		}
		if !accepted {
			add(subject + " 应为 " + strings.Join(names, " 或 ") + "，收到的是 " + typeName(value))
			return
		}
	}
	if node.enumeration != nil {
		allowed := false
		for _, candidate := range node.enumeration {
			if candidate.isSameJSON(value) {
				allowed = true
				break
			}
		}
		if !allowed {
			shown := node.enumeration[:min(20, len(node.enumeration))]
			listed := make([]string, len(shown))
			for i, candidate := range shown {
				listed[i] = candidate.CanonicalJSON()
			}
			add(subject + " 的取值必须是以下之一：" + strings.Join(listed, "、"))
			return
		}
	}

	switch value.kind {
	case KindString:
		length := int64(utf8.RuneCountInString(value.s))
		if node.maxLength != nil && length > *node.maxLength {
			add(subject + " 过长：最多 " + strconv.FormatInt(*node.maxLength, 10) + " 个字符，收到 " + strconv.FormatInt(length, 10) + " 个")
		}
		if node.minLength != nil && length < *node.minLength {
			add(subject + " 过短：至少 " + strconv.FormatInt(*node.minLength, 10) + " 个字符")
		}
	case KindInteger, KindNumber:
		number, _ := value.DoubleValue()
		if node.minimum != nil && number < *node.minimum {
			add(subject + " 不能小于 " + formatBound(*node.minimum))
		}
		if node.maximum != nil && number > *node.maximum {
			add(subject + " 不能大于 " + formatBound(*node.maximum))
		}
		if node.exclusiveMinimum != nil && number <= *node.exclusiveMinimum {
			add(subject + " 必须大于 " + formatBound(*node.exclusiveMinimum))
		}
		if node.exclusiveMaximum != nil && number >= *node.exclusiveMaximum {
			add(subject + " 必须小于 " + formatBound(*node.exclusiveMaximum))
		}
	case KindArray:
		count := int64(len(value.a))
		if node.maxItems != nil && count > *node.maxItems {
			add(subject + " 的元素过多：最多 " + strconv.FormatInt(*node.maxItems, 10) + " 个，收到 " + strconv.FormatInt(count, 10) + " 个")
		}
		if node.minItems != nil && count < *node.minItems {
			add(subject + " 的元素过少：至少 " + strconv.FormatInt(*node.minItems, 10) + " 个")
		}
		if node.items != nil {
			for index, item := range value.a {
				checkValue(item, node.items, path+"["+strconv.Itoa(index)+"]", problems)
			}
		}
	case KindObject:
		qualified := func(name string) string {
			if path == "" {
				return name
			}
			return path + "." + name
		}
		for _, name := range node.required {
			if _, ok := value.o[name]; !ok {
				add("缺少必填字段 " + qualified(name))
			}
		}
		members := sortedKeys(value.o)
		if !node.allowsUnknownFields {
			var unknown []string
			for _, name := range members {
				if node.properties[name] == nil {
					unknown = append(unknown, name)
				}
			}
			if len(unknown) > 0 {
				shown := make([]string, min(5, len(unknown)))
				for i := range shown {
					shown[i] = displayName(unknown[i])
				}
				available := strings.Join(sortedKeys(node.properties), "、")
				if available == "" {
					available = "（无）"
				}
				location := ""
				if path != "" {
					location = "（位于 " + path + "）"
				}
				add("不认识的字段" + location + "：" + strings.Join(shown, "、") + "。可用的字段：" + available)
			}
		}
		for _, name := range members {
			if child := node.properties[name]; child != nil {
				checkValue(value.o[name], child, qualified(name), problems)
			}
		}
	}
}

// formatBound 对应 ToolSchema.format：整数值按整数写，其余按 Swift 的 Double 描述写
// （最短的可还原表示；小于 1e-4 或不小于 1e16 时用指数形式）。
func formatBound(number float64) string {
	if integer, ok := exactInt(number); ok {
		return strconv.FormatInt(integer, 10)
	}
	if magnitude := math.Abs(number); magnitude < 1e-4 || magnitude >= 1e16 {
		return strconv.FormatFloat(number, 'e', -1, 64)
	}
	return strconv.FormatFloat(number, 'f', -1, 64)
}

func isIdentifierByte(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// displayName：模型给出的字段名只有在形如普通标识符时才回显；其余情况（很长、含空白或标点）可能是被注入的文字，
// 不放进宿主消息。对应 ToolSchema.displayName。
func displayName(name string) string {
	safe := name != "" && len(name) <= 64
	for i := 0; safe && i < len(name); i++ {
		safe = isIdentifierByte(name[i]) || name[i] == '.'
	}
	if safe {
		return name
	}
	return "（名称不是合法的标识符，已省略）"
}

// isValidToolName 对应 AgentTool.isValidName：1–64 个 ASCII 字母、数字、下划线或连字符。
func isValidToolName(name string) bool {
	if len(name) < 1 || len(name) > 64 {
		return false
	}
	for i := 0; i < len(name); i++ {
		if !isIdentifierByte(name[i]) {
			return false
		}
	}
	return true
}
