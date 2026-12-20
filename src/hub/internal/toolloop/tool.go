package toolloop

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log/slog"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// 工具目录：一份定义，两种投影。对应 Sources/AmaiAgent/AgentTool.swift。
//
//	投影一（本包实现）：进程内直接调用，供原生循环使用——Catalog.ToolSpecs 给模型，RunHost.Invoke 执行。
//	投影二（别的包）：内部 MCP 入口，供子进程类 Runtime 使用。为了不妨碍它：schema 是 JSON 字符串，
//	参数是 JSON 值，结果 Output 可序列化且形状与 MCP 的 tools/call 结果一致（内容块 + isError）。
//
// 无论哪种投影，执行都经过同一个 RunHost，校验、预算、访问主体、结果封装与审计只有一份实现。

// ToolContext 是一次工具调用的宿主上下文。由宿主构造，工具只能读取。
type ToolContext struct {
	// 这次运行绑定的访问主体：由执行器所用的模型决定，工具向存储层查询时必须原样传入。
	// 它不来自工具参数，Agent 无法指定或更改。
	Principal Principal
	// 本次运行的标识；写入类工具用它关联运行记录与读取记录。
	RunID string
	// 结果文本的长度预算（字符）。超出的部分会被宿主截断并告知模型；能分页的工具应当自己按它分页。
	ResultCharacterBudget int
	// 当前执行器能否把图像结果交给模型。为 false 时返回的图像会被宿主省略。
	SupportsImages bool
}

// WriteTarget 是写入类工具实际改动的对象，对应 agent_run_write 的 target_kind / target_id / operation。
// 只含标识，不含内容。ID 为空表示没有。
type WriteTarget struct {
	Kind      string `json:"kind"`
	ID        string `json:"id,omitempty"`
	Operation string `json:"operation"`
}

// Part 是工具输出的一块内容：文字，或一张 JPEG 图像。
type Part struct {
	// JPEG 非 nil 时是图像（执行器不支持图像结果时由宿主省略并告知模型），否则是文字。
	Text string
	JPEG []byte
}

// TextPart 是一块文字。
func TextPart(text string) Part { return Part{Text: text} }

// ImagePart 是一张 JPEG 图像。
func ImagePart(jpeg []byte) Part {
	if jpeg == nil {
		jpeg = []byte{}
	}
	return Part{JPEG: jpeg}
}

// IsImage 报告这一块是不是图像。
func (p Part) IsImage() bool { return p.JPEG != nil }

type partJSON struct {
	Type     string  `json:"type"`
	Text     *string `json:"text,omitempty"`
	MimeType string  `json:"mimeType,omitempty"`
	Data     *[]byte `json:"data,omitempty"`
}

// MarshalJSON 的形状与 MCP 的内容块一致（与 Swift 的 Codable 实现相同）。
func (p Part) MarshalJSON() ([]byte, error) {
	if p.IsImage() {
		return json.Marshal(partJSON{Type: "image", MimeType: "image/jpeg", Data: &p.JPEG})
	}
	return json.Marshal(partJSON{Type: "text", Text: &p.Text})
}

// UnmarshalJSON 实现 json.Unmarshaler。
func (p *Part) UnmarshalJSON(data []byte) error {
	var raw partJSON
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.Type {
	case "text":
		if raw.Text == nil {
			return errors.New("agent: text part without text")
		}
		*p = TextPart(*raw.Text)
	case "image":
		if raw.Data == nil {
			return errors.New("agent: image part without data")
		}
		*p = ImagePart(*raw.Data)
	default:
		return errors.New("agent: unknown part type")
	}
	return nil
}

// Output 是工具的返回值。可序列化；形状与 MCP 的工具结果一致。对应 ToolOutput。
type Output struct {
	Parts []Part `json:"parts"`
	// 工具已经执行，但没有完成请求（找不到对象、写入被校验拒绝等）。文本部分是给模型看的、可据以改正的说明。
	IsError bool `json:"isError"`
	// 仅写入类工具、且 IsError 为真时：拒绝原因的类别，稳定的短代码（如 `user_edited`、`missing_evidence`）。
	// 进入审计记录，所以只能是代码，不能含内容；不符合 `[a-z0-9_]{1,48}` 的值会被宿主替换为 `rejected`。
	// 空表示没有给。
	RejectCode string `json:"rejectCode,omitempty"`
	// 仅写入类工具：被改动的对象。
	WriteTarget *WriteTarget `json:"writeTarget,omitempty"`
}

// LogValue 不输出结果内容。
func (Output) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// TextOutput 是一段文字结果。对应 ToolOutput.text。
func TextOutput(text string, target *WriteTarget) Output {
	return Output{Parts: []Part{TextPart(text)}, WriteTarget: target}
}

// FailureOutput 是可读的失败说明。预期之内的失败都应当用它返回，而不是返回错误：错误的内容不会交给模型。
// 对应 ToolOutput.failure。
func FailureOutput(message, code string, target *WriteTarget) Output {
	return Output{Parts: []Part{TextPart(message)}, IsError: true, RejectCode: code, WriteTarget: target}
}

// ImageOutput 是一张图像，caption 非空时前面带一段说明。对应 ToolOutput.image。
func ImageOutput(jpeg []byte, caption string) Output {
	var parts []Part
	if caption != "" {
		parts = append(parts, TextPart(caption))
	}
	return Output{Parts: append(parts, ImagePart(jpeg))}
}

// Access 是工具的读写标记。
type Access string

const (
	AccessRead Access = "read"
	// 会改动存储。写入类调用全部进入审计记录（Record.Writes）。
	AccessWrite Access = "write"
)

// Handler 是工具的处理函数。参数已通过 schema 校验。
//   - 预期之内的失败返回 FailureOutput；返回的错误只会让模型看到"工具内部出错"。
//   - 必须响应 ctx 的取消：宿主在超时或运行被取消时取消它，并且不等它返回。
type Handler func(ctx context.Context, arguments Arguments, tool ToolContext) (Output, error)

// Tool 是一个可被 Agent 调用的工具。只能经 NewTool 构造。对应 AgentTool。
type Tool struct {
	name           string
	description    string
	parametersJSON string
	access         Access
	handler        Handler
	schema         *toolSchema
}

// NewTool 定义一个工具。名称或 schema 不合格时返回 DefinitionError。
// parametersJSON 是参数的 JSON Schema（object），支持的子集见 schema.go 顶部；原样交给模型。
func NewTool(name, description, parametersJSON string, access Access, handler Handler) (Tool, error) {
	if !isValidToolName(name) {
		return Tool{}, DefinitionError{Kind: InvalidName, Tool: name}
	}
	schema, err := newToolSchema(parametersJSON, name)
	if err != nil {
		return Tool{}, err
	}
	return Tool{name: name, description: description, parametersJSON: parametersJSON, access: access, handler: handler, schema: schema}, nil
}

func (t Tool) Name() string           { return t.name }
func (t Tool) Description() string    { return t.description }
func (t Tool) ParametersJSON() string { return t.parametersJSON }
func (t Tool) Access() Access         { return t.access }

// TranscriptEntry 是一次工具调用的转录：工具名、参数与结果正文。**含内容**，只用于评测。
type TranscriptEntry struct {
	Tool      string
	Arguments Arguments
	Output    Output
}

// LogValue 不输出内容。
func (TranscriptEntry) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Observer 在工具的处理函数返回结果之后被调用（返回错误的调用不经过它）。
type Observer func(ctx context.Context, entry TranscriptEntry)

// Observed 返回同一个工具，每次调用之后把参数与结果交给 observer。定义、校验与处理函数都不变。
// 对应 AgentTool.observed(by:)。
//
// 观测用（Benchmark 的"Agent 实际读到了什么"）：运行记录按设计只留结构信息（工具名、摘要、字符数），
// 不含内容，评测要在隔离的合成数据上看到结果正文，只能在工具这一层旁听。应用本身不使用它：
// 不显式调用 Observed / Transcript.Observe，就没有任何地方记录参数与结果的内容。
func (t Tool) Observed(observer Observer) Tool {
	inner := t.handler
	name := t.name
	observed := t
	observed.handler = func(ctx context.Context, arguments Arguments, tool ToolContext) (Output, error) {
		output, err := inner(ctx, arguments, tool)
		if err != nil {
			return output, err
		}
		observer(ctx, TranscriptEntry{Tool: name, Arguments: arguments, Output: output})
		return output, nil
	}
	return observed
}

// Transcript 收集被旁听的工具调用。零值可用。
type Transcript struct {
	mu      sync.Mutex
	entries []TranscriptEntry
}

// Observe 返回同一份目录，其中每个工具的调用都记进这份转录。
func (t *Transcript) Observe(catalog Catalog) Catalog {
	tools := make([]Tool, len(catalog.tools))
	for i, tool := range catalog.tools {
		tools[i] = tool.Observed(func(_ context.Context, entry TranscriptEntry) {
			t.mu.Lock()
			defer t.mu.Unlock()
			t.entries = append(t.entries, entry)
		})
	}
	return Catalog{tools: tools, index: catalog.index}
}

// Entries 返回到目前为止的全部转录，按调用完成的先后。
func (t *Transcript) Entries() []TranscriptEntry {
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([]TranscriptEntry(nil), t.entries...)
}

// Catalog 是一次运行可用的全部工具。顺序固定（模型看到的顺序、摘要都依赖它）。零值是空目录。对应 ToolCatalog。
type Catalog struct {
	tools []Tool
	index map[string]int
}

// NewCatalog 建一份目录。名称重复时返回 DefinitionError。
func NewCatalog(tools ...Tool) (Catalog, error) {
	index := make(map[string]int, len(tools))
	for position, tool := range tools {
		if _, exists := index[tool.name]; exists {
			return Catalog{}, DefinitionError{Kind: DuplicateName, Tool: tool.name}
		}
		index[tool.name] = position
	}
	return Catalog{tools: append([]Tool(nil), tools...), index: index}, nil
}

// Tools 返回全部工具。不要修改返回的切片。
func (c Catalog) Tools() []Tool { return c.tools }

func (c Catalog) IsEmpty() bool { return len(c.tools) == 0 }

// Names 按目录顺序返回工具名。
func (c Catalog) Names() []string {
	names := make([]string, len(c.tools))
	for i, tool := range c.tools {
		names[i] = tool.name
	}
	return names
}

// Tool 按名称查找。
func (c Catalog) Tool(name string) (Tool, bool) {
	position, ok := c.index[name]
	if !ok {
		return Tool{}, false
	}
	return c.tools[position], true
}

// ToolSpecs 是给 llm.Model 的工具定义（投影一）。对应 chatToolSpecs。
func (c Catalog) ToolSpecs() []llm.ToolSpec {
	specs := make([]llm.ToolSpec, len(c.tools))
	for i, tool := range c.tools {
		specs[i] = llm.ToolSpec{Name: tool.name, Description: tool.description, ParametersJSON: tool.parametersJSON}
	}
	return specs
}

// Digest 是工具定义的摘要：名称、读写标记、说明与 schema（键排序后）的 SHA-256。
// 对照实验用它确认各执行器拿到的是同一套工具。
func (c Catalog) Digest() string {
	hasher := sha256.New()
	for _, tool := range c.tools {
		for _, field := range []string{tool.name, string(tool.access), tool.description, tool.schema.canonicalJSON} {
			hasher.Write([]byte(field))
			hasher.Write([]byte{0})
		}
	}
	return hex.EncodeToString(hasher.Sum(nil))
}

// digestSHA256 对应 AgentDigest.sha256。
func digestSHA256(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}
