package chatgptplan

import (
	"context"
	"errors"
	"iter"
	"net/http"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

// Client 用 ChatGPT 套餐额度调用 Responses API（`store: false`、`stream: true`），支持工具调用与图片。实现 llm.Model。
// 服务端不保存会话，每次发送完整的输入项列表。对应 ChatGPTPlanClient 的对话实现（SubscriptionChat.swift）。
//
//   - `POST {APIBase}/responses`，系统提示放 `instructions`（不能用 system 角色消息），
//     不发送 temperature / max_output_tokens 等不支持的字段；
//   - 只有收到 `response.completed` 才算成功；
//   - 访问令牌过期（401）：刷新一次后重发，仍然 401 就要求重新登录；
//   - 429 是套餐额度用尽，等几秒不会好，不是瞬时失败。
//
// Swift 的非流式 `generate`（含结构化输出与"不支持 Schema 时退回"的逻辑）没有移植。
type Client struct {
	session         *Session
	model           string
	reasoningEffort string
	transport       cloudhttp.Transport
}

// ClientConfig 配置 Client。
type ClientConfig struct {
	// 订阅模型的 slug（来自 Session.ListModels）。
	Model string
	// Responses API 的 `reasoning.effort`（low / medium / high……）；空字符串表示不发送，用模型自己的默认值。
	ReasoningEffort string
	// nil 时用不带总超时的共享客户端。
	HTTPClient *http.Client
	// 连接上多久没有数据就放弃；0 时为 300 秒。
	IdleTimeout time.Duration
}

// NewClient 创建客户端。session 由 Host 里所有用到 ChatGPT 订阅的地方共用（见 Session）。
func NewClient(session *Session, config ClientConfig) *Client {
	return &Client{
		session: session, model: config.Model, reasoningEffort: config.ReasoningEffort,
		transport: cloudhttp.Transport{Client: config.HTTPClient, IdleTimeout: config.IdleTimeout},
	}
}

func (c *Client) Identifier() string     { return "chatgpt-plan:" + c.model }
func (*Client) SendsDataOffDevice() bool { return true }
func (*Client) SupportsImages() bool     { return true }
func (*Client) SupportsTools() bool      { return true }

// Prepare 实现 llm.Model：云端没有可以提前做的事。
func (*Client) Prepare(context.Context, llm.Request) {}

// Reset 实现 llm.Model：没有与会话绑定的状态。
func (*Client) Reset(context.Context) {}

// Stream 实现 llm.Model。对应 ChatGPTPlanClient.stream。
func (c *Client) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	return func(yield func(llm.Event, error) bool) {
		if strings.TrimFunc(c.model, func(r rune) bool { return r == ' ' || r == '\t' }) == "" {
			yield(nil, &llm.CallError{Kind: llm.KindMissingModel})
			return
		}
		body, err := cloudhttp.Marshal(chatBody(request, c.model, c.reasoningEffort))
		if err != nil {
			yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
			return
		}
		token, err := c.session.AccessTokenForInference(ctx)
		if err != nil {
			yield(nil, err)
			return
		}
		refreshed := false
		for {
			produced := false
			httpRequest, err := cloudhttp.NewRequest(ctx, cloudhttp.JoinURL(c.session.config.APIBase, "responses"), body, map[string]string{
				"authorization": "Bearer " + token,
				"content-type":  "application/json",
				"accept":        "text/event-stream",
			})
			if err != nil {
				yield(nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err})
				return
			}
			var parser streamParser
			err = c.transport.SSE(ctx, httpRequest, func(status int, data []byte) *llm.CallError {
				if status == http.StatusUnauthorized {
					return &llm.CallError{Kind: llm.KindUnauthorized, StatusCode: status}
				}
				return mapError(status, data)
			}, func(data string) error {
				events, err := parser.consume(data)
				for _, event := range events {
					produced = true
					if !yield(event, nil) {
						return cloudhttp.ErrStopped
					}
				}
				return err
			})
			if err == cloudhttp.ErrStopped {
				return
			}
			var failure *llm.CallError
			if errors.As(err, &failure) && failure.Kind == llm.KindUnauthorized {
				if !refreshed && !produced {
					// 访问令牌过期：刷新一次后重发。
					refreshed = true
					if token, err = c.session.ForceRefresh(ctx); err != nil {
						yield(nil, err)
						return
					}
					continue
				}
				yield(nil, signInRequired("ChatGPT rejected the current sign-in"))
				return
			}
			if err != nil {
				yield(nil, err)
				return
			}
			if !parser.finished {
				// 响应流在 response.completed 之前结束。
				yield(nil, &llm.CallError{Kind: llm.KindStreamInterrupted})
			}
			return
		}
	}
}

func inputImages(images []llm.Image) []any {
	items := make([]any, len(images))
	for index, image := range images {
		items[index] = map[string]any{"type": "input_image", "image_url": cloudhttp.DataURL(image)}
	}
	return items
}

// chatBody 构造请求体。对应 ChatGPTPlanClient.chatBody。
// 发往服务端的字段必须与 Swift 逐个相同（testdata/spec/llm/bodies.jsonl 是参照）。
func chatBody(request llm.Request, model, reasoningEffort string) map[string]any {
	input := []any{}
	var pendingImages []llm.Image
	// 工具结果带的图片要等这一组结果全部结束后再发，由一条 user 消息携带。
	flushImages := func() {
		if len(pendingImages) == 0 {
			return
		}
		content := append([]any{map[string]any{"type": "input_text", "text": "Images returned by the tool call(s) above."}}, inputImages(pendingImages)...)
		input = append(input, map[string]any{"role": "user", "content": content})
		pendingImages = nil
	}
	for _, message := range request.Messages {
		if message.Role != llm.RoleTool {
			flushImages()
		}
		switch message.Role {
		case llm.RoleUser:
			content := append([]any{map[string]any{"type": "input_text", "text": message.Text}}, inputImages(message.Images)...)
			input = append(input, map[string]any{"role": "user", "content": content})
		case llm.RoleAssistant:
			if message.Text != "" {
				input = append(input, map[string]any{
					"role": "assistant", "content": []any{map[string]any{"type": "output_text", "text": message.Text}},
				})
			}
			for _, call := range message.ToolCalls {
				input = append(input, map[string]any{
					"type": "function_call", "call_id": call.ID, "name": call.Name, "arguments": call.ArgumentsJSON,
				})
			}
		case llm.RoleTool:
			input = append(input, map[string]any{"type": "function_call_output", "call_id": message.ToolCallID, "output": message.Text})
			pendingImages = append(pendingImages, message.Images...)
		}
	}
	flushImages()

	body := map[string]any{
		"model":        model,
		"instructions": request.System,
		"input":        input,
		"store":        false,
		"stream":       true,
	}
	if reasoningEffort != "" {
		body["reasoning"] = map[string]any{"effort": reasoningEffort}
	}
	if len(request.Tools) > 0 {
		// Responses API 的函数工具缺省按严格模式处理：所有字段都必须给出，可选字段无法省略。
		// 我们的工具用「不给 id」表示新建，严格模式下模型只能给一个空的 id，写入就变成更新、找不到对象。
		// 参数校验由工具自己完成（与其他来源一致），这里明确关掉严格模式。
		tools := make([]any, len(request.Tools))
		for index, tool := range request.Tools {
			tools[index] = map[string]any{
				"type": "function", "name": tool.Name, "description": tool.Description,
				"parameters": cloudhttp.Schema(tool), "strict": false,
			}
		}
		body["tools"] = tools
	}
	return body
}

// streamParser 解析 Responses API 的流式事件：文本增量、完成的函数调用项、以 `response.completed` 为成功信号。
// 对应 ResponsesStreamParser。
type streamParser struct {
	finished bool
	sawText  bool
}

func (p *streamParser) consume(data string) ([]llm.Event, error) {
	if data == "[DONE]" {
		return nil, nil
	}
	event, ok := cloudhttp.ParseObject(data)
	if !ok {
		return nil, nil
	}
	eventType, ok := cloudhttp.String(event, "type")
	if !ok {
		return nil, nil
	}
	switch eventType {
	case "response.output_text.delta":
		delta, _ := cloudhttp.String(event, "delta")
		if delta == "" {
			return nil, nil
		}
		p.sawText = true
		return []llm.Event{llm.TextDelta{Text: delta}}, nil
	case "response.output_item.done":
		item, ok := cloudhttp.Object(event, "item")
		if itemType, _ := cloudhttp.String(item, "type"); !ok || itemType != "function_call" {
			return nil, nil
		}
		raw, _ := cloudhttp.String(item, "arguments")
		id, ok := cloudhttp.String(item, "call_id")
		if !ok {
			id, _ = cloudhttp.String(item, "id")
		}
		name, _ := cloudhttp.String(item, "name")
		return []llm.Event{llm.ToolCallEvent{Call: llm.ToolCall{
			ID: id, Name: name, ArgumentsJSON: cloudhttp.JSONString(cloudhttp.ParseObjectOrEmpty(raw)),
		}}}, nil
	case "response.completed":
		p.finished = true
		response, _ := cloudhttp.Object(event, "response")
		usage, _ := cloudhttp.Object(response, "usage")
		var events []llm.Event
		// 有的路由不发增量，只在完成事件里给出全文。
		if !p.sawText {
			if text := outputText(response); text != "" {
				events = append(events, llm.TextDelta{Text: text})
			}
		}
		input, _ := cloudhttp.Int(usage, "input_tokens")
		output, _ := cloudhttp.Int(usage, "output_tokens")
		details, _ := cloudhttp.Object(usage, "input_tokens_details")
		cached, _ := cloudhttp.Int(details, "cached_tokens")
		return append(events, llm.Finished{Usage: llm.Usage{InputTokens: input, OutputTokens: output, CachedInputTokens: cached}}), nil
	case "response.failed":
		response, _ := cloudhttp.Object(event, "response")
		failure, _ := cloudhttp.Object(response, "error")
		code, _ := cloudhttp.String(failure, "code")
		message, _ := cloudhttp.String(failure, "message")
		return nil, mapCode(code, message, 0)
	case "response.incomplete":
		return nil, &llm.CallError{Kind: llm.KindTruncated}
	case "error":
		nested, _ := cloudhttp.Object(event, "error")
		code, ok := cloudhttp.String(event, "code")
		if !ok {
			code, _ = cloudhttp.String(nested, "code")
		}
		message, ok := cloudhttp.String(event, "message")
		if !ok {
			message, _ = cloudhttp.String(nested, "message")
		}
		return nil, mapCode(code, message, 0)
	default:
		return nil, nil
	}
}

// outputText 把完成事件里各输出项的 output_text 拼起来。对应 SSEParser.outputText。
func outputText(response map[string]any) string {
	output, _ := cloudhttp.Objects(response, "output")
	var text strings.Builder
	for _, item := range output {
		content, _ := cloudhttp.Objects(item, "content")
		for _, part := range content {
			if partType, _ := cloudhttp.String(part, "type"); partType == "output_text" {
				if value, ok := cloudhttp.String(part, "text"); ok {
					text.WriteString(value)
				}
			}
		}
	}
	return text.String()
}

// mapError 把一个失败的 HTTP 响应归类。对应 ChatGPTPlanClient.mapError。
func mapError(status int, data []byte) *llm.CallError {
	object, _ := cloudhttp.ParseObject(string(data))
	failure, _ := cloudhttp.Object(object, "error")
	code, _ := cloudhttp.String(failure, "code")
	message, ok := cloudhttp.String(failure, "message")
	if !ok {
		message, _ = cloudhttp.String(object, "detail")
	}
	return mapCode(code, message, status)
}

// mapCode 按 SIWC 的错误码映射（errors-and-recovery 页），没有认识的错误码时按 HTTP 状态码。对应 ChatGPTPlanClient.mapCode。
//
// Swift 的错误里带的是本地化的界面文字；这里只带类别，界面文字由 Client 按类别给出。
// 服务端给的说明（截断到 160 个字符）在 Swift 保留它的那些情况下挂在错误上（cloudhttp.MessageOf）。
func mapCode(code, message string, status int) *llm.CallError {
	short := cloudhttp.Prefix(message, 160)
	switch code {
	case "subscription_sharing_usage_limit_exceeded":
		return &llm.CallError{Kind: llm.KindUsageLimit, StatusCode: status}
	case "subscription_sharing_user_not_eligible":
		return cloudhttp.CallError(llm.KindPlanNotEligible, status, short)
	case "subscription_sharing_invalid_user":
		return &llm.CallError{Kind: llm.KindSignInRequired, StatusCode: status}
	case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
		return &llm.CallError{Kind: llm.KindServer, StatusCode: 503}
	case "subscription_sharing_unsupported_capability":
		return cloudhttp.CallError(llm.KindBadRequest, status, short)
	case "subscription_sharing_route_not_supported", "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
		return cloudhttp.CallError(llm.KindBadRequest, status, code)
	case "server_error":
		// 流里的 `response.failed` / `error` 事件报告的服务端内部错误，等同 HTTP 500。
		return &llm.CallError{Kind: llm.KindServer, StatusCode: 500}
	}
	switch {
	case status == http.StatusUnauthorized:
		return &llm.CallError{Kind: llm.KindSignInRequired, StatusCode: status}
	case status == http.StatusForbidden:
		return cloudhttp.CallError(llm.KindBadRequest, status, short)
	case status == http.StatusTooManyRequests:
		return cloudhttp.CallError(llm.KindUsageLimit, status, short)
	case status == http.StatusRequestTimeout || (status >= 500 && status <= 599):
		return &llm.CallError{Kind: llm.KindServer, StatusCode: status}
	default:
		return cloudhttp.CallError(llm.KindBadRequest, status, short)
	}
}
