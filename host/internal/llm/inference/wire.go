// Package inference 是独立的本地推理服务 `amai-inference` 的客户端，并在它上面实现 llm.Model。
//
// 对应 Sources/AmaiInferenceWire/InferenceWire.swift（线上格式，版本 1）、
// Sources/AmaiInferenceClient/InferenceServiceClient.swift 与 RemoteChatModel.swift。
// 服务端是 Sources/AmaiInferenceService（Swift，原样使用 MLX 运行时）；验证记录见
// eval/experiments/E20-mlx-inference-service/README.md。
//
// 线上格式以对话契约为准，不是 OpenAI 兼容的格式：请求是无状态的完整 llm.Request，响应逐条给出事件，
// 前缀缓存、工具调用与 Gemma 的修复都在服务进程里发生。KV cache 属于模型、不属于会话，所以接口上没有会话键；
// 调用方要命中缓存，要做的与进程内相同：同一段对话的 system 逐字节不变、消息只追加。
package inference

import (
	"log/slog"
	"strconv"

	"github.com/Penrose0v0/Amai/host/internal/llm"
)

// WireVersion 是这个客户端实现的线上格式版本。对应 InferenceWire.version。
const WireVersion = 1

// 内容类型在日志里的固定占位。
const redactedLogValue = "[content]"

// Priority 是推理请求的优先级：交互式（用户正在等待的对话）优先于后台（记忆生成）。
type Priority string

const (
	PriorityInteractive Priority = "interactive"
	PriorityBackground  Priority = "background"
)

// Tool 对应 InferenceWire.Tool。
type Tool struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	// JSON Schema（object）的序列化字符串：原样传给模型的对话模板。
	ParametersJSON string `json:"parametersJSON"`
}

// Image 对应 InferenceWire.Image。
type Image struct {
	// JPEG；在 JSON 里是 base64。
	JPEG []byte `json:"jpeg"`
	// 十进制字符串：64 位无符号整数在 JSON 数字里会丢精度。
	PerceptualHash *string `json:"perceptualHash,omitempty"`
}

// Message 对应 InferenceWire.Message。
type Message struct {
	Role   string  `json:"role"`
	Text   string  `json:"text"`
	Images []Image `json:"images,omitempty"`
	// 工具调用的参数读不出来时是空字符串（不是合法的 JSON），必须原样传递。
	ToolCalls     []llm.ToolCall `json:"toolCalls,omitempty"`
	ToolCallID    *string        `json:"toolCallId,omitempty"`
	ToolName      *string        `json:"toolName,omitempty"`
	ProviderState *string        `json:"providerState,omitempty"`
}

// LogValue 不输出消息内容。
func (Message) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Request 对应 InferenceWire.Request。
type Request struct {
	System      string    `json:"system"`
	Tools       []Tool    `json:"tools"`
	Messages    []Message `json:"messages"`
	MaxTokens   *int      `json:"maxTokens,omitempty"`
	Temperature *float32  `json:"temperature,omitempty"`
	Ephemeral   *bool     `json:"ephemeral,omitempty"`
}

// LogValue 不输出请求内容。
func (Request) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// ChatCall 是 `POST /v1/chat` 与 `POST /v1/prepare` 的请求体。对应 InferenceWire.ChatCall。
type ChatCall struct {
	// 模型标签（Hugging Face Hub 的仓库 id）。
	Model string `json:"model"`
	// 缺省为 interactive。
	Priority Priority `json:"priority,omitempty"`
	Request  Request  `json:"request"`
}

// LogValue 只输出模型与优先级。
func (c ChatCall) LogValue() slog.Value {
	return slog.GroupValue(slog.String("model", c.Model), slog.String("priority", string(c.Priority)))
}

// Usage 对应 InferenceWire.Usage。
type Usage struct {
	InputTokens       int `json:"inputTokens"`
	OutputTokens      int `json:"outputTokens"`
	CachedInputTokens int `json:"cachedInputTokens"`
}

// Event 是流式响应里的一行。Type：`text`、`toolCall`、`providerState`、`finished`、`error`。
// `finished` 或 `error` 之后流结束；两者都没有出现就断开的流是不完整的。对应 InferenceWire.Event。
type Event struct {
	Type          string        `json:"type"`
	Text          *string       `json:"text,omitempty"`
	ToolCall      *llm.ToolCall `json:"toolCall,omitempty"`
	ProviderState *string       `json:"providerState,omitempty"`
	Usage         *Usage        `json:"usage,omitempty"`
	Code          *string       `json:"code,omitempty"`
	Message       *string       `json:"message,omitempty"`
}

// LogValue 只输出事件的类型。
func (e Event) LogValue() slog.Value { return slog.StringValue(e.Type) }

// 服务给出的错误代码。对应 InferenceWire.ErrorCode。
const (
	CodeModelNotInstalled = "model_not_installed"
	CodeLoadFailed        = "load_failed"
	CodeGenerationFailed  = "generation_failed"
	CodeCancelled         = "cancelled"
	CodeBadRequest        = "bad_request"
	CodeUnauthorized      = "unauthorized"
	CodeNotFound          = "not_found"
	CodeTooLarge          = "too_large"
	CodeBusy              = "busy"
	CodeInternal          = "internal"
)

// ErrorBody 对应 InferenceWire.ErrorBody。
type ErrorBody struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// ErrorResponse 是非流式接口失败时的响应体。对应 InferenceWire.ErrorResponse。
type ErrorResponse struct {
	Error ErrorBody `json:"error"`
}

// ModelCall 是 `POST /v1/reset` 的请求体：丢掉这个模型的全部对话缓存。
type ModelCall struct {
	Model string `json:"model"`
}

// ResidencyCall 是 `POST /v1/residency` 的请求体。
type ResidencyCall struct {
	Model string `json:"model"`
	// 空闲多少秒后卸载；缺省（null）表示常驻。
	IdleUnloadSeconds *float64 `json:"idleUnloadSeconds,omitempty"`
	WarmUp            *bool    `json:"warmUp,omitempty"`
}

// EmbedKind 是向量的用途：查询与被检索的段落用不同的前缀。
type EmbedKind string

const (
	EmbedQuery   EmbedKind = "query"
	EmbedPassage EmbedKind = "passage"
)

// EmbedCall 是 `POST /v1/embed` 的请求体。
type EmbedCall struct {
	// 缺省为服务的默认向量模型。
	Model *string   `json:"model,omitempty"`
	Texts []string  `json:"texts"`
	Kind  EmbedKind `json:"kind"`
}

// LogValue 不输出要计算向量的文字。
func (c EmbedCall) LogValue() slog.Value {
	return slog.GroupValue(slog.Int("texts", len(c.Texts)), slog.String("kind", string(c.Kind)))
}

// EmbedResponse 对应 InferenceWire.EmbedResponse。
type EmbedResponse struct {
	Identifier string      `json:"identifier"`
	Vectors    [][]float32 `json:"vectors"`
}

// ModelInfo 对应 InferenceWire.ModelInfo。
type ModelInfo struct {
	Tag string `json:"tag"`
	// 写入活动记录 `provider` 字段的标识，例如 `mlx:gemma-4-e4b-it-4bit`。
	Identifier string `json:"identifier"`
	// `chat` 或 `embedding`。
	Kind        string `json:"kind"`
	DisplayName string `json:"displayName"`
	DiskGB      *int   `json:"diskGB,omitempty"`
	MemoryGB    *int   `json:"memoryGB,omitempty"`
	Verified    *bool  `json:"verified,omitempty"`
	Installed   bool   `json:"installed"`
	// 向量模型的加载状态服务没有公开，为 nil。
	Loaded *bool `json:"loaded,omitempty"`
}

// ModelsResponse 对应 InferenceWire.ModelsResponse。
type ModelsResponse struct {
	Models []ModelInfo `json:"models"`
	// 对话缓存的持有维度：恒为 `model`。
	CacheScope string `json:"cacheScope"`
}

// Health 对应 InferenceWire.Health。
type Health struct {
	Status      string `json:"status"`
	WireVersion int    `json:"wireVersion"`
	Backend     string `json:"backend"`
	// 推理闸门此刻是否被占用（有生成、预填充或向量计算在进行）。
	GateBusy bool `json:"gateBusy"`
	// 已经收下、还没有结束的推理请求数（含在闸门前排队的）。
	ActiveRequests int     `json:"activeRequests"`
	UptimeSeconds  float64 `json:"uptimeSeconds"`
	// 是否有交互式请求正在进行、在排队，或刚在 InteractiveWindowSeconds 秒内结束
	// （服务进程里 InferenceGate.interactiveRecentlyActive 的结果）。早于这个字段的服务不给出它（nil）。
	InteractiveRecentlyActive *bool    `json:"interactiveRecentlyActive,omitempty"`
	InteractiveWindowSeconds  *float64 `json:"interactiveWindowSeconds,omitempty"`
}

// NewRequest 把 llm.Request 转成线上格式。对应 InferenceWire.Request.init(_: ChatRequest)。
func NewRequest(request llm.Request) Request {
	wire := Request{
		System: request.System, Tools: make([]Tool, len(request.Tools)), Messages: make([]Message, len(request.Messages)),
		MaxTokens: &request.MaxTokens, Temperature: &request.Temperature, Ephemeral: &request.Ephemeral,
	}
	for index, tool := range request.Tools {
		wire.Tools[index] = Tool{Name: tool.Name, Description: tool.Description, ParametersJSON: tool.ParametersJSON}
	}
	for index, message := range request.Messages {
		item := Message{Role: string(message.Role), Text: message.Text, ToolCalls: message.ToolCalls}
		for _, image := range message.Images {
			wireImage := Image{JPEG: image.JPEG}
			if wireImage.JPEG == nil {
				wireImage.JPEG = []byte{}
			}
			if image.PerceptualHash != nil {
				hash := strconv.FormatUint(*image.PerceptualHash, 10)
				wireImage.PerceptualHash = &hash
			}
			item.Images = append(item.Images, wireImage)
		}
		// llm.Message 用空字符串表示"没有"（Swift 是可选值）：空字符串在线上省略。
		// 服务端把省略的字段读成 nil；Swift 里"有值但为空"与"没有"在这里合成一种。
		if message.ToolCallID != "" {
			item.ToolCallID = &message.ToolCallID
		}
		if message.ToolName != "" {
			item.ToolName = &message.ToolName
		}
		if message.ProviderState != "" {
			item.ProviderState = &message.ProviderState
		}
		wire.Messages[index] = item
	}
	return wire
}

// LLM 把线上格式转回 llm.Request；省略的字段取 llm.DefaultMaxTokens 等缺省值。角色不认识时返回 false。
// 对应 InferenceWire.Request.chatRequest()。客户端自己用不到它：测试里的假服务端、以及将来 Go 写的服务端用。
func (r Request) LLM() (llm.Request, bool) {
	request := llm.Request{System: r.System, MaxTokens: llm.DefaultMaxTokens, Temperature: llm.DefaultTemperature}
	if r.MaxTokens != nil {
		request.MaxTokens = *r.MaxTokens
	}
	if r.Temperature != nil {
		request.Temperature = *r.Temperature
	}
	if r.Ephemeral != nil {
		request.Ephemeral = *r.Ephemeral
	}
	for _, tool := range r.Tools {
		request.Tools = append(request.Tools, llm.ToolSpec{Name: tool.Name, Description: tool.Description, ParametersJSON: tool.ParametersJSON})
	}
	for _, item := range r.Messages {
		role := llm.Role(item.Role)
		if role != llm.RoleUser && role != llm.RoleAssistant && role != llm.RoleTool {
			return llm.Request{}, false
		}
		message := llm.Message{Role: role, Text: item.Text, ToolCalls: item.ToolCalls}
		for _, wireImage := range item.Images {
			image := llm.Image{JPEG: wireImage.JPEG}
			if wireImage.PerceptualHash != nil {
				if hash, err := strconv.ParseUint(*wireImage.PerceptualHash, 10, 64); err == nil {
					image.PerceptualHash = &hash
				}
			}
			message.Images = append(message.Images, image)
		}
		if item.ToolCallID != nil {
			message.ToolCallID = *item.ToolCallID
		}
		if item.ToolName != nil {
			message.ToolName = *item.ToolName
		}
		if item.ProviderState != nil {
			message.ProviderState = *item.ProviderState
		}
		request.Messages = append(request.Messages, message)
	}
	return request, true
}

// NewEvent 把 llm.Event 转成线上格式。llm.UsageUpdate 在版本 1 的线上格式里没有对应的事件，返回 false。
// 对应 InferenceWire.Event.init(_: ChatEvent)。
func NewEvent(event llm.Event) (Event, bool) {
	switch event := event.(type) {
	case llm.TextDelta:
		return Event{Type: "text", Text: &event.Text}, true
	case llm.ToolCallEvent:
		return Event{Type: "toolCall", ToolCall: &event.Call}, true
	case llm.ProviderState:
		return Event{Type: "providerState", ProviderState: &event.State}, true
	case llm.Finished:
		return Event{Type: "finished", Usage: &Usage{
			InputTokens: event.Usage.InputTokens, OutputTokens: event.Usage.OutputTokens, CachedInputTokens: event.Usage.CachedInputTokens,
		}}, true
	default:
		return Event{}, false
	}
}

// LLM 把线上的事件转回 llm.Event；`error` 与不认识的类型（以及缺了对应字段的事件）返回 false。
// 对应 InferenceWire.Event.chatEvent。
func (e Event) LLM() (llm.Event, bool) {
	switch e.Type {
	case "text":
		if e.Text != nil {
			return llm.TextDelta{Text: *e.Text}, true
		}
	case "toolCall":
		if e.ToolCall != nil {
			return llm.ToolCallEvent{Call: *e.ToolCall}, true
		}
	case "providerState":
		if e.ProviderState != nil {
			return llm.ProviderState{State: *e.ProviderState}, true
		}
	case "finished":
		if e.Usage != nil {
			return llm.Finished{Usage: llm.Usage{
				InputTokens: e.Usage.InputTokens, OutputTokens: e.Usage.OutputTokens, CachedInputTokens: e.Usage.CachedInputTokens,
			}}, true
		}
	}
	return nil, false
}
