package anthropic

import (
	"slices"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

// chatBody 构造请求体。对应 AnthropicClient.chatBody。
// 发往服务端的字段必须与 Swift 逐个相同（testdata/spec/llm/bodies.jsonl 是参照）：它决定提示词缓存是否命中。
// 不发送 temperature；request.Ephemeral 对云端没有意义。
func chatBody(request llm.Request, model, effort string) map[string]any {
	body := map[string]any{
		"model": model,
		// 思考 token 计入 max_tokens：在回答所需输出之外预留思考空间。
		"max_tokens":    min(64_000, request.MaxTokens+16_000),
		"stream":        true,
		"cache_control": map[string]any{"type": "ephemeral"},
		"messages":      chatMessages(request.Messages),
	}
	if request.System != "" {
		body["system"] = request.System
	}
	if effort != "" {
		body["output_config"] = map[string]any{"effort": effort}
	}
	if len(request.Tools) > 0 {
		tools := make([]any, len(request.Tools))
		for index, tool := range request.Tools {
			tools[index] = map[string]any{
				"name": tool.Name, "description": tool.Description, "input_schema": cloudhttp.Schema(tool),
			}
		}
		body["tools"] = tools
	}
	return body
}

// 可以原样带回的内容块类型。
var replayableBlockTypes = []string{"thinking", "redacted_thinking", "text", "tool_use"}

type wireMessage struct {
	role    string
	content []any
}

func imageBlock(image llm.Image) any {
	return map[string]any{
		"type":   "image",
		"source": map[string]any{"type": "base64", "media_type": "image/jpeg", "data": cloudhttp.Base64(image.JPEG)},
	}
}

func textOrSpace(text string) string {
	if text == "" {
		return " "
	}
	return text
}

// chatMessages 把消息列表转成 Messages API 的格式。对应 AnthropicClient.chatMessages。
// 工具结果在 Anthropic 的格式里属于 user 消息；同一轮的多个结果必须放在同一条消息里。
func chatMessages(messages []llm.Message) []any {
	var result []wireMessage
	appendUser := func(blocks []any) {
		if last := len(result) - 1; last >= 0 && result[last].role == "user" {
			result[last].content = append(result[last].content, blocks...)
		} else {
			result = append(result, wireMessage{role: "user", content: blocks})
		}
	}
	for _, message := range messages {
		switch message.Role {
		case llm.RoleUser:
			blocks := make([]any, 0, len(message.Images)+1)
			for _, image := range message.Images {
				blocks = append(blocks, imageBlock(image))
			}
			blocks = append(blocks, map[string]any{"type": "text", "text": textOrSpace(message.Text)})
			appendUser(blocks)
		case llm.RoleTool:
			content := []any{map[string]any{"type": "text", "text": textOrSpace(message.Text)}}
			for _, image := range message.Images {
				content = append(content, imageBlock(image))
			}
			appendUser([]any{map[string]any{"type": "tool_result", "tool_use_id": message.ToolCallID, "content": content}})
		case llm.RoleAssistant:
			// 同一个 Provider 产生的内容块原样带回（思考块签名只对原文有效）。
			if blocks, ok := replayedBlocks(message.ProviderState); ok {
				result = append(result, wireMessage{role: "assistant", content: blocks})
				continue
			}
			var blocks []any
			if message.Text != "" {
				blocks = append(blocks, map[string]any{"type": "text", "text": message.Text})
			}
			for _, call := range message.ToolCalls {
				blocks = append(blocks, map[string]any{
					"type": "tool_use", "id": call.ID, "name": call.Name, "input": cloudhttp.Arguments(call),
				})
			}
			if len(blocks) == 0 {
				blocks = append(blocks, map[string]any{"type": "text", "text": " "})
			}
			result = append(result, wireMessage{role: "assistant", content: blocks})
		}
	}
	wire := make([]any, len(result))
	for index, message := range result {
		wire[index] = map[string]any{"role": message.role, "content": message.content}
	}
	return wire
}

// replayedBlocks 解析要带回的内容块：必须是非空的对象数组，且每个块的类型都在允许的范围内。
// 别的 Provider 留下的 ProviderState 不满足这些条件，于是退回到用文字与工具调用重建。
func replayedBlocks(state string) ([]any, bool) {
	if state == "" {
		return nil, false
	}
	value, ok := cloudhttp.ParseTopLevel(state)
	if !ok {
		return nil, false
	}
	objects, ok := cloudhttp.AsObjects(value)
	if !ok || len(objects) == 0 {
		return nil, false
	}
	for _, block := range objects {
		blockType, _ := cloudhttp.String(block, "type")
		if !slices.Contains(replayableBlockTypes, blockType) {
			return nil, false
		}
	}
	return value.([]any), true
}

// streamParser 解析 Messages API 的流式事件：文本增量立即产出，工具调用在其内容块结束时产出，
// `message_stop` 时产出要带回的内容块与用量。对应 AnthropicStreamParser。
type streamParser struct {
	blocks      map[int]map[string]any
	partialJSON map[int]string
	usage       llm.Usage
	stopReason  string
	finished    bool
}

func (p *streamParser) consume(data string) ([]llm.Event, error) {
	event, ok := cloudhttp.ParseObject(data)
	if !ok {
		return nil, nil
	}
	eventType, ok := cloudhttp.String(event, "type")
	if !ok {
		return nil, nil
	}
	switch eventType {
	case "message_start":
		message, _ := cloudhttp.Object(event, "message")
		usage, _ := cloudhttp.Object(message, "usage")
		return p.apply(usage), nil
	case "content_block_start":
		index, hasIndex := cloudhttp.Int(event, "index")
		block, hasBlock := cloudhttp.Object(event, "content_block")
		if !hasIndex || !hasBlock {
			return nil, nil
		}
		if p.blocks == nil {
			p.blocks = map[int]map[string]any{}
		}
		p.blocks[index] = block
		return nil, nil
	case "content_block_delta":
		index, hasIndex := cloudhttp.Int(event, "index")
		delta, hasDelta := cloudhttp.Object(event, "delta")
		if !hasIndex || !hasDelta {
			return nil, nil
		}
		block := p.blocks[index] // 没有对应的块时为 nil：只累积不到块里，文本增量照常产出。
		deltaType, _ := cloudhttp.String(delta, "type")
		switch deltaType {
		case "text_delta":
			text, _ := cloudhttp.String(delta, "text")
			if block != nil {
				previous, _ := cloudhttp.String(block, "text")
				block["text"] = previous + text
			}
			if text != "" {
				return []llm.Event{llm.TextDelta{Text: text}}, nil
			}
		case "input_json_delta":
			partial, _ := cloudhttp.String(delta, "partial_json")
			if p.partialJSON == nil {
				p.partialJSON = map[int]string{}
			}
			p.partialJSON[index] += partial
		case "thinking_delta":
			if block != nil {
				previous, _ := cloudhttp.String(block, "thinking")
				thinking, _ := cloudhttp.String(delta, "thinking")
				block["thinking"] = previous + thinking
			}
		case "signature_delta":
			if block != nil {
				signature, _ := cloudhttp.String(delta, "signature")
				block["signature"] = signature
			}
		}
		return nil, nil
	case "content_block_stop":
		index, hasIndex := cloudhttp.Int(event, "index")
		block := p.blocks[index]
		if blockType, _ := cloudhttp.String(block, "type"); !hasIndex || block == nil || blockType != "tool_use" {
			return nil, nil
		}
		// 工具参数以 JSON 片段流式到达；拼完后必须能解析成对象，否则按空参数处理，由工具报参数错误。
		input := cloudhttp.ParseObjectOrEmpty(p.partialJSON[index])
		block["input"] = input
		id, _ := cloudhttp.String(block, "id")
		name, _ := cloudhttp.String(block, "name")
		return []llm.Event{llm.ToolCallEvent{Call: llm.ToolCall{
			ID: id, Name: name, ArgumentsJSON: cloudhttp.JSONString(input),
		}}}, nil
	case "message_delta":
		delta, _ := cloudhttp.Object(event, "delta")
		if reason, ok := cloudhttp.String(delta, "stop_reason"); ok {
			p.stopReason = reason
		}
		usage, _ := cloudhttp.Object(event, "usage")
		return p.apply(usage), nil
	case "message_stop":
		switch p.stopReason {
		case "refusal":
			return nil, &llm.CallError{Kind: llm.KindRefusal}
		case "max_tokens":
			return nil, &llm.CallError{Kind: llm.KindTruncated}
		}
		p.finished = true
		indexes := make([]int, 0, len(p.blocks))
		for index := range p.blocks {
			indexes = append(indexes, index)
		}
		slices.Sort(indexes)
		ordered := make([]any, len(indexes))
		for position, index := range indexes {
			ordered[position] = p.blocks[index]
		}
		return []llm.Event{llm.ProviderState{State: cloudhttp.JSONString(ordered)}, llm.Finished{Usage: p.usage}}, nil
	case "error":
		inner, _ := cloudhttp.Object(event, "error")
		message, _ := cloudhttp.String(inner, "message")
		errorType, _ := cloudhttp.String(inner, "type")
		switch errorType {
		case "overloaded_error":
			return nil, &llm.CallError{Kind: llm.KindServer, StatusCode: 529}
		case "rate_limit_error":
			return nil, &llm.CallError{Kind: llm.KindRateLimited}
		case "api_error":
			// 流里的 `api_error` 是服务端内部错误（等同 HTTP 500）。
			return nil, &llm.CallError{Kind: llm.KindServer, StatusCode: 500}
		default:
			return nil, cloudhttp.CallError(llm.KindBadRequest, 0, cloudhttp.Prefix(message, 200))
		}
	default:
		return nil, nil
	}
}

// apply 记下服务端报告的用量，并在它变化时给出一个 llm.UsageUpdate（用量全为零时不给）。
// inputTokens 含缓存写入与缓存读取的部分。
func (p *streamParser) apply(raw map[string]any) []llm.Event {
	if raw == nil {
		return nil
	}
	before := p.usage
	cached, hasCached := cloudhttp.Int(raw, "cache_read_input_tokens")
	if hasCached {
		p.usage.CachedInputTokens = cached
	}
	if input, ok := cloudhttp.Int(raw, "input_tokens"); ok {
		creation, _ := cloudhttp.Int(raw, "cache_creation_input_tokens")
		p.usage.InputTokens = input + creation + cached
	}
	if output, ok := cloudhttp.Int(raw, "output_tokens"); ok {
		p.usage.OutputTokens = output
	}
	if p.usage == before || p.usage == (llm.Usage{}) {
		return nil
	}
	return []llm.Event{llm.UsageUpdate{Usage: p.usage}}
}
