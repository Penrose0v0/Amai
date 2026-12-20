// Package openaicompat 是 OpenAI Chat Completions 的对话客户端（`stream: true`）。BaseURL 可指向任何兼容该接口的服务，
// 这也是接入其他云端 Provider 的通用途径。
//
// 对应 Sources/AmaiCloud/OpenAIClient.swift 与 OpenAIChat.swift。只实现流式对话（llm.Model）；
// Swift 的非流式 `generate` 没有移植（见 anthropic 包的说明）。
//
//   - 工具结果里的图片：该接口的 tool 消息只能是文字，图片改由紧随其后的一条 user 消息携带；
//   - `finish_reason == "length"` 视为截断，`delta.refusal` 视为拒绝；
//   - `reasoning_effort` 只在配置了时才发送（非推理模型不接受该参数）；
//   - 连接被干净地关闭、但既没有 `finish_reason` 也没有 `[DONE]` 时算流中断，不算完成的一轮。
//
// 手写 net/http，不用官方 SDK（docs/host-client-architecture.md §6.8）。
package openaicompat

import (
	"context"
	"iter"
	"net/http"
	"slices"
	"strconv"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

// DefaultBaseURL 对应 OpenAIClient.defaultBaseURL。
const DefaultBaseURL = "https://api.openai.com/v1"

// ReasoningEfforts 是 `reasoning_effort` 的可选值；空字符串表示不发送。对应 OpenAIClient.reasoningEfforts。
var ReasoningEfforts = []string{"", "minimal", "low", "medium", "high"}

// Config 配置客户端。
type Config struct {
	APIKey string
	// 没有缺省模型，必须给出。
	Model string
	// 空字符串表示不发送 `reasoning_effort`。
	ReasoningEffort string
	// 空字符串时用 DefaultBaseURL。
	BaseURL string
	// nil 时用不带总超时的共享客户端。
	HTTPClient *http.Client
	// 连接上多久没有数据就放弃；0 时为 300 秒。
	IdleTimeout time.Duration
}

// Client 实现 llm.Model。可以并发使用：没有可变状态。
type Client struct {
	apiKey          string
	model           string
	reasoningEffort string
	baseURL         string
	transport       cloudhttp.Transport
}

// New 创建客户端。Key 或模型缺失时客户端在调用时报错。
func New(config Config) *Client {
	baseURL := config.BaseURL
	if baseURL == "" {
		baseURL = DefaultBaseURL
	}
	return &Client{
		apiKey: config.APIKey, model: config.Model, reasoningEffort: config.ReasoningEffort, baseURL: baseURL,
		transport: cloudhttp.Transport{Client: config.HTTPClient, IdleTimeout: config.IdleTimeout},
	}
}

func (c *Client) Identifier() string { return "openai:" + c.model }

// SendsDataOffDevice 按 base URL 判断（domain.IsOnDeviceURL）：指向本机的外部模型服务（Ollama、llama.cpp 等）时为 false。
func (c *Client) SendsDataOffDevice() bool { return !domain.IsOnDeviceURL(c.baseURL) }
func (*Client) SupportsImages() bool       { return true }
func (*Client) SupportsTools() bool        { return true }

// headers 是请求头。没有 Key 时不发 authorization：外部模型服务可以不要求 Key。
func (c *Client) headers() map[string]string {
	headers := map[string]string{"content-type": "application/json"}
	if c.apiKey != "" {
		headers["authorization"] = "Bearer " + c.apiKey
	}
	return headers
}

// missingKey：缺省的 OpenAI 地址必须有 Key；其他地址（外部模型服务）由服务自己决定。
func (c *Client) missingKey() bool { return c.apiKey == "" && c.baseURL == DefaultBaseURL }

// Prepare 实现 llm.Model：云端没有可以提前做的事。
func (*Client) Prepare(context.Context, llm.Request) {}

// Reset 实现 llm.Model：没有与会话绑定的状态。
func (*Client) Reset(context.Context) {}

// Stream 实现 llm.Model。对应 OpenAIClient.stream。
func (c *Client) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		if c.missingKey() {
			yield(nil, &llm.CallError{Kind: llm.KindMissingAPIKey})
			return
		}
		if c.model == "" {
			yield(nil, &llm.CallError{Kind: llm.KindMissingModel})
			return
		}
		body, err := cloudhttp.Marshal(chatBody(request, c.model, c.reasoningEffort))
		if err != nil {
			yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
			return
		}
		httpRequest, err := cloudhttp.NewRequest(ctx, cloudhttp.JoinURL(c.baseURL, "chat/completions"), body, c.headers())
		if err != nil {
			yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
			return
		}

		var parser streamParser
		emit := func(events []llm.Event) bool {
			for _, event := range events {
				if !yield(event, nil) {
					return false
				}
			}
			return true
		}
		err = c.transport.SSE(ctx, httpRequest, cloudhttp.StandardError, func(data string) error {
			events, err := parser.consume(data)
			if !emit(events) {
				return cloudhttp.ErrStopped
			}
			return err
		})
		if err == cloudhttp.ErrStopped {
			return
		}
		if err != nil {
			yield(nil, err)
			return
		}
		// 工具调用与用量在流结束时一并产出。
		events, err := parser.finish()
		if err != nil {
			yield(nil, err)
			return
		}
		emit(events)
	}
}

func imageURLPart(image llm.Image) any {
	return map[string]any{"type": "image_url", "image_url": map[string]any{"url": cloudhttp.DataURL(image)}}
}

// chatBody 构造请求体。对应 OpenAIClient.chatBody。
// 发往服务端的字段必须与 Swift 逐个相同（testdata/spec/llm/bodies.jsonl 是参照）。不发送 temperature。
func chatBody(request llm.Request, model, reasoningEffort string) map[string]any {
	var messages []any
	if request.System != "" {
		messages = append(messages, map[string]any{"role": "system", "content": request.System})
	}
	// 工具结果带的图片要等这一组 tool 消息全部结束后再发，否则会打断 tool 消息与调用的对应关系。
	var pendingImages []llm.Image
	flushImages := func() {
		if len(pendingImages) == 0 {
			return
		}
		content := []any{map[string]any{"type": "text", "text": "Images returned by the tool call(s) above."}}
		for _, image := range pendingImages {
			content = append(content, imageURLPart(image))
		}
		messages = append(messages, map[string]any{"role": "user", "content": content})
		pendingImages = nil
	}
	for _, message := range request.Messages {
		if message.Role != llm.RoleTool {
			flushImages()
		}
		switch message.Role {
		case llm.RoleUser:
			if len(message.Images) == 0 {
				messages = append(messages, map[string]any{"role": "user", "content": message.Text})
			} else {
				content := []any{map[string]any{"type": "text", "text": message.Text}}
				for _, image := range message.Images {
					content = append(content, imageURLPart(image))
				}
				messages = append(messages, map[string]any{"role": "user", "content": content})
			}
		case llm.RoleAssistant:
			item := map[string]any{"role": "assistant", "content": message.Text}
			if len(message.ToolCalls) > 0 {
				calls := make([]any, len(message.ToolCalls))
				for index, call := range message.ToolCalls {
					calls[index] = map[string]any{
						"id": call.ID, "type": "function",
						"function": map[string]any{"name": call.Name, "arguments": call.ArgumentsJSON},
					}
				}
				item["tool_calls"] = calls
			}
			messages = append(messages, item)
		case llm.RoleTool:
			messages = append(messages, map[string]any{"role": "tool", "tool_call_id": message.ToolCallID, "content": message.Text})
			pendingImages = append(pendingImages, message.Images...)
		}
	}
	flushImages()
	if messages == nil {
		messages = []any{}
	}

	body := map[string]any{
		"model":          model,
		"messages":       messages,
		"stream":         true,
		"stream_options": map[string]any{"include_usage": true},
		// 推理模型的推理 token 也计入上限，预留空间。
		"max_completion_tokens": min(64_000, request.MaxTokens+16_000),
	}
	if reasoningEffort != "" {
		body["reasoning_effort"] = reasoningEffort
	}
	if len(request.Tools) > 0 {
		tools := make([]any, len(request.Tools))
		for index, tool := range request.Tools {
			tools[index] = map[string]any{"type": "function", "function": map[string]any{
				"name": tool.Name, "description": tool.Description, "parameters": cloudhttp.Schema(tool),
			}}
		}
		body["tools"] = tools
	}
	return body
}

type pendingCall struct {
	id        string
	name      string
	arguments string
}

// streamParser 解析 Chat Completions 的流式分片。工具调用的名称与参数按 `index` 分片到达，流结束时一并产出。
// 对应 OpenAIStreamParser。
type streamParser struct {
	calls        map[int]*pendingCall
	usage        llm.Usage
	refusal      string
	finishReason string
	hasFinish    bool
	sawChoice    bool
	sawDone      bool
}

func (p *streamParser) consume(data string) ([]llm.Event, error) {
	if data == "[DONE]" {
		p.sawDone = true
		return nil, nil
	}
	chunk, ok := cloudhttp.ParseObject(data)
	if !ok {
		return nil, nil
	}
	if inner, ok := cloudhttp.Object(chunk, "error"); ok {
		message, _ := cloudhttp.String(inner, "message")
		return nil, cloudhttp.CallError(llm.KindBadRequest, 0, cloudhttp.Prefix(message, 200))
	}
	if raw, ok := cloudhttp.Object(chunk, "usage"); ok {
		if value, ok := cloudhttp.Int(raw, "prompt_tokens"); ok {
			p.usage.InputTokens = value
		}
		if value, ok := cloudhttp.Int(raw, "completion_tokens"); ok {
			p.usage.OutputTokens = value
		}
		details, _ := cloudhttp.Object(raw, "prompt_tokens_details")
		if value, ok := cloudhttp.Int(details, "cached_tokens"); ok {
			p.usage.CachedInputTokens = value
		}
	}
	choices, ok := cloudhttp.Objects(chunk, "choices")
	if !ok || len(choices) == 0 {
		return nil, nil
	}
	choice := choices[0]
	p.sawChoice = true
	if reason, ok := cloudhttp.String(choice, "finish_reason"); ok {
		p.finishReason, p.hasFinish = reason, true
	}
	delta, ok := cloudhttp.Object(choice, "delta")
	if !ok {
		return nil, nil
	}
	if text, ok := cloudhttp.String(delta, "refusal"); ok {
		p.refusal += text
	}
	toolCalls, _ := cloudhttp.Objects(delta, "tool_calls")
	for _, call := range toolCalls {
		index, _ := cloudhttp.Int(call, "index")
		if p.calls == nil {
			p.calls = map[int]*pendingCall{}
		}
		pending := p.calls[index]
		if pending == nil {
			pending = &pendingCall{}
			p.calls[index] = pending
		}
		if id, ok := cloudhttp.String(call, "id"); ok && id != "" {
			pending.id = id
		}
		function, _ := cloudhttp.Object(call, "function")
		if name, ok := cloudhttp.String(function, "name"); ok {
			pending.name += name
		}
		if arguments, ok := cloudhttp.String(function, "arguments"); ok {
			pending.arguments += arguments
		}
	}
	if text, ok := cloudhttp.String(delta, "content"); ok && text != "" {
		return []llm.Event{llm.TextDelta{Text: text}}, nil
	}
	return nil, nil
}

// finish 在响应体读完之后调用：给出攒下的工具调用与用量，或者说明这一轮为什么不算完成。
func (p *streamParser) finish() ([]llm.Event, error) {
	if p.refusal != "" {
		return nil, cloudhttp.CallError(llm.KindRefusal, 0, cloudhttp.Prefix(p.refusal, 200))
	}
	if p.hasFinish && p.finishReason == "length" {
		return nil, &llm.CallError{Kind: llm.KindTruncated}
	}
	if !p.sawChoice {
		return nil, &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	// 连接关闭时既没有 `finish_reason` 也没有 `[DONE]`：流是中途断的。此时已经收到的工具调用参数可能只有半截，
	// 绝不能当作完整的一轮交出去（会被执行）；按瞬时的错误处理，由调用方整轮重发。
	if !p.hasFinish && !p.sawDone {
		return nil, &llm.CallError{Kind: llm.KindStreamInterrupted}
	}
	indexes := make([]int, 0, len(p.calls))
	for index := range p.calls {
		indexes = append(indexes, index)
	}
	slices.Sort(indexes)
	var events []llm.Event
	for _, index := range indexes {
		call := p.calls[index]
		if call.name == "" {
			continue
		}
		id := call.id
		if id == "" {
			id = "call_" + strconv.Itoa(index)
		}
		events = append(events, llm.ToolCallEvent{Call: llm.ToolCall{
			ID: id, Name: call.name, ArgumentsJSON: cloudhttp.JSONString(cloudhttp.ParseObjectOrEmpty(call.arguments)),
		}})
	}
	return append(events, llm.Finished{Usage: p.usage}), nil
}
