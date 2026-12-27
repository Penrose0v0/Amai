package mcpserver

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// stdio 薄转发的端到端：官方 SDK 的 CommandTransport 启动测试二进制自身作为转发进程（见 TestMain），
// 它把 stdin / stdout 的帧转发到测试里运行的 HTTP 端点。对应 AmaiMCPServerTests.stdioSubprocess
// 与 MCPHostileInputTests.outOfRangeLimit（以子进程方式验证越界的 limit 不让进程退出）。

// lockedBuffer 收子进程的 stderr：exec 在自己的 goroutine 里写，测试同时读。
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func forwardCommand(t *testing.T, args ...string) (*exec.Cmd, *lockedBuffer) {
	t.Helper()
	command := exec.Command(os.Args[0], args...)
	command.Env = append(os.Environ(), "AMAI_MCP_TEST_FORWARD=1", EnvForwardURL+"=", EnvForwardToken+"=", EnvForwardTokenFile+"=")
	stderr := &lockedBuffer{}
	command.Stderr = stderr
	return command, stderr
}

func connectStdio(t *testing.T, version string, args ...string) (*mcp.ClientSession, *lockedBuffer, error) {
	t.Helper()
	command, stderr := forwardCommand(t, args...)
	client := mcp.NewClient(&mcp.Implementation{Name: "amai-tests", Version: "1"}, nil)
	ctx, cancel := context.WithTimeout(ctxBg, 20*time.Second)
	defer cancel()
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: command, TerminateDuration: 2 * time.Second}, &mcp.ClientSessionOptions{ProtocolVersion: version})
	if err == nil {
		t.Cleanup(func() { _ = session.Close() })
	}
	return session, stderr, err
}

func writeTokenFile(t *testing.T, token string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "token")
	noError(t, os.WriteFile(path, []byte(token+"\n"), 0o600))
	return path
}

func TestForward_StdioEndToEnd(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	judge(t, s, domain.TopicsOf("goals"))
	f.grant(desktop, domain.ScopeMemory("goals"), domain.Personal)
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	tokenFile := writeTokenFile(t, f.issue(desktop))

	for _, version := range []string{"", "2025-11-25"} {
		session, stderr, err := connectStdio(t, version, "--url", f.url, "--token-file", tokenFile)
		if err != nil {
			t.Fatalf("connect over stdio (%q): %v; stderr: %s", version, err, stderr)
		}
		tools, err := session.ListTools(ctxBg, nil)
		noError(t, err)
		expect(t, len(tools.Tools) == 6 && tools.Tools[0].Name == "search_memory", "tools over stdio: %d", len(tools.Tools))

		detail := call(t, session, "get_observation", map[string]any{"id": "obs-1"})
		expect(t, !detail.isError && strings.Contains(detail.text, "release") && !strings.Contains(detail.text, "salary"), "detail: %s", detail.text)
		refused := call(t, session, "get_memory", map[string]any{"category": "work"})
		expect(t, refused.isError && refused.text == unavailableTo(desktop), "refused: %s", refused.text)
		// 越界的 limit：转发进程与 Hub 都不出错（Swift 曾因此崩溃，退出码 133）。
		for _, limit := range []any{1e300, -1e300, 9223372036854775808.0} {
			result := call(t, session, "search_observations", map[string]any{"query": "release", "limit": limit})
			expect(t, !result.isError && strings.Contains(result.text, "obs-1"), "limit %v: %s", limit, result.text)
		}

		// 并行的调用：每个回复完整、对得上自己的请求（stdout 上的帧不交错）。
		var wg sync.WaitGroup
		errs := make(chan string, 16)
		for i := range 16 {
			wg.Go(func() {
				id := "obs-1"
				if i%2 == 1 {
					id = fmt.Sprintf("missing-%d", i)
				}
				result, err := session.CallTool(ctxBg, &mcp.CallToolParams{Name: "get_observation", Arguments: map[string]any{"id": id}})
				if err != nil {
					errs <- err.Error()
					return
				}
				text := resultText(result)
				if (i%2 == 1) != text.isError {
					errs <- fmt.Sprintf("call %d: %s", i, text.text)
				}
			})
		}
		wg.Wait()
		close(errs)
		for problem := range errs {
			t.Error(problem)
		}
		expect(t, !strings.Contains(stderr.String(), "release"), "stderr carries content: %s", stderr)
	}
}

// Hub 没在运行：每个请求得到说明原因的错误，stderr 有一行说明；进程不打开任何数据库。
func TestForward_HubNotRunning(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	noError(t, err)
	address := listener.Addr().String()
	noError(t, listener.Close()) // 这个端口上没有人监听
	_, stderr, err := connectStdio(t, "2025-11-25", "--url", "http://"+address+EndpointPath, "--token", "amai_mcp_x")
	if err == nil || !strings.Contains(err.Error(), "Amai is not running") {
		t.Fatalf("connect error: %v", err)
	}
	expect(t, strings.Contains(stderr.String(), "Amai is not running"), "stderr: %q", stderr)
}

// 连接断在半路时，请求可能已经送到：读取再送一次，操作设备的不再送，并说明不知道有没有做过。
// 客户端取消一个请求时，断开它对应的连接（Hub 由此知道不必再等），也不再回复它。
func TestForward_DeviceOperationsAreSentOnceAndCanBeCancelled(t *testing.T) {
	arrived, abandoned := make(chan string, 8), make(chan string, 1)
	hub := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		name := inspectFrame(body).name
		arrived <- name
		if name == "control_screen" {
			<-r.Context().Done()
			abandoned <- name
		}
		panic(http.ErrAbortHandler)
	}))
	t.Cleanup(hub.Close)
	in, frames := io.Pipe()
	out := &lockedBuffer{}
	done := make(chan error, 1)
	go func() {
		done <- Forward(ctxBg, in, out, ForwardOptions{
			URL: hub.URL + EndpointPath, Token: "x", Stderr: io.Discard,
			Reconnect: func(context.Context) (string, error) { return hub.URL + EndpointPath, nil },
		})
	}()
	send := func(frame string) { _, err := frames.Write([]byte(frame + "\n")); noError(t, err) }
	next := func(from chan string) string {
		select {
		case name := <-from:
			return name
		case <-time.After(10 * time.Second):
			t.Fatal("timed out")
			return ""
		}
	}
	send(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_memory"}}`)
	expect(t, next(arrived) == "search_memory" && next(arrived) == "search_memory", "a read was not sent again")
	send(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run_command"}}`)
	expect(t, next(arrived) == "run_command", "the command did not arrive")
	send(`{"jsonrpc":"2.0","id":"three","method":"tools/call","params":{"name":"control_screen"}}`)
	expect(t, next(arrived) == "control_screen", "the command was sent again")
	send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"three"}}`)
	next(abandoned)
	noError(t, frames.Close())
	noError(t, <-done)
	replies := out.String()
	expect(t, len(arrived) == 0, "%d more requests", len(arrived))
	expect(t, strings.Count(replies, "\n") == 2 && strings.Contains(replies, `"id":2`) && strings.Contains(replies, "unknown whether it was done") &&
		!strings.Contains(replies, "three"), "replies: %s", replies)
}

// 令牌被拒（不存在、已吊销）：明确的说明，而不是挂起或无声地断开。
func TestForward_RejectedToken(t *testing.T) {
	s := openTestStore(t)
	f := newFixture(t, s, fixtureOptions{})
	_, _, err := connectStdio(t, "", "--url", f.url, "--token", "amai_mcp_not-a-real-token")
	if err == nil || !strings.Contains(err.Error(), "rejected this MCP client's token") {
		t.Fatalf("connect error: %v", err)
	}
	// 已连接的客户端在令牌吊销后：下一次调用得到同样的说明。
	token := f.issue(desktop)
	session, _, err := connectStdio(t, "2025-11-25", "--url", f.url, "--token-file", writeTokenFile(t, token))
	noError(t, err)
	_, err = s.RevokeMCPClient(ctxBg, desktop, base)
	noError(t, err)
	_, err = session.CallTool(ctxBg, &mcp.CallToolParams{Name: "search_memory", Arguments: map[string]any{"query": "x"}})
	expect(t, err != nil && strings.Contains(err.Error(), "rejected this MCP client's token"), "after revocation: %v", err)
}

// 配置缺失：转发进程以明确的错误退出，不尝试连接。
func TestForward_MissingConfiguration(t *testing.T) {
	command, stderr := forwardCommand(t)
	err := command.Run()
	expect(t, err != nil && strings.Contains(stderr.String(), "no Amai MCP endpoint"), "run: %v, stderr %q", err, stderr)

	getenv := func(values map[string]string) func(string) string { return func(k string) string { return values[k] } }
	opts, err := ForwardOptionsFromArgs(nil, getenv(map[string]string{EnvForwardURL: "http://127.0.0.1:1/mcp", EnvForwardToken: "env-token"}))
	expect(t, err == nil && opts.Token == "env-token" && opts.URL == "http://127.0.0.1:1/mcp", "env: %+v %v", opts, err)
	file := writeTokenFile(t, "file-token")
	opts, err = ForwardOptionsFromArgs([]string{"--url=http://x/mcp", "--token-file", file}, getenv(map[string]string{EnvForwardToken: "env-token"}))
	expect(t, err == nil && opts.Token == "file-token" && opts.URL == "http://x/mcp", "flags: %+v %v", opts, err)
	_, err = ForwardOptionsFromArgs([]string{"--url", "http://x/mcp"}, getenv(nil))
	expect(t, err != nil && strings.Contains(err.Error(), "no Amai MCP token"), "no token: %v", err)
	_, err = ForwardOptionsFromArgs([]string{"--client", "x"}, getenv(nil))
	expect(t, err != nil && strings.Contains(err.Error(), "unknown argument"), "--client: %v", err)
	_, err = ForwardOptionsFromArgs([]string{"--token-file", filepath.Join(t.TempDir(), "missing")}, getenv(map[string]string{EnvForwardURL: "u"}))
	expect(t, err != nil, "missing token file accepted")
}

// 本机通道上的端点（Unix socket 或命名管道）：Serve 接受 Host: localhost，转发进程经 localipc.URL 的地址连接。
func TestForward_OverTheLocalChannel(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	server, err := New(Options{Store: s, Settings: alwaysOn{}, Logger: discardLogger()})
	noError(t, err)
	dir, err := os.MkdirTemp("", "amai-mcp-sock")
	noError(t, err)
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	endpoint := localipc.DefaultMCP(dir, "") // 套接字路径有长度上限：不用 t.TempDir() 的长路径
	listener, err := localipc.Listen(endpoint)
	noError(t, err)
	ctx, cancel := context.WithCancel(ctxBg)
	done := make(chan error, 1)
	go func() { done <- server.Serve(ctx, listener) }()
	t.Cleanup(func() { cancel(); <-done })

	token, _, err := s.IssueMCPToken(ctxBg, desktop, "", base)
	noError(t, err)
	judge(t, s, domain.TopicsOf("goals"))
	for _, scope := range []domain.AccessScope{domain.ScopeObservation, domain.ScopeMemory("goals")} {
		noError(t, s.SetGrant(ctxBg, domain.External("mcp:"+desktop), scope, domain.Personal, store.GrantOptions{}, base))
	}
	session, stderr, err := connectStdio(t, "", "--url", localipc.URL(endpoint), "--token-file", writeTokenFile(t, token))
	if err != nil {
		t.Fatalf("connect: %v; %s", err, stderr)
	}
	result := call(t, session, "get_observation", map[string]any{"id": "obs-1"})
	expect(t, !result.isError && strings.Contains(result.text, "project"), "over the local channel: %s", result.text)
}

type alwaysOn struct{}

func (alwaysOn) MCPEnabled(context.Context) (bool, error) { return true, nil }

// Hub 在另一台机器上：经 TLS 按指纹固定证书转发；指纹不对时拒绝并说明，不把令牌发出去；没有指纹时不启动。
func TestForward_RemoteHubIsPinnedByFingerprint(t *testing.T) {
	s := openTestStore(t)
	seedObservation(t, s)
	server, err := New(Options{Store: s, Settings: alwaysOn{}, Logger: discardLogger()})
	noError(t, err)
	var reached atomic.Int32
	mux := http.NewServeMux()
	mux.Handle(EndpointPath, server.NetworkHandler())
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { reached.Add(1); mux.ServeHTTP(w, r) }))
	remote.Config.ErrorLog = log.New(io.Discard, "", 0)
	remote.EnableHTTP2 = true
	remote.StartTLS()
	t.Cleanup(remote.Close)
	sum := sha256.Sum256(remote.Certificate().Raw)
	fingerprint := hex.EncodeToString(sum[:])

	token, _, err := s.IssueMCPToken(ctxBg, desktop, "laptop", base)
	noError(t, err)
	judge(t, s, domain.TopicsOf("goals"))
	for _, scope := range []domain.AccessScope{domain.ScopeObservation, domain.ScopeMemory("goals")} {
		noError(t, s.SetGrant(ctxBg, domain.External("mcp:"+desktop), scope, domain.Personal, store.GrantOptions{}, base))
	}
	tokenFile := writeTokenFile(t, token)
	session, stderr, err := connectStdio(t, "", "--url", remote.URL+EndpointPath, "--fingerprint", fingerprint, "--token-file", tokenFile)
	if err != nil {
		t.Fatalf("connect: %v; %s", err, stderr)
	}
	result := call(t, session, "get_observation", map[string]any{"id": "obs-1"})
	expect(t, !result.isError && strings.Contains(result.text, "project"), "over TLS: %s", result.text)

	before := reached.Load()
	_, stderr, err = connectStdio(t, "", "--url", remote.URL+EndpointPath, "--fingerprint", strings.Repeat("0", 64), "--token-file", tokenFile)
	expect(t, err != nil && strings.Contains(stderr.String(), "identity has changed") && reached.Load() == before,
		"another certificate: %v; %s; %d requests", err, stderr, reached.Load()-before)

	_, err = ForwardOptionsFromArgs([]string{"--url", remote.URL, "--token", "x"}, func(string) string { return "" })
	expect(t, err != nil && strings.Contains(err.Error(), "fingerprint"), "an https endpoint without a fingerprint: %v", err)
}
