package clienttest

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"iter"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// Response 是假服务端对一次请求的脚本化响应。取代 Swift 测试里的 URLProtocol 桩。
type Response struct {
	// 0 表示 200。
	Status int
	Header map[string]string
	Body   string
	// 逐字节写出并刷新：分片边界落在每一个位置。
	ByteAtATime bool
	// 写完 Body 之后不结束响应，直接断开连接（客户端读到的是中途断开，不是干净的结尾）。
	Abort bool
	// 写完 Body 之后一直不结束，直到客户端断开。
	Hold bool
}

// Recorded 是假服务端收到的一次请求。
type Recorded struct {
	Method string
	Path   string
	Header http.Header
	Body   []byte
	At     time.Time
}

// JSON 把请求体读成对象。
func (r Recorded) JSON(t testing.TB) map[string]any {
	t.Helper()
	var object map[string]any
	if err := json.Unmarshal(r.Body, &object); err != nil {
		t.Fatalf("request body is not a JSON object: %v", err)
	}
	return object
}

// Server 是脚本化的假服务端：按顺序给出响应，并记下收到的请求。
type Server struct {
	*httptest.Server
	mu        sync.Mutex
	responses []Response
	route     func(index int, request Recorded) Response
	requests  []Recorded
	// 每有一个被 Hold 住的响应因为客户端断开而结束，就收到一次。
	Disconnected chan struct{}
}

// NewServer 启动一个按顺序给出 responses 的假服务端；用完之后一律回 500（与 Swift 的桩相同）。
func NewServer(t testing.TB, responses ...Response) *Server {
	return NewRoutedServer(t, nil, responses...)
}

// NewRoutedServer：route 非 nil 时由它决定每次请求的响应。
func NewRoutedServer(t testing.TB, route func(index int, request Recorded) Response, responses ...Response) *Server {
	t.Helper()
	server := &Server{responses: responses, route: route, Disconnected: make(chan struct{}, 16)}
	server.Server = httptest.NewServer(http.HandlerFunc(server.serve))
	t.Cleanup(server.Close)
	return server
}

func (s *Server) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	recorded := Recorded{Method: r.Method, Path: r.URL.Path, Header: r.Header.Clone(), Body: body, At: time.Now()}
	s.mu.Lock()
	index := len(s.requests)
	s.requests = append(s.requests, recorded)
	response := Response{Status: 500, Body: "{}"}
	if s.route != nil {
		response = s.route(index, recorded)
	} else if index < len(s.responses) {
		response = s.responses[index]
	}
	s.mu.Unlock()

	for name, value := range response.Header {
		w.Header().Set(name, value)
	}
	if response.Status == 0 {
		response.Status = http.StatusOK
	}
	w.WriteHeader(response.Status)
	flusher, _ := w.(http.Flusher)
	if response.ByteAtATime {
		for i := 0; i < len(response.Body); i++ {
			_, _ = w.Write([]byte{response.Body[i]})
			flusher.Flush()
		}
	} else {
		_, _ = io.WriteString(w, response.Body)
		flusher.Flush()
	}
	if response.Hold {
		<-r.Context().Done()
		s.Disconnected <- struct{}{}
		return
	}
	if response.Abort {
		// 不写结束的分块就断开连接。
		panic(http.ErrAbortHandler)
	}
}

// Requests 返回到目前为止收到的全部请求。
func (s *Server) Requests() []Recorded {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]Recorded(nil), s.requests...)
}

// SSE 把一串事件内容写成 Server-Sent Events 的响应体：每条 `data: <内容>` 加一个空行。
func SSE(events ...string) string {
	var b strings.Builder
	for _, event := range events {
		b.WriteString("data: ")
		b.WriteString(event)
		b.WriteString("\n\n")
	}
	return b.String()
}

// Collect 读完一个事件流。
func Collect(stream iter.Seq2[llm.Event, error]) ([]llm.Event, error) {
	var events []llm.Event
	for event, err := range stream {
		if err != nil {
			return events, err
		}
		events = append(events, event)
	}
	return events, nil
}

// Hello 是最小的请求。对应 Swift 测试里的 `hello`。
var Hello = llm.Request{Messages: []llm.Message{llm.UserMessage("hi")}, MaxTokens: llm.DefaultMaxTokens, Temperature: llm.DefaultTemperature}

// LoopTool 是端到端场景里的工具名；它的参数是 `{"title": string}`。
const LoopTool = "upsert_activity"

// LoopRun 是 RunRetryScenario 的结果。
type LoopRun struct {
	Result toolloop.Result
	// 工具每被执行一次，记下它收到的 title。
	Titles []string
}

// RunRetryScenario 让 agent.NativeLoopExecutor 用给定的模型跑一个带工具的任务。
// 服务端依次给出 server 脚本里的响应；调用方据此编排"429 之后重试""流中断之后重试"这类场景。
//
// 退避 1 毫秒起；Retry-After 最多遵守 maxRetryAfter（脚本里的 Retry-After 可以写得很大，测试不会真的等那么久）。
func RunRetryScenario(t testing.TB, model llm.Model, maxRetryAfter time.Duration) LoopRun {
	t.Helper()
	var mu sync.Mutex
	var titles []string
	tool, err := toolloop.NewTool(
		LoopTool, "Record an activity.",
		`{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}`,
		toolloop.AccessRead,
		func(_ context.Context, arguments toolloop.Arguments, _ toolloop.ToolContext) (toolloop.Output, error) {
			title, _ := arguments.String("title")
			mu.Lock()
			titles = append(titles, title)
			mu.Unlock()
			return toolloop.TextOutput("saved", nil), nil
		},
	)
	if err != nil {
		t.Fatal(err)
	}
	catalog, err := toolloop.NewCatalog(tool)
	if err != nil {
		t.Fatal(err)
	}
	budgets := toolloop.NewBudgets(8, 1_000_000, 30*time.Second)
	budgets.ModelCallTimeout = 10 * time.Second
	config := toolloop.DefaultNativeLoopConfig()
	config.RetryBackoff = time.Millisecond
	config.MaxRetryAfter = maxRetryAfter
	request := toolloop.RunRequest{SystemPrompt: "You organise memories.", Task: "Organise today.", Tools: catalog, Budgets: budgets}
	result := toolloop.NewNativeLoopExecutor(model, "", config).Run(context.Background(), request, nil)
	mu.Lock()
	defer mu.Unlock()
	return LoopRun{Result: result, Titles: append([]string(nil), titles...)}
}

// CheckRetryScenario 断言 RunRetryScenario 在下面这份四步脚本上的结果：
//
//  1. 429，带 Retry-After；
//  2. 流出半个工具调用之后连接断开；
//  3. 完整的一轮：一个工具调用；
//  4. 最终答复 finalText。
//
// 期望：前三次请求的正文逐字节相同（重试重发同一份请求）；第二次请求在等过 Retry-After 之后才发出；
// 工具只执行一次，拿到的是完整的参数；运行正常结束。
func CheckRetryScenario(t testing.TB, run LoopRun, requests []Recorded, waited time.Duration, title, finalText string) {
	t.Helper()
	if run.Result.Status() != toolloop.StatusCompleted {
		t.Fatalf("status %s (error type %q), want completed", run.Result.Status(), run.Result.Record.ErrorType)
	}
	if run.Result.Summary != finalText {
		t.Errorf("summary %q, want %q", run.Result.Summary, finalText)
	}
	if len(run.Titles) != 1 || run.Titles[0] != title {
		t.Errorf("the tool ran with %q, want exactly once with %q", run.Titles, title)
	}
	if run.Result.Record.ModelRetries != 2 {
		t.Errorf("model retries %d, want 2", run.Result.Record.ModelRetries)
	}
	if len(requests) != 4 {
		t.Fatalf("the server saw %d requests, want 4", len(requests))
	}
	if !bytes.Equal(requests[0].Body, requests[1].Body) || !bytes.Equal(requests[1].Body, requests[2].Body) {
		t.Error("a retried call did not resend the same request body")
	}
	if bytes.Equal(requests[2].Body, requests[3].Body) {
		t.Error("the round after the tool call sent the same body again")
	}
	if gap := requests[1].At.Sub(requests[0].At); gap < waited {
		t.Errorf("the retry after 429 came after %v, want at least %v (Retry-After)", gap, waited)
	}
}
