package anthropic

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
)

// 移植自 Tests/AmaiCloudTests 里与 Anthropic 流式对话有关的用例（CloudChatTests.swift、TransientFailureTests.swift、
// CloudClientTests.swift 中不依赖非流式 generate 的部分）。URLProtocol 桩换成 httptest 的假服务端。

var memoryTool = llm.ToolSpec{
	Name: "search_memory", Description: "Search memory.",
	ParametersJSON: `{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}`,
}

func client(server *clienttest.Server, effort string) *Client {
	return New(Config{APIKey: "sk-test", Model: DefaultModel, Effort: effort, BaseURL: server.URL})
}

func callError(t *testing.T, err error) *llm.CallError {
	t.Helper()
	var call *llm.CallError
	if !errors.As(err, &call) {
		t.Fatalf("expected an llm.CallError, got %v", err)
	}
	return call
}

var fullStream = []string{
	`{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":300,"cache_creation_input_tokens":5}}}`,
	`{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}`,
	`{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig123"}}`,
	`{"type":"content_block_stop","index":0}`,
	`{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`,
	`{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"我查"}}`,
	`{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"一下。"}}`,
	`{"type":"content_block_stop","index":1}`,
	`{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"search_memory","input":{}}}`,
	`{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"que"}}`,
	`{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"ry\":\"论文\"}"}}`,
	`{"type":"content_block_stop","index":2}`,
	`{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}`,
	`{"type":"message_stop"}`,
}

// "Anthropic chat: streamed text, thinking and tool call; request carries tools, caching and no sampling params"
// 外加 "Anthropic: headers, structured output and effort in the request" 里的 URL 与请求头。
func TestStreamTextThinkingAndToolCall(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(fullStream...)})
	model := client(server, "medium")
	if model.Identifier() != "anthropic:claude-opus-5-5" || !model.SendsDataOffDevice() || !model.SupportsImages() || !model.SupportsTools() {
		t.Errorf("identifier %q or capabilities are wrong", model.Identifier())
	}
	events, err := clienttest.Collect(model.Stream(context.Background(), llm.Request{
		System: "sys", Tools: []llm.ToolSpec{memoryTool}, Messages: []llm.Message{llm.UserMessage("上周投了哪个会议？")},
		MaxTokens: 1000, Temperature: 0.3,
	}))
	if err != nil {
		t.Fatal(err)
	}
	usage := llm.Usage{InputTokens: 325, OutputTokens: 42, CachedInputTokens: 300}
	// 用量在知道时提前报告（Swift 没有这类事件）：message_start 一次，message_delta 一次。
	if events[0] != (llm.UsageUpdate{Usage: llm.Usage{InputTokens: 325, CachedInputTokens: 300}}) {
		t.Errorf("first event %#v", events[0])
	}
	rest, last := clienttest.WithoutUsageUpdates(events)
	if last == nil || *last != usage {
		t.Errorf("last usage update %v", last)
	}
	if len(rest) != 5 || rest[0] != (llm.TextDelta{Text: "我查"}) || rest[1] != (llm.TextDelta{Text: "一下。"}) {
		t.Fatalf("events %#v", rest)
	}
	call := rest[2].(llm.ToolCallEvent).Call
	if call.ID != "toolu_1" || call.Name != "search_memory" || call.ArgumentsJSON != `{"query":"论文"}` {
		t.Errorf("tool call %#v", call)
	}
	state := rest[3].(llm.ProviderState).State
	if !strings.Contains(state, "sig123") || !strings.Contains(state, "toolu_1") {
		t.Errorf("provider state %s", state)
	}
	if rest[4] != (llm.Finished{Usage: usage}) {
		t.Errorf("finished %#v", rest[4])
	}

	sent := server.Requests()[0]
	if sent.Method != "POST" || sent.Path != "/v1/messages" {
		t.Errorf("%s %s", sent.Method, sent.Path)
	}
	if sent.Header.Get("x-api-key") != "sk-test" || sent.Header.Get("anthropic-version") != "2023-06-01" ||
		sent.Header.Get("content-type") != "application/json" {
		t.Errorf("headers %v", sent.Header)
	}
	body := sent.JSON(t)
	if body["stream"] != true || body["model"] != "claude-opus-5-5" || body["system"] != "sys" {
		t.Errorf("body %v", body)
	}
	if !reflect.DeepEqual(body["cache_control"], map[string]any{"type": "ephemeral"}) {
		t.Errorf("cache_control %v", body["cache_control"])
	}
	if !reflect.DeepEqual(body["output_config"], map[string]any{"effort": "medium"}) {
		t.Errorf("output_config %v", body["output_config"])
	}
	if _, ok := body["temperature"]; ok {
		t.Error("temperature was sent")
	}
	if _, ok := body["thinking"]; ok {
		t.Error("thinking was sent")
	}
	if body["max_tokens"] != float64(17_000) {
		t.Errorf("max_tokens %v", body["max_tokens"])
	}
	tool := body["tools"].([]any)[0].(map[string]any)
	if tool["name"] != "search_memory" || tool["input_schema"].(map[string]any)["type"] != "object" {
		t.Errorf("tools %v", body["tools"])
	}

	// 下一轮：assistant 的内容块原样带回，工具结果（含图片）放在一条 user 消息里。
	followUp := chatMessages([]llm.Message{
		llm.UserMessage("上周投了哪个会议？"),
		{Role: llm.RoleAssistant, Text: "我查一下。", ToolCalls: []llm.ToolCall{call}, ProviderState: state},
		llm.ToolMessage("CHI 2027", call, llm.Image{JPEG: []byte{0xFF, 0xD8}}),
	})
	if len(followUp) != 3 {
		t.Fatalf("%d messages", len(followUp))
	}
	types := func(blocks any) []string {
		var result []string
		for _, block := range blocks.([]any) {
			result = append(result, block.(map[string]any)["type"].(string))
		}
		return result
	}
	assistant := followUp[1].(map[string]any)["content"]
	if !reflect.DeepEqual(types(assistant), []string{"thinking", "text", "tool_use"}) {
		t.Errorf("assistant blocks %v", types(assistant))
	}
	if assistant.([]any)[0].(map[string]any)["signature"] != "sig123" {
		t.Error("the signature was not carried back")
	}
	result := followUp[2].(map[string]any)["content"].([]any)[0].(map[string]any)
	if result["type"] != "tool_result" || result["tool_use_id"] != "toolu_1" ||
		!reflect.DeepEqual(types(result["content"]), []string{"text", "image"}) {
		t.Errorf("tool result %v", result)
	}
}

// "Anthropic chat: HTTP errors and refusals surface as CloudError without the key"
func TestHTTPErrorsAndRefusals(t *testing.T) {
	server := clienttest.NewServer(t,
		clienttest.Response{Status: 401, Body: `{"error":{"message":"invalid x-api-key"}}`},
		clienttest.Response{Body: clienttest.SSE(`{"type":"message_delta","delta":{"stop_reason":"refusal"}}`, `{"type":"message_stop"}`)},
		clienttest.Response{Body: clienttest.SSE(`{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}`, `{"type":"message_stop"}`)},
	)
	model := New(Config{APIKey: "sk-secret", Model: DefaultModel, Effort: DefaultEffort, BaseURL: server.URL})
	_, err := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	call := callError(t, err)
	if call.Kind != llm.KindUnauthorized || call.StatusCode != 401 || cloudhttp.MessageOf(err) != "invalid x-api-key" {
		t.Errorf("%v", err)
	}
	if strings.Contains(fmt.Sprintf("%v %+v", err, err), "sk-secret") {
		t.Error("the key appears in the error")
	}
	_, err = clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	if callError(t, err).Kind != llm.KindRefusal {
		t.Errorf("%v", err)
	}
	// "Anthropic: refusal and max_tokens stop reasons are errors" 的流式对应。
	_, err = clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	if callError(t, err).Kind != llm.KindTruncated {
		t.Errorf("%v", err)
	}
}

// "missing key or model fails before any request"
func TestMissingKeyOrModelFailsBeforeAnyRequest(t *testing.T) {
	server := clienttest.NewServer(t)
	_, err := clienttest.Collect(New(Config{Model: DefaultModel, BaseURL: server.URL}).Stream(context.Background(), clienttest.Hello))
	if callError(t, err).Kind != llm.KindMissingAPIKey {
		t.Errorf("%v", err)
	}
	_, err = clienttest.Collect(New(Config{APIKey: "k", BaseURL: server.URL}).Stream(context.Background(), clienttest.Hello))
	if callError(t, err).Kind != llm.KindMissingModel {
		t.Errorf("%v", err)
	}
	if len(server.Requests()) != 0 {
		t.Error("a request was sent")
	}
}

// "streaming: 429 with Retry-After in seconds is a transient failure that carries the wait"
func TestStreamingRateLimitWithRetryAfter(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Status: 429, Body: "{}", Header: map[string]string{"Retry-After": "7"}})
	_, err := clienttest.Collect(client(server, DefaultEffort).Stream(context.Background(), clienttest.Hello))
	if call := callError(t, err); call.Kind != llm.KindRateLimited || call.RetryAfter != 7*time.Second {
		t.Errorf("%v", err)
	}
	if retry := llm.ClassifyRetry(err); retry != (llm.Retry{Retryable: true, After: 7 * time.Second}) {
		t.Errorf("%+v", retry)
	}
	// 这一层自己不重试。
	if len(server.Requests()) != 1 {
		t.Errorf("%d requests", len(server.Requests()))
	}
}

// "streaming: a connection failure before the response is a transient network error"
func TestStreamingConnectionFailure(t *testing.T) {
	server := clienttest.NewServer(t)
	model := client(server, DefaultEffort)
	server.Close()
	events, err := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	if callError(t, err).Kind != llm.KindNetwork || !llm.ClassifyRetry(err).Retryable || len(events) != 0 {
		t.Errorf("%v after %d events", err, len(events))
	}
}

// "streaming: 401 and 400 are not transient"
func TestStreamingPermanentErrors(t *testing.T) {
	for _, status := range []int{401, 400} {
		server := clienttest.NewServer(t, clienttest.Response{
			Status: status, Body: `{"error":{"message":"no"}}`, Header: map[string]string{"Retry-After": "1"},
		})
		_, err := clienttest.Collect(client(server, DefaultEffort).Stream(context.Background(), clienttest.Hello))
		if retry := llm.ClassifyRetry(err); retry != (llm.Retry{}) || callError(t, err).RetryAfter != 0 {
			t.Errorf("%d: %+v", status, retry)
		}
		if len(server.Requests()) != 1 {
			t.Errorf("%d: %d requests", status, len(server.Requests()))
		}
	}
}

var cutStream = []string{
	`{"type":"message_start","message":{"usage":{"input_tokens":20,"cache_read_input_tokens":300,"cache_creation_input_tokens":5,"output_tokens":1}}}`,
	`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
	`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"我先"}}`,
	`{"type":"content_block_stop","index":0}`,
	`{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"upsert_activity","input":{}}}`,
	`{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"title\":\"写"}}`,
}

// "Anthropic streaming: a stream cut after a partial tool call is transient and carries the usage already reported"
// 两种断法：响应体干净地结束（没有 message_stop），与连接中途断开。
func TestStreamCutMidToolCall(t *testing.T) {
	for _, abort := range []bool{false, true} {
		server := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(cutStream...), Abort: abort})
		events, err := clienttest.Collect(client(server, DefaultEffort).Stream(context.Background(), clienttest.Hello))
		if callError(t, err).Kind != llm.KindStreamInterrupted || !llm.ClassifyRetry(err).Retryable {
			t.Errorf("abort=%v: %v", abort, err)
		}
		// `message_start` 报告过的用量已经计费：在失败之前报告出去。半截的工具调用没有作为事件发出去，更没有 Finished。
		want := []llm.Event{
			llm.UsageUpdate{Usage: llm.Usage{InputTokens: 325, OutputTokens: 1, CachedInputTokens: 300}},
			llm.TextDelta{Text: "我先"},
		}
		if !reflect.DeepEqual(events, want) {
			t.Errorf("abort=%v: events %#v", abort, events)
		}
		if len(server.Requests()) != 1 {
			t.Errorf("abort=%v: %d requests", abort, len(server.Requests()))
		}
	}
}

// 请求体的一致性：与 Swift 的 AnthropicClient.chatBody 在 JSON 语义上逐字段相同（testdata/spec/llm/bodies.jsonl）。
// 经过真实的 HTTP 发送：比较的是服务端收到的正文。
func TestRequestBodyMatchesSwift(t *testing.T) {
	cases := clienttest.Vectors[clienttest.BodyCase](t, "bodies.jsonl")
	server := clienttest.NewRoutedServer(t, func(int, clienttest.Recorded) clienttest.Response {
		return clienttest.Response{Body: clienttest.SSE(`{"type":"message_stop"}`)}
	})
	for index, c := range cases {
		model := New(Config{APIKey: "k", Model: c.In.Anthropic.Model, Effort: c.In.Anthropic.Effort, BaseURL: server.URL})
		if _, err := clienttest.Collect(model.Stream(context.Background(), c.In.Request.Request())); err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		clienttest.SameJSON(t, c.Name, server.Requests()[index].Body, c.Out["anthropic"])
	}
}

func parse(lines []string) ([]llm.Event, error) {
	var parser streamParser
	var events []llm.Event
	for _, line := range lines {
		produced, err := parser.consume(line)
		events = append(events, produced...)
		if err != nil {
			return events, err
		}
	}
	if !parser.finished {
		return events, &llm.CallError{Kind: llm.KindStreamInterrupted}
	}
	return events, nil
}

// 流式解析的一致性：对同一串事件，得到与 Swift 的 AnthropicStreamParser 相同的事件（工具调用的参数与
// ProviderState 逐字节相同）、相同类别的错误。含 "Anthropic stream: overloaded, rate limit and api_error events
// are transient; other error events are not"。
func TestStreamParsingMatchesSwift(t *testing.T) {
	count := 0
	for _, c := range clienttest.Vectors[clienttest.StreamCase](t, "streams.jsonl") {
		if c.Provider != "anthropic" {
			continue
		}
		count++
		events, err := parse(c.In)
		clienttest.CheckOutcome(t, c, events, err)
	}
	if count < 30 {
		t.Errorf("only %d anthropic stream vectors", count)
	}
	for errorType, want := range map[string]llm.CallError{
		"overloaded_error":      {Kind: llm.KindServer, StatusCode: 529},
		"rate_limit_error":      {Kind: llm.KindRateLimited},
		"api_error":             {Kind: llm.KindServer, StatusCode: 500},
		"invalid_request_error": {Kind: llm.KindBadRequest},
	} {
		_, err := parse([]string{`{"type":"error","error":{"type":"` + errorType + `","message":"m"}}`})
		var call *llm.CallError
		if !errors.As(err, &call) || call.Kind != want.Kind || call.StatusCode != want.StatusCode {
			t.Errorf("%s: %v", errorType, err)
		}
	}
}

// 分片边界落在任意位置（逐字节到达），经过真实的 HTTP，结果与一次到达相同。
func TestStreamIsTheSameHoweverTheBytesAreSplit(t *testing.T) {
	for _, c := range clienttest.Vectors[clienttest.StreamCase](t, "streams.jsonl") {
		if c.Provider != "anthropic" {
			continue
		}
		body := clienttest.SSE(c.In...)
		server := clienttest.NewServer(t, clienttest.Response{Body: body}, clienttest.Response{Body: body, ByteAtATime: true})
		model := client(server, DefaultEffort)
		whole, wholeErr := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
		split, splitErr := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
		if !reflect.DeepEqual(whole, split) || fmt.Sprint(wholeErr) != fmt.Sprint(splitErr) {
			t.Errorf("%s: split delivery changed the result\n%#v %v\n%#v %v", c.Name, whole, wholeErr, split, splitErr)
		}
		clienttest.CheckOutcome(t, c, split, splitErr)
		server.Close()
	}
}

// 停止迭代就是取消：连接随之关闭。ctx 取消时流以 ctx 的错误结束。
func TestCancellation(t *testing.T) {
	head := clienttest.SSE(cutStream[:3]...)
	t.Run("breaking out of the loop closes the connection", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: head, Hold: true})
		for event, err := range client(server, DefaultEffort).Stream(context.Background(), clienttest.Hello) {
			if err != nil {
				t.Fatal(err)
			}
			if _, ok := event.(llm.TextDelta); ok {
				break
			}
		}
		select {
		case <-server.Disconnected:
		case <-time.After(5 * time.Second):
			t.Error("the server did not see the connection close")
		}
	})
	t.Run("a cancelled context ends the stream with the context's error", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: head, Hold: true})
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		var last error
		for event, err := range client(server, DefaultEffort).Stream(ctx, clienttest.Hello) {
			if _, ok := event.(llm.TextDelta); ok {
				cancel()
			}
			last = err
		}
		if !errors.Is(last, context.Canceled) || llm.ClassifyRetry(last).Retryable {
			t.Errorf("%v", last)
		}
	})
}

func toolTurn(title string) string {
	return clienttest.SSE(
		`{"type":"message_start","message":{"usage":{"input_tokens":30,"output_tokens":1}}}`,
		`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"upsert_activity","input":{}}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"title\":\"`+title+`\"}"}}`,
		`{"type":"content_block_stop","index":0}`,
		`{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":12}}`,
		`{"type":"message_stop"}`,
	)
}

// 与 agent.NativeLoopExecutor 配合：429 带 Retry-After 后重试成功；流出半个工具调用后断开并重试，工具只执行一次。
func TestNativeLoopRetriesAndRunsTheToolOnce(t *testing.T) {
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))
	defer slog.SetDefault(previous)

	server := clienttest.NewServer(t,
		clienttest.Response{Status: 429, Body: `{"error":{"message":"CANARY slow down"}}`, Header: map[string]string{"Retry-After": "30"}},
		clienttest.Response{Body: clienttest.SSE(cutStream...), Abort: true},
		clienttest.Response{Body: toolTurn("写论文")},
		clienttest.Response{Body: clienttest.SSE(
			`{"type":"message_start","message":{"usage":{"input_tokens":50,"cache_read_input_tokens":40,"output_tokens":1}}}`,
			`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`,
			`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"已记录。"}}`,
			`{"type":"content_block_stop","index":0}`,
			`{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":6}}`,
			`{"type":"message_stop"}`,
		)},
	)
	const wait = 60 * time.Millisecond
	run := clienttest.RunRetryScenario(t, New(Config{APIKey: "sk-CANARY-key", Model: DefaultModel, Effort: DefaultEffort, BaseURL: server.URL}), wait)
	clienttest.CheckRetryScenario(t, run, server.Requests(), wait, "写论文", "已记录。")

	// 用量：被中断的那次调用报告过的（325 + 1）也计入；两轮成功的调用 30 + 12、90 + 6。
	usage := run.Result.Usage()
	if usage.InputTokens != 325+30+90 || usage.OutputTokens != 1+12+6 || usage.CachedInputTokens != 300+40 {
		t.Errorf("usage %+v", usage)
	}
	// 第二轮把上一轮的内容块原样带回，工具结果跟在后面。
	messages := server.Requests()[3].JSON(t)["messages"].([]any)
	if len(messages) != 3 || messages[1].(map[string]any)["content"].([]any)[0].(map[string]any)["type"] != "tool_use" {
		t.Errorf("follow-up messages %v", messages)
	}
	if strings.Contains(logs.String(), "CANARY") {
		t.Errorf("the logs carry content or the key:\n%s", logs.String())
	}
}
