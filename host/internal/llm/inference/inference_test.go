package inference_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/llm/internal/clienttest"
)

// 对一个 Go 写的假 `amai-inference` 服务端测试（按 InferenceWire.swift 的格式）。
// 移植自 Tests/AmaiInferenceServiceTests/InferenceServiceTests.swift 里客户端一侧的用例；
// 线上格式本身与 Swift 的一致性由 spec/llm/inference-wire.jsonl（Swift 编码出的 JSON）保证。

const token = "test-token-0123456789abcdef"

// script 决定假服务端的一次对话怎样进行。
type script struct {
	events []llm.Event
	// 在全部事件之后给出一个 error 事件。
	errorCode, errorMessage string
	// 每 5 毫秒一个增量，直到客户端断开。
	endless bool
	// 发完事件之后不给 finished，直接结束（干净的结尾）或断开连接。
	cut, abort bool
	// 逐字节写出。
	byteAtATime bool
}

type received struct {
	Path     string
	Model    string
	Priority inference.Priority
	Request  llm.Request
}

// fakeService 是假的推理服务：鉴权、路由、NDJSON 流式输出、断开即取消。
type fakeService struct {
	mu          sync.Mutex
	installed   map[string]bool
	scripts     []script
	calls       []received
	resets      []string
	interactive *bool
	// 每有一个对话因为客户端断开而结束，就收到一次。
	disconnected chan struct{}
}

func newFakeService(scripts ...script) *fakeService {
	return &fakeService{installed: map[string]bool{"test/model": true}, scripts: scripts, disconnected: make(chan struct{}, 16)}
}

func (s *fakeService) received() []received {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]received(nil), s.calls...)
}

func respond(w http.ResponseWriter, status int, value any) {
	data, _ := json.Marshal(value)
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.WriteHeader(status)
	_, _ = w.Write(data)
}

func fail(w http.ResponseWriter, status int, code, message string) {
	respond(w, status, inference.ErrorResponse{Error: inference.ErrorBody{Code: code, Message: message}})
}

func (s *fakeService) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "Bearer "+token {
		fail(w, 401, inference.CodeUnauthorized, "missing or wrong bearer token")
		return
	}
	body, _ := io.ReadAll(r.Body)
	switch r.Method + " " + r.URL.Path {
	case "GET /v1/health":
		s.mu.Lock()
		health := inference.Health{Status: "ok", WireVersion: inference.WireVersion, Backend: "fake", InteractiveRecentlyActive: s.interactive}
		if s.interactive != nil {
			window := 30.0
			health.InteractiveWindowSeconds = &window
		}
		s.mu.Unlock()
		respond(w, 200, health)
	case "GET /v1/models":
		verified := true
		respond(w, 200, inference.ModelsResponse{CacheScope: "model", Models: []inference.ModelInfo{
			{Tag: "test/model", Identifier: "mlx:model", Kind: "chat", DisplayName: "Test", Verified: &verified, Installed: true},
		}})
	case "POST /v1/chat", "POST /v1/prepare":
		var call inference.ChatCall
		if json.Unmarshal(body, &call) != nil {
			fail(w, 400, inference.CodeBadRequest, "request body does not match the wire format")
			return
		}
		request, ok := call.Request.LLM()
		if !ok {
			fail(w, 400, inference.CodeBadRequest, "unknown message role")
			return
		}
		if !s.installed[call.Model] {
			fail(w, 404, inference.CodeModelNotInstalled, call.Model)
			return
		}
		s.mu.Lock()
		index := 0
		for _, c := range s.calls {
			if c.Path == "/v1/chat" {
				index++
			}
		}
		s.calls = append(s.calls, received{Path: r.URL.Path, Model: call.Model, Priority: call.Priority, Request: request})
		var turn script
		if r.URL.Path == "/v1/chat" && index < len(s.scripts) {
			turn = s.scripts[index]
		}
		s.mu.Unlock()
		if r.URL.Path == "/v1/prepare" {
			respond(w, 200, map[string]string{})
			return
		}
		s.chat(w, r, turn)
	case "POST /v1/reset":
		var call inference.ModelCall
		_ = json.Unmarshal(body, &call)
		if !s.installed[call.Model] {
			fail(w, 404, inference.CodeModelNotInstalled, call.Model)
			return
		}
		s.mu.Lock()
		s.resets = append(s.resets, call.Model)
		s.mu.Unlock()
		respond(w, 200, map[string]string{})
	case "POST /v1/embed":
		var call inference.EmbedCall
		if json.Unmarshal(body, &call) != nil || (call.Kind != inference.EmbedQuery && call.Kind != inference.EmbedPassage) {
			fail(w, 400, inference.CodeBadRequest, "kind must be query or passage")
			return
		}
		response := inference.EmbedResponse{Identifier: "fake:embedder", Vectors: [][]float32{}}
		for _, text := range call.Texts {
			query := float32(0)
			if call.Kind == inference.EmbedQuery {
				query = 1
			}
			response.Vectors = append(response.Vectors, []float32{float32(len([]rune(text))), query, 0.5})
		}
		respond(w, 200, response)
	default:
		fail(w, 404, inference.CodeNotFound, "unknown path")
	}
}

func (s *fakeService) chat(w http.ResponseWriter, r *http.Request, turn script) {
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.WriteHeader(200)
	flusher := w.(http.Flusher)
	// 头部先发出去：响应一定是分块传输的，哪怕一个事件都没有。
	flusher.Flush()
	write := func(event inference.Event) {
		line, _ := json.Marshal(event)
		line = append(line, '\n')
		if turn.byteAtATime {
			for _, b := range line {
				_, _ = w.Write([]byte{b})
				flusher.Flush()
			}
			return
		}
		_, _ = w.Write(line)
		flusher.Flush()
	}
	for _, event := range turn.events {
		if wire, ok := inference.NewEvent(event); ok {
			write(wire)
		}
	}
	switch {
	case turn.endless:
		text := "x"
		for {
			select {
			case <-r.Context().Done():
				s.disconnected <- struct{}{}
				return
			case <-time.After(5 * time.Millisecond):
				write(inference.Event{Type: "text", Text: &text})
			}
		}
	case turn.errorCode != "":
		write(inference.Event{Type: "error", Code: &turn.errorCode, Message: &turn.errorMessage})
	case turn.abort:
		panic(http.ErrAbortHandler)
	}
}

// start 在 Unix socket 与回环 TCP 上各起一个监听，返回两个客户端。
func start(t *testing.T, service *fakeService) (unix, tcp *inference.Client) {
	t.Helper()
	// Unix socket 的路径有长度上限（macOS 103 字节），t.TempDir() 带着测试名，可能太长。
	dir, err := os.MkdirTemp("", "amai-inf")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	path := filepath.Join(dir, "s.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	unixServer := httptest.NewUnstartedServer(service)
	unixServer.Listener = listener
	unixServer.Start()
	t.Cleanup(unixServer.Close)
	tcpServer := httptest.NewServer(service)
	t.Cleanup(tcpServer.Close)
	address := tcpServer.Listener.Addr().(*net.TCPAddr)
	return inference.NewClient(inference.UnixSocket(path), token), inference.NewClient(inference.TCP("127.0.0.1", address.Port), token)
}

var hash = ^uint64(0)

// 与 Swift 测试里的 `request` 相同：非 ASCII 的 system、工具、带 64 位哈希的图片、读不出参数的工具调用、ProviderState。
var fullRequest = llm.Request{
	System: "规则。\nRules with \"quotes\" and \U0001F600.",
	Tools:  []llm.ToolSpec{{Name: "search", Description: "Search.", ParametersJSON: `{"type":"object","properties":{"q":{"type":"string"}}}`}},
	Messages: []llm.Message{
		llm.UserMessage("看这张图", llm.Image{JPEG: []byte{0xFF, 0xD8, 0x00, 0xFF}, PerceptualHash: &hash}),
		{Role: llm.RoleAssistant, ToolCalls: []llm.ToolCall{{ID: "call_1", Name: "search", ArgumentsJSON: ""}}, ProviderState: "opaque"},
		llm.ToolMessage("[]", llm.ToolCall{ID: "call_1", Name: "search"}),
	},
	MaxTokens: 77, Temperature: 0, Ephemeral: true,
}

var helloEvents = []llm.Event{
	llm.TextDelta{Text: "he"}, llm.TextDelta{Text: "llo"},
	llm.Finished{Usage: llm.Usage{InputTokens: 12, OutputTokens: 2, CachedInputTokens: 7}},
}

// "a ChatRequest survives the wire format unchanged, including a 64-bit image hash and an unparseable tool call"
func TestRequestRoundTrip(t *testing.T) {
	data, err := json.Marshal(inference.NewRequest(fullRequest))
	if err != nil {
		t.Fatal(err)
	}
	var wire inference.Request
	if err := json.Unmarshal(data, &wire); err != nil {
		t.Fatal(err)
	}
	back, ok := wire.LLM()
	if !ok || !back.Equal(fullRequest) {
		t.Errorf("round trip changed the request: %s", data)
	}
	if !strings.Contains(string(data), `"perceptualHash":"18446744073709551615"`) {
		t.Errorf("the hash is not a decimal string: %s", data)
	}
}

// "omitted fields take the ChatRequest defaults; an unknown role is rejected"
func TestRequestDefaults(t *testing.T) {
	var wire inference.Request
	if err := json.Unmarshal([]byte(`{"system":"s","messages":[{"role":"user","text":"hi"}]}`), &wire); err != nil {
		t.Fatal(err)
	}
	request, ok := wire.LLM()
	want := llm.Request{System: "s", Messages: []llm.Message{llm.UserMessage("hi")}, MaxTokens: 2048, Temperature: 0.3}
	if !ok || !request.Equal(want) {
		t.Errorf("%+v", request)
	}
	_ = json.Unmarshal([]byte(`{"system":"s","messages":[{"role":"system","text":"hi"}]}`), &wire)
	if _, ok := wire.LLM(); ok {
		t.Error("an unknown role was accepted")
	}
}

// "every ChatEvent survives the wire format"
func TestEventRoundTrip(t *testing.T) {
	events := []llm.Event{
		llm.TextDelta{Text: "增量"}, llm.ToolCallEvent{Call: llm.ToolCall{ID: "c", Name: "n", ArgumentsJSON: ""}},
		llm.ProviderState{State: "s"}, llm.Finished{Usage: llm.Usage{InputTokens: 1, OutputTokens: 2, CachedInputTokens: 3}},
	}
	for _, event := range events {
		wire, ok := inference.NewEvent(event)
		data, _ := json.Marshal(wire)
		var decoded inference.Event
		_ = json.Unmarshal(data, &decoded)
		if back, backOK := decoded.LLM(); !ok || !backOK || !reflect.DeepEqual(back, event) {
			t.Errorf("%#v came back as %#v (%s)", event, back, data)
		}
	}
	if _, ok := inference.NewEvent(llm.UsageUpdate{}); ok {
		t.Error("a usage update has no wire event in version 1")
	}
	for _, line := range []string{`{"type":"error","code":"x"}`, `{"type":"later-addition"}`, `{"type":"text"}`} {
		var decoded inference.Event
		_ = json.Unmarshal([]byte(line), &decoded)
		if _, ok := decoded.LLM(); ok {
			t.Errorf("%s converted to an event", line)
		}
	}
}

// 线上格式与 Swift 的一致性：Go 编码出的请求体与 Swift 的 JSONEncoder 编码出的在 JSON 语义上相同；
// Swift 编码出的事件与响应体，Go 解码之后得到同样的值。
func TestWireFormatMatchesSwift(t *testing.T) {
	type wireCase struct {
		Kind    string `json:"kind"`
		Name    string `json:"name"`
		Request struct {
			clienttest.RequestJSON
			Hashes [][]string `json:"hashes"`
		} `json:"request"`
		Priority inference.Priority   `json:"priority"`
		Event    clienttest.EventJSON `json:"event"`
		Wire     string               `json:"wire"`
	}
	others := map[string]string{}
	chats, events := 0, 0
	for _, c := range clienttest.Vectors[wireCase](t, "inference-wire.jsonl") {
		switch c.Kind {
		case "chat":
			chats++
			request := c.Request.Request()
			for m, hashes := range c.Request.Hashes {
				for i, text := range hashes {
					if text != "" {
						value, _ := strconv.ParseUint(text, 10, 64)
						request.Messages[m].Images[i].PerceptualHash = &value
					}
				}
			}
			data, err := json.Marshal(inference.ChatCall{Model: "mlx-community/test-model", Priority: c.Priority, Request: inference.NewRequest(request)})
			if err != nil {
				t.Fatal(err)
			}
			// 一处表示上的差别：llm.Message 用空字符串表示"没有 ProviderState"，Swift 的可选值还能表示"有、但为空"。
			// 这个用例里有一条 ProviderState 为空字符串的消息：Swift 发出 `"providerState":""`，Go 省略。
			// 服务端读到的都是"没有可用的 ProviderState"（下面的反方向比较照常进行）。
			if c.Name != "provider state that is not a block list" {
				clienttest.SameJSON(t, c.Name, data, []byte(c.Wire))
			}
			// 反方向：Swift 编码出的请求，Go 解码之后与原来的请求相同。
			var decoded inference.ChatCall
			if err := json.Unmarshal([]byte(c.Wire), &decoded); err != nil {
				t.Fatalf("%s: %v", c.Name, err)
			}
			if back, ok := decoded.Request.LLM(); !ok || !back.Equal(request) || decoded.Priority != c.Priority {
				t.Errorf("%s: decoding Swift's request gave a different request", c.Name)
			}
		case "event":
			events++
			var decoded inference.Event
			if err := json.Unmarshal([]byte(c.Wire), &decoded); err != nil {
				t.Fatal(err)
			}
			want := clienttest.StreamCase{}
			want.Out.Events = []clienttest.EventJSON{c.Event}
			got, ok := decoded.LLM()
			if !ok || !reflect.DeepEqual(got, want.Events()[0]) {
				t.Errorf("%s decoded as %#v", c.Wire, got)
			}
			// Go 编码同一个事件，得到语义相同的 JSON。
			encoded, _ := inference.NewEvent(got)
			data, _ := json.Marshal(encoded)
			clienttest.SameJSON(t, c.Wire, data, []byte(c.Wire))
		default:
			others[c.Name] = c.Wire
		}
	}
	if chats < 40 || events < 8 {
		t.Errorf("%d chat and %d event vectors", chats, events)
	}

	same := func(name string, value any) {
		t.Helper()
		data, _ := json.Marshal(value)
		clienttest.SameJSON(t, name, data, []byte(others[name]))
	}
	yes, no, ninety, model := true, false, 90.0, "m/e"
	same("reset", inference.ModelCall{Model: "m/x"})
	same("residency-resident", inference.ResidencyCall{Model: "m/x", WarmUp: &yes})
	same("residency-idle", inference.ResidencyCall{Model: "m/x", IdleUnloadSeconds: &ninety, WarmUp: &no})
	same("embed-default", inference.EmbedCall{Texts: []string{"ab", "汉字"}, Kind: inference.EmbedQuery})
	same("embed-model", inference.EmbedCall{Model: &model, Texts: []string{}, Kind: inference.EmbedPassage})

	decode := func(name string, into any) {
		t.Helper()
		if err := json.Unmarshal([]byte(others[name]), into); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	var embedded inference.EmbedResponse
	decode("embed-response", &embedded)
	if embedded.Identifier != "fake:embedder" || !reflect.DeepEqual(embedded.Vectors, [][]float32{{2, 1, 0.5}, {}}) {
		t.Errorf("%+v", embedded)
	}
	var failure inference.ErrorResponse
	decode("error", &failure)
	if failure.Error != (inference.ErrorBody{Code: inference.CodeModelNotInstalled, Message: "missing/model"}) {
		t.Errorf("%+v", failure)
	}
	var models inference.ModelsResponse
	decode("models", &models)
	if models.CacheScope != "model" || len(models.Models) != 2 || !models.Models[0].Installed || *models.Models[0].Loaded ||
		*models.Models[0].MemoryGB != 2 || models.Models[1].Loaded != nil || models.Models[1].Kind != "embedding" {
		t.Errorf("%+v", models)
	}
	var health, old inference.Health
	decode("health", &health)
	decode("health-old", &old)
	if !health.GateBusy || health.ActiveRequests != 2 || health.UptimeSeconds != 12.5 || health.WireVersion != inference.WireVersion ||
		health.InteractiveRecentlyActive == nil || !*health.InteractiveRecentlyActive || *health.InteractiveWindowSeconds != 30 {
		t.Errorf("%+v", health)
	}
	if old.Status != "ok" || old.InteractiveRecentlyActive != nil || old.InteractiveWindowSeconds != nil {
		t.Errorf("%+v", old)
	}
}

// "a chat streams the backend's events in order, with model, priority and request passed through"
func TestChatStreams(t *testing.T) {
	service := newFakeService(script{events: helloEvents})
	client, _ := start(t, service)
	model := inference.NewModel(client, "test/model", inference.PriorityBackground)
	if model.Identifier() != "mlx:model" || model.SendsDataOffDevice() || !model.SupportsImages() || !model.SupportsTools() {
		t.Errorf("identifier %q or capabilities are wrong", model.Identifier())
	}
	events, err := clienttest.Collect(model.Stream(context.Background(), fullRequest))
	if err != nil || !reflect.DeepEqual(events, helloEvents) {
		t.Fatalf("%v %#v", err, events)
	}
	calls := service.received()
	if len(calls) != 1 || calls[0].Model != "test/model" || calls[0].Priority != inference.PriorityBackground || !calls[0].Request.Equal(fullRequest) {
		t.Errorf("the service received %+v", calls)
	}
	model.Reset(context.Background())
	if !reflect.DeepEqual(service.resets, []string{"test/model"}) {
		t.Errorf("resets %v", service.resets)
	}
	model.Prepare(context.Background(), fullRequest)
	if calls = service.received(); len(calls) != 2 || calls[1].Path != "/v1/prepare" || !calls[1].Request.Equal(fullRequest) {
		t.Errorf("after prepare the service received %+v", calls)
	}
	// 缺省的优先级是 interactive。
	if inference.NewModel(client, "org/sub/name", "").Priority() != inference.PriorityInteractive ||
		inference.NewModel(client, "org/sub/name", "").Identifier() != "mlx:name" || inference.NewModel(client, "bare", "").Identifier() != "mlx:bare" {
		t.Error("defaults are wrong")
	}
}

// "the unix socket ..., and the same interface works over loopback TCP"
func TestTransports(t *testing.T) {
	service := newFakeService(script{events: helloEvents}, script{events: helloEvents})
	unix, tcp := start(t, service)
	for name, client := range map[string]*inference.Client{"unix": unix, "tcp": tcp} {
		ctx := context.Background()
		health, err := client.Health(ctx)
		if err != nil || health.Status != "ok" || health.WireVersion != 1 {
			t.Errorf("%s: health %+v %v", name, health, err)
		}
		models, err := client.Models(ctx)
		if err != nil || models.CacheScope != "model" || len(models.Models) != 1 {
			t.Errorf("%s: models %+v %v", name, models, err)
		}
		events, err := clienttest.Collect(inference.NewModel(client, "test/model", "").Stream(ctx, fullRequest))
		if err != nil || len(events) != 3 {
			t.Errorf("%s: %v %#v", name, err, events)
		}
		embedded, err := client.Embed(ctx, []string{"ab", "abc"}, inference.EmbedQuery, "")
		if err != nil || embedded.Identifier != "fake:embedder" || !reflect.DeepEqual(embedded.Vectors, [][]float32{{2, 1, 0.5}, {3, 1, 0.5}}) {
			t.Errorf("%s: embed %+v %v", name, embedded, err)
		}
		if err := client.SetResidency(ctx, "test/model", nil, true); err == nil {
			// 假服务端没有这个接口：得到的是服务给出的 not_found，而不是连接错误。
			t.Errorf("%s: residency succeeded against a service without it", name)
		} else if service := new(inference.ServiceError); !errors.As(err, &service) || service.Code != inference.CodeNotFound {
			t.Errorf("%s: residency %v", name, err)
		}
	}
}

func TestEndpointIsOnDevice(t *testing.T) {
	onDevice := []inference.Endpoint{
		inference.UnixSocket("/tmp/x.sock"), inference.TCP("127.0.0.1", 1), inference.TCP("::1", 1), inference.TCP("LocalHost", 1),
	}
	for _, endpoint := range onDevice {
		if !endpoint.IsOnDevice() || inference.NewModel(inference.NewClient(endpoint, token), "m", "").SendsDataOffDevice() {
			t.Errorf("%s is treated as off-device", endpoint)
		}
	}
	// 保守：认不出来的地址一律按离开本机处理，包括别的回环写法与局域网地址。
	offDevice := []inference.Endpoint{
		inference.TCP("192.168.1.20", 1), inference.TCP("inference.example.test", 1), inference.TCP("0.0.0.0", 1),
		inference.TCP("127.0.0.2", 1), inference.TCP("", 1),
	}
	for _, endpoint := range offDevice {
		if endpoint.IsOnDevice() || !inference.NewModel(inference.NewClient(endpoint, token), "m", "").SendsDataOffDevice() {
			t.Errorf("%s is treated as on-device", endpoint)
		}
	}
}

func serviceError(t *testing.T, err error) *inference.ServiceError {
	t.Helper()
	var service *inference.ServiceError
	if !errors.As(err, &service) {
		t.Fatalf("expected a ServiceError, got %v", err)
	}
	if llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v is retryable", err)
	}
	return service
}

// "a wrong token is refused before anything reaches the backend"
func TestAuthentication(t *testing.T) {
	service := newFakeService()
	client, _ := start(t, service)
	wrong := inference.NewClient(client.Endpoint(), "wrong-token-0123456789abcdef")
	_, err := wrong.Health(context.Background())
	if serviceError(t, err).Code != inference.CodeUnauthorized {
		t.Errorf("%v", err)
	}
	_, err = clienttest.Collect(inference.NewModel(wrong, "test/model", "").Stream(context.Background(), fullRequest))
	if serviceError(t, err).Code != inference.CodeUnauthorized {
		t.Errorf("%v", err)
	}
	if len(service.received()) != 0 {
		t.Error("a request reached the backend")
	}
}

// "errors keep their kind across the service: not installed, a failure mid-stream"
func TestErrors(t *testing.T) {
	service := newFakeService(script{events: []llm.Event{llm.TextDelta{Text: "partial"}}, errorCode: inference.CodeGenerationFailed, errorMessage: "CANARY boom"})
	client, _ := start(t, service)
	_, err := clienttest.Collect(inference.NewModel(client, "missing/model", "").Stream(context.Background(), fullRequest))
	if failure := serviceError(t, err); failure.Code != inference.CodeModelNotInstalled || failure.Message != "missing/model" {
		t.Errorf("%v", err)
	}
	if len(service.received()) != 0 {
		t.Error("a request for a missing model reached the backend")
	}
	if err := client.Reset(context.Background(), "missing/model"); serviceError(t, err).Code != inference.CodeModelNotInstalled {
		t.Errorf("%v", err)
	}
	events, err := clienttest.Collect(inference.NewModel(client, "test/model", "").Stream(context.Background(), fullRequest))
	failure := serviceError(t, err)
	if failure.Code != inference.CodeGenerationFailed || failure.Message != "CANARY boom" || !reflect.DeepEqual(events, []llm.Event{llm.TextDelta{Text: "partial"}}) {
		t.Errorf("%v after %#v", err, events)
	}
	// 错误的文字只有代码：服务给出的说明可能带有内容。
	var logs bytes.Buffer
	slog.New(slog.NewTextHandler(&logs, nil)).Info("failed", "error", err, "value", failure)
	if strings.Contains(err.Error()+logs.String(), "CANARY") {
		t.Errorf("the error text carries the message: %s %s", err, logs.String())
	}
}

// 流在 finished 之前结束（干净的结尾或连接中途断开）是"中断的流"，按瞬时失败处理；连不上是瞬时的网络错误。
func TestIncompleteStreamsAndConnectionFailures(t *testing.T) {
	partial := []llm.Event{llm.TextDelta{Text: "he"}, llm.ToolCallEvent{Call: llm.ToolCall{ID: "c", Name: "n", ArgumentsJSON: "{}"}}}
	service := newFakeService(script{events: partial, cut: true}, script{events: partial, abort: true}, script{cut: true})
	client, _ := start(t, service)
	for index := range 3 {
		events, err := clienttest.Collect(inference.NewModel(client, "test/model", "").Stream(context.Background(), fullRequest))
		if !errors.As(err, new(llm.IncompleteStream)) || !llm.ClassifyRetry(err).Retryable {
			t.Errorf("stream %d: %v", index, err)
		}
		if index < 2 && !reflect.DeepEqual(events, partial) {
			t.Errorf("stream %d: %#v", index, events)
		}
	}

	gone := inference.NewClient(inference.UnixSocket(filepath.Join(os.TempDir(), "amai-inf-nobody-listens.sock")), token)
	_, err := gone.Health(context.Background())
	var call *llm.CallError
	if !errors.As(err, &call) || call.Kind != llm.KindNetwork || !llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	_, err = clienttest.Collect(inference.NewModel(gone, "test/model", "").Stream(context.Background(), fullRequest))
	if !errors.As(err, &call) || call.Kind != llm.KindNetwork {
		t.Errorf("%v", err)
	}
}

// "ending the iteration disconnects, and the server cancels the generation"
func TestCancellation(t *testing.T) {
	waitForDisconnect := func(t *testing.T, service *fakeService) {
		t.Helper()
		select {
		case <-service.disconnected:
		case <-time.After(5 * time.Second):
			t.Error("the server did not see the connection close")
		}
	}
	t.Run("breaking out of the loop", func(t *testing.T) {
		service := newFakeService(script{endless: true})
		client, _ := start(t, service)
		received := 0
		for _, err := range inference.NewModel(client, "test/model", "").Stream(context.Background(), fullRequest) {
			if err != nil {
				t.Fatal(err)
			}
			if received++; received == 3 {
				break
			}
		}
		waitForDisconnect(t, service)
	})
	t.Run("cancelling the context", func(t *testing.T) {
		service := newFakeService(script{endless: true})
		_, client := start(t, service)
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		received := 0
		var last error
		for _, err := range inference.NewModel(client, "test/model", "").Stream(ctx, fullRequest) {
			if received++; received == 3 {
				cancel()
			}
			last = err
		}
		if !errors.Is(last, context.Canceled) || llm.ClassifyRetry(last).Retryable {
			t.Errorf("%v", last)
		}
		waitForDisconnect(t, service)
	})
	t.Run("the service reporting a cancellation", func(t *testing.T) {
		service := newFakeService(script{errorCode: inference.CodeCancelled})
		client, _ := start(t, service)
		_, err := clienttest.Collect(inference.NewModel(client, "test/model", "").Stream(context.Background(), fullRequest))
		if !errors.Is(err, context.Canceled) {
			t.Errorf("%v", err)
		}
	})
}

// 分片边界落在任意位置（逐字节到达）结果相同。对应 "chunked bodies decode the same however the bytes are split"。
func TestStreamIsTheSameHoweverTheBytesAreSplit(t *testing.T) {
	events := []llm.Event{
		llm.TextDelta{Text: "多字节：汉字 \U0001F600\n换行"}, llm.ProviderState{State: "s"},
		llm.ToolCallEvent{Call: llm.ToolCall{ID: "c1", Name: "search", ArgumentsJSON: `{"q":"x\ny"}`}},
		llm.Finished{Usage: llm.Usage{InputTokens: 5, OutputTokens: 6, CachedInputTokens: 4}},
	}
	service := newFakeService(script{events: events}, script{events: events, byteAtATime: true})
	client, _ := start(t, service)
	for range 2 {
		got, err := clienttest.Collect(inference.NewModel(client, "test/model", "").Stream(context.Background(), fullRequest))
		if err != nil || !reflect.DeepEqual(got, events) {
			t.Errorf("%v %#v", err, got)
		}
	}
}

func TestInteractiveRecentlyActive(t *testing.T) {
	service := newFakeService()
	client, _ := start(t, service)
	if _, err := client.InteractiveRecentlyActive(context.Background()); !errors.Is(err, inference.ErrInteractiveActivityUnknown) {
		t.Errorf("a service without the field: %v", err)
	}
	for _, active := range []bool{true, false} {
		service.mu.Lock()
		service.interactive = &active
		service.mu.Unlock()
		got, err := client.InteractiveRecentlyActive(context.Background())
		if err != nil || got != active {
			t.Errorf("active=%v: %v %v", active, got, err)
		}
	}
}

// 与 agent.NativeLoopExecutor 配合：流出一个工具调用之后连接断开（没有 finished），整轮重试，工具只执行一次。
// 推理服务没有限流，所以这里没有 429 的场景。
func TestNativeLoopRetriesAnInterruptedStreamAndRunsTheToolOnce(t *testing.T) {
	call := func(title string) llm.Event {
		return llm.ToolCallEvent{Call: llm.ToolCall{ID: "call_1", Name: clienttest.LoopTool, ArgumentsJSON: `{"title":"` + title + `"}`}}
	}
	service := newFakeService(
		// 这个调用看上去是完整的，但流没有结束：执行器不能执行它。
		script{events: []llm.Event{call("写")}, abort: true},
		script{events: []llm.Event{call("写论文"), llm.Finished{Usage: llm.Usage{InputTokens: 30, OutputTokens: 12}}}},
		script{events: []llm.Event{llm.TextDelta{Text: "已记录。"}, llm.Finished{Usage: llm.Usage{InputTokens: 50, OutputTokens: 6, CachedInputTokens: 40}}}},
	)
	client, _ := start(t, service)
	run := clienttest.RunRetryScenario(t, inference.NewModel(client, "test/model", inference.PriorityBackground), time.Second)
	if run.Result.Status() != "completed" || run.Result.Summary != "已记录。" || run.Result.Record.ModelRetries != 1 {
		t.Fatalf("status %s, summary %q, retries %d", run.Result.Status(), run.Result.Summary, run.Result.Record.ModelRetries)
	}
	if !reflect.DeepEqual(run.Titles, []string{"写论文"}) {
		t.Errorf("the tool ran with %q, want exactly once with the complete arguments", run.Titles)
	}
	calls := service.received()
	if len(calls) != 3 || !calls[0].Request.Equal(calls[1].Request) || calls[1].Request.Equal(calls[2].Request) {
		t.Errorf("%d requests; the retry must resend the same request", len(calls))
	}
	for _, c := range calls {
		if c.Priority != inference.PriorityBackground {
			t.Errorf("priority %q", c.Priority)
		}
	}
	if usage := run.Result.Usage(); usage.InputTokens != 80 || usage.OutputTokens != 18 || usage.CachedInputTokens != 40 {
		t.Errorf("usage %+v", usage)
	}
	// 本机的服务：访问主体是设备，不是云端引擎。
	if run.Result.Record.Principal != "device:mlx:model" {
		t.Errorf("principal %q", run.Result.Record.Principal)
	}
}

// 对真实的 Swift 服务进程（`amai-inference`）核对 HTTP 封装与线上格式。只在设置了 AMAI_INFERENCE_BIN
// （可执行文件的路径，旁边要有 mlx.metallib）时运行，缺省跳过。
//
// 只走不需要加载模型的路径：健康检查、模型目录、鉴权失败、对没有安装的模型发起对话 / 预填充 / 重置。
// 不做任何推理，不占用 GPU。
func TestAgainstTheRealService(t *testing.T) {
	binary := os.Getenv("AMAI_INFERENCE_BIN")
	if binary == "" {
		t.Skip("set AMAI_INFERENCE_BIN to run against the real amai-inference")
	}
	dir, err := os.MkdirTemp("", "amai-inf")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	tokenFile, socket := filepath.Join(dir, "token"), filepath.Join(dir, "s.sock")
	if err := os.WriteFile(tokenFile, []byte(token+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	process, err := os.StartProcess(binary, []string{binary, "--socket", socket, "--token-file", tokenFile}, &os.ProcAttr{
		Files: []*os.File{nil, os.Stderr, os.Stderr},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = process.Signal(os.Interrupt)
		_, _ = process.Wait()
	})

	client := inference.NewClient(inference.UnixSocket(socket), token)
	ctx := context.Background()
	var health inference.Health
	for deadline := time.Now().Add(20 * time.Second); ; {
		if health, err = client.Health(ctx); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the service did not come up: %v", err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if health.Status != "ok" || health.WireVersion != inference.WireVersion || health.GateBusy || health.ActiveRequests != 0 {
		t.Errorf("health %+v", health)
	}
	// 刚启动、没有任何交互式请求：服务给出这一项，值为 false。
	if active, err := client.InteractiveRecentlyActive(ctx); err != nil || active {
		t.Errorf("interactive activity %v %v", active, err)
	}
	if health.InteractiveWindowSeconds == nil || *health.InteractiveWindowSeconds != 30 {
		t.Errorf("window %v", health.InteractiveWindowSeconds)
	}
	models, err := client.Models(ctx)
	if err != nil || models.CacheScope != "model" || len(models.Models) == 0 {
		t.Errorf("models %+v %v", models, err)
	}

	wrong := inference.NewClient(inference.UnixSocket(socket), "wrong-token-0123456789abcdef")
	if _, err := wrong.Health(ctx); serviceError(t, err).Code != inference.CodeUnauthorized {
		t.Errorf("%v", err)
	}
	const missing = "amai-test/not-installed-model"
	_, err = clienttest.Collect(inference.NewModel(client, missing, inference.PriorityBackground).Stream(ctx, fullRequest))
	if failure := serviceError(t, err); failure.Code != inference.CodeModelNotInstalled || failure.Message != missing {
		t.Errorf("%v", err)
	}
	if err := client.Reset(ctx, missing); serviceError(t, err).Code != inference.CodeModelNotInstalled {
		t.Errorf("%v", err)
	}
	if err := client.Prepare(ctx, missing, inference.PriorityBackground, fullRequest); serviceError(t, err).Code != inference.CodeModelNotInstalled {
		t.Errorf("%v", err)
	}
	if err := client.SetResidency(ctx, missing, nil, false); serviceError(t, err).Code != inference.CodeModelNotInstalled {
		t.Errorf("%v", err)
	}
	if _, err := client.Embed(ctx, []string{"x"}, inference.EmbedKind("neither"), ""); serviceError(t, err).Code != inference.CodeBadRequest {
		t.Errorf("%v", err)
	}
}
