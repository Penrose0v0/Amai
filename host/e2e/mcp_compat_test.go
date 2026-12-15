package e2e

import (
	"bufio"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// 真实的 `amai-host serve` + 外部 Agent 以子进程启动的 `amai-host mcp`：逐帧回放 OpenAI Secure MCP Tunnel
// （tunnel-client v0.0.23）在同一个 stdio 子进程上实际发出的帧（E22 的 traces/after.jsonl.txt：server/discover、
// 重复的 initialize、tools/list），之后再用 2026-07-28 的方式调用一个工具。每个请求都必须得到没有错误的回复。
func TestEndToEnd_MCPForwardingUnderTheTunnelSequence(t *testing.T) {
	if testing.Short() {
		t.Skip("builds and runs the real binary")
	}
	trace, err := os.ReadFile(filepath.Join("..", "..", "eval", "experiments", "E22-mcp-tunnel-compat", "traces", "after.jsonl.txt"))
	if err != nil {
		t.Skipf("trace not available: %v", err)
	}
	inferenceSocket, inferenceToken, _ := startFakeInference(t, shortDir(t))
	e := newEnvironment(t, inferenceSocket, inferenceToken)
	p := e.start("--memory-generation=off")
	defer p.stop()
	if code, _, stderr := e.cli("settings", "--mcp", "on"); code != 0 {
		t.Fatalf("settings --mcp on: %d %s", code, stderr)
	}
	tokenFile := filepath.Join(t.TempDir(), "mcp.token")
	if code, _, stderr := e.cli("mcp-token", "issue", "--client", "tunnel", "--out", tokenFile); code != 0 {
		t.Fatalf("mcp-token issue: %d %s", code, stderr)
	}

	command := exec.Command(hostBinary(t), "mcp", "--token-file", tokenFile)
	command.Env = e.env
	stderr := &syncBuffer{}
	command.Stderr = stderr
	stdin, err := command.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := command.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = stdin.Close(); _ = command.Wait() }()
	lines := make(chan string, 16)
	go func() {
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64<<10), 16<<20)
		for scanner.Scan() {
			lines <- scanner.Text()
		}
		close(lines)
	}()
	exchange := func(frame string) {
		t.Helper()
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}
		if err := json.Unmarshal([]byte(frame), &message); err != nil {
			t.Fatal(err)
		}
		if _, err := stdin.Write([]byte(frame + "\n")); err != nil {
			t.Fatal(err)
		}
		if len(message.ID) == 0 {
			return
		}
		select {
		case reply, ok := <-lines:
			if !ok {
				t.Fatalf("%s: stdout closed; stderr: %s", message.Method, stderr)
			}
			var decoded struct {
				ID     json.RawMessage `json:"id"`
				Result json.RawMessage `json:"result"`
				Error  json.RawMessage `json:"error"`
			}
			if err := json.Unmarshal([]byte(reply), &decoded); err != nil || string(decoded.ID) != string(message.ID) ||
				len(decoded.Error) > 0 || len(decoded.Result) == 0 {
				t.Fatalf("%s (id %s): %s", message.Method, message.ID, reply)
			}
		case <-time.After(30 * time.Second):
			t.Fatalf("%s: no reply; stderr: %s", message.Method, stderr)
		}
	}
	replayed := 0
	for _, line := range strings.Split(string(trace), "\n") {
		if frame, ok := strings.CutPrefix(line, "tunnel->amai "); ok {
			exchange(frame)
			replayed++
		}
	}
	if replayed < 10 {
		t.Fatalf("replayed %d frames", replayed)
	}
	exchange(`{"jsonrpc":"2.0","id":100,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"x"},` +
		`"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},` +
		`"io.modelcontextprotocol/clientInfo":{"name":"e2e","version":"1"}}}}`)
}
