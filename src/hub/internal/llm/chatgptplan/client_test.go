package chatgptplan

import (
	"bytes"
	"context"
	"fmt"
	"log/slog"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
)

// 移植自 SubscriptionTests.swift 的"套餐客户端"部分与 CloudChatTests.swift 的 Responses 用例。
// Swift 的这几条测试走的是非流式的 generate；这里测的是实际使用的流式对话路径上同样的行为。

var memoryTool = llm.ToolSpec{
	Name: "search_memory", Description: "Search memory.",
	ParametersJSON: `{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}`,
}

// 与 Swift 测试里的 `sse` 相同：带 event: 行。
const planSSE = `event: response.created
data: {"type":"response.created","response":{"id":"r1"}}

event: response.output_text.delta
data: {"type":"response.output_text.delta","delta":"{\"summary\":"}

event: response.output_text.delta
data: {"type":"response.output_text.delta","delta":"\"ok\"}"}

event: response.completed
data: {"type":"response.completed","response":{"model":"gpt-a","usage":{"input_tokens":50,"output_tokens":7,"input_tokens_details":{"cached_tokens":20}}}}

`

// planClient 接到一个脚本化的假服务端上；令牌端点（刷新）由 token 给出响应。
func planClient(t testing.TB, server *clienttest.Server, credential *Credential) (*Client, *Session, *secrets.Memory) {
	t.Helper()
	config := DefaultConfiguration()
	config.APIBase = server.URL + "/v1"
	config.TokenEndpoint = server.URL + tokenPath
	config.OpenIDConfigurationURL = server.URL + "/.well-known/openid-configuration"
	store := storeWith(t, credential)
	session := NewSession(config, store)
	return NewClient(session, ClientConfig{Model: "gpt-a"}), session, store
}

func signedIn() *Credential { return signedInCredential(time.Hour, fullScope) }

// "Responses request carries instructions, store:false, stream:true ...; SSE is assembled"
func TestPlanRequestAndStream(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: planSSE})
	client, _, _ := planClient(t, server, signedIn())
	if client.Identifier() != "chatgpt-plan:gpt-a" || !client.SendsDataOffDevice() || !client.SupportsImages() || !client.SupportsTools() {
		t.Errorf("identifier %q or capabilities are wrong", client.Identifier())
	}
	events, err := clienttest.Collect(client.Stream(context.Background(), llm.Request{
		System: "sys", Messages: []llm.Message{llm.UserMessage("hello")}, MaxTokens: 500, Temperature: 0.3,
	}))
	want := []llm.Event{
		llm.TextDelta{Text: `{"summary":`}, llm.TextDelta{Text: `"ok"}`},
		llm.Finished{Usage: llm.Usage{InputTokens: 50, OutputTokens: 7, CachedInputTokens: 20}},
	}
	if err != nil || !reflect.DeepEqual(events, want) {
		t.Fatalf("%v %#v", err, events)
	}
	sent := server.Requests()[0]
	if sent.Method != "POST" || sent.Path != "/v1/responses" || sent.Header.Get("authorization") != "Bearer access-1" ||
		sent.Header.Get("accept") != "text/event-stream" || sent.Header.Get("content-type") != "application/json" {
		t.Errorf("%s %s %v", sent.Method, sent.Path, sent.Header)
	}
	body := sent.JSON(t)
	if body["instructions"] != "sys" || body["store"] != false || body["stream"] != true || body["model"] != "gpt-a" {
		t.Errorf("body %v", body)
	}
	for _, unsupported := range []string{"temperature", "max_output_tokens", "reasoning", "tools"} {
		if _, ok := body[unsupported]; ok {
			t.Errorf("%s was sent", unsupported)
		}
	}
	if body["input"].([]any)[0].(map[string]any)["role"] != "user" {
		t.Errorf("input %v", body["input"])
	}
}

// "Responses API: text deltas, function call items and completion"
func TestResponsesParser(t *testing.T) {
	var parser streamParser
	events, err := parser.consume(`{"type":"response.output_text.delta","delta":"Hi"}`)
	if err != nil || !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "Hi"}}) {
		t.Errorf("%v %#v", err, events)
	}
	events, err = parser.consume(`{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c1","name":"get_memory","arguments":"{\"category\":\"work\"}"}}`)
	if err != nil || !reflect.DeepEqual(events, []llm.Event{llm.ToolCallEvent{Call: llm.ToolCall{ID: "c1", Name: "get_memory", ArgumentsJSON: `{"category":"work"}`}}}) {
		t.Errorf("%v %#v", err, events)
	}
	if parser.finished {
		t.Error("finished before response.completed")
	}
	events, err = parser.consume(`{"type":"response.completed","response":{"usage":{"input_tokens":9,"output_tokens":3}}}`)
	if err != nil || !reflect.DeepEqual(events, []llm.Event{llm.Finished{Usage: llm.Usage{InputTokens: 9, OutputTokens: 3}}}) || !parser.finished {
		t.Errorf("%v %#v", err, events)
	}
	if _, err := parser.consume(`{"type":"response.incomplete"}`); kindOf(err) != llm.KindTruncated {
		t.Errorf("%v", err)
	}
}

// "Responses API request: function calls and outputs become input items"
func TestResponsesBody(t *testing.T) {
	call := llm.ToolCall{ID: "c1", Name: "get_memory", ArgumentsJSON: `{"category":"work"}`}
	body := chatBody(llm.Request{System: "sys", Tools: []llm.ToolSpec{memoryTool}, Messages: []llm.Message{
		llm.UserMessage("我的项目进展？"), llm.AssistantMessage("", call), llm.ToolMessage("…", call),
	}}, "gpt-test", "")
	var kinds []string
	for _, item := range body["input"].([]any) {
		object := item.(map[string]any)
		if kind, ok := object["type"].(string); ok {
			kinds = append(kinds, kind)
		} else {
			kinds = append(kinds, object["role"].(string))
		}
	}
	if !reflect.DeepEqual(kinds, []string{"user", "function_call", "function_call_output"}) {
		t.Errorf("input %v", kinds)
	}
	tool := body["tools"].([]any)[0].(map[string]any)
	// 可选字段（例如新建时不给的 id）必须能省略：不能交给接口缺省的严格模式。
	if body["store"] != false || tool["name"] != "search_memory" || tool["strict"] != false {
		t.Errorf("body %v", body)
	}
}

// "usage limits map to planUsageLimit, before or during the stream"：429 是套餐额度用尽，不重试。
func TestUsageLimits(t *testing.T) {
	server := clienttest.NewServer(t,
		clienttest.Response{Status: 429, Body: `{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"limit"}}`, Header: map[string]string{"Retry-After": "5"}},
		clienttest.Response{Body: clienttest.SSE(
			`{"type":"response.output_text.delta","delta":"{"}`,
			`{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}`,
		)},
		clienttest.Response{Status: 429, Body: `{}`, Header: map[string]string{"Retry-After": "5"}},
	)
	client, _, _ := planClient(t, server, signedIn())
	for index := range 3 {
		_, err := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
		if kindOf(err) != llm.KindUsageLimit || llm.ClassifyRetry(err) != (llm.Retry{}) {
			t.Errorf("response %d: %v", index, err)
		}
	}
	if len(server.Requests()) != 3 {
		t.Errorf("%d requests", len(server.Requests()))
	}
}

// "a stream that ends without response.completed is a failure; incomplete means truncated"
func TestIncompleteStreams(t *testing.T) {
	server := clienttest.NewServer(t,
		clienttest.Response{Body: clienttest.SSE(`{"type":"response.incomplete","response":{}}`)},
		clienttest.Response{Body: clienttest.SSE(`{"type":"response.output_text.delta","delta":"x"}`)},
		clienttest.Response{Body: clienttest.SSE(`{"type":"response.output_text.delta","delta":"x"}`), Abort: true},
	)
	client, _, _ := planClient(t, server, signedIn())
	_, err := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
	if kindOf(err) != llm.KindTruncated || llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	for range 2 {
		events, err := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
		if kindOf(err) != llm.KindStreamInterrupted || !llm.ClassifyRetry(err).Retryable || !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "x"}}) {
			t.Errorf("%v after %#v", err, events)
		}
	}
}

// "a 401 triggers one token refresh and a retry"；第二次仍然 401 就要求重新登录，不再刷新。
func TestUnauthorizedTriggersOneRefresh(t *testing.T) {
	apiCalls := 0
	always401 := false
	server := clienttest.NewRoutedServer(t, func(_ int, request clienttest.Recorded) clienttest.Response {
		if request.Path == tokenPath {
			return clienttest.Response{Body: `{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}`}
		}
		apiCalls++
		if apiCalls == 1 || always401 {
			return clienttest.Response{Status: 401, Body: `{"detail":"unauthorized"}`}
		}
		return clienttest.Response{Body: planSSE}
	})
	client, _, store := planClient(t, server, signedIn())
	events, err := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
	if err != nil || len(events) != 3 {
		t.Fatalf("%v %#v", err, events)
	}
	var auth, paths []string
	for _, request := range server.Requests() {
		paths = append(paths, request.Path)
		auth = append(auth, request.Header.Get("authorization"))
	}
	if !reflect.DeepEqual(paths, []string{"/v1/responses", tokenPath, "/v1/responses"}) || auth[0] != "Bearer access-1" || auth[2] != "Bearer access-2" {
		t.Errorf("%v %v", paths, auth)
	}
	// 重发的是同一份请求体。
	if !bytes.Equal(server.Requests()[0].Body, server.Requests()[2].Body) {
		t.Error("the retried request has a different body")
	}
	if !strings.Contains(saved(store), "refresh-2") {
		t.Error("the rotated refresh token was not saved")
	}

	always401 = true
	before := len(server.Requests())
	_, err = clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
	if kindOf(err) != llm.KindSignInRequired || llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	// 一次调用里只刷新一次：401 → 刷新 → 401 → 放弃。
	if got := len(server.Requests()) - before; got != 3 {
		t.Errorf("%d requests for the second call", got)
	}
}

func TestModelAndSessionPreconditions(t *testing.T) {
	server := clienttest.NewServer(t)
	client, session, _ := planClient(t, server, signedIn())
	_, err := clienttest.Collect(NewClient(session, ClientConfig{Model: " \t"}).Stream(context.Background(), clienttest.Hello))
	if kindOf(err) != llm.KindMissingModel {
		t.Errorf("%v", err)
	}
	_ = client
	// 没有登录、或没有授予套餐用量：调用时才报错，不发任何请求。
	notSignedIn, _, _ := planClient(t, server, nil)
	if _, err := clienttest.Collect(notSignedIn.Stream(context.Background(), clienttest.Hello)); kindOf(err) != llm.KindSignInRequired {
		t.Errorf("%v", err)
	}
	noScope, _, _ := planClient(t, server, signedInCredential(time.Hour, "openid"))
	if _, err := clienttest.Collect(noScope.Stream(context.Background(), clienttest.Hello)); kindOf(err) != llm.KindPlanNotEligible {
		t.Errorf("%v", err)
	}
	if len(server.Requests()) != 0 {
		t.Errorf("%d requests", len(server.Requests()))
	}
}

// 请求体的一致性：与 Swift 的 ChatGPTPlanClient.chatBody 在 JSON 语义上逐字段相同（testdata/spec/llm/bodies.jsonl）。
// 经过真实的 HTTP 发送：比较的是服务端收到的正文。
func TestRequestBodyMatchesSwift(t *testing.T) {
	cases := clienttest.Vectors[clienttest.BodyCase](t, "bodies.jsonl")
	server := clienttest.NewRoutedServer(t, func(int, clienttest.Recorded) clienttest.Response {
		return clienttest.Response{Body: clienttest.SSE(`{"type":"response.completed","response":{}}`)}
	})
	_, session, _ := planClient(t, server, signedIn())
	for index, c := range cases {
		client := NewClient(session, ClientConfig{Model: c.In.ChatGPT.Model, ReasoningEffort: c.In.ChatGPT.ReasoningEffort})
		if _, err := clienttest.Collect(client.Stream(context.Background(), c.In.Request.Request())); err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		clienttest.SameJSON(t, c.Name, server.Requests()[index].Body, c.Out["chatgpt"])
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

// 流式解析与错误码映射的一致性（testdata/spec/llm/streams.jsonl、status.jsonl）；逐字节到达时结果相同。
func TestStreamParsingAndErrorMappingMatchSwift(t *testing.T) {
	count := 0
	for _, c := range clienttest.Vectors[clienttest.StreamCase](t, "streams.jsonl") {
		if c.Provider != "responses" {
			continue
		}
		count++
		events, err := parse(c.In)
		clienttest.CheckOutcome(t, c, events, err)

		body := clienttest.SSE(c.In...)
		server := clienttest.NewServer(t, clienttest.Response{Body: body}, clienttest.Response{Body: body, ByteAtATime: true})
		client, _, _ := planClient(t, server, signedIn())
		whole, wholeErr := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
		split, splitErr := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
		if !reflect.DeepEqual(whole, split) || fmt.Sprint(wholeErr) != fmt.Sprint(splitErr) {
			t.Errorf("%s: split delivery changed the result", c.Name)
		}
		clienttest.CheckOutcome(t, c, split, splitErr)
		server.Close()
	}
	if count < 40 {
		t.Errorf("only %d responses stream vectors", count)
	}

	type statusCase struct {
		In struct {
			Status int    `json:"status"`
			Body   string `json:"body"`
		} `json:"in"`
		Out map[string]struct {
			Category  string `json:"category"`
			Transient bool   `json:"transient"`
		} `json:"out"`
	}
	for _, c := range clienttest.Vectors[statusCase](t, "status.jsonl") {
		err := mapError(c.In.Status, []byte(c.In.Body))
		want := c.Out["chatgpt"]
		if got := clienttest.Category(err); got != want.Category || llm.ClassifyRetry(err).Retryable != want.Transient {
			t.Errorf("%d %q: %s, want %s", c.In.Status, c.In.Body, got, want.Category)
		}
	}
	// "HTTP status mapping ..." 里 ChatGPT 订阅的部分：429 是套餐额度用尽，等几秒不会好，不重试；5xx 与 408 重试。
	if llm.ClassifyRetry(mapCode("", "", 429)).Retryable || llm.ClassifyRetry(mapCode("", "", 401)).Retryable {
		t.Error("429 or 401 is retryable")
	}
	for _, status := range []int{503, 408} {
		if err := mapCode("", "", status); err.Kind != llm.KindServer || err.StatusCode != status {
			t.Errorf("%d: %v", status, err)
		}
	}
	if err := mapCode("server_error", "", 0); err.Kind != llm.KindServer || err.StatusCode != 500 {
		t.Errorf("server_error: %v", err)
	}
	if llm.ClassifyRetry(mapCode("subscription_sharing_usage_limit_exceeded", "", 0)).Retryable {
		t.Error("a usage limit is retryable")
	}
}

func functionCall(title string) string {
	arguments := cloudhttp.JSONString(map[string]any{"title": title})
	item := cloudhttp.JSONString(map[string]any{
		"type": "response.output_item.done",
		"item": map[string]any{"type": "function_call", "call_id": "call_9", "name": clienttest.LoopTool, "arguments": arguments},
	})
	return item
}

// 与 agent.NativeLoopExecutor 配合。ChatGPT 订阅上 429 不是瞬时失败（见上），所以"带 Retry-After 的重试"用 503：
// 503 带 Retry-After 后重试成功；流出一个工具调用后断开（没有 response.completed）并重试，工具只执行一次。
func TestNativeLoopRetriesAndRunsTheToolOnce(t *testing.T) {
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))
	defer slog.SetDefault(previous)

	server := clienttest.NewServer(t,
		clienttest.Response{Status: 503, Body: `{"error":{"message":"CANARY overloaded"}}`, Header: map[string]string{"Retry-After": "30"}},
		// 这个函数调用项是完整的，但流在 response.completed 之前断了：执行器不能执行它。
		clienttest.Response{Body: clienttest.SSE(functionCall("写")), Abort: true},
		clienttest.Response{Body: clienttest.SSE(
			functionCall("写论文"),
			`{"type":"response.completed","response":{"usage":{"input_tokens":30,"output_tokens":12}}}`,
		)},
		clienttest.Response{Body: clienttest.SSE(
			`{"type":"response.output_text.delta","delta":"已记录。"}`,
			`{"type":"response.completed","response":{"usage":{"input_tokens":50,"output_tokens":6,"input_tokens_details":{"cached_tokens":40}}}}`,
		)},
	)
	credential := signedIn()
	credential.AccessToken = "CANARY-access-token"
	client, _, _ := planClient(t, server, credential)
	const wait = 60 * time.Millisecond
	run := clienttest.RunRetryScenario(t, client, wait)
	clienttest.CheckRetryScenario(t, run, server.Requests(), wait, "写论文", "已记录。")
	if usage := run.Result.Usage(); usage.InputTokens != 80 || usage.OutputTokens != 18 || usage.CachedInputTokens != 40 {
		t.Errorf("usage %+v", usage)
	}
	// 第二轮把函数调用与它的输出作为输入项带回。
	input := server.Requests()[3].JSON(t)["input"].([]any)
	last := input[len(input)-1].(map[string]any)
	if last["type"] != "function_call_output" || last["call_id"] != "call_9" || input[len(input)-2].(map[string]any)["arguments"] != `{"title":"写论文"}` {
		t.Errorf("follow-up input %v", input)
	}
	if strings.Contains(logs.String(), "CANARY") {
		t.Errorf("the logs carry content or a token:\n%s", logs.String())
	}

	// 429：套餐额度用尽，不重试，这次运行直接失败。
	limited := clienttest.NewServer(t, clienttest.Response{Status: 429, Body: `{}`, Header: map[string]string{"Retry-After": "1"}})
	client, _, _ = planClient(t, limited, signedIn())
	run = clienttest.RunRetryScenario(t, client, wait)
	if run.Result.Status() != "failed" || run.Result.Record.ModelRetries != 0 || len(limited.Requests()) != 1 || len(run.Titles) != 0 {
		t.Errorf("status %s, retries %d, %d requests", run.Result.Status(), run.Result.Record.ModelRetries, len(limited.Requests()))
	}
}

// 错误与日志里没有令牌。
func TestErrorsAndLogsCarryNoTokens(t *testing.T) {
	credential := signedIn()
	credential.AccessToken, credential.RefreshToken, credential.IDToken = "CANARY-access", "CANARY-refresh", "CANARY-id"
	server := clienttest.NewRoutedServer(t, func(_ int, request clienttest.Recorded) clienttest.Response {
		if request.Path == tokenPath {
			return clienttest.Response{Status: 400, Body: `{"error":"invalid_grant","error_description":"CANARY-refresh is revoked"}`}
		}
		return clienttest.Response{Status: 401, Body: `{"detail":"CANARY-access is expired"}`}
	})
	client, session, _ := planClient(t, server, credential)
	_, err := clienttest.Collect(client.Stream(context.Background(), clienttest.Hello))
	if kindOf(err) != llm.KindSignInRequired {
		t.Errorf("%v", err)
	}
	var logs bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&logs, nil))
	logger.Info("call failed", "error", err, "credential", *credential, "tokens", TokenResponse{AccessToken: &credential.AccessToken}, "status", session.Status())
	text := logs.String() + fmt.Sprintf("%v %+v %s", err, err, cloudhttp.MessageOf(err))
	if strings.Contains(text, "CANARY") {
		t.Errorf("a token leaked: %s", text)
	}
}
