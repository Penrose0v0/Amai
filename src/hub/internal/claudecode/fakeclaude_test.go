//go:build unix

package claudecode

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// 假的 `claude`：测试二进制自己。测试生成一个 shell 脚本，脚本设好场景后 exec 这个测试二进制（同一个 pid、同一个进程组），
// TestMain 看到场景变量就不跑测试，而是按 stream-json 格式输出预设事件；需要时真的按 `--mcp-config` 连回内部入口调用工具。
// 不调用任何模型，全部是合成内容。

const (
	fakeScenarioVariable  = "AMAI_FAKE_CLAUDE_SCENARIO"
	fakeDirectoryVariable = "AMAI_FAKE_CLAUDE_DIR"
)

func TestMain(m *testing.M) {
	if scenario := os.Getenv(fakeScenarioVariable); scenario != "" {
		os.Exit(fakeClaude(scenario, os.Getenv(fakeDirectoryVariable), os.Args[1:]))
	}
	os.Exit(m.Run())
}

// fakeClaudeScript 写出一个可执行的脚本，作为执行器的 Executable。dir 是场景可以写文件的目录（pid 等）。
func fakeClaudeScript(t *testing.T, scenario string) (script, dir string) {
	t.Helper()
	dir = t.TempDir()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	script = filepath.Join(dir, "claude")
	body := "#!/bin/sh\n" + fakeScenarioVariable + "='" + scenario + "' " + fakeDirectoryVariable + "='" + dir + "' exec '" + self + "' \"$@\"\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return script, dir
}

func emit(value any) {
	encoded, _ := json.Marshal(value)
	fmt.Println(string(encoded))
}

func assistantText(id, text string, input, cacheRead, output int) map[string]any {
	return map[string]any{"type": "assistant", "message": map[string]any{
		"id": id, "content": []any{map[string]any{"type": "text", "text": text}},
		"usage": map[string]any{"input_tokens": input, "cache_creation_input_tokens": 0, "cache_read_input_tokens": cacheRead, "output_tokens": output},
	}}
}

func assistantToolUse(id, tool string) map[string]any {
	return map[string]any{"type": "assistant", "message": map[string]any{
		"id": id, "content": []any{map[string]any{"type": "tool_use", "name": "mcp__amai__" + tool}}, "stop_reason": "tool_use",
		"usage": map[string]any{"input_tokens": 10, "output_tokens": 2},
	}}
}

func argumentAfter(arguments []string, flag string) string {
	for i, argument := range arguments {
		if argument == flag && i+1 < len(arguments) {
			return arguments[i+1]
		}
	}
	return ""
}

type headerTransport struct{ authorization string }

func (t headerTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	request = request.Clone(request.Context())
	request.Header.Set("Authorization", t.authorization)
	return http.DefaultTransport.RoundTrip(request)
}

// connectMCP 像 CLI 一样按 `--mcp-config` 连上内部入口。authorization 为空时用配置里的令牌头。
func connectMCP(ctx context.Context, configJSON, authorization string) (*mcp.ClientSession, error) {
	var config struct {
		Servers map[string]struct {
			Type    string            `json:"type"`
			URL     string            `json:"url"`
			Headers map[string]string `json:"headers"`
		} `json:"mcpServers"`
	}
	if err := json.Unmarshal([]byte(configJSON), &config); err != nil {
		return nil, err
	}
	server, ok := config.Servers["amai"]
	if !ok || server.Type != "http" {
		return nil, fmt.Errorf("no http server named amai in the config")
	}
	if authorization == "" {
		authorization = server.Headers["Authorization"]
	}
	client := mcp.NewClient(&mcp.Implementation{Name: "fake-claude", Version: "1"}, nil)
	return client.Connect(ctx, &mcp.StreamableClientTransport{
		Endpoint: server.URL, HTTPClient: &http.Client{Transport: headerTransport{authorization}}, DisableStandaloneSSE: true,
	}, nil)
}

func writePID(dir, name string, pid int) {
	_ = os.WriteFile(filepath.Join(dir, name), []byte(strconv.Itoa(pid)), 0o644)
}

func fakeClaude(scenario, dir string, arguments []string) int {
	// 记下收到的参数与标准输入，测试据此核对命令行。
	_ = os.WriteFile(filepath.Join(dir, "args.json"), mustJSON(arguments), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "cwd"), []byte(mustGetwd()), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "env"), []byte(strings.Join(os.Environ(), "\n")), 0o644)
	writePID(dir, "pid", os.Getpid())
	stdin, _ := io.ReadAll(os.Stdin)
	_ = os.WriteFile(filepath.Join(dir, "stdin"), stdin, 0o644)
	config := argumentAfter(arguments, "--mcp-config")
	ctx := context.Background()

	switch scenario {
	case "complete":
		emit(map[string]any{"type": "system", "subtype": "init", "mcp_servers": []any{map[string]any{"name": "amai", "status": "connected"}}})
		emit(assistantText("m1", "OK", 100, 40, 2))
		emit(assistantText("m2", "DONE", 100, 40, 2))
		emit(map[string]any{"type": "result", "subtype": "success", "is_error": false, "num_turns": 2})

	case "tools":
		session, err := connectMCP(ctx, config, "")
		if err != nil {
			emit(map[string]any{"type": "result", "subtype": "error_during_execution", "is_error": true})
			return 1
		}
		defer session.Close()
		listed, err := session.ListTools(ctx, nil)
		if err != nil {
			return 1
		}
		_ = os.WriteFile(filepath.Join(dir, "tools.json"), mustJSON(listed.Tools), 0o644)
		emit(assistantToolUse("m1", "echo"))
		echoed, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "echo", Arguments: map[string]any{"text": "合成内容"}})
		if err != nil {
			return 1
		}
		_ = os.WriteFile(filepath.Join(dir, "echo.json"), mustJSON(echoed), 0o644)
		emit(map[string]any{"type": "user", "message": map[string]any{"content": []any{map[string]any{"type": "tool_result"}}}})
		emit(assistantToolUse("m2", "save"))
		if _, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "save", Arguments: map[string]any{"evidence": []string{"b:1"}}}); err != nil {
			return 1
		}
		emit(map[string]any{"type": "user", "message": map[string]any{"content": []any{map[string]any{"type": "tool_result"}}}})
		emit(assistantText("m3", "两个工具都调用了", 20, 0, 5))
		emit(map[string]any{"type": "result", "subtype": "success", "is_error": false, "num_turns": 3})

	case "bad-token":
		// 令牌不对：入口拒绝，一个工具也调不到。
		status := "connected"
		if _, err := connectMCP(ctx, config, "Bearer not-the-token"); err != nil {
			status = "failed"
		}
		emit(map[string]any{"type": "system", "subtype": "init", "mcp_servers": []any{map[string]any{"name": "amai", "status": status}}})
		emit(assistantText("m1", "没有工具可用", 10, 0, 2))
		emit(map[string]any{"type": "result", "subtype": "success", "is_error": false})

	case "two-then-sleep":
		emit(assistantText("m1", "OK", 100, 40, 2))
		emit(assistantText("m2", "OK", 100, 40, 2))
		time.Sleep(30 * time.Second)

	case "token-budget":
		// 第一条消息就用掉了大部分预算；第二条消息到达时宿主拒绝继续。
		emit(assistantText("m1", "很长的一步", 90_000, 0, 20_000))
		emit(assistantText("m2", "还想继续", 10, 0, 2))
		time.Sleep(30 * time.Second)

	case "stderr-flood":
		_, _ = os.Stderr.WriteString(strings.Repeat("x", 400_000))
		emit(assistantText("m1", "OK", 100, 40, 2))
		emit(map[string]any{"type": "result", "subtype": "success"})

	case "crash":
		emit(assistantText("m1", "正要做事", 10, 0, 2))
		return 3

	case "killed":
		emit(assistantText("m1", "正要做事", 10, 0, 2))
		_ = os.Stdout.Sync()
		_ = syscall.Kill(os.Getpid(), syscall.SIGKILL)
		time.Sleep(time.Second)

	case "garbage":
		fmt.Println("this is not json")
		fmt.Println(`["an","array"]`)
		fmt.Println(`{"no_type":true}`)
		fmt.Println("{\"type\":\"assistant\",\"message\":")
		_, _ = os.Stdout.Write([]byte{0xff, 0xfe, 0x00, '\n'})
		fmt.Println(strings.Repeat("{", 2000))

	case "error-result":
		emit(assistantText("m1", "出错了", 10, 0, 2))
		emit(map[string]any{"type": "result", "subtype": "error_during_execution", "is_error": true})

	case "max-turns":
		emit(assistantText("m1", "到上限了", 10, 0, 2))
		emit(map[string]any{"type": "result", "subtype": "error_max_turns", "is_error": true})

	case "hang", "hang-ignoring-sigterm", "chat-hang":
		if scenario == "hang-ignoring-sigterm" {
			signal.Ignore(syscall.SIGTERM)
		}
		// 再启动一个进程（同一个进程组）：结束时它也必须一起结束。
		grandchild := exec.Command("/bin/sleep", "300")
		if err := grandchild.Start(); err == nil {
			writePID(dir, "grandchild", grandchild.Process.Pid)
		}
		if scenario == "chat-hang" {
			emit(map[string]any{"type": "stream_event", "event": map[string]any{
				"type": "content_block_delta", "delta": map[string]any{"type": "text_delta", "text": "第一段"},
			}})
		} else {
			emit(assistantText("m1", "开始等待", 10, 0, 2))
		}
		time.Sleep(300 * time.Second)

	case "undelivered":
		// 完成一次真实的工具调用，然后假装没有收到结果——只输出 tool_progress。
		session, err := connectMCP(ctx, config, "")
		if err != nil {
			return 1
		}
		emit(assistantToolUse("m1", "echo"))
		// 让执行器先读到上面这一行：判定"回复没有送达"看的是最后一条诊断事件是不是 mcp.call_replied。
		time.Sleep(500 * time.Millisecond)
		if _, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "echo", Arguments: map[string]any{"text": "x"}}); err != nil {
			return 1
		}
		for i := 0; i < 600; i++ {
			emit(map[string]any{"type": "tool_progress"})
			time.Sleep(100 * time.Millisecond)
		}

	case "oneshot":
		// `--output-format json` 的一次性调用：一行结果。
		emit(map[string]any{
			"type": "result", "is_error": false, "result": `{"levels":[1,0]}`,
			"modelUsage": map[string]any{"claude-haiku-test": map[string]any{
				"inputTokens": 3, "outputTokens": 20, "cacheCreationInputTokens": 100, "cacheReadInputTokens": 7,
			}},
		})

	case "chat":
		emit(map[string]any{"type": "system", "subtype": "init", "tools": []any{}})
		for _, piece := range []string{"你", "好"} {
			emit(map[string]any{"type": "stream_event", "event": map[string]any{
				"type": "content_block_delta", "delta": map[string]any{"type": "text_delta", "text": piece},
			}})
		}
		emit(map[string]any{"type": "result", "subtype": "success", "is_error": false, "result": "你好",
			"usage": map[string]any{"input_tokens": 2, "cache_creation_input_tokens": 700, "cache_read_input_tokens": 0, "output_tokens": 9}})

	default:
		return 64
	}
	return 0
}

func mustJSON(value any) []byte {
	encoded, err := json.Marshal(value)
	if err != nil {
		return []byte("null")
	}
	return encoded
}

func mustGetwd() string {
	directory, _ := os.Getwd()
	return directory
}

// readPID 读出场景写下的 pid。
func readPID(t *testing.T, dir, name string) int {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if raw, err := os.ReadFile(filepath.Join(dir, name)); err == nil {
			if pid, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil {
				return pid
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("the fake claude did not write %s", name)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// processGone 报告这个 pid 是否已经不存在（kill 0 得到 ESRCH）。
func processGone(pid int) bool {
	return syscall.Kill(pid, 0) == syscall.ESRCH
}

// waitGone 等进程消失（被结束的进程要等父进程回收之后才真正消失）。
func waitGone(pid int, limit time.Duration) bool {
	deadline := time.Now().Add(limit)
	for !processGone(pid) {
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(10 * time.Millisecond)
	}
	return true
}
