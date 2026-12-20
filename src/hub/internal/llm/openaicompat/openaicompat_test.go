package openaicompat

import (
	"bytes"
	"context"
	"encoding/json"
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

// 移植自 Tests/AmaiCloudTests 里与 OpenAI 兼容接口的流式对话有关的用例（CloudChatTests.swift、
// TransientFailureTests.swift、CloudClientTests.swift 中不依赖非流式 generate 的部分）。

var memoryTool = llm.ToolSpec{
	Name: "search_memory", Description: "Search memory.",
	ParametersJSON: `{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}`,
}

func client(server *clienttest.Server) *Client {
	return New(Config{APIKey: "sk-test", Model: "gpt-test", BaseURL: server.URL})
}

func callError(t *testing.T, err error) *llm.CallError {
	t.Helper()
	var call *llm.CallError
	if !errors.As(err, &call) {
		t.Fatalf("expected an llm.CallError, got %v", err)
	}
	return call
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
	produced, err := parser.finish()
	return append(events, produced...), err
}

// "OpenAI chat: streamed text and a tool call split across chunks; tool images follow as a user message"
// 外加 "OpenAI: bearer auth ... no reasoning_effort unless set" 里的 URL、请求头与 reasoning_effort。
func TestStreamTextAndToolCall(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(
		`{"choices":[{"delta":{"role":"assistant","content":"好"}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"get_timeline","arguments":"{\"da"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"te\":\"today\"}"}}]}}]}`,
		`{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}`,
		`{"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":32}}}`,
		"[DONE]",
	)})
	model := client(server)
	// 测试服务在回环地址上：本机调用，不外发。
	if model.Identifier() != "openai:gpt-test" || model.SendsDataOffDevice() || !model.SupportsImages() || !model.SupportsTools() {
		t.Errorf("identifier %q or capabilities are wrong", model.Identifier())
	}
	if !New(Config{}).SendsDataOffDevice() || !New(Config{BaseURL: "http://192.168.1.20:11434/v1"}).SendsDataOffDevice() {
		t.Error("a remote endpoint counts as on-device")
	}
	call := llm.ToolCall{ID: "call_1", Name: "look_at_screen", ArgumentsJSON: "{}"}
	events, err := clienttest.Collect(model.Stream(context.Background(), llm.Request{
		System: "sys", Tools: []llm.ToolSpec{memoryTool},
		Messages: []llm.Message{
			llm.UserMessage("看看屏幕"),
			llm.AssistantMessage("", call),
			llm.ToolMessage("screenshot attached", call, llm.Image{JPEG: []byte{1}}),
		},
		MaxTokens: llm.DefaultMaxTokens, Temperature: llm.DefaultTemperature,
	}))
	if err != nil {
		t.Fatal(err)
	}
	want := []llm.Event{
		llm.TextDelta{Text: "好"},
		llm.ToolCallEvent{Call: llm.ToolCall{ID: "call_9", Name: "get_timeline", ArgumentsJSON: `{"date":"today"}`}},
		llm.Finished{Usage: llm.Usage{InputTokens: 50, OutputTokens: 7, CachedInputTokens: 32}},
	}
	if !reflect.DeepEqual(events, want) {
		t.Errorf("events %#v", events)
	}

	sent := server.Requests()[0]
	if sent.Method != "POST" || sent.Path != "/chat/completions" || sent.Header.Get("authorization") != "Bearer sk-test" ||
		sent.Header.Get("content-type") != "application/json" {
		t.Errorf("%s %s %v", sent.Method, sent.Path, sent.Header)
	}
	body := sent.JSON(t)
	var roles []string
	messages := body["messages"].([]any)
	for _, message := range messages {
		roles = append(roles, message.(map[string]any)["role"].(string))
	}
	if !reflect.DeepEqual(roles, []string{"system", "user", "assistant", "tool", "user"}) {
		t.Errorf("roles %v", roles)
	}
	if messages[3].(map[string]any)["tool_call_id"] != "call_1" {
		t.Errorf("tool message %v", messages[3])
	}
	content := messages[4].(map[string]any)["content"].([]any)
	if content[len(content)-1].(map[string]any)["type"] != "image_url" {
		t.Errorf("image message %v", messages[4])
	}
	if body["tools"].([]any)[0].(map[string]any)["type"] != "function" {
		t.Errorf("tools %v", body["tools"])
	}
	if _, ok := body["reasoning_effort"]; ok {
		t.Error("reasoning_effort was sent without being configured")
	}
	if _, ok := body["temperature"]; ok {
		t.Error("temperature was sent")
	}
	if body["stream"] != true || !reflect.DeepEqual(body["stream_options"], map[string]any{"include_usage": true}) {
		t.Errorf("stream options %v", body["stream_options"])
	}
}

// "OpenAI: reasoning_effort sent when configured; custom base URL"
func TestReasoningEffortAndCustomBaseURL(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(`{"choices":[{"delta":{"content":"x"},"finish_reason":"stop"}]}`)})
	model := New(Config{APIKey: "k", Model: "m", ReasoningEffort: "high", BaseURL: server.URL + "/compat/v1/"})
	if _, err := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello)); err != nil {
		t.Fatal(err)
	}
	sent := server.Requests()[0]
	if sent.Path != "/compat/v1/chat/completions" || sent.JSON(t)["reasoning_effort"] != "high" {
		t.Errorf("%s %v", sent.Path, sent.JSON(t)["reasoning_effort"])
	}
	if New(Config{}).baseURL != "https://api.openai.com/v1" {
		t.Error("the default base URL is wrong")
	}
}

// "missing key or model fails before any request"：缺省端点要 Key；自定义端点（外部模型服务）不强制要求。
func TestMissingKeyOrModelFailsBeforeAnyRequest(t *testing.T) {
	server := clienttest.NewServer(t)
	_, err := clienttest.Collect(New(Config{Model: "m"}).Stream(context.Background(), clienttest.Hello))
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
	keyless := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(`{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}`, "[DONE]")})
	if _, err := clienttest.Collect(New(Config{Model: "m", BaseURL: keyless.URL}).Stream(context.Background(), clienttest.Hello)); err != nil {
		t.Fatal(err)
	}
	if sent := keyless.Requests(); len(sent) != 1 || sent[0].Header.Get("authorization") != "" {
		t.Errorf("a keyless request: %+v", sent)
	}
}

// "OpenAI chat: truncation and refusal are errors"（也是 "OpenAI: refusal and length are errors" 的流式对应）
func TestTruncationAndRefusalAreErrors(t *testing.T) {
	_, err := parse([]string{`{"choices":[{"delta":{"content":"a"},"finish_reason":"length"}]}`})
	if callError(t, err).Kind != llm.KindTruncated {
		t.Errorf("%v", err)
	}
	_, err = parse([]string{`{"choices":[{"delta":{"refusal":"no"}}]}`})
	if callError(t, err).Kind != llm.KindRefusal || cloudhttp.MessageOf(err) != "no" {
		t.Errorf("%v", err)
	}
}

// "OpenAI stream: a stream that ends without finish_reason or [DONE] is an interruption, not a finished turn"
// 连接干净地关闭但流没有结束标记：已经收到的工具调用参数可能只有半截，不能当作完整的一轮交出去。
func TestStreamWithoutAnEndMarkerIsAnInterruption(t *testing.T) {
	events, err := parse([]string{
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"upsert_activity","arguments":"{\"title\":\"写"}}]}}]}`,
	})
	if callError(t, err).Kind != llm.KindStreamInterrupted || !llm.ClassifyRetry(err).Retryable || len(events) != 0 {
		t.Errorf("%v after %#v", err, events)
	}
	// 参数看上去完整也一样：没有结束标记就不能确定后面没有别的内容。
	events, err = parse([]string{
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"upsert_activity","arguments":"{\"title\":\"写\"}"}}]}}]}`,
	})
	if callError(t, err).Kind != llm.KindStreamInterrupted || len(events) != 0 {
		t.Errorf("%v after %#v", err, events)
	}

	events, err = parse([]string{`{"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}`})
	if err != nil || !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "好"}, llm.Finished{}}) {
		t.Errorf("with a finish reason: %v %#v", err, events)
	}
	// 有的兼容服务不给 finish_reason，只发 [DONE]：仍然算正常结束。
	events, err = parse([]string{`{"choices":[{"delta":{"content":"好"}}]}`, "[DONE]"})
	if err != nil || !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "好"}, llm.Finished{}}) {
		t.Errorf("with [DONE]: %v %#v", err, events)
	}
}

// "streaming: 429 without Retry-After and 503 with an HTTP-date Retry-After"
func TestStreamingRateLimitAndServerError(t *testing.T) {
	server := clienttest.NewServer(t,
		clienttest.Response{Status: 429, Body: "{}"},
		clienttest.Response{Status: 503, Body: "{}", Header: map[string]string{
			"Retry-After": time.Now().Add(40 * time.Second).UTC().Format("Mon, 02 Jan 2006 15:04:05 GMT"),
		}},
	)
	model := client(server)
	_, err := clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	if call := callError(t, err); call.Kind != llm.KindRateLimited || call.RetryAfter != 0 || !llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	_, err = clienttest.Collect(model.Stream(context.Background(), clienttest.Hello))
	call := callError(t, err)
	// 头里的时间精确到秒，测试自己也要花一点时间。
	if call.Kind != llm.KindServer || call.StatusCode != 503 || call.RetryAfter <= 30*time.Second || call.RetryAfter > 40*time.Second {
		t.Errorf("%v with wait %v", err, call.RetryAfter)
	}
	if len(server.Requests()) != 2 {
		t.Errorf("%d requests: the client retried on its own", len(server.Requests()))
	}
}

var cutStream = []string{
	`{"choices":[{"delta":{"role":"assistant","content":"好"}}]}`,
	`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"upsert_activity","arguments":"{\"ti"}}]}}]}`,
}

// "OpenAI streaming: a stream cut after a partial tool call is a transient error, not a finished turn"
// 两种断法：响应体干净地结束（没有 finish_reason 也没有 [DONE]），与连接中途断开。
func TestStreamCutMidToolCall(t *testing.T) {
	for _, abort := range []bool{false, true} {
		server := clienttest.NewServer(t, clienttest.Response{Body: clienttest.SSE(cutStream...), Abort: abort})
		events, err := clienttest.Collect(client(server).Stream(context.Background(), clienttest.Hello))
		if callError(t, err).Kind != llm.KindStreamInterrupted || !llm.ClassifyRetry(err).Retryable {
			t.Errorf("abort=%v: %v", abort, err)
		}
		if !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "好"}}) {
			t.Errorf("abort=%v: events %#v", abort, events)
		}
		if len(server.Requests()) != 1 {
			t.Errorf("abort=%v: %d requests", abort, len(server.Requests()))
		}
	}
}

// "streaming: 401 and 400 are not transient" 在这个客户端上的对应；说明文字不带 Key。
func TestStreamingPermanentErrors(t *testing.T) {
	for _, status := range []int{401, 400, 404} {
		server := clienttest.NewServer(t, clienttest.Response{
			Status: status, Body: `{"error":{"message":"no"}}`, Header: map[string]string{"Retry-After": "1"},
		})
		_, err := clienttest.Collect(New(Config{APIKey: "sk-secret", Model: "m", BaseURL: server.URL}).Stream(context.Background(), clienttest.Hello))
		if retry := llm.ClassifyRetry(err); retry != (llm.Retry{}) || callError(t, err).RetryAfter != 0 {
			t.Errorf("%d: %+v", status, retry)
		}
		if cloudhttp.MessageOf(err) != "no" || strings.Contains(fmt.Sprintf("%v %+v", err, err), "sk-secret") {
			t.Errorf("%d: %v", status, err)
		}
	}
}

// 请求体的一致性：与 Swift 的 OpenAIClient.chatBody 在 JSON 语义上逐字段相同（testdata/spec/llm/bodies.jsonl）。
// 经过真实的 HTTP 发送：比较的是服务端收到的正文。
func TestRequestBodyMatchesSwift(t *testing.T) {
	cases := clienttest.Vectors[clienttest.BodyCase](t, "bodies.jsonl")
	server := clienttest.NewRoutedServer(t, func(int, clienttest.Recorded) clienttest.Response {
		return clienttest.Response{Body: clienttest.SSE(`{"choices":[{"delta":{"content":"x"},"finish_reason":"stop"}]}`)}
	})
	for index, c := range cases {
		model := New(Config{APIKey: "k", Model: c.In.OpenAI.Model, ReasoningEffort: c.In.OpenAI.ReasoningEffort, BaseURL: server.URL})
		if _, err := clienttest.Collect(model.Stream(context.Background(), c.In.Request.Request())); err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		clienttest.SameJSON(t, c.Name, server.Requests()[index].Body, c.Out["openai"])
	}
}

// 流式解析的一致性：对同一串分片，得到与 Swift 的 OpenAIStreamParser 相同的事件（工具调用的参数逐字节相同）、
// 相同类别的错误。
func TestStreamParsingMatchesSwift(t *testing.T) {
	count := 0
	for _, c := range clienttest.Vectors[clienttest.StreamCase](t, "streams.jsonl") {
		if c.Provider != "openai" {
			continue
		}
		count++
		events, err := parse(c.In)
		clienttest.CheckOutcome(t, c, events, err)
	}
	if count < 25 {
		t.Errorf("only %d openai stream vectors", count)
	}
}

// 分片边界落在任意位置（逐字节到达），经过真实的 HTTP，结果与一次到达相同。
func TestStreamIsTheSameHoweverTheBytesAreSplit(t *testing.T) {
	for _, c := range clienttest.Vectors[clienttest.StreamCase](t, "streams.jsonl") {
		if c.Provider != "openai" {
			continue
		}
		body := clienttest.SSE(c.In...)
		server := clienttest.NewServer(t, clienttest.Response{Body: body}, clienttest.Response{Body: body, ByteAtATime: true})
		model := client(server)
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
	head := clienttest.SSE(cutStream[0])
	t.Run("breaking out of the loop closes the connection", func(t *testing.T) {
		server := clienttest.NewServer(t, clienttest.Response{Body: head, Hold: true})
		for _, err := range client(server).Stream(context.Background(), clienttest.Hello) {
			if err != nil {
				t.Fatal(err)
			}
			break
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
		for _, err := range client(server).Stream(ctx, clienttest.Hello) {
			cancel()
			last = err
		}
		if !errors.Is(last, context.Canceled) || llm.ClassifyRetry(last).Retryable {
			t.Errorf("%v", last)
		}
	})
}

func toolTurn(arguments ...string) string {
	lines := []string{`{"choices":[{"delta":{"role":"assistant","content":""}}]}`}
	for index, fragment := range arguments {
		head := `"index":0,`
		if index == 0 {
			head += `"id":"call_9","type":"function",`
		}
		name := ""
		if index == 0 {
			name = `"name":"upsert_activity",`
		}
		lines = append(lines, `{"choices":[{"delta":{"tool_calls":[{`+head+`"function":{`+name+`"arguments":`+quote(fragment)+`}}]}}]}`)
	}
	lines = append(lines,
		`{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}`,
		`{"choices":[],"usage":{"prompt_tokens":30,"completion_tokens":12}}`,
		"[DONE]",
	)
	return clienttest.SSE(lines...)
}

func quote(text string) string {
	data, _ := json.Marshal(text)
	return string(data)
}

// 与 agent.NativeLoopExecutor 配合：429 带 Retry-After 后重试成功；流出半个工具调用后断开并重试，工具只执行一次。
// 第二次请求的响应是"连接干净地关闭、没有 finish_reason 也没有 [DONE]"——Q2 修复里发现的重复执行风险：
// 那半截参数若被当成完整的一轮，工具会被执行两次。
func TestNativeLoopRetriesAndRunsTheToolOnce(t *testing.T) {
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))
	defer slog.SetDefault(previous)

	server := clienttest.NewServer(t,
		clienttest.Response{Status: 429, Body: `{"error":{"message":"CANARY slow down"}}`, Header: map[string]string{"Retry-After": "30"}},
		// 参数恰好停在一个合法的 JSON 对象上：`{"title":"写"}` 是完整的，但模型原本要写的是 "写论文"。
		clienttest.Response{Body: clienttest.SSE(
			`{"choices":[{"delta":{"role":"assistant","content":""}}]}`,
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"upsert_activity","arguments":"{\"title\":\"写\"}"}}]}}]}`,
		)},
		clienttest.Response{Body: toolTurn(`{"title":"写`, `论文"}`)},
		clienttest.Response{Body: clienttest.SSE(
			`{"choices":[{"delta":{"content":"已记录。"},"finish_reason":"stop"}]}`,
			`{"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":6,"prompt_tokens_details":{"cached_tokens":40}}}`,
			"[DONE]",
		)},
	)
	const wait = 60 * time.Millisecond
	run := clienttest.RunRetryScenario(t, New(Config{APIKey: "sk-CANARY-key", Model: "gpt-test", BaseURL: server.URL}), wait)
	clienttest.CheckRetryScenario(t, run, server.Requests(), wait, "写论文", "已记录。")

	usage := run.Result.Usage()
	if usage.InputTokens != 80 || usage.OutputTokens != 18 || usage.CachedInputTokens != 40 {
		t.Errorf("usage %+v", usage)
	}
	// 第二轮把工具调用与结果带回；参数是规范化之后的字符串，原样发回。
	messages := server.Requests()[3].JSON(t)["messages"].([]any)
	assistant := messages[len(messages)-2].(map[string]any)
	function := assistant["tool_calls"].([]any)[0].(map[string]any)["function"].(map[string]any)
	if function["arguments"] != `{"title":"写论文"}` || messages[len(messages)-1].(map[string]any)["role"] != "tool" {
		t.Errorf("follow-up messages %v", messages)
	}
	if strings.Contains(logs.String(), "CANARY") {
		t.Errorf("the logs carry content or the key:\n%s", logs.String())
	}
}
