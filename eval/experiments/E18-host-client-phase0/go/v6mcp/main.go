// V6：Claude Code CLI 经 HTTP（Streamable HTTP，回环 + 一次性令牌）回调 Go 进程里的 MCP 工具。
// 取代现状的"Unix socket + amai-agent-relay 转接进程"时，行为是否成立（含并行工具调用）。
// 会真实调用一次 Claude Code（用本机已登录的账户，提示词与工具结果都是合成内容）。
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type getIn struct {
	ID string `json:"id" jsonschema:"observation id, e.g. o:1"`
}
type getOut struct {
	Text string `json:"text"`
}
type writeIn struct {
	Title string `json:"title" jsonschema:"short activity title"`
}
type writeOut struct {
	Accepted bool `json:"accepted"`
}

func main() {
	stateless := len(os.Args) > 1 && os.Args[1] == "stateless"
	model := "haiku"
	tb := make([]byte, 24)
	rand.Read(tb)
	token := hex.EncodeToString(tb)

	var mu sync.Mutex
	var calls []string
	var active, maxActive int32
	var versions = map[string]int{}
	var unauthorized int32

	server := mcp.NewServer(&mcp.Implementation{Name: "amai", Version: "e18"}, nil)
	mcp.AddTool(server, &mcp.Tool{Name: "get_observation", Description: "Read one screen observation by id."},
		func(ctx context.Context, req *mcp.CallToolRequest, in getIn) (*mcp.CallToolResult, getOut, error) {
			n := atomic.AddInt32(&active, 1)
			for {
				m := atomic.LoadInt32(&maxActive)
				if n <= m || atomic.CompareAndSwapInt32(&maxActive, m, n) {
					break
				}
			}
			time.Sleep(700 * time.Millisecond)
			atomic.AddInt32(&active, -1)
			mu.Lock()
			calls = append(calls, "get_observation("+in.ID+")")
			mu.Unlock()
			return nil, getOut{Text: "window Terminal: build finished, marker E18-" + strings.ToUpper(strings.TrimPrefix(in.ID, "o:")) + "-KIWI"}, nil
		})
	mcp.AddTool(server, &mcp.Tool{Name: "write_activity", Description: "Record one activity with a short title."},
		func(ctx context.Context, req *mcp.CallToolRequest, in writeIn) (*mcp.CallToolResult, writeOut, error) {
			mu.Lock()
			calls = append(calls, "write_activity("+in.Title+")")
			mu.Unlock()
			return nil, writeOut{Accepted: true}, nil
		})
	h := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, &mcp.StreamableHTTPOptions{Stateless: stateless})
	mux := http.NewServeMux()
	mux.HandleFunc("/mcp", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			atomic.AddInt32(&unauthorized, 1)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		mu.Lock()
		versions[r.Method+" "+r.Header.Get("Mcp-Protocol-Version")]++
		mu.Unlock()
		h.ServeHTTP(w, r)
	})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	go http.Serve(ln, mux)
	url := "http://" + ln.Addr().String() + "/mcp"

	// 没有令牌的请求必须被拒
	resp, _ := http.Post(url, "application/json", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	fmt.Println("no-token request status:", resp.StatusCode)

	cfg, _ := json.Marshal(map[string]any{"mcpServers": map[string]any{"amai": map[string]any{
		"type": "http", "url": url, "headers": map[string]string{"Authorization": "Bearer " + token}}}})
	work, _ := os.MkdirTemp("", "e18-v6-")
	defer os.RemoveAll(work)
	ctx, cancel := context.WithTimeout(context.Background(), 240*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "claude", "-p", "--output-format", "stream-json", "--verbose", "--model", model,
		"--system-prompt", "You are a test harness driver. Use only the provided tools. Be terse.",
		"--tools", "", "--mcp-config", string(cfg), "--strict-mcp-config", "--allowedTools", "mcp__amai",
		"--permission-mode", "dontAsk", "--no-session-persistence", "--setting-sources", "project", "--disable-slash-commands")
	cmd.Dir = work
	cmd.Stdin = strings.NewReader("In ONE turn, issue three get_observation tool calls in parallel for ids o:1, o:2 and o:3. After you have all three results, call write_activity once with a title that contains the three markers you read. Then answer with the single word DONE.")
	stdout, _ := cmd.StdoutPipe()
	var stderr strings.Builder
	cmd.Stderr = &stderr
	t0 := time.Now()
	if err := cmd.Start(); err != nil {
		fmt.Println("start error:", err)
		return
	}
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	var result string
	toolUsesPerTurn := []int{}
	for sc.Scan() {
		var ev map[string]any
		if json.Unmarshal(sc.Bytes(), &ev) != nil {
			continue
		}
		switch ev["type"] {
		case "system":
			if ev["subtype"] == "init" {
				fmt.Println("init: mcp_servers =", ev["mcp_servers"], " tools =", ev["tools"])
			}
		case "assistant":
			if msg, ok := ev["message"].(map[string]any); ok {
				n := 0
				if content, ok := msg["content"].([]any); ok {
					for _, c := range content {
						if m, ok := c.(map[string]any); ok && m["type"] == "tool_use" {
							n++
						}
					}
				}
				if n > 0 {
					toolUsesPerTurn = append(toolUsesPerTurn, n)
				}
			}
		case "result":
			result = fmt.Sprint(ev["result"])
			fmt.Println("result:", ev["subtype"], "is_error =", ev["is_error"], "num_turns =", ev["num_turns"], "usage =", ev["usage"])
		}
	}
	err = cmd.Wait()
	fmt.Println("exit:", err, "elapsed:", time.Since(t0).Round(time.Millisecond))
	if s := strings.TrimSpace(stderr.String()); s != "" {
		fmt.Println("stderr:", s[:min(len(s), 600)])
	}
	mu.Lock()
	fmt.Println("stateless:", stateless)
	fmt.Println("tool calls received:", calls)
	fmt.Println("tool_use blocks per assistant message:", toolUsesPerTurn)
	fmt.Println("max concurrent get_observation handlers:", maxActive)
	fmt.Println("requests by method + Mcp-Protocol-Version:", versions)
	fmt.Println("unauthorized requests:", unauthorized)
	fmt.Printf("final answer: %q\n", result)
	mu.Unlock()
}
