package mcpserver

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// stdio 转发在新旧两版 MCP 规范的客户端、以及 OpenAI Secure MCP Tunnel 的用法下的兼容性
// （eval/experiments/E22-mcp-tunnel-compat）：在**同一个** stdio 子进程上逐帧收发原始的 JSON-RPC，
// 不经过任何 SDK 的客户端，看到的就是隧道看到的。

// rawStdio 是一个运行中的转发子进程：逐行写请求、逐行读回复。
type rawStdio struct {
	t      *testing.T
	stdin  io.WriteCloser
	lines  chan string
	stderr *lockedBuffer
	nextID int
}

func startRawStdio(t *testing.T, args ...string) *rawStdio {
	t.Helper()
	command, stderr := forwardCommand(t, args...)
	stdin, err := command.StdinPipe()
	noError(t, err)
	stdout, err := command.StdoutPipe()
	noError(t, err)
	noError(t, command.Start())
	r := &rawStdio{t: t, stdin: stdin, lines: make(chan string, 64), stderr: stderr}
	go func() {
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64<<10), 16<<20)
		for scanner.Scan() {
			r.lines <- scanner.Text()
		}
		close(r.lines)
	}()
	t.Cleanup(func() {
		_ = stdin.Close()
		done := make(chan struct{})
		go func() { _ = command.Wait(); close(done) }()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			_ = command.Process.Kill()
			<-done
		}
	})
	return r
}

type rpcReply struct {
	ID     json.RawMessage `json:"id"`
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func (r *rawStdio) write(message map[string]any) {
	r.t.Helper()
	data, err := json.Marshal(message)
	noError(r.t, err)
	_, err = r.stdin.Write(append(data, '\n'))
	noError(r.t, err)
}

// request 发一个请求，返回它的回复（按 id 对上；中间不应有别的消息）。
func (r *rawStdio) request(method string, params map[string]any) rpcReply {
	r.t.Helper()
	r.nextID++
	id := r.nextID
	message := map[string]any{"jsonrpc": "2.0", "id": id, "method": method}
	if params != nil {
		message["params"] = params
	}
	r.write(message)
	select {
	case line, ok := <-r.lines:
		if !ok {
			r.t.Fatalf("%s: the forwarder closed stdout; stderr: %s", method, r.stderr)
		}
		var reply rpcReply
		if err := json.Unmarshal([]byte(line), &reply); err != nil {
			r.t.Fatalf("%s: unreadable reply %q", method, line)
		}
		if string(reply.ID) != fmt.Sprint(id) {
			r.t.Fatalf("%s: reply for id %s, want %d: %s", method, reply.ID, id, line)
		}
		return reply
	case <-time.After(20 * time.Second):
		r.t.Fatalf("%s: no reply; stderr: %s", method, r.stderr)
	}
	return rpcReply{}
}

func (r *rawStdio) notify(method string) {
	r.t.Helper()
	r.write(map[string]any{"jsonrpc": "2.0", "method": method})
}

// ok 要求回复没有错误，并返回结果。
func (r *rawStdio) ok(method string, params map[string]any) map[string]any {
	r.t.Helper()
	reply := r.request(method, params)
	if reply.Error != nil {
		r.t.Fatalf("%s: error response %d %q", method, reply.Error.Code, reply.Error.Message)
	}
	var result map[string]any
	noError(r.t, json.Unmarshal(reply.Result, &result))
	return result
}

// noStrayMessages：没有多余的消息（通知不应得到回复）。
func (r *rawStdio) noStrayMessages() {
	r.t.Helper()
	select {
	case line, ok := <-r.lines:
		if ok {
			r.t.Fatalf("unexpected message: %s", line)
		}
	case <-time.After(200 * time.Millisecond):
	}
}

func initializeParams(version string) map[string]any {
	return map[string]any{
		"protocolVersion": version, "capabilities": map[string]any{},
		"clientInfo": map[string]any{"name": "compat-test", "version": "1"},
	}
}

func meta(version string, extra map[string]any) map[string]any {
	// 2026-07-28 的每个请求在 _meta 里声明版本、客户端能力与身份（与隧道的实际帧相同）。
	params := map[string]any{"_meta": map[string]any{
		metaProtocolVersion:                          version,
		"io.modelcontextprotocol/clientCapabilities": map[string]any{},
		"io.modelcontextprotocol/clientInfo":         map[string]any{"name": "compat-test", "version": "1"},
	}}
	for k, v := range extra {
		params[k] = v
	}
	return params
}

func toolNames(t *testing.T, result map[string]any) []string {
	t.Helper()
	var names []string
	tools, _ := result["tools"].([]any)
	for _, tool := range tools {
		if m, ok := tool.(map[string]any); ok {
			names = append(names, fmt.Sprint(m["name"]))
		}
	}
	if len(names) != 6 || names[0] != "search_memory" {
		t.Fatalf("tools: %v", names)
	}
	// 严格校验的客户端（Claude Code 2.1.35x）只接受 "public" / "private"；空字符串会让它拒绝整个工具列表。
	if scope, present := result["cacheScope"]; present && scope != "public" && scope != "private" {
		t.Fatalf("tools/list cacheScope = %q, want public or private", scope)
	}
	return names
}

// callText 是一次 tools/call 的文字与是否是错误结果。
func callText(t *testing.T, result map[string]any) (string, bool) {
	t.Helper()
	var text strings.Builder
	content, _ := result["content"].([]any)
	for _, c := range content {
		if m, ok := c.(map[string]any); ok {
			text.WriteString(fmt.Sprint(m["text"]))
		}
	}
	isError, _ := result["isError"].(bool)
	return text.String(), isError
}

func compatFixture(t *testing.T) (*fixture, string) {
	t.Helper()
	s := openTestStore(t)
	seedObservation(t, s)
	f := newFixture(t, s, fixtureOptions{})
	judge(t, s, domain.TopicsOf("goals"))
	f.grant(desktop, domain.ScopeMemory("goals"), domain.Personal)
	f.grant(desktop, domain.ScopeObservation, domain.Personal)
	return f, writeTokenFile(t, f.issue(desktop))
}

// 旧版规范（initialize 握手）：2025-06-18 与 2025-11-25 各一个子进程。
func TestForwardCompat_LegacyInitializeClients(t *testing.T) {
	f, tokenFile := compatFixture(t)
	for _, version := range []string{"2025-06-18", "2025-11-25"} {
		r := startRawStdio(t, "--url", f.url, "--token-file", tokenFile)
		result := r.ok("initialize", initializeParams(version))
		if result["protocolVersion"] != version {
			t.Fatalf("%s: negotiated %v", version, result["protocolVersion"])
		}
		r.notify("notifications/initialized")
		toolNames(t, r.ok("tools/list", nil))
		text, isError := callText(t, r.ok("tools/call", map[string]any{"name": "get_observation", "arguments": map[string]any{"id": "obs-1"}}))
		if isError || !strings.Contains(text, "release") || strings.Contains(text, "salary") {
			t.Fatalf("%s: get_observation: %s", version, text)
		}
		r.noStrayMessages()
	}
}

// 2026-07-28：server/discover，之后每个请求在 _meta 里声明版本，没有 initialize。
func TestForwardCompat_DiscoverClient(t *testing.T) {
	f, tokenFile := compatFixture(t)
	const version = "2026-07-28"
	r := startRawStdio(t, "--url", f.url, "--token-file", tokenFile)
	discovered := r.ok("server/discover", meta(version, nil))
	versions, _ := discovered["supportedVersions"].([]any)
	if len(versions) == 0 {
		t.Fatalf("discover: %v", discovered)
	}
	toolNames(t, r.ok("tools/list", meta(version, nil)))
	text, isError := callText(t, r.ok("tools/call", meta(version, map[string]any{"name": "get_observation", "arguments": map[string]any{"id": "obs-1"}})))
	if isError || !strings.Contains(text, "release") {
		t.Fatalf("get_observation: %s", text)
	}
	r.noStrayMessages()
}

// OpenAI Secure MCP Tunnel：同一个子进程上，每次发现先 server/discover，再 initialize；之后再来一轮 initialize。
// 每一步都不能是错误响应；重复的握手不改变客户端的身份与授权；别的令牌、吊销的令牌照旧被拒。
func TestForwardCompat_TunnelRepeatsDiscoverAndInitialize(t *testing.T) {
	f, tokenFile := compatFixture(t)
	r := startRawStdio(t, "--url", f.url, "--token-file", tokenFile)
	for round := range 2 {
		discovered := r.ok("server/discover", meta("2026-07-28", nil))
		if versions, _ := discovered["supportedVersions"].([]any); len(versions) == 0 {
			t.Fatalf("round %d discover: %v", round, discovered)
		}
		result := r.ok("initialize", initializeParams("2025-11-25"))
		if result["protocolVersion"] != "2025-11-25" {
			t.Fatalf("round %d initialize: %v", round, result)
		}
		r.notify("notifications/initialized")
		toolNames(t, r.ok("tools/list", nil))
		again := r.ok("initialize", initializeParams("2025-06-18"))
		if again["protocolVersion"] != "2025-06-18" {
			t.Fatalf("round %d second initialize: %v", round, again)
		}
		r.notify("notifications/initialized")
		toolNames(t, r.ok("tools/list", nil))
		// 身份不变：仍是 external:mcp:<desktop> 的授权（感知数据到 L1），读不到 L2 与记忆。
		text, isError := callText(t, r.ok("tools/call", map[string]any{"name": "get_observation", "arguments": map[string]any{"id": "obs-1"}}))
		if isError || !strings.Contains(text, "project") || strings.Contains(text, "salary") {
			t.Fatalf("round %d get_observation: %s", round, text)
		}
		text, isError = callText(t, r.ok("tools/call", map[string]any{"name": "get_memory", "arguments": map[string]any{"category": "work"}}))
		if !isError || !strings.Contains(text, "may not be open to this client") {
			t.Fatalf("round %d get_memory: %s", round, text)
		}
	}
	r.noStrayMessages()

	// 另一个客户端的令牌：自己的身份，没有授权。
	other := startRawStdio(t, "--url", f.url, "--token-file", writeTokenFile(t, f.issue("other-client")))
	other.ok("server/discover", meta("2026-07-28", nil))
	other.ok("initialize", initializeParams("2025-11-25"))
	other.ok("initialize", initializeParams("2025-11-25"))
	text, isError := callText(t, other.ok("tools/call", map[string]any{"name": "get_observation", "arguments": map[string]any{"id": "obs-1"}}))
	if !isError || strings.Contains(text, "release") {
		t.Fatalf("other client read the observation: %s", text)
	}

	// 吊销之后：重复握手也换不回来。
	_, err := f.store.RevokeMCPClient(ctxBg, desktop, base)
	noError(t, err)
	for _, method := range []string{"server/discover", "initialize", "tools/list"} {
		params := map[string]any(nil)
		switch method {
		case "server/discover":
			params = meta("2026-07-28", nil)
		case "initialize":
			params = initializeParams("2025-11-25")
		}
		reply := r.request(method, params)
		if reply.Error == nil || !strings.Contains(reply.Error.Message, "rejected this MCP client's token") {
			t.Fatalf("%s after revocation: %+v", method, reply)
		}
	}
}

// 逐帧回放 E22 里 tunnel-client v0.0.23 实际发出的帧（traces/after.jsonl.txt 的 tunnel->amai 行）：每个请求都得到
// 没有错误的回复，通知没有回复。
func TestForwardCompat_ReplayTheRecordedTunnelTrace(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "eval", "experiments", "E22-mcp-tunnel-compat", "traces", "after.jsonl.txt"))
	if err != nil {
		t.Skipf("trace not available: %v", err)
	}
	f, tokenFile := compatFixture(t)
	r := startRawStdio(t, "--url", f.url, "--token-file", tokenFile)
	requests := 0
	for _, line := range strings.Split(string(data), "\n") {
		frame, ok := strings.CutPrefix(line, "tunnel->amai ")
		if !ok {
			continue
		}
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}
		noError(t, json.Unmarshal([]byte(frame), &message))
		_, err := io.WriteString(r.stdin, frame+"\n")
		noError(t, err)
		if len(message.ID) == 0 {
			continue
		}
		requests++
		select {
		case reply := <-r.lines:
			var decoded rpcReply
			noError(t, json.Unmarshal([]byte(reply), &decoded))
			if string(decoded.ID) != string(message.ID) || decoded.Error != nil || len(decoded.Result) == 0 {
				t.Fatalf("%s (id %s): %s", message.Method, message.ID, reply)
			}
		case <-time.After(20 * time.Second):
			t.Fatalf("%s: no reply; stderr: %s", message.Method, r.stderr)
		}
	}
	if requests != 8 {
		t.Fatalf("replayed %d requests, want 8", requests)
	}
	r.noStrayMessages()
}

// 2026-07-28 的标准请求头：单条请求带 Mcp-Method，按名称路由的方法带 Mcp-Name（不安全的值包成 Base64）；
// 旧版本与批量的帧不带。
func TestForwardCompat_StandardHeaders(t *testing.T) {
	header := func(frame, version string) http.Header {
		h := http.Header{}
		setStandardHeaders(h, inspectFrame([]byte(frame)), version)
		return h
	}
	h := header(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_observation"}}`, "2026-07-28")
	expect(t, h.Get("Mcp-Method") == "tools/call" && h.Get("Mcp-Name") == "get_observation", "tools/call: %v", h)
	h = header(`{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"amai://记忆"}}`, "2026-07-28")
	expect(t, h.Get("Mcp-Name") == "=?base64?"+base64.StdEncoding.EncodeToString([]byte("amai://记忆"))+"?=", "uri: %v", h)
	h = header(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "2026-07-28")
	expect(t, h.Get("Mcp-Method") == "tools/list" && h.Get("Mcp-Name") == "", "tools/list: %v", h)
	h = header(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x"}}`, "2025-11-25")
	expect(t, len(h) == 0, "old version: %v", h)
	h = header(`[{"jsonrpc":"2.0","id":1,"method":"tools/list"},{"jsonrpc":"2.0","id":2,"method":"tools/list"}]`, "2026-07-28")
	expect(t, len(h) == 0, "batch: %v", h)
}
