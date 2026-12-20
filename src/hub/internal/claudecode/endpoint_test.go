//go:build unix

package claudecode

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 对应 Tests/AmaiAgentMCPTests/InternalMCPEndpointTests.swift。数据全部是合成的。

func quietLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func mustTool(t testing.TB, name, description, schema string, access toolloop.Access, handler toolloop.Handler) toolloop.Tool {
	t.Helper()
	tool, err := toolloop.NewTool(name, description, schema, access, handler)
	if err != nil {
		t.Fatalf("tool %s: %v", name, err)
	}
	return tool
}

const (
	echoSchema = `{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}`
	saveSchema = `{"type":"object","properties":{"evidence":{"type":"array","items":{"type":"string","maxLength":70}}},"required":["evidence"]}`
)

func testCatalog(t testing.TB) toolloop.Catalog {
	t.Helper()
	echo := mustTool(t, "echo", "回显。", echoSchema, toolloop.AccessRead,
		func(_ context.Context, arguments toolloop.Arguments, _ toolloop.ToolContext) (toolloop.Output, error) {
			text, _ := arguments.String("text")
			return toolloop.TextOutput("echo: "+text, nil), nil
		})
	save := mustTool(t, "save", "写入。", saveSchema, toolloop.AccessWrite,
		func(_ context.Context, arguments toolloop.Arguments, _ toolloop.ToolContext) (toolloop.Output, error) {
			evidence, _ := arguments.Strings("evidence")
			return toolloop.TextOutput("saved "+strconv.Itoa(len(evidence)), &toolloop.WriteTarget{Kind: "memory", ID: "m-1", Operation: "create"}), nil
		})
	catalog, err := toolloop.NewCatalog(echo, save)
	if err != nil {
		t.Fatal(err)
	}
	return catalog
}

func testRequest(catalog toolloop.Catalog, steps int) toolloop.RunRequest {
	return toolloop.RunRequest{
		SystemPrompt: "测试", Task: "回复 OK", Tools: catalog,
		Budgets: toolloop.NewBudgets(steps, 100_000, 30*time.Second),
		Hooks:   toolloop.RunHooks{Logger: quietLogger()},
	}
}

func testHost(t testing.TB, catalog toolloop.Catalog) *toolloop.RunHost {
	t.Helper()
	return toolloop.NewRunHost(testRequest(catalog, 4), toolloop.NewScriptedExecutorWithActions(toolloop.DefaultScriptedConfig()), nil)
}

func openEndpoint(t testing.TB, host *toolloop.RunHost) *Endpoint {
	t.Helper()
	endpoint, err := NewEndpoint(context.Background(), host)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(endpoint.Close)
	return endpoint
}

func connectTo(t testing.TB, endpoint *Endpoint) *mcp.ClientSession {
	t.Helper()
	session, err := connectMCP(context.Background(), endpoint.MCPConfigJSON(), "")
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	t.Cleanup(func() { _ = session.Close() })
	return session
}

func call(t testing.TB, session *mcp.ClientSession, name string, arguments map[string]any) *mcp.CallToolResult {
	t.Helper()
	result, err := session.CallTool(context.Background(), &mcp.CallToolParams{Name: name, Arguments: arguments})
	if err != nil {
		t.Fatalf("call %s: %v", name, err)
	}
	return result
}

func traceKinds(record toolloop.Record) []string {
	kinds := make([]string, len(record.ExecutorTrace))
	for i, event := range record.ExecutorTrace {
		kinds[i] = event.Kind
	}
	return kinds
}

func contains(items []string, wanted string) bool {
	for _, item := range items {
		if item == wanted {
			return true
		}
	}
	return false
}

func TestEndpoint_ToolsAreServedThroughTheHost(t *testing.T) {
	host := testHost(t, testCatalog(t))
	endpoint := openEndpoint(t, host)
	session := connectTo(t, endpoint)

	listed, err := session.ListTools(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, tool := range listed.Tools {
		names = append(names, tool.Name)
	}
	if !reflect.DeepEqual(names, []string{"echo", "save"}) {
		t.Fatalf("tools = %v", names)
	}
	echoed := call(t, session, "echo", map[string]any{"text": "hi"})
	if echoed.IsError {
		t.Fatal("echo should succeed")
	}
	if text := echoed.Content[0].(*mcp.TextContent).Text; !strings.Contains(text, "echo: hi") {
		t.Fatalf("echo result = %q", text)
	}
	// 不合格的参数在宿主里就被拒绝，工具没有执行。
	if invalid := call(t, session, "echo", map[string]any{}); !invalid.IsError {
		t.Fatal("missing argument should be an error result")
	}
	// 字符串写法的证据被宿主放宽为数组。
	if saved := call(t, session, "save", map[string]any{"evidence": "b:1, b:2"}); saved.IsError {
		t.Fatal("save should succeed")
	}
	result := host.Finish(toolloop.Stop{Status: toolloop.StatusCompleted}, "", "")
	if result.Record.ToolCalls != 3 {
		t.Fatalf("tool calls = %d", result.Record.ToolCalls)
	}
	if len(result.Record.Writes) != 1 || !result.Record.Writes[0].Accepted {
		t.Fatalf("writes = %+v", result.Record.Writes)
	}
	kinds := traceKinds(result.Record)
	for _, wanted := range []string{"mcp.connected", "mcp.list_tools", "mcp.call_received", "mcp.call_replied"} {
		if !contains(kinds, wanted) {
			t.Errorf("trace is missing %s: %v", wanted, kinds)
		}
	}

	// 只在运行期间监听：关闭之后端口不再接受连接。
	endpoint.Close()
	if connection, err := net.DialTimeout("tcp", endpoint.address, time.Second); err == nil {
		_ = connection.Close()
		t.Fatal("the endpoint still accepts connections after Close")
	}
}

// 工具的名称、说明与参数 schema 经 MCP 暴露出去之后，客户端解码得到的内容与工具定义完全相同。
func TestEndpoint_ToolTextsReachTheClientUnchanged(t *testing.T) {
	description := "读取一条感知数据。\n- 换行、引号 \" 与 <尖括号> & 斜杠 / 都原样保留；\n- emoji 🙂 与日文 かな 也是。"
	schema := `{"type":"object","properties":{"id":{"type":"string","description":"感知数据的短标识，如 o:1；<b> & \"引号\" / 斜杠","maxLength":70},"limit":{"type":"integer","minimum":1,"maximum":50},"ratio":{"type":"number","minimum":0.5}},"required":["id"],"additionalProperties":false}`
	tool := mustTool(t, "get_observation", description, schema, toolloop.AccessRead,
		func(context.Context, toolloop.Arguments, toolloop.ToolContext) (toolloop.Output, error) {
			return toolloop.TextOutput("", nil), nil
		})
	write := mustTool(t, "write_activity", "写入一条活动。", `{"type":"object","properties":{}}`, toolloop.AccessWrite,
		func(context.Context, toolloop.Arguments, toolloop.ToolContext) (toolloop.Output, error) {
			return toolloop.TextOutput("", nil), nil
		})
	catalog, err := toolloop.NewCatalog(tool, write)
	if err != nil {
		t.Fatal(err)
	}
	session := connectTo(t, openEndpoint(t, testHost(t, catalog)))
	listed, err := session.ListTools(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(listed.Tools) != 2 {
		t.Fatalf("tools = %d", len(listed.Tools))
	}
	for i, defined := range catalog.Tools() {
		got := listed.Tools[i]
		if got.Name != defined.Name() {
			t.Errorf("name = %q, want %q", got.Name, defined.Name())
		}
		if got.Description != defined.Description() {
			t.Errorf("description of %s differs:\n got %q\nwant %q", defined.Name(), got.Description, defined.Description())
		}
		var want any
		if err := json.Unmarshal([]byte(defined.ParametersJSON()), &want); err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got.InputSchema, want) {
			t.Errorf("schema of %s differs:\n got %#v\nwant %#v", defined.Name(), got.InputSchema, want)
		}
		if got.Annotations == nil || got.Annotations.ReadOnlyHint != (defined.Access() == toolloop.AccessRead) ||
			got.Annotations.OpenWorldHint == nil || *got.Annotations.OpenWorldHint {
			t.Errorf("annotations of %s = %+v", defined.Name(), got.Annotations)
		}
	}
}

func post(t *testing.T, endpoint *Endpoint, configure func(*http.Request)) int {
	t.Helper()
	body := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"x"}}}`
	request, err := http.NewRequest(http.MethodPost, endpoint.URL(), strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json, text/event-stream")
	configure(request)
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, response.Body)
	return response.StatusCode
}

func TestEndpoint_RequestsWithoutTheTokenOrWithAForeignHostOrOriginAreRefused(t *testing.T) {
	host := testHost(t, testCatalog(t))
	endpoint := openEndpoint(t, host)
	authorize := func(r *http.Request) { r.Header.Set("Authorization", "Bearer "+endpoint.Token()) }

	if status := post(t, endpoint, func(*http.Request) {}); status != http.StatusUnauthorized {
		t.Errorf("no token: status %d", status)
	}
	if status := post(t, endpoint, func(r *http.Request) { r.Header.Set("Authorization", "Bearer not-the-token") }); status != http.StatusUnauthorized {
		t.Errorf("wrong token: status %d", status)
	}
	// 令牌只差大小写、或者少了前缀，同样不行。
	if status := post(t, endpoint, func(r *http.Request) { r.Header.Set("Authorization", endpoint.Token()) }); status != http.StatusUnauthorized {
		t.Errorf("token without scheme: status %d", status)
	}
	if status := post(t, endpoint, func(r *http.Request) { authorize(r); r.Host = "evil.example" }); status != http.StatusForbidden {
		t.Errorf("foreign host: status %d", status)
	}
	if status := post(t, endpoint, func(r *http.Request) { authorize(r); r.Host = "localhost:" + strings.Split(endpoint.address, ":")[1] }); status != http.StatusForbidden {
		t.Errorf("localhost alias: status %d", status)
	}
	if status := post(t, endpoint, func(r *http.Request) { authorize(r); r.Header.Set("Origin", "https://evil.example") }); status != http.StatusForbidden {
		t.Errorf("origin: status %d", status)
	}
	if endpoint.RejectedRequests() != 6 {
		t.Errorf("rejected = %d", endpoint.RejectedRequests())
	}
	if len(endpoint.Token()) != 64 {
		t.Errorf("token length = %d", len(endpoint.Token()))
	}
	result := host.Finish(toolloop.Stop{Status: toolloop.StatusCompleted}, "", "")
	if result.Record.ToolCalls != 0 {
		t.Fatalf("a refused request reached the host: %d tool calls", result.Record.ToolCalls)
	}
	kinds := traceKinds(result.Record)
	if !contains(kinds, "mcp.token_rejected") || !contains(kinds, "mcp.request_rejected") || contains(kinds, "mcp.connected") {
		t.Errorf("trace = %v", kinds)
	}
	// 每种拒绝只记第一条：别的进程反复尝试不会刷满时间线。
	if len(kinds) != 3 {
		t.Errorf("expected three trace events (token, host, origin), got %v", kinds)
	}
	// 令牌不出现在诊断事件里。
	for _, event := range result.Record.ExecutorTrace {
		if strings.Contains(event.Detail, endpoint.Token()) {
			t.Fatal("the token leaked into the trace")
		}
	}
}

// 两次运行的令牌与端口各不相同；上一次运行的令牌对下一次无效。
func TestEndpoint_EachRunHasItsOwnToken(t *testing.T) {
	first := openEndpoint(t, testHost(t, testCatalog(t)))
	second := openEndpoint(t, testHost(t, testCatalog(t)))
	if first.Token() == second.Token() || first.URL() == second.URL() {
		t.Fatal("endpoints share a token or an address")
	}
	if status := post(t, second, func(r *http.Request) { r.Header.Set("Authorization", "Bearer "+first.Token()) }); status != http.StatusUnauthorized {
		t.Fatalf("status %d", status)
	}
}

// 目录里没有的工具名也交给宿主：它计数，并在连续无效调用过多时停止运行。
func TestEndpoint_UnknownToolsAreCountedByTheHost(t *testing.T) {
	host := testHost(t, testCatalog(t))
	session := connectTo(t, openEndpoint(t, host))
	for range 3 {
		if result := call(t, session, "编造的工具 with content", map[string]any{}); !result.IsError {
			t.Fatal("an unknown tool should be an error result")
		}
	}
	result := host.Finish(toolloop.Stop{Status: toolloop.StatusCompleted}, "", "")
	if result.Record.UnknownToolCalls != 3 {
		t.Fatalf("unknown tool calls = %d", result.Record.UnknownToolCalls)
	}
	if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureInvalidToolCalls {
		t.Fatalf("status = %s / %s", result.Status(), result.Record.Failure)
	}
	for _, event := range result.Record.ExecutorTrace {
		if strings.Contains(event.Detail, "编造") {
			t.Fatal("a tool name made up by the model reached the trace")
		}
	}
}

// 并行到达的工具调用由宿主串行执行：同一时刻只有一个处理函数在运行。
func TestEndpoint_ParallelCallsRunOneAtATime(t *testing.T) {
	var active, peak, total atomic.Int32
	slow := mustTool(t, "slow", "慢。", `{"type":"object","properties":{}}`, toolloop.AccessWrite,
		func(context.Context, toolloop.Arguments, toolloop.ToolContext) (toolloop.Output, error) {
			now := active.Add(1)
			for {
				seen := peak.Load()
				if now <= seen || peak.CompareAndSwap(seen, now) {
					break
				}
			}
			time.Sleep(30 * time.Millisecond)
			active.Add(-1)
			return toolloop.TextOutput("done "+strconv.Itoa(int(total.Add(1))), nil), nil
		})
	catalog, err := toolloop.NewCatalog(slow)
	if err != nil {
		t.Fatal(err)
	}
	request := testRequest(catalog, 10)
	host := toolloop.NewRunHost(request, toolloop.NewScriptedExecutorWithActions(toolloop.DefaultScriptedConfig()), nil)
	endpoint := openEndpoint(t, host)
	// 每个调用用自己的连接与会话，像几个独立的请求同时到达。
	const parallel = 8
	var wait sync.WaitGroup
	results := make([]string, parallel)
	for i := range parallel {
		session := connectTo(t, endpoint)
		wait.Add(1)
		go func() {
			defer wait.Done()
			result, err := session.CallTool(context.Background(), &mcp.CallToolParams{Name: "slow", Arguments: map[string]any{}})
			if err == nil && !result.IsError {
				results[i] = result.Content[0].(*mcp.TextContent).Text
			}
		}()
	}
	wait.Wait()
	if peak.Load() != 1 {
		t.Fatalf("handlers overlapped: %d ran at the same time", peak.Load())
	}
	seen := map[string]bool{}
	for _, text := range results {
		if text == "" || seen[text] {
			t.Fatalf("a reply is missing or duplicated: %q", results)
		}
		seen[text] = true
	}
	record := host.Finish(toolloop.Stop{Status: toolloop.StatusCompleted}, "", "").Record
	if record.ToolCalls != parallel || len(record.Writes) != parallel {
		t.Fatalf("tool calls = %d, writes = %d", record.ToolCalls, len(record.Writes))
	}
	for i, write := range record.Writes {
		if write.Sequence != i+1 {
			t.Fatalf("audit entries out of order: %+v", record.Writes)
		}
	}
}

// 图像结果作为 MCP 的图像内容块交出去（执行器支持图像时）。
func TestEndpoint_ImagesAreReturnedAsImageContent(t *testing.T) {
	jpeg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3}
	shot := mustTool(t, "shot", "截图。", `{"type":"object","properties":{}}`, toolloop.AccessRead,
		func(context.Context, toolloop.Arguments, toolloop.ToolContext) (toolloop.Output, error) {
			return toolloop.ImageOutput(jpeg, "说明"), nil
		})
	catalog, err := toolloop.NewCatalog(shot)
	if err != nil {
		t.Fatal(err)
	}
	host := toolloop.NewRunHost(testRequest(catalog, 4), toolloop.NewScriptedExecutorWithActions(toolloop.DefaultScriptedConfig()), nil)
	result := call(t, connectTo(t, openEndpoint(t, host)), "shot", map[string]any{})
	if len(result.Content) != 2 {
		t.Fatalf("content blocks = %d", len(result.Content))
	}
	image, ok := result.Content[1].(*mcp.ImageContent)
	if !ok || image.MIMEType != "image/jpeg" || !reflect.DeepEqual(image.Data, jpeg) {
		t.Fatalf("image block = %#v", result.Content[1])
	}
}

// 对应 theStreamParserCountsMessagesAndUsage。
func TestStreamParser_CountsMessagesAndUsage(t *testing.T) {
	parser := newStreamParser(nil)
	lines := []string{
		`{"type":"system","subtype":"init"}`,
		`{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"先看概览"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5000,"cache_read_input_tokens":0,"output_tokens":3}}}`,
		`{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","name":"mcp__amai__echo"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5000,"cache_read_input_tokens":0,"output_tokens":40}}}`,
		`{"type":"user","message":{"content":[{"type":"tool_result"}]}}`,
		`{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"完成"}],"usage":{"input_tokens":2,"cache_creation_input_tokens":300,"cache_read_input_tokens":5000,"output_tokens":20}}}`,
		`{"type":"result","subtype":"success"}`,
	}
	messages := 0
	var usages []llm.Usage
	for _, line := range lines {
		for _, event := range parser.consume(line) {
			if event.kind == eventNewMessage {
				messages++
				if committed := parser.takeCommittedUsage(); committed != nil {
					usages = append(usages, *committed)
				}
			}
		}
	}
	if last := parser.takeFinalUsage(); last != nil {
		usages = append(usages, *last)
	}
	if messages != 2 {
		t.Fatalf("messages = %d", messages)
	}
	want := []llm.Usage{
		{InputTokens: 5010, OutputTokens: 40, CachedInputTokens: 0},
		{InputTokens: 5302, OutputTokens: 20, CachedInputTokens: 5000},
	}
	if !reflect.DeepEqual(usages, want) {
		t.Fatalf("usages = %+v", usages)
	}
	if !parser.hasResult || parser.resultSubtype != "success" {
		t.Fatalf("result subtype = %q", parser.resultSubtype)
	}
}

// 对应 theTimelineKeepsStructureButNoContent：时间线只记结构（工具名、子类型、状态码）；
// 工具出错的原因只取白名单里的词（参数名与校验类别），不带内容。期望的字符串与 Swift 测试里的逐字相同。
func TestStreamParser_TheTimelineKeepsStructureButNoContent(t *testing.T) {
	parser := newStreamParser(diagnosticWords(testCatalog(t)))
	lines := []string{
		`{"type":"system","subtype":"api_retry","attempt":2,"max_retries":10,"retry_delay_ms":4000,"error_status":529,"error":"overloaded"}`,
		`{"type":"assistant","message":{"id":"msg_abcdef","content":[{"type":"tool_use","name":"mcp__amai__save","input":{"evidence":["屏幕上的秘密"]}}],"stop_reason":"tool_use"}}`,
		"{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"is_error\":true,\"content\":\"InputValidationError: save failed: The parameter `evidence` is too_big (maxItems 40). 屏幕上的秘密 alice@example.com\"}]}}",
		`{"type":"tool_progress"}`,
		`{"type":"something_new","secret":"x"}`,
	}
	var traces []string
	progress := 0
	for _, line := range lines {
		for _, event := range parser.consume(line) {
			switch event.kind {
			case eventTrace:
				traces = append(traces, event.trace+" "+event.detail)
			case eventToolProgress:
				progress++
			}
		}
	}
	want := []string{
		"stream.system subtype=api_retry attempt=2 max_retries=10 retry_delay_ms=4000 error_status=529 error=overloaded",
		"stream.assistant msg=abcdef tool_use:save stop=tool_use",
		"stream.user tool_results=1 errors=1 reason=inputvalidationerror,save,failed,evidence,too_big,maxitems shape=inputvalidationerror: save failed: w w `evidence` w too_big (maxitems 9). 字 w@w.w",
		"stream.other something_new",
	}
	if !reflect.DeepEqual(traces, want) {
		t.Fatalf("traces:\n got %q\nwant %q", traces, want)
	}
	if progress != 1 {
		t.Fatalf("progress = %d", progress)
	}
	joined := strings.Join(traces, "")
	if strings.Contains(joined, "秘密") || strings.Contains(joined, "alice") {
		t.Fatal("content leaked into the timeline")
	}
}

func TestStreamParser_OtherShapes(t *testing.T) {
	parser := newStreamParser(nil)
	// 模型编造的工具名记为占位名；没有 id 的消息各算一条。
	first := parser.consume(`{"type":"assistant","message":{"content":[{"type":"tool_use","name":"mcp__amai__Bad Name 内容"},{"type":"thinking"}]}}`)
	second := parser.consume(`{"type":"assistant","message":{"content":[]}}`)
	if first[0].kind != eventNewMessage || second[0].kind != eventNewMessage {
		t.Fatal("a message without an id should count as a new message")
	}
	if detail := first[len(first)-1].detail; !strings.HasSuffix(detail, " tool_use:<unknown>,thinking") {
		t.Fatalf("detail = %q", detail)
	}
	init := parser.consume(`{"type":"system","subtype":"init","mcp_servers":[{"name":"amai","status":"connected"},{"name":"x"}]}`)
	if init[0].detail != "subtype=init mcp=amai:connected,x:?" {
		t.Fatalf("init detail = %q", init[0].detail)
	}
	result := parser.consume(`{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":7}`)
	if result[1].detail != "subtype=error_max_turns is_error=true turns=7" {
		t.Fatalf("result detail = %q", result[1].detail)
	}
	// 过长的 error 不记；内容块数组形式的错误文字取各块的 text。
	long := parser.consume(`{"type":"system","subtype":"api_retry","error":"` + strings.Repeat("e", 49) + `"}`)
	if long[0].detail != "subtype=api_retry" {
		t.Fatalf("detail = %q", long[0].detail)
	}
	for _, ignored := range []string{"", "not json", `[1,2]`, `{"message":{}}`, `{"type":7}`, `{"type":"assistant"}`} {
		if events := parser.consume(ignored); len(events) != 0 {
			t.Errorf("%q should be ignored, got %d events", ignored, len(events))
		}
	}
}
