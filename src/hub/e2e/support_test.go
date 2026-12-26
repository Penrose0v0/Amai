package e2e

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 子进程夹具：编译出真实的 amai-hub，在临时数据目录、本机通道与 TLS 上启动它；一个只在测试里存在的假模型服务
// （回环地址上的 OpenAI 兼容服务）给出确定的回答与向量。没有任何真实的网络或模型调用。

var (
	buildOnce   sync.Once
	binaryPath  string
	buildOutput []byte
	buildErr    error
)

// hubBinary 编译一次 amai-hub（开着竞态检测）。没有 Go 工具链的机器上（交叉编译的测试）由 AMAI_HUB_TEST_BINARY 给出编好的程序。
func hubBinary(t *testing.T) string {
	t.Helper()
	if prebuilt := os.Getenv("AMAI_HUB_TEST_BINARY"); prebuilt != "" {
		return prebuilt
	}
	buildOnce.Do(func() {
		dir, err := os.MkdirTemp("", "amai-hub-e2e-bin-")
		if err != nil {
			buildErr = err
			return
		}
		binaryPath = filepath.Join(dir, "amai-hub")
		if runtime.GOOS == "windows" {
			binaryPath += ".exe"
		}
		buildOutput, buildErr = exec.Command("go", "build", "-race", "-o", binaryPath, "../cmd/amai-hub").CombinedOutput()
	})
	if buildErr != nil {
		t.Fatalf("build amai-hub: %v\n%s", buildErr, buildOutput)
	}
	return binaryPath
}

func TestMain(m *testing.M) {
	exit := m.Run()
	if binaryPath != "" {
		_ = os.RemoveAll(filepath.Dir(binaryPath))
	}
	os.Exit(exit)
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// environment 是一次测试的目录与环境变量（同一个 Hub 的多次启动共用）。
type environment struct {
	t         *testing.T
	home      string
	dataDir   string
	backupDir string
	env       []string
	logs      *syncBuffer
}

func newEnvironment(t *testing.T) *environment {
	t.Helper()
	root := t.TempDir()
	e := &environment{
		t: t, home: filepath.Join(root, "home"), dataDir: filepath.Join(root, "data"), backupDir: filepath.Join(root, "backups"), logs: &syncBuffer{},
	}
	_ = os.MkdirAll(e.home, 0o700)
	// 只保留运行 Go 程序需要的环境变量：不继承开发者机器上的 AMAI_*。
	for _, kv := range os.Environ() {
		key, _, _ := strings.Cut(kv, "=")
		switch key = strings.ToUpper(key); key {
		case "PATH", "TMPDIR", "TZ", "SYSTEMROOT", "TEMP", "TMP":
			e.env = append(e.env, kv)
		default:
			if strings.HasPrefix(key, "GO") {
				e.env = append(e.env, kv)
			}
		}
	}
	endpoint, mcpEndpoint := apptest.LocalEndpoint(t), apptest.LocalEndpoint(t)
	e.env = append(e.env,
		"HOME="+e.home, "USERPROFILE="+e.home,
		"AMAI_HUB_DATA_DIR="+e.dataDir, "AMAI_HUB_SOCKET="+endpoint,
		"AMAI_HUB_SECRETS=file", "AMAI_HUB_MCP_LISTEN="+localipc.URL(mcpEndpoint),
		"AMAI_HUB_BACKUP_DIR="+e.backupDir, "AMAI_HUB_LOG_LEVEL=debug",
	)
	return e
}

// hubProcess 是一个运行中的 amai-hub serve。
type hubProcess struct {
	t       *testing.T
	cmd     *exec.Cmd
	stdin   io.Closer
	exited  chan struct{}
	waitErr error
	info    app.RuntimeInfo
}

func (e *environment) start(extra ...string) *hubProcess {
	e.t.Helper()
	// --exit-with-parent：go test 被杀（超时、Ctrl-C）时 t.Cleanup 不会执行，Hub 随测试进程退出。
	cmd := exec.Command(hubBinary(e.t), append([]string{"serve", "--listen", "127.0.0.1:0", "--exit-with-parent"}, extra...)...)
	cmd.Env = e.env
	cmd.Stderr = e.logs
	cmd.Stdout = e.logs
	stdin, err := cmd.StdinPipe()
	if err != nil {
		e.t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		e.t.Fatal(err)
	}
	p := &hubProcess{t: e.t, cmd: cmd, stdin: stdin, exited: make(chan struct{})}
	go func() {
		p.waitErr = cmd.Wait()
		close(p.exited)
	}()
	e.t.Cleanup(func() { p.kill() })
	deadline := time.Now().Add(60 * time.Second)
	for {
		select {
		case <-p.exited:
			e.t.Fatalf("amai-hub exited during startup: %v\n%s", p.waitErr, tail(e.logs.String()))
		default:
		}
		if info, err := app.ReadRuntimeInfo(e.dataDir); err == nil && info.PID == cmd.Process.Pid {
			if conn, err := localipc.Dial(context.Background(), info.Socket); err == nil {
				_ = conn.Close()
				p.info = info
				return p
			}
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("amai-hub did not become ready\n%s", tail(e.logs.String()))
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// stop 让它优雅退出：发 SIGTERM；Windows 上没有，关掉给它的标准输入（--exit-with-parent）。
func (p *hubProcess) stop() {
	p.t.Helper()
	if runtime.GOOS == "windows" {
		_ = p.stdin.Close()
	} else {
		_ = p.cmd.Process.Signal(syscall.SIGTERM)
	}
	select {
	case <-p.exited:
		if p.waitErr != nil {
			p.t.Fatalf("amai-hub did not exit cleanly: %v", p.waitErr)
		}
	case <-time.After(60 * time.Second):
		p.t.Fatal("amai-hub did not stop")
	}
}

// kill 强行结束它（kill -9）。
func (p *hubProcess) kill() {
	select {
	case <-p.exited:
		return
	default:
	}
	_ = p.cmd.Process.Kill()
	<-p.exited
}

func tail(s string) string {
	if len(s) > 4000 {
		return "…" + s[len(s)-4000:]
	}
	return s
}

// cli 运行一个 amai-hub 子命令，返回退出码与输出。
func (e *environment) cli(args ...string) (int, string, string) {
	e.t.Helper()
	cmd := exec.Command(hubBinary(e.t), args...)
	cmd.Env = e.env
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	code := 0
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		code = exit.ExitCode()
	} else if err != nil {
		e.t.Fatal(err)
	}
	return code, stdout.String(), stderr.String()
}

// MARK: Connect 客户端

// authInterceptor 给每个请求（含流式）加上令牌与协议版本头。
type authInterceptor struct{ token string }

func (a authInterceptor) set(h http.Header) {
	h.Set("Authorization", "Bearer "+a.token)
	h.Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
}

func (a authInterceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		a.set(req.Header())
		return next(ctx, req)
	}
}

func (a authInterceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return func(ctx context.Context, spec connect.Spec) connect.StreamingClientConn {
		conn := next(ctx, spec)
		a.set(conn.RequestHeader())
		return conn
	}
}

func (a authInterceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return next
}

// MARK: 假模型服务

const (
	fakeModelName = "e2e-model"
	fakeAnswerOne = "这是假模型"
	fakeAnswerTwo = "给出的回答。"
)

// fakeModelService 是本机（回环地址）上的外部模型服务，说 OpenAI 兼容的协议（POST /v1/chat/completions、/v1/embeddings）。
// 在回环地址上，所以不要 Key、不需要云端确认（docs/project-structure-plan.md §5）。
// 对话总是回答两段固定的文字；向量按文字的长度确定地给出。
//
// 带工具的请求是记忆生成的运行（助手不带工具）：按脚本回放一次运行（见 memoryGenerationTurn）。
type fakeModelService struct {
	mu     sync.Mutex
	chats  int
	embeds int
	server *http.Server
	// URL 是 base URL（`http://127.0.0.1:<端口>/v1`）。
	URL string
	// background：记忆生成发来的模型调用次数。
	background int
	// hold：非 nil 时，下一次增量运行的第一次模型调用先发 held 信号，再等 release 关闭（模拟一次很慢的运行）。
	hold *fakeHold
	// authorizations：收到的 Authorization 头（外部服务不强制要求 Key：应当都是空的）。
	authorizations []string
}

type fakeHold struct {
	held    chan struct{}
	release chan struct{}
}

func startFakeModelService(t *testing.T) *fakeModelService {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	fake := &fakeModelService{URL: "http://" + listener.Addr().String() + "/v1"}
	fake.server = &http.Server{Handler: fake}
	go func() { _ = fake.server.Serve(listener) }()
	t.Cleanup(func() { _ = fake.server.Close() })
	return fake
}

// model 是指向这个服务的模型配置（记忆模型与助手共用）。
func (f *fakeModelService) model() *amaiv1.MemoryModelSettings {
	return &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_OPENAI,
		OpenaiModel: fakeModelName, OpenaiBaseUrl: f.URL,
	}
}

func (f *fakeModelService) chatCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.chats
}

func (f *fakeModelService) embedCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.embeds
}

func (f *fakeModelService) backgroundCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.background
}

func (f *fakeModelService) sentAuthorization() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, value := range f.authorizations {
		if value != "" {
			return true
		}
	}
	return false
}

// holdNextRun 让下一次增量运行停在第一次模型调用上：返回"已经停住"的信号与放行的函数。
func (f *fakeModelService) holdNextRun() (held <-chan struct{}, release func()) {
	hold := &fakeHold{held: make(chan struct{}), release: make(chan struct{})}
	f.mu.Lock()
	f.hold = hold
	f.mu.Unlock()
	var once sync.Once
	return hold.held, func() { once.Do(func() { close(hold.release) }) }
}

// 记忆生成运行的脚本。只认合成数据里的结构（时间范围、b: 引用），不认内容。
const fakeActivityTitle = "FAKE-ACTIVITY-TITLE-5150"

var (
	runRangePattern  = regexp.MustCompile(`(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) 到 (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})`)
	blockRefPattern  = regexp.MustCompile(`b:\d+`)
	dayClosePrefix   = "本次是**日终运行**"
	fakeRunFinished  = "完成。"
	fakeToolArgument = func(v map[string]any) string { data, _ := json.Marshal(v); return string(data) }
)

// chatRequest 是 OpenAI 兼容的对话请求里这里用到的部分。
type chatRequest struct {
	Model    string `json:"model"`
	Messages []struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"messages"`
	Tools []struct {
		Function struct {
			Name string `json:"name"`
		} `json:"function"`
	} `json:"tools"`
}

// text 是一条消息的文字（content 是字符串，或带图片时的分段数组）。
func messageText(content json.RawMessage) string {
	var text string
	if json.Unmarshal(content, &text) == nil {
		return text
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	_ = json.Unmarshal(content, &parts)
	for _, part := range parts {
		if part.Type == "text" {
			return part.Text
		}
	}
	return ""
}

func firstUserText(request chatRequest) string {
	for _, message := range request.Messages {
		if message.Role == "user" {
			return messageText(message.Content)
		}
	}
	return ""
}

// memoryGenerationTurn 是记忆生成一次运行里下一轮模型输出：
//   - 识别人物（工具里没有 upsert_activity）：先 search_memories，再结束。
//   - 增量 / 日终：先读这次运行时间范围的概览；增量运行里概览给出了内容块时，写一条覆盖整个范围、以第一个内容块为证据的活动；
//     然后结束。范围从任务说明里的"<开始> 到 <结束>"读出（本地时间的写法，原样传回）。
func memoryGenerationTurn(request chatRequest) []llm.Event {
	writes := false
	for _, tool := range request.Tools {
		if tool.Function.Name == "upsert_activity" {
			writes = true
		}
	}
	step := 0
	lastTool, task := "", ""
	for _, message := range request.Messages {
		switch message.Role {
		case "assistant":
			step++
		case "tool":
			lastTool = messageText(message.Content)
		case "user":
			if task == "" {
				task = messageText(message.Content)
			}
		}
	}
	call := func(name string, arguments map[string]any) []llm.Event {
		return []llm.Event{llm.ToolCallEvent{Call: llm.ToolCall{ID: fmt.Sprintf("c%d", step), Name: name, ArgumentsJSON: fakeToolArgument(arguments)}}}
	}
	finish := []llm.Event{llm.TextDelta{Text: fakeRunFinished}}
	if !writes {
		if step == 0 {
			return call("search_memories", map[string]any{})
		}
		return finish
	}
	match := runRangePattern.FindStringSubmatch(task)
	if match == nil {
		return finish
	}
	switch {
	case step == 0:
		return call("get_perception_overview", map[string]any{"from": match[1], "to": match[2]})
	case step == 1 && !strings.HasPrefix(task, dayClosePrefix):
		block := blockRefPattern.FindString(lastTool)
		if block == "" {
			return finish
		}
		return call("upsert_activity", map[string]any{
			"start": match[1], "end": match[2], "title": fakeActivityTitle, "privacy_level": 0, "evidence": []string{block},
		})
	default:
		return finish
	}
}

func respondJSON(w http.ResponseWriter, status int, value any) {
	data, _ := json.Marshal(value)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}

func (f *fakeModelService) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	f.mu.Lock()
	f.authorizations = append(f.authorizations, r.Header.Get("Authorization"))
	f.mu.Unlock()
	switch r.Method + " " + r.URL.Path {
	case "POST /v1/embeddings":
		var call struct {
			Input []string `json:"input"`
		}
		_ = json.Unmarshal(body, &call)
		type item struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		}
		data := []item{}
		for index, text := range call.Input {
			data = append(data, item{Index: index, Embedding: []float32{float32(len([]rune(text))%7) + 1, 1, 0.5}})
		}
		f.mu.Lock()
		f.embeds++
		f.mu.Unlock()
		respondJSON(w, 200, map[string]any{"object": "list", "data": data})
	case "POST /v1/chat/completions":
		var call chatRequest
		if json.Unmarshal(body, &call) != nil || call.Model != fakeModelName {
			respondJSON(w, 404, map[string]any{"error": map[string]string{"message": "model not found: " + call.Model}})
			return
		}
		events := []llm.Event{llm.TextDelta{Text: fakeAnswerOne}, llm.TextDelta{Text: fakeAnswerTwo}}
		f.mu.Lock()
		var hold *fakeHold
		if len(call.Tools) > 0 {
			f.background++
			events = memoryGenerationTurn(call)
			first, isCall := events[0].(llm.ToolCallEvent)
			isIncrementalStart := isCall && first.Call.Name == "get_perception_overview" &&
				!strings.HasPrefix(firstUserText(call), dayClosePrefix)
			if f.hold != nil && isIncrementalStart {
				hold, f.hold = f.hold, nil
			}
		} else {
			f.chats++
		}
		f.mu.Unlock()
		if hold != nil {
			close(hold.held)
			select {
			case <-hold.release:
			case <-r.Context().Done():
				return
			}
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(200)
		flusher := w.(http.Flusher)
		send := func(chunk any) {
			data, _ := json.Marshal(chunk)
			_, _ = fmt.Fprintf(w, "data: %s\n\n", data)
			flusher.Flush()
		}
		reason := "stop"
		for index, event := range events {
			switch event := event.(type) {
			case llm.TextDelta:
				send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": event.Text}}}})
			case llm.ToolCallEvent:
				reason = "tool_calls"
				send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{
					"index": index, "id": event.Call.ID, "type": "function",
					"function": map[string]any{"name": event.Call.Name, "arguments": event.Call.ArgumentsJSON},
				}}}}}})
			}
		}
		send(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{}, "finish_reason": reason}}})
		send(map[string]any{"choices": []any{}, "usage": map[string]any{"prompt_tokens": 10, "completion_tokens": 2}})
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
		flusher.Flush()
	default:
		respondJSON(w, 404, map[string]any{"error": map[string]string{"message": "unknown path"}})
	}
}

// MARK: 文件

// readTree 读出目录下的全部文件（相对路径 → 内容），跳过 skip 里的目录名。
func readTree(t *testing.T, root string, skip ...string) map[string][]byte {
	t.Helper()
	out := map[string][]byte{}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			for _, name := range skip {
				if d.Name() == name {
					return filepath.SkipDir
				}
			}
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(root, path)
		out[filepath.ToSlash(rel)] = data
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// scan 在目录下每个文件的原始字节里找这些文字。
func scan(t *testing.T, root string, needles ...[]byte) []string {
	t.Helper()
	var found []string
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || d.Type()&fs.ModeSocket != 0 {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, needle := range needles {
			if bytes.Contains(data, needle) {
				rel, _ := filepath.Rel(root, path)
				found = append(found, fmt.Sprintf("%q in %s", truncate(needle), rel))
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func truncate(b []byte) string {
	if len(b) > 24 {
		return string(b[:24])
	}
	return string(b)
}
