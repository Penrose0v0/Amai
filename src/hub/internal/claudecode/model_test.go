//go:build unix

package claudecode

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 对应 Tests/AmaiCloudTests/SubscriptionTests.swift 的 ClaudeCodeClientTests 与 CloudChatTests.swift 的
// ClaudeCodeChatTests / claudeCodeTranscript。不调用任何模型。

type auditLog struct {
	mu    sync.Mutex
	items []toolloop.WriteAudit
}

func (a *auditLog) RecordWrite(_ string, audit toolloop.WriteAudit) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.items = append(a.items, audit)
}

func (a *auditLog) entries() []toolloop.WriteAudit {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]toolloop.WriteAudit(nil), a.items...)
}

// tryPost 向入口发一个请求；连不上时返回 0。
func tryPost(url, authorization string) int {
	request, err := http.NewRequest(http.MethodPost, url, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	if err != nil {
		return -1
	}
	request.Header.Set("Authorization", authorization)
	request.Header.Set("Content-Type", "application/json")
	client := &http.Client{Timeout: 2 * time.Second}
	response, err := client.Do(request)
	if err != nil {
		return 0
	}
	_ = response.Body.Close()
	return response.StatusCode
}

type fakeRunner struct {
	mu        sync.Mutex
	responses []runResult
	calls     []runSpec
}

func (f *fakeRunner) run(_ context.Context, spec runSpec) (runResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, spec)
	if len(f.responses) == 0 {
		return runResult{}, nil
	}
	response := f.responses[0]
	f.responses = f.responses[1:]
	return response, nil
}

type fakeStreamer struct {
	lines []string
	exit  runResult
	calls []runSpec
}

func (f *fakeStreamer) stream(_ context.Context, spec runSpec, onLine func(string) error) (runResult, error) {
	f.calls = append(f.calls, spec)
	for _, line := range f.lines {
		if err := onLine(line); err != nil {
			return runResult{}, err
		}
	}
	return f.exit, nil
}

func output(stdout string) runResult { return runResult{stdout: []byte(stdout)} }

func flagValue(arguments []string, flag string) string { return argumentAfter(arguments, flag) }

func callKind(err error) llm.ErrorKind {
	var call *llm.CallError
	if errors.As(err, &call) {
		return call.Kind
	}
	return ""
}

func TestClient_RunsClaudeTextOnlyAndIsolatedWithThePromptOnStdin(t *testing.T) {
	const schema = `{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"],"additionalProperties":false}`
	runner := &fakeRunner{responses: []runResult{output(
		`{"type":"result","is_error":false,"result":"","structured_output":{"summary":"ok"},"modelUsage":{"claude-opus-5-5":{"inputTokens":3,"outputTokens":20,"cacheCreationInputTokens":100,"cacheReadInputTokens":0}}}`,
	)}}
	cwd := filepath.Join(t.TempDir(), "amai-claude-test")
	client := NewClaudeCodeClient("/opt/fake/bin/claude", "opus", cwd)
	client.runner = runner
	response, err := client.Generate(context.Background(), GenerateRequest{System: "整理规则", User: "当天记录", SchemaJSON: schema})
	if err != nil {
		t.Fatal(err)
	}
	if response.Text != `{"summary":"ok"}` {
		t.Fatalf("text = %q", response.Text)
	}
	if response.Model != "claude-opus-5-5" || response.Usage.InputTokens != 103 || response.Usage.OutputTokens != 20 {
		t.Fatalf("response = %+v", response)
	}
	if client.Identifier() != "claude-code:opus" {
		t.Fatalf("identifier = %q", client.Identifier())
	}
	call := runner.calls[0]
	a := call.arguments
	want := []string{
		"-p", "--output-format", "json", "--model", "opus", "--system-prompt", "整理规则", "--tools", "",
		"--no-session-persistence", "--setting-sources", "project", "--strict-mcp-config", "--disable-slash-commands",
		"--json-schema", schema,
	}
	if !reflect.DeepEqual(a, want) {
		t.Fatalf("arguments:\n got %q\nwant %q", a, want)
	}
	if string(call.stdin) != "当天记录" || call.directory != cwd || call.timeout != DefaultTimeout {
		t.Fatalf("stdin = %q, cwd = %q, timeout = %s", call.stdin, call.directory, call.timeout)
	}
	if _, present := call.environment["ANTHROPIC_API_KEY"]; present {
		t.Fatal("the API key variable was passed to the child")
	}
	// 不约束输出时没有 --json-schema。
	runner.responses = []runResult{output(`{"is_error":false,"result":"x"}`)}
	if _, err := client.Generate(context.Background(), GenerateRequest{System: "s", User: "u"}); err != nil {
		t.Fatal(err)
	}
	if contains(runner.calls[1].arguments, "--json-schema") {
		t.Fatal("--json-schema without a schema")
	}

	environment := Environment("/opt/fake/bin/claude", map[string]string{
		"HOME": "/Users/x", "USER": "x", "ANTHROPIC_API_KEY": "sk-secret", "CLAUDE_CODE_SESSION_ID": "s",
	})
	wantEnvironment := map[string]string{"HOME": "/Users/x", "USER": "x", "LANG": "en_US.UTF-8", "PATH": "/opt/fake/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
	if !reflect.DeepEqual(environment, wantEnvironment) {
		t.Fatalf("environment = %v", environment)
	}
}

func TestClient_FallsBackToResultTextWithoutStructuredOutput(t *testing.T) {
	response, err := parseGenerateResult(output("diagnostic line\n"+`{"is_error":false,"result":"{\"summary\":\"x\"}"}`), "sonnet")
	if err != nil || response.Text != `{"summary":"x"}` || response.Model != "sonnet" {
		t.Fatalf("response = %+v, err = %v", response, err)
	}
	if _, err := parseGenerateResult(output(`{"is_error":false,"result":""}`), "sonnet"); callKind(err) != llm.KindInvalidResponse {
		t.Fatalf("empty result: %v", err)
	}
}

func TestClient_ErrorsAreClassified(t *testing.T) {
	_, err := parseGenerateResult(output(`{"is_error":true,"result":"Not logged in · Please run /login"}`), "opus")
	if !errors.Is(err, ErrSignInRequired) || callKind(err) != llm.KindUnauthorized {
		t.Fatalf("not logged in: %v", err)
	}
	_, err = parseGenerateResult(output(`{"is_error":true,"result":"Claude usage limit reached. Your limit will reset at 5pm"}`), "opus")
	if !errors.Is(err, ErrUsageLimit) || callKind(err) != llm.KindUsageLimit {
		t.Fatalf("usage limit: %v", err)
	}
	unknown := output(`{"is_error":true,"result":""}`)
	unknown.stderr = `[claude-code:unrecognized_model] {"model":"x"}`
	_, err = parseGenerateResult(unknown, "x")
	if !errors.Is(err, ErrModelUnavailable) || callKind(err) != llm.KindBadRequest {
		t.Fatalf("unknown model: %v", err)
	}
	crashed := output("")
	crashed.status = 139
	_, err = parseGenerateResult(crashed, "opus")
	var exit *ExitError
	if !errors.As(err, &exit) || exit.Status != 139 || callKind(err) != llm.KindOther {
		t.Fatalf("crash: %v", err)
	}
	// 错误里不带 CLI 的输出（它可能带有请求的片段）。
	if strings.Contains(err.Error(), "139") || strings.Contains(err.Error(), "claude-code:") {
		t.Fatalf("error text = %q", err.Error())
	}
	_, err = parseGenerateResult(output(`{"is_error":true,"result":"something else 屏幕内容"}`), "opus")
	if callKind(err) != llm.KindBadRequest || strings.Contains(err.Error(), "屏幕内容") {
		t.Fatalf("other error: %v", err)
	}
}

func TestClient_StatusReadsOnlyTheLoginState(t *testing.T) {
	runner := &fakeRunner{responses: []runResult{
		output("2.1.302 (Claude Code)\n"),
		output(`{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max","email":"a@b.c"}`),
	}}
	status, err := queryStatus(context.Background(), runner, "/opt/fake/bin/claude", filepath.Join(t.TempDir(), "cwd"))
	if err != nil {
		t.Fatal(err)
	}
	if status.Version != "2.1.302 (Claude Code)" || !status.UsesSubscription() || status.SubscriptionType != "max" {
		t.Fatalf("status = %+v", status)
	}
	if !reflect.DeepEqual(runner.calls[0].arguments, []string{"--version"}) || !reflect.DeepEqual(runner.calls[1].arguments, []string{"auth", "status"}) {
		t.Fatalf("calls = %v / %v", runner.calls[0].arguments, runner.calls[1].arguments)
	}
	if runner.calls[0].timeout != 20*time.Second {
		t.Fatalf("timeout = %s", runner.calls[0].timeout)
	}
	// 输出不是 JSON：按未登录处理。
	runner.responses = []runResult{output("1.0"), output("not json")}
	status, err = queryStatus(context.Background(), runner, "/opt/fake/bin/claude", t.TempDir())
	if err != nil || status.LoggedIn || status.UsesSubscription() {
		t.Fatalf("status = %+v, err = %v", status, err)
	}
	// API Key 登录不算订阅。
	if (Status{LoggedIn: true, AuthMethod: "api_key"}).UsesSubscription() {
		t.Fatal("api key login counted as a subscription")
	}
}

func TestLocator_PrefersTheConfiguredPathAndFindsNvmInstallsNewestFirst(t *testing.T) {
	home := t.TempDir()
	for _, version := range []string{"v18.0.0", "v24.21.0", "v9.11.2"} {
		bin := filepath.Join(home, ".nvm/versions/node", version, "bin")
		if err := os.MkdirAll(bin, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// 本机在 /opt/homebrew 或 /usr/local 装了 claude 时，那两个固定位置排在 nvm 前面。
	if !isExecutableFile("/opt/homebrew/bin/claude") && !isExecutableFile("/usr/local/bin/claude") {
		if found, ok := Locate("", home); !ok || !strings.Contains(found, "v24.21.0") {
			t.Fatalf("found = %q, ok = %v", found, ok)
		}
	}
	candidates := Candidates(home)
	var nvm []string
	for _, candidate := range candidates {
		if strings.Contains(candidate, ".nvm") {
			nvm = append(nvm, filepath.Base(filepath.Dir(filepath.Dir(candidate))))
		}
	}
	if !reflect.DeepEqual(nvm, []string{"v24.21.0", "v18.0.0", "v9.11.2"}) {
		t.Fatalf("nvm order = %v", nvm)
	}
	wantHead := []string{filepath.Join(home, ".claude/local/claude"), filepath.Join(home, ".local/bin/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude"}
	if !reflect.DeepEqual(candidates[:4], wantHead) {
		t.Fatalf("candidates = %v", candidates[:4])
	}
	if _, ok := Locate("/nonexistent/claude", home); ok {
		t.Fatal("a configured path that is not executable must not fall back")
	}
	configured := filepath.Join(home, ".nvm/versions/node/v18.0.0/bin/claude")
	if found, ok := Locate("~/.nvm/versions/node/v18.0.0/bin/claude", home); !ok || found != configured {
		t.Fatalf("configured = %q, ok = %v", found, ok)
	}
	// 不可执行的文件不算。
	plain := filepath.Join(home, "plain")
	_ = os.WriteFile(plain, []byte("x"), 0o644)
	if _, ok := Locate(plain, home); ok {
		t.Fatal("a file without the execute bit was accepted")
	}
}

func TestTranscript_ASingleMessageIsSentAsIsAConversationAsALabelledTranscript(t *testing.T) {
	if got := Transcript([]llm.Message{llm.UserMessage("翻译：hello")}); got != "翻译：hello" {
		t.Fatalf("single = %q", got)
	}
	if got := Transcript(nil); got != "" {
		t.Fatalf("empty = %q", got)
	}
	call := llm.ToolCall{ID: "1", Name: "search_memory"}
	got := Transcript([]llm.Message{
		llm.UserMessage("你好"), llm.AssistantMessage("你好！"), llm.AssistantMessage("", call),
		llm.ToolMessage("结果", call), llm.Message{Role: llm.RoleTool, Text: "无名"}, llm.UserMessage("今天做了什么？"),
	})
	want := "Conversation so far (reply to the last user message only):\n\n[User]\n你好\n\n[Assistant]\n你好！\n\n" +
		"[Tool result: search_memory]\n结果\n\n[Tool result: tool]\n无名\n\n[User]\n今天做了什么？\n"
	if got != want {
		t.Fatalf("transcript:\n got %q\nwant %q", got, want)
	}
}

func collect(t *testing.T, model llm.Model, request llm.Request) (string, []llm.Event, error) {
	t.Helper()
	var text strings.Builder
	var events []llm.Event
	for event, err := range model.Stream(context.Background(), request) {
		if err != nil {
			return text.String(), events, err
		}
		if delta, ok := event.(llm.TextDelta); ok {
			text.WriteString(delta.Text)
		}
		events = append(events, event)
	}
	return text.String(), events, nil
}

func TestChat_StreamsTextDeltasWithTheScreenshotBeforeTheText(t *testing.T) {
	streamer := &fakeStreamer{lines: []string{
		`{"type":"system","subtype":"init","tools":[]}`,
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hmm"}}}`,
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"你"}}}`,
		`{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"好"}}}`,
		`{"type":"result","subtype":"success","is_error":false,"result":"你好","usage":{"input_tokens":2,"cache_creation_input_tokens":700,"cache_read_input_tokens":0,"output_tokens":9}}`,
	}}
	client := NewClaudeCodeClient("/opt/fake/bin/claude", "haiku", filepath.Join(t.TempDir(), "cwd"))
	client.streamer = streamer
	if !client.SupportsImages() || client.SupportsTools() || !client.SendsDataOffDevice() {
		t.Fatal("capabilities")
	}
	jpeg := []byte{0xFF, 0xD8, 0xFF}
	request := llm.Request{System: "规则", MaxTokens: 500, Messages: []llm.Message{
		llm.UserMessage("你好"), llm.AssistantMessage("你好！"), llm.UserMessage("屏幕上是什么？", llm.Image{JPEG: jpeg}),
	}}
	text, events, err := collect(t, client, request)
	if err != nil {
		t.Fatal(err)
	}
	if text != "你好" {
		t.Fatalf("text = %q", text)
	}
	if last := events[len(events)-1]; last != (llm.Finished{Usage: llm.Usage{InputTokens: 702, OutputTokens: 9}}) {
		t.Fatalf("last event = %#v", last)
	}
	call := streamer.calls[0]
	want := []string{
		"-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
		"--model", "haiku", "--system-prompt", "规则", "--tools", "",
		"--no-session-persistence", "--setting-sources", "project", "--strict-mcp-config", "--disable-slash-commands",
	}
	if !reflect.DeepEqual(call.arguments, want) {
		t.Fatalf("arguments = %q", call.arguments)
	}
	if _, present := call.environment["ANTHROPIC_API_KEY"]; present {
		t.Fatal("the API key variable was passed to the child")
	}
	// 一行 JSON、一条用户消息：历史在文字稿里，不作为多条消息回放。
	if call.stdin[len(call.stdin)-1] != '\n' || strings.Count(string(call.stdin), "\n") != 1 {
		t.Fatalf("stdin = %q", call.stdin)
	}
	var message struct {
		Type    string `json:"type"`
		Message struct {
			Role    string `json:"role"`
			Content []struct {
				Type   string `json:"type"`
				Text   string `json:"text"`
				Source struct {
					Type      string `json:"type"`
					MediaType string `json:"media_type"`
					Data      string `json:"data"`
				} `json:"source"`
			} `json:"content"`
		} `json:"message"`
	}
	if err := json.Unmarshal(call.stdin, &message); err != nil {
		t.Fatal(err)
	}
	content := message.Message.Content
	if message.Type != "user" || message.Message.Role != "user" || len(content) != 2 || content[0].Type != "image" || content[1].Type != "text" {
		t.Fatalf("stdin = %s", call.stdin)
	}
	if content[0].Source.Data != base64.StdEncoding.EncodeToString(jpeg) || content[0].Source.MediaType != "image/jpeg" || content[0].Source.Type != "base64" {
		t.Fatalf("image source = %+v", content[0].Source)
	}
	if content[1].Text != Transcript(request.Messages) || !strings.HasSuffix(content[1].Text, "[User]\n屏幕上是什么？\n") {
		t.Fatalf("text = %q", content[1].Text)
	}
}

func TestChat_FallsBackToTheResultTextAndClassifiesErrors(t *testing.T) {
	var parser chatStreamParser
	events, err := parser.consume(`{"type":"result","is_error":false,"result":"整段","usage":{"input_tokens":1,"output_tokens":2}}`)
	if err != nil {
		t.Fatal(err)
	}
	want := []llm.Event{llm.TextDelta{Text: "整段"}, llm.Finished{Usage: llm.Usage{InputTokens: 1, OutputTokens: 2}}}
	if !reflect.DeepEqual(events, want) {
		t.Fatalf("events = %#v", events)
	}
	if err := parser.finish(0, ""); err != nil {
		t.Fatal(err)
	}
	var failing chatStreamParser
	if _, err := failing.consume(`{"type":"result","is_error":true,"result":"Claude usage limit reached"}`); !errors.Is(err, ErrUsageLimit) {
		t.Fatalf("err = %v", err)
	}
	var empty chatStreamParser
	if _, err := empty.consume(`{"type":"result","is_error":false,"result":""}`); callKind(err) != llm.KindInvalidResponse {
		t.Fatalf("err = %v", err)
	}

	streamer := &fakeStreamer{exit: runResult{status: 1, stderr: "Not logged in · Please run /login"}}
	client := NewClaudeCodeClient("/opt/fake/bin/claude", "haiku", filepath.Join(t.TempDir(), "cwd"))
	client.streamer = streamer
	if _, _, err := collect(t, client, llm.Request{Messages: []llm.Message{llm.UserMessage("hi")}, MaxTokens: 10}); !errors.Is(err, ErrSignInRequired) {
		t.Fatalf("err = %v", err)
	}
	streamer.exit = runResult{timedOut: true}
	if _, _, err := collect(t, client, llm.Request{Messages: []llm.Message{llm.UserMessage("hi")}}); !errors.Is(err, ErrTimedOut) || callKind(err) != llm.KindNetwork {
		t.Fatalf("err = %v", err)
	}
	// 没有设置模型：不启动子进程。
	blank := NewClaudeCodeClient("/opt/fake/bin/claude", "  ", t.TempDir())
	blank.streamer = streamer
	before := len(streamer.calls)
	if _, _, err := collect(t, blank, llm.Request{}); !errors.Is(err, ErrMissingModel) || len(streamer.calls) != before {
		t.Fatalf("err = %v", err)
	}
}

// 一次性调用包成对话模型：只取最后一条用户消息，一次给出全文与用量（含缓存命中）。用假的 claude 走真实的子进程路径。
func TestOneShotModel_RunsARealProcess(t *testing.T) {
	script, dir := fakeClaudeScript(t, "oneshot")
	client := NewClaudeCodeClient(script, "haiku", filepath.Join(t.TempDir(), "amai-privacy-classifier"))
	client.Timeout = 30 * time.Second
	model := &OneShotModel{Client: client}
	if model.Identifier() != "claude-code:haiku" || model.SupportsImages() || model.SupportsTools() || !model.SendsDataOffDevice() {
		t.Fatal("identity or capabilities")
	}
	text, events, err := collect(t, model, llm.Request{System: "标准", Messages: []llm.Message{
		llm.UserMessage("第一条"), llm.AssistantMessage("回答"), llm.UserMessage("要分类的内容"),
	}})
	if err != nil {
		t.Fatal(err)
	}
	if text != `{"levels":[1,0]}` {
		t.Fatalf("text = %q", text)
	}
	if last := events[len(events)-1]; last != (llm.Finished{Usage: llm.Usage{InputTokens: 110, OutputTokens: 20, CachedInputTokens: 7}}) {
		t.Fatalf("last event = %#v", last)
	}
	if stdin, _ := os.ReadFile(filepath.Join(dir, "stdin")); string(stdin) != "要分类的内容" {
		t.Fatalf("stdin = %q", stdin)
	}
	var arguments []string
	raw, _ := os.ReadFile(filepath.Join(dir, "args.json"))
	_ = json.Unmarshal(raw, &arguments)
	if flagValue(arguments, "--system-prompt") != "标准" || flagValue(arguments, "--output-format") != "json" || contains(arguments, "--json-schema") {
		t.Fatalf("arguments = %q", arguments)
	}
	expectGone(t, readPID(t, dir, "pid"), "the claude process")
}

func TestChat_RunsARealProcessAndStopsItWhenTheConsumerStops(t *testing.T) {
	script, dir := fakeClaudeScript(t, "chat")
	client := NewClaudeCodeClient(script, "haiku", filepath.Join(t.TempDir(), "cwd"))
	text, _, err := collect(t, client, llm.Request{System: "规则", Messages: []llm.Message{llm.UserMessage("你好")}})
	if err != nil || text != "你好" {
		t.Fatalf("text = %q, err = %v", text, err)
	}
	expectGone(t, readPID(t, dir, "pid"), "the claude process")

	// 调用方不再读取：子进程被结束。
	script, dir = fakeClaudeScript(t, "chat-hang")
	client = NewClaudeCodeClient(script, "haiku", filepath.Join(t.TempDir(), "cwd"))
	for range client.Stream(context.Background(), llm.Request{Messages: []llm.Message{llm.UserMessage("x")}}) {
		break
	}
	if !processGone(readPID(t, dir, "pid")) {
		t.Fatal("the claude process outlived the stream")
	}
	expectGone(t, readPID(t, dir, "grandchild"), "the process started by claude")
}

// 取消与超时：一次性调用也结束子进程并确认它退出（Swift 的 SystemProcessRunner 不响应取消）。
func TestClient_CancellationAndTimeoutStopTheProcess(t *testing.T) {
	script, dir := fakeClaudeScript(t, "hang")
	client := NewClaudeCodeClient(script, "haiku", filepath.Join(t.TempDir(), "cwd"))
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		_, err := client.Generate(ctx, GenerateRequest{System: "s", User: "u"})
		done <- err
	}()
	pid, grandchild := readPID(t, dir, "pid"), readPID(t, dir, "grandchild")
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("err = %v", err)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("Generate did not return after the cancellation")
	}
	if !processGone(pid) {
		t.Fatal("the claude process outlived the call")
	}
	expectGone(t, grandchild, "the process started by claude")

	script, dir = fakeClaudeScript(t, "hang-ignoring-sigterm")
	client = NewClaudeCodeClient(script, "haiku", filepath.Join(t.TempDir(), "cwd"))
	client.Timeout = 2 * time.Second
	_, err := client.Generate(context.Background(), GenerateRequest{System: "s", User: "u"})
	if !errors.Is(err, ErrTimedOut) {
		t.Fatalf("err = %v", err)
	}
	if !processGone(readPID(t, dir, "pid")) {
		t.Fatal("the claude process outlived the timeout")
	}

	// 找不到程序。
	missing := NewClaudeCodeClient("/nonexistent/claude", "haiku", t.TempDir())
	if _, err := missing.Generate(context.Background(), GenerateRequest{}); !errors.Is(err, ErrToolNotFound) {
		t.Fatalf("err = %v", err)
	}
}
