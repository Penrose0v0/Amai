package claudecode

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// serverName 是 `--mcp-config` 里这台服务器的名字：CLI 把工具暴露成 `mcp__amai__<工具>`，
// 执行器用 `--allowedTools mcp__amai` 放行它们。
const serverName = "amai"

// endpointPath 是入口在回环地址上的路径。
const endpointPath = "/mcp"

// Endpoint 是内部 MCP 入口：把一次运行的工具目录投影成 MCP 工具，给 CLI 类 Runtime（Claude Code）使用。
// 对应 Sources/AmaiAgentMCP/InternalMCPEndpoint.swift。
//
//   - 只在一次运行期间存在：NewEndpoint 开始监听，Close 之后端口关闭。与对外的 MCP 服务分开，不写进任何用户可见的 MCP 配置。
//   - 传输：回环地址（127.0.0.1，系统分配的端口）上的 Streamable HTTP。每个请求必须带这次运行的一次性令牌
//     （`Authorization: Bearer <令牌>`），`Host` 必须是监听地址，带 `Origin` 的请求（浏览器）一律拒绝。
//   - 每次调用都经过同一个 agent.RunHost：参数校验、预算、串行、访问主体与写入审计与原生循环完全相同。
//     目录里没有的工具名也交给宿主（它计数，并在连续无效调用过多时停止运行），不在协议层直接拒绝。
//   - 并行到达的调用由宿主串行执行（RunHost.Invoke 的工具槽）；这里不另加并发。
//
// 与 Swift 的差别见包注释。
type Endpoint struct {
	host      *toolloop.RunHost
	invokeCtx context.Context
	token     string
	address   string
	listener  net.Listener
	server    *http.Server
	mcpServer *mcp.Server

	// 正在处理的工具调用。Close 之后用 waitCalls 等它们返回。
	calls sync.WaitGroup
	// 被拒绝的请求数（令牌、Host、Origin 不对）。每种只记第一条诊断事件，免得别的本机进程刷满时间线。
	rejected  atomic.Int64
	rejectLog [3]atomic.Bool
	connected atomic.Bool
	closeOnce sync.Once
}

// NewEndpoint 为这次运行建一个入口并开始监听。ctx 是这次运行的上下文：工具的处理函数拿到的就是它
// （HTTP 请求自己的上下文不交给工具——客户端断开不等于运行被取消）。
func NewEndpoint(ctx context.Context, host *toolloop.RunHost) (*Endpoint, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return nil, err
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	e := &Endpoint{
		host:      host,
		invokeCtx: ctx,
		token:     hex.EncodeToString(raw[:]),
		address:   listener.Addr().String(),
		listener:  listener,
	}
	e.mcpServer = e.newMCPServer()
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return e.mcpServer }, nil)
	mux := http.NewServeMux()
	mux.Handle(endpointPath, e.guard(handler))
	e.server = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		// net/http 的内部错误日志可能带出请求的片段，不要。
		ErrorLog: log.New(io.Discard, "", 0),
	}
	go func() {
		if err := e.server.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
			host.Trace("mcp.accept_failed", typeName(err))
		}
	}()
	return e, nil
}

// URL 是入口的地址，例如 `http://127.0.0.1:53124/mcp`。
func (e *Endpoint) URL() string { return "http://" + e.address + endpointPath }

// Token 是这次运行的一次性令牌（64 个十六进制字符，256 位随机数）。
func (e *Endpoint) Token() string { return e.token }

// MCPConfigJSON 是给 `claude --mcp-config` 的配置：一台 HTTP 类型的服务器，带令牌头。
// 令牌因此出现在子进程的命令行里（同一用户的其他进程看得到），与 Swift 版本把令牌作为转接进程的参数相同；
// 它只在这次运行期间有效。
func (e *Endpoint) MCPConfigJSON() string {
	config := map[string]any{"mcpServers": map[string]any{serverName: map[string]any{
		"type":    "http",
		"url":     e.URL(),
		"headers": map[string]string{"Authorization": "Bearer " + e.token},
	}}}
	encoded, _ := json.Marshal(config) // 只有字符串，不会失败
	return string(encoded)
}

// RejectedRequests 是被拒绝的请求数（令牌、Host 或 Origin 不对）。
func (e *Endpoint) RejectedRequests() int { return int(e.rejected.Load()) }

// Close 停止监听并断开全部连接。可以重复调用。已经在执行的工具调用不受影响（见 waitCalls）。
func (e *Endpoint) Close() {
	e.closeOnce.Do(func() {
		_ = e.server.Close()
		for session := range e.mcpServer.Sessions() {
			_ = session.Close()
		}
	})
}

// waitCalls 等正在处理的工具调用返回，最多等 limit；全部返回了为 true。
func (e *Endpoint) waitCalls(limit time.Duration) bool {
	done := make(chan struct{})
	go func() {
		e.calls.Wait()
		close(done)
	}()
	timer := time.NewTimer(limit)
	defer timer.Stop()
	select {
	case <-done:
		return true
	case <-timer.C:
		return false
	}
}

func (e *Endpoint) reject(w http.ResponseWriter, slot int, reason string, status int) {
	e.rejected.Add(1)
	if e.rejectLog[slot].CompareAndSwap(false, true) {
		if slot == 0 {
			e.host.Trace("mcp.token_rejected", "")
		} else {
			e.host.Trace("mcp.request_rejected", reason)
		}
	}
	http.Error(w, http.StatusText(status), status)
}

// guard 是鉴权：令牌、Host、Origin。全部通过才进入 MCP 的处理。
func (e *Endpoint) guard(next http.Handler) http.Handler {
	expected := []byte("Bearer " + e.token)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), expected) != 1 {
			e.reject(w, 0, "token", http.StatusUnauthorized)
			return
		}
		// DNS 重绑定：浏览器里的页面可以让一个域名解析到 127.0.0.1，但 Host 头仍是那个域名。
		if r.Host != e.address {
			e.reject(w, 1, "host", http.StatusForbidden)
			return
		}
		// CLI 不是浏览器，不发 Origin；带 Origin 的是网页发起的请求。
		if len(r.Header.Values("Origin")) > 0 {
			e.reject(w, 2, "origin", http.StatusForbidden)
			return
		}
		if e.connected.CompareAndSwap(false, true) {
			e.host.Trace("mcp.connected", "")
		}
		next.ServeHTTP(w, r)
	})
}

func (e *Endpoint) newMCPServer() *mcp.Server {
	server := mcp.NewServer(&mcp.Implementation{Name: "amai-internal", Version: "1"}, &mcp.ServerOptions{
		Capabilities: &mcp.ServerCapabilities{Tools: &mcp.ToolCapabilities{ListChanged: false}},
	})
	tools := mcpTools(e.host.Catalog())
	for _, tool := range tools {
		// 处理函数不会被调用：tools/call 在下面的中间件里全部交给宿主。留着它只是为了让 SDK 列出这个工具。
		server.AddTool(tool, func(context.Context, *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			return nil, errors.New("agentmcp: tool calls are routed through the run host")
		})
	}
	count := strconv.Itoa(len(tools))
	server.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
		return func(ctx context.Context, method string, request mcp.Request) (mcp.Result, error) {
			switch method {
			case "tools/list":
				e.host.Trace("mcp.list_tools", count)
			case "tools/call":
				if call, ok := request.(*mcp.CallToolRequest); ok && call.Params != nil {
					return e.call(call.Params), nil
				}
			}
			return next(ctx, method, request)
		}
	})
	return server
}

// mcpTools 是工具目录的 MCP 投影。说明原样给出；schema 是工具定义里的 JSON 文本本身（不经过解析与重新编码）。
// 对应 InternalMCPEndpoint.tools。
func mcpTools(catalog toolloop.Catalog) []*mcp.Tool {
	closedWorld := false
	tools := make([]*mcp.Tool, 0, len(catalog.Tools()))
	for _, tool := range catalog.Tools() {
		tools = append(tools, &mcp.Tool{
			Name:        tool.Name(),
			Description: tool.Description(),
			InputSchema: json.RawMessage(tool.ParametersJSON()),
			Annotations: &mcp.ToolAnnotations{ReadOnlyHint: tool.Access() == toolloop.AccessRead, OpenWorldHint: &closedWorld},
		})
	}
	return tools
}

// call 把一次 tools/call 交给宿主。对应 InternalMCPEndpoint.call。
func (e *Endpoint) call(params *mcp.CallToolParamsRaw) *mcp.CallToolResult {
	e.calls.Add(1)
	defer e.calls.Done()
	// 收到与回复分开记：两者之间是宿主的排队与工具执行；回复之后 CLI 没有动静，问题就在 CLI 一侧。
	// 工具名由模型给出：目录里没有的记为占位名。
	name := toolloop.UnknownToolName
	if tool, ok := e.host.Catalog().Tool(params.Name); ok {
		name = tool.Name()
	}
	e.host.Trace("mcp.call_received", name)
	arguments := string(params.Arguments)
	if len(params.Arguments) == 0 {
		arguments = "{}"
	}
	invocation := e.host.Invoke(e.invokeCtx, newCallID(), params.Name, arguments)
	content := []mcp.Content{&mcp.TextContent{Text: invocation.Text}}
	for _, image := range invocation.Images {
		content = append(content, &mcp.ImageContent{Data: image, MIMEType: "image/jpeg"})
	}
	e.host.Trace("mcp.call_replied", name)
	return &mcp.CallToolResult{Content: content, IsError: invocation.Outcome != toolloop.OutcomeOK}
}

func newCallID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}
