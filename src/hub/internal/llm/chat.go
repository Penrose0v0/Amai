// Package llm 是对话式模型调用的统一契约：消息、请求、流式事件与 Model 接口，
// 以及装在模型出口上的外发闸门（egress.go）和"瞬时失败"的错误分类（errors.go）。
//
// 对应 Swift 的 Sources/AmaiCore/ChatModel.swift 与 EgressGate.swift。这个包只有接口与测试替身
// （llmtest），不含任何真实的云端或本地模型客户端。
//
// 请求是无状态的：每次给出完整的 system、工具定义与消息列表。消息列表只追加、不改写，
// 这样云端可以命中前缀缓存，本地实现可以把上一轮的 KV cache 接着用。
package llm

import (
	"bytes"
	"context"
	"iter"
	"log/slog"
	"slices"
	"strings"
)

// 内容类型在日志里的固定占位：误把它们传给 slog 也不会泄漏内容。
const redactedLogValue = "[content]"

// ToolSpec 是一个可被模型调用的工具。ParametersJSON 是 JSON Schema（object）的序列化字符串。
// 对应 ChatToolSpec。
type ToolSpec struct {
	Name           string
	Description    string
	ParametersJSON string
}

// ToolCall 是模型发出的一次工具调用。ArgumentsJSON 是参数对象的 JSON 字符串。对应 ChatToolCall。
type ToolCall struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	ArgumentsJSON string `json:"argumentsJSON"`
}

// LogValue 不输出参数内容。
func (ToolCall) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Image 是随消息发送的一张图片（JPEG）。PerceptualHash 用于判断"屏幕没变"。对应 ChatImage。
type Image struct {
	JPEG           []byte
	PerceptualHash *uint64
}

// Equal 按内容比较。
func (i Image) Equal(o Image) bool {
	if !bytes.Equal(i.JPEG, o.JPEG) {
		return false
	}
	if (i.PerceptualHash == nil) != (o.PerceptualHash == nil) {
		return false
	}
	return i.PerceptualHash == nil || *i.PerceptualHash == *o.PerceptualHash
}

// Role 是消息的角色。
type Role string

const (
	RoleUser      Role = "user"
	RoleAssistant Role = "assistant"
	// RoleTool 是工具结果。ToolCallID 指向它回答的那次调用。
	RoleTool Role = "tool"
)

// Message 对应 ChatMessage。Swift 里的可选字段（toolCallId、toolName、providerState）在这里用空字符串表示"没有"。
type Message struct {
	Role   Role
	Text   string
	Images []Image
	// 仅 assistant：这一轮发出的工具调用。
	ToolCalls []ToolCall
	// 仅 tool。
	ToolCallID string
	ToolName   string
	// 仅 assistant：Provider 要求原样带回的内容（例如 Anthropic 的思考块及其签名）。
	// 对其他 Provider 没有意义，换模型后被忽略。
	ProviderState string
}

// LogValue 不输出消息内容。
func (Message) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Equal 按内容比较；nil 与空切片等价。
func (m Message) Equal(o Message) bool {
	return m.Role == o.Role && m.Text == o.Text && m.ToolCallID == o.ToolCallID && m.ToolName == o.ToolName &&
		m.ProviderState == o.ProviderState && slices.Equal(m.ToolCalls, o.ToolCalls) &&
		slices.EqualFunc(m.Images, o.Images, Image.Equal)
}

// UserMessage 对应 ChatMessage.user。
func UserMessage(text string, images ...Image) Message {
	return Message{Role: RoleUser, Text: text, Images: images}
}

// AssistantMessage 对应 ChatMessage.assistant。
func AssistantMessage(text string, calls ...ToolCall) Message {
	return Message{Role: RoleAssistant, Text: text, ToolCalls: calls}
}

// ToolMessage 对应 ChatMessage.tool。
func ToolMessage(text string, call ToolCall, images ...Image) Message {
	return Message{Role: RoleTool, Text: text, Images: images, ToolCallID: call.ID, ToolName: call.Name}
}

// Swift 的 ChatRequest 初始化器的默认值。Go 没有默认参数，调用方按需取用。
const (
	DefaultMaxTokens   = 2048
	DefaultTemperature = float32(0.3)
)

// Request 对应 ChatRequest。
type Request struct {
	// 固定前缀：身份与规则。同一会话内必须字节一致，否则缓存失效。
	System      string
	Tools       []ToolSpec
	Messages    []Message
	MaxTokens   int
	Temperature float32
	// 一次性请求（快速文本操作）：不读也不写会话缓存，避免顶掉正在进行的对话的 KV cache。
	Ephemeral bool
}

// LogValue 不输出请求内容。
func (Request) LogValue() slog.Value { return slog.StringValue(redactedLogValue) }

// Equal 按内容比较；nil 与空切片等价。
func (r Request) Equal(o Request) bool {
	return r.System == o.System && r.MaxTokens == o.MaxTokens && r.Temperature == o.Temperature &&
		r.Ephemeral == o.Ephemeral && slices.Equal(r.Tools, o.Tools) &&
		slices.EqualFunc(r.Messages, o.Messages, Message.Equal)
}

// Usage 对应 ChatUsage。
type Usage struct {
	InputTokens  int
	OutputTokens int
	// 命中缓存的输入 token（云端的 prompt cache；本地为复用的 KV cache 是否命中，命中时为非零）。
	CachedInputTokens int
}

// Event 是流式生成的一个事件。对应 ChatEvent，外加 UsageUpdate。
type Event interface{ isEvent() }

// TextDelta 是一段文字增量。
type TextDelta struct{ Text string }

// ToolCallEvent 是一次**完整的**工具调用（不暴露参数增量）。
type ToolCallEvent struct{ Call ToolCall }

// ProviderState 是这一轮 assistant 消息需要原样带回的 Provider 内容（见 Message.ProviderState）。在 Finished 之前发出。
type ProviderState struct{ State string }

// UsageUpdate 是这一次调用到目前为止的用量（累计值，后到的取代先到的）。可以不发。
//
// Swift 的契约里用量只随 finished 到达，中途失败的调用消耗了多少无从得知。Go 侧让实现在知道时提前报告
// （例如流开头就给出输入 token 的 Provider），执行器据此把被重试的调用的实际消耗计入用量。
// 流正常结束时以 Finished 里的用量为准。
type UsageUpdate struct{ Usage Usage }

// Finished 表示一轮生成正常结束。之后流关闭。它不带结束原因：截断与拒绝由实现以错误表达。
type Finished struct{ Usage Usage }

func (TextDelta) isEvent()     {}
func (ToolCallEvent) isEvent() {}
func (ProviderState) isEvent() {}
func (UsageUpdate) isEvent()   {}
func (Finished) isEvent()      {}

// Model 对应 ChatModel 协议。实现必须可以并发使用。
type Model interface {
	// 例如 `anthropic:claude-opus-5-5`、`openai:gpt-x`。
	Identifier() string
	// 只调用本机服务（回环地址）的实现为 false；把内容发出本机的实现必须为 true。
	SendsDataOffDevice() bool
	SupportsImages() bool
	SupportsTools() bool

	// Stream 流式生成一轮。
	//
	// 返回的序列依次给出事件（错误为 nil）；失败时给出一次 (nil, err) 后结束。正常结束的流以 Finished 收尾；
	// 没有 Finished、也没有错误就结束的流是"中断的流"（见 IncompleteStream）。
	// 取消：取消 ctx，或者停止迭代。实现在 ctx 取消后应当尽快以 ctx.Err() 结束。
	Stream(ctx context.Context, request Request) iter.Seq2[Event, error]

	// Prepare 在用户提交之前提前做能做的事（加载模型、把已经确定的前缀算进缓存）。
	//
	// request.Messages 的最后一条如果是 user 消息，表示"接下来要发的那条消息会以这段文字开头"；
	// 之后真正的请求必须只在它后面追加，前缀才用得上。没有这种能力的实现什么都不做。
	Prepare(ctx context.Context, request Request)

	// Reset 在用户离开当前会话时调用，释放与它绑定的状态（本地的 KV cache）。对应 resetConversation。
	Reset(ctx context.Context)
}

// Complete 是不需要流式输出时的便捷调用：返回完整文本（忽略工具调用）。对应 ChatModel.complete。
func Complete(ctx context.Context, model Model, request Request) (string, error) {
	var text strings.Builder
	for event, err := range model.Stream(ctx, request) {
		if err != nil {
			return "", err
		}
		if delta, ok := event.(TextDelta); ok {
			text.WriteString(delta.Text)
		}
	}
	return text.String(), nil
}
