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
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/host/internal/app"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
	"github.com/Penrose0v0/Amai/host/internal/transport"
)

// 子进程夹具：编译出真实的 amai-host，在临时数据目录、Unix socket 与 TLS 上启动它；一个只在测试里存在的假推理服务
// （Unix socket，说 amai-inference 的协议）给出确定的回答与向量。没有任何真实的网络或模型调用。

var (
	buildOnce   sync.Once
	binaryPath  string
	buildOutput []byte
	buildErr    error
)

// hostBinary 编译一次 amai-host（开着竞态检测）。
func hostBinary(t *testing.T) string {
	t.Helper()
	buildOnce.Do(func() {
		dir, err := os.MkdirTemp("", "amai-host-e2e-bin-")
		if err != nil {
			buildErr = err
			return
		}
		binaryPath = filepath.Join(dir, "amai-host")
		if runtime.GOOS == "windows" {
			binaryPath += ".exe"
		}
		buildOutput, buildErr = exec.Command("go", "build", "-race", "-o", binaryPath, "../cmd/amai-host").CombinedOutput()
	})
	if buildErr != nil {
		t.Fatalf("build amai-host: %v\n%s", buildErr, buildOutput)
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

// shortDir：Unix socket 的路径有长度上限，t.TempDir() 在 macOS 上太深。
func shortDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "amh-e2e-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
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

// environment 是一次测试的目录与环境变量（同一个 Host 的多次启动共用）。
type environment struct {
	t         *testing.T
	home      string
	dataDir   string
	backupDir string
	socket    string
	mcpSocket string
	env       []string
	logs      *syncBuffer
}

func newEnvironment(t *testing.T, inferenceSocket, inferenceTokenFile string) *environment {
	t.Helper()
	short := shortDir(t)
	root := t.TempDir()
	e := &environment{
		t: t, home: filepath.Join(root, "home"), dataDir: filepath.Join(root, "data"), backupDir: filepath.Join(root, "backups"),
		socket: filepath.Join(short, "h.sock"), mcpSocket: filepath.Join(short, "m.sock"), logs: &syncBuffer{},
	}
	_ = os.MkdirAll(e.home, 0o700)
	// 只保留运行 Go 程序需要的环境变量：不继承开发者机器上的 AMAI_*。
	for _, kv := range os.Environ() {
		key, _, _ := strings.Cut(kv, "=")
		if key == "PATH" || key == "TMPDIR" || key == "TZ" || strings.HasPrefix(key, "GO") {
			e.env = append(e.env, kv)
		}
	}
	e.env = append(e.env,
		"HOME="+e.home, "USERPROFILE="+e.home,
		"AMAI_HOST_DATA_DIR="+e.dataDir, "AMAI_HOST_SOCKET="+e.socket,
		"AMAI_HOST_SECRETS=file", "AMAI_HOST_MCP_LISTEN=unix:"+e.mcpSocket,
		"AMAI_HOST_BACKUP_DIR="+e.backupDir, "AMAI_HOST_LOG_LEVEL=debug",
		"AMAI_HOST_INFERENCE=unix:"+inferenceSocket, "AMAI_HOST_INFERENCE_TOKEN_FILE="+inferenceTokenFile,
	)
	return e
}

// hostProcess 是一个运行中的 amai-host serve。
type hostProcess struct {
	t       *testing.T
	cmd     *exec.Cmd
	exited  chan struct{}
	waitErr error
	info    app.RuntimeInfo
}

func (e *environment) start() *hostProcess {
	e.t.Helper()
	cmd := exec.Command(hostBinary(e.t), "serve", "--listen", "127.0.0.1:0")
	cmd.Env = e.env
	cmd.Stderr = e.logs
	cmd.Stdout = e.logs
	if err := cmd.Start(); err != nil {
		e.t.Fatal(err)
	}
	p := &hostProcess{t: e.t, cmd: cmd, exited: make(chan struct{})}
	go func() {
		p.waitErr = cmd.Wait()
		close(p.exited)
	}()
	e.t.Cleanup(func() { p.kill() })
	deadline := time.Now().Add(60 * time.Second)
	for {
		select {
		case <-p.exited:
			e.t.Fatalf("amai-host exited during startup: %v\n%s", p.waitErr, tail(e.logs.String()))
		default:
		}
		if info, err := app.ReadRuntimeInfo(e.dataDir); err == nil && info.PID == cmd.Process.Pid {
			if conn, err := net.Dial("unix", info.Socket); err == nil {
				_ = conn.Close()
				p.info = info
				return p
			}
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("amai-host did not become ready\n%s", tail(e.logs.String()))
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// stop 发 SIGTERM 并等它优雅退出。
func (p *hostProcess) stop() {
	p.t.Helper()
	_ = p.cmd.Process.Signal(syscall.SIGTERM)
	select {
	case <-p.exited:
		if p.waitErr != nil {
			p.t.Fatalf("amai-host did not exit cleanly: %v", p.waitErr)
		}
	case <-time.After(60 * time.Second):
		p.t.Fatal("amai-host did not stop")
	}
}

// kill 发 SIGKILL（kill -9）。
func (p *hostProcess) kill() {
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

// cli 运行一个 amai-host 子命令，返回退出码与输出。
func (e *environment) cli(args ...string) (int, string, string) {
	e.t.Helper()
	cmd := exec.Command(hostBinary(e.t), args...)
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

// MARK: 假推理服务

const (
	fakeModelTag  = "test/e2e-model"
	fakeAnswerOne = "这是假模型"
	fakeAnswerTwo = "给出的回答。"
)

// fakeInference 说 amai-inference 的协议（GET /v1/health、/v1/models；POST /v1/chat、/v1/prepare、/v1/reset、/v1/embed）。
// 对话总是回答两段固定的文字；向量按文字的长度确定地给出。
type fakeInference struct {
	token  string
	mu     sync.Mutex
	chats  int
	server *http.Server
}

func startFakeInference(t *testing.T, dir string) (socket, tokenFile string, fake *fakeInference) {
	t.Helper()
	socket = filepath.Join(dir, "inf.sock")
	tokenFile = filepath.Join(dir, "inf.token")
	fake = &fakeInference{token: "e2e-inference-token"}
	if err := os.WriteFile(tokenFile, []byte(fake.token+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	fake.server = &http.Server{Handler: fake}
	go func() { _ = fake.server.Serve(listener) }()
	t.Cleanup(func() { _ = fake.server.Close() })
	return socket, tokenFile, fake
}

func (f *fakeInference) chatCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.chats
}

func respondJSON(w http.ResponseWriter, status int, value any) {
	data, _ := json.Marshal(value)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}

func (f *fakeInference) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "Bearer "+f.token {
		respondJSON(w, 401, inference.ErrorResponse{Error: inference.ErrorBody{Code: inference.CodeUnauthorized, Message: "token"}})
		return
	}
	body, _ := io.ReadAll(r.Body)
	switch r.Method + " " + r.URL.Path {
	case "GET /v1/health":
		respondJSON(w, 200, inference.Health{Status: "ok", WireVersion: inference.WireVersion, Backend: "fake"})
	case "GET /v1/models":
		respondJSON(w, 200, inference.ModelsResponse{CacheScope: "model", Models: []inference.ModelInfo{
			{Tag: fakeModelTag, Identifier: "fake:e2e", Kind: "chat", DisplayName: "Fake", Installed: true},
		}})
	case "POST /v1/prepare", "POST /v1/reset", "POST /v1/residency":
		respondJSON(w, 200, map[string]string{})
	case "POST /v1/embed":
		var call inference.EmbedCall
		_ = json.Unmarshal(body, &call)
		response := inference.EmbedResponse{Identifier: "fake:embedder", Vectors: [][]float32{}}
		for _, text := range call.Texts {
			response.Vectors = append(response.Vectors, []float32{float32(len([]rune(text))%7) + 1, 1, 0.5})
		}
		respondJSON(w, 200, response)
	case "POST /v1/chat":
		var call inference.ChatCall
		if json.Unmarshal(body, &call) != nil || call.Model != fakeModelTag {
			respondJSON(w, 404, inference.ErrorResponse{Error: inference.ErrorBody{Code: inference.CodeModelNotInstalled, Message: call.Model}})
			return
		}
		f.mu.Lock()
		f.chats++
		f.mu.Unlock()
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.WriteHeader(200)
		flusher := w.(http.Flusher)
		for _, event := range []llm.Event{llm.TextDelta{Text: fakeAnswerOne}, llm.TextDelta{Text: fakeAnswerTwo}, llm.Finished{}} {
			wire, ok := inference.NewEvent(event)
			if !ok {
				continue
			}
			line, _ := json.Marshal(wire)
			_, _ = w.Write(append(line, '\n'))
			flusher.Flush()
		}
	default:
		respondJSON(w, 404, inference.ErrorResponse{Error: inference.ErrorBody{Code: inference.CodeNotFound, Message: "unknown path"}})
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
