package claudecode

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 用一个假的 `claude`（见 fakeclaude_test.go）检验执行器：进程管理、stream-json 的解析、经内部入口的工具调用。
// 对应 Tests/AmaiAgentMCPTests/ClaudeCodeExecutorTests.swift，外加 Swift 没有的结束确认与停滞超时。不调用任何模型。

func runFake(t *testing.T, scenario string, steps int, configure func(*ClaudeCodeExecutor, *toolloop.RunRequest)) (toolloop.Result, string) {
	t.Helper()
	executable, dir := placeFakeClaude(t, scenario)
	executor := NewClaudeCodeExecutor(executable, "test")
	request := testRequest(testCatalog(t), steps)
	if configure != nil {
		configure(executor, &request)
	}
	return executor.Run(context.Background(), request, nil), dir
}

func tracePID(t *testing.T, record toolloop.Record) int {
	t.Helper()
	for _, event := range record.ExecutorTrace {
		if event.Kind == "process.launched" {
			fields := strings.Fields(event.Detail)
			pid, err := strconv.Atoi(strings.TrimPrefix(fields[0], "pid="))
			if err != nil {
				t.Fatalf("process.launched detail = %q", event.Detail)
			}
			return pid
		}
	}
	t.Fatal("no process.launched event")
	return 0
}

func traceDetail(record toolloop.Record, kind string) (string, bool) {
	for _, event := range record.ExecutorTrace {
		if event.Kind == kind {
			return event.Detail, true
		}
	}
	return "", false
}

func expectGone(t *testing.T, pid int, what string) {
	t.Helper()
	if !waitGone(pid, 3*time.Second) {
		t.Fatalf("%s (pid %d) is still running", what, pid)
	}
}

func inputTokens(record toolloop.Record) (input, cached []int) {
	for _, step := range record.StepTrace {
		input = append(input, step.InputTokens)
		cached = append(cached, step.CachedInputTokens)
	}
	return input, cached
}

func TestExecutor_ACompletedRunIsRecordedStepByStep(t *testing.T) {
	result, dir := runFake(t, "complete", 5, nil)
	if result.Status() != toolloop.StatusCompleted {
		t.Fatalf("status = %s (%s)", result.Status(), result.Record.ErrorType)
	}
	input, cached := inputTokens(result.Record)
	if !reflect.DeepEqual(input, []int{140, 140}) || !reflect.DeepEqual(cached, []int{40, 40}) {
		t.Fatalf("step usage = %v / %v", input, cached)
	}
	if result.Summary != "DONE" || result.Steps() != 2 {
		t.Fatalf("summary = %q, steps = %d", result.Summary, result.Steps())
	}
	if result.Record.Principal != "engine:claude-code" || result.Record.Executor != "claude-code" || result.Record.Model != "claude-code:test" {
		t.Fatalf("record identity = %s / %s / %s", result.Record.Principal, result.Record.Executor, result.Record.Model)
	}
	expectGone(t, tracePID(t, result.Record), "the claude process")
	if detail, _ := traceDetail(result.Record, "process.exited"); !strings.HasPrefix(detail, "status=0 reason=exit stderrBytes=") {
		t.Fatalf("process.exited = %q", detail)
	}
	if detail, _ := traceDetail(result.Record, "stream.system"); detail != "subtype=init mcp=amai:connected" {
		t.Fatalf("stream.system = %q", detail)
	}

	// 命令行与 Swift 的 ClaudeCodeExecutor 相同，只有 --mcp-config 的内容换成了 HTTP 类型的服务器。
	var arguments []string
	raw, err := os.ReadFile(filepath.Join(dir, "args.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &arguments); err != nil {
		t.Fatal(err)
	}
	config := argumentAfter(arguments, "--mcp-config")
	want := []string{
		"-p", "--output-format", "stream-json", "--verbose",
		"--model", "test",
		"--system-prompt", toolloop.ToolResultRules + "\n\n测试",
		"--tools", "",
		"--mcp-config", config, "--strict-mcp-config",
		"--allowedTools", "mcp__amai",
		"--permission-mode", "dontAsk",
		"--no-session-persistence", "--setting-sources", "project", "--disable-slash-commands",
	}
	if !reflect.DeepEqual(arguments, want) {
		t.Fatalf("arguments:\n got %q\nwant %q", arguments, want)
	}
	var parsed struct {
		Servers map[string]struct {
			Type    string            `json:"type"`
			URL     string            `json:"url"`
			Headers map[string]string `json:"headers"`
		} `json:"mcpServers"`
	}
	if err := json.Unmarshal([]byte(config), &parsed); err != nil {
		t.Fatal(err)
	}
	server := parsed.Servers["amai"]
	if len(parsed.Servers) != 1 || server.Type != "http" || !strings.HasPrefix(server.URL, "http://127.0.0.1:") ||
		!strings.HasSuffix(server.URL, "/mcp") || !strings.HasPrefix(server.Headers["Authorization"], "Bearer ") {
		t.Fatalf("mcp config = %s", config)
	}
	// 任务说明经标准输入给出；工作目录是新建的临时目录，结束后删除；环境只有基本变量。
	if stdin, _ := os.ReadFile(filepath.Join(dir, "stdin")); string(stdin) != "回复 OK" {
		t.Fatalf("stdin = %q", stdin)
	}
	cwd, _ := os.ReadFile(filepath.Join(dir, "cwd"))
	if !strings.Contains(string(cwd), "amai-claude-") {
		t.Fatalf("working directory = %q", cwd)
	}
	if _, err := os.Stat(string(cwd)); !os.IsNotExist(err) {
		t.Fatalf("the working directory was not removed: %v", err)
	}
	environment, _ := os.ReadFile(filepath.Join(dir, "env"))
	allowed := map[string]bool{"PATH": true, "LANG": true, "PWD": true}
	for _, name := range inheritedVariables {
		allowed[strings.ToUpper(name)] = true
	}
	for _, line := range strings.Split(string(environment), "\n") {
		// Windows 的环境里有以 "=" 开头的隐藏项（各个盘的当前目录）。
		if name, _, _ := strings.Cut(line, "="); name != "" && !allowed[strings.ToUpper(name)] {
			t.Errorf("unexpected environment variable %s", name)
		}
	}
	// 结束之后入口不再监听。
	if status := tryPost(server.URL, server.Headers["Authorization"]); status != 0 {
		t.Fatalf("the endpoint still answers after the run (status %d)", status)
	}
}

func TestExecutor_ToolCallsFromTheCLIGoThroughTheHost(t *testing.T) {
	audit := &auditLog{}
	result, dir := runFake(t, "tools", 5, func(_ *ClaudeCodeExecutor, request *toolloop.RunRequest) {
		request.Hooks.AuditSink = audit
	})
	if result.Status() != toolloop.StatusCompleted {
		t.Fatalf("status = %s (%s) trace %v", result.Status(), result.Record.ErrorType, traceKinds(result.Record))
	}
	record := result.Record
	if record.ToolCalls != 2 || record.ToolStats["echo"].Calls != 1 || record.ToolStats["save"].Calls != 1 {
		t.Fatalf("tool calls = %d, stats = %+v", record.ToolCalls, record.ToolStats)
	}
	if record.WritesAccepted != 1 || len(record.Writes) != 1 || record.Writes[0].Tool != "save" || record.Writes[0].Target.ID != "m-1" {
		t.Fatalf("writes = %+v", record.Writes)
	}
	if len(audit.entries()) != 1 {
		t.Fatalf("audit sink received %d entries", len(audit.entries()))
	}
	if result.Summary != "两个工具都调用了" || result.Steps() != 3 {
		t.Fatalf("summary = %q, steps = %d", result.Summary, result.Steps())
	}
	// 每一步的工具调用记在那一步上。
	if got := record.StepTrace[0].ToolCalls; len(got) != 1 || got[0].Tool != "echo" || got[0].Outcome != toolloop.OutcomeOK {
		t.Fatalf("step 1 tool calls = %+v", got)
	}
	kinds := traceKinds(record)
	for _, wanted := range []string{
		"process.launched", "mcp.connected", "mcp.list_tools", "mcp.call_received", "tool.start", "tool.end", "mcp.call_replied",
		"stream.assistant", "stream.user", "stream.result", "stream.eof", "process.exited",
	} {
		if !contains(kinds, wanted) {
			t.Errorf("trace is missing %s", wanted)
		}
	}
	// 模型拿到的结果是宿主封装过的文本（不可信数据的标记在里面）。
	var echoed struct {
		Content []struct{ Text string } `json:"content"`
	}
	raw, _ := os.ReadFile(filepath.Join(dir, "echo.json"))
	if err := json.Unmarshal(raw, &echoed); err != nil || len(echoed.Content) != 1 {
		t.Fatalf("echo result = %s", raw)
	}
	if !strings.Contains(echoed.Content[0].Text, "echo: 合成内容") || !strings.Contains(echoed.Content[0].Text, toolloop.EnvelopeOpenMarker) {
		t.Fatalf("echo text = %q", echoed.Content[0].Text)
	}
	// 诊断事件里没有内容。
	for _, event := range record.ExecutorTrace {
		if strings.Contains(event.Detail, "合成内容") || strings.Contains(event.Detail, "调用了") {
			t.Fatalf("content in the trace: %s %s", event.Kind, event.Detail)
		}
	}
}

// 超过步数：结束子进程并及时返回。
func TestExecutor_ExceedingTheStepBudgetStopsTheProcessPromptly(t *testing.T) {
	started := time.Now()
	result, _ := runFake(t, "two-then-sleep", 1, nil)
	if result.Status() != toolloop.StatusMaxSteps {
		t.Fatalf("status = %s", result.Status())
	}
	if elapsed := time.Since(started); elapsed > 10*time.Second {
		t.Fatalf("took %s", elapsed)
	}
	if detail, _ := traceDetail(result.Record, "process.terminate"); detail != "host_stop=max_steps" {
		t.Fatalf("process.terminate = %q", detail)
	}
	expectGone(t, tracePID(t, result.Record), "the claude process")
}

// token 预算耗尽：用量在下一条消息到达时计入，宿主拒绝继续，子进程被结束。
func TestExecutor_ExhaustingTheTokenBudgetStopsTheRun(t *testing.T) {
	result, _ := runFake(t, "token-budget", 5, nil)
	if result.Status() != toolloop.StatusBudget {
		t.Fatalf("status = %s", result.Status())
	}
	if result.Usage().InputTokens != 90_010 || result.Usage().OutputTokens != 20_002 {
		t.Fatalf("usage = %+v", result.Usage())
	}
	expectGone(t, tracePID(t, result.Record), "the claude process")
}

// 标准错误写满管道缓冲区也不会让子进程卡住。
func TestExecutor_AFloodOnStderrDoesNotBlockTheProcess(t *testing.T) {
	result, _ := runFake(t, "stderr-flood", 5, nil)
	if result.Status() != toolloop.StatusCompleted {
		t.Fatalf("status = %s", result.Status())
	}
	if detail, _ := traceDetail(result.Record, "process.exited"); detail != "status=0 reason=exit stderrBytes=400000" {
		t.Fatalf("process.exited = %q", detail)
	}
}

func TestExecutor_AMissingExecutableFailsCleanly(t *testing.T) {
	executor := NewClaudeCodeExecutor("/nonexistent/claude", "test")
	result := executor.Run(context.Background(), testRequest(testCatalog(t), 5), nil)
	if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureExecutorError || result.Record.ErrorType != "ProcessLaunch" {
		t.Fatalf("status = %s / %s / %s", result.Status(), result.Record.Failure, result.Record.ErrorType)
	}
}

// 子进程崩溃（非零退出、被信号结束）：没有 result 行，记为模型错误，时间线里有退出状态。
func TestExecutor_ACrashedProcessIsAFailedRun(t *testing.T) {
	for scenario, exited := range map[string]string{"crash": "status=3 reason=exit", "killed": killedDetail} {
		result, _ := runFake(t, scenario, 5, nil)
		if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureModelError || result.Record.ErrorType != "NoResult" {
			t.Fatalf("%s: status = %s / %s / %s", scenario, result.Status(), result.Record.Failure, result.Record.ErrorType)
		}
		if detail, _ := traceDetail(result.Record, "process.exited"); !strings.HasPrefix(detail, exited) {
			t.Fatalf("%s: process.exited = %q", scenario, detail)
		}
		if result.Steps() != 1 || result.Summary != "正要做事" {
			t.Fatalf("%s: steps = %d, summary = %q", scenario, result.Steps(), result.Summary)
		}
	}
}

// 输出不是 stream-json：一行也解析不了，没有步数，记为模型错误；不崩溃。
func TestExecutor_GarbageOutputIsAFailedRun(t *testing.T) {
	result, _ := runFake(t, "garbage", 5, nil)
	if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureModelError || result.Record.ErrorType != "NoResult" {
		t.Fatalf("status = %s / %s / %s", result.Status(), result.Record.Failure, result.Record.ErrorType)
	}
	if result.Steps() != 0 {
		t.Fatalf("steps = %d", result.Steps())
	}
	for _, event := range result.Record.ExecutorTrace {
		if strings.HasPrefix(event.Kind, "stream.") && event.Kind != "stream.eof" {
			t.Fatalf("unexpected stream event %s %q", event.Kind, event.Detail)
		}
	}
}

func TestExecutor_TheResultSubtypeDecidesTheStatus(t *testing.T) {
	failed, _ := runFake(t, "error-result", 5, nil)
	if failed.Status() != toolloop.StatusFailed || failed.Record.Failure != toolloop.FailureModelError || failed.Record.ErrorType != "error_during_execution" {
		t.Fatalf("status = %s / %s / %s", failed.Status(), failed.Record.Failure, failed.Record.ErrorType)
	}
	turns, _ := runFake(t, "max-turns", 5, nil)
	if turns.Status() != toolloop.StatusMaxSteps {
		t.Fatalf("status = %s", turns.Status())
	}
}

// 取消：子进程（连同它启动的进程）确实退出之后才返回。
func TestExecutor_CancellingStopsTheProcessAndItsChildren(t *testing.T) {
	for _, scenario := range []string{"hang", "hang-ignoring-termination"} {
		executable, dir := placeFakeClaude(t, scenario)
		executor := NewClaudeCodeExecutor(executable, "test")
		executor.TerminateGrace = 300 * time.Millisecond
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan toolloop.Result, 1)
		go func() { done <- executor.Run(ctx, testRequest(testCatalog(t), 5), nil) }()
		pid, grandchild := readPID(t, dir, "pid"), readPID(t, dir, "grandchild")
		if processGone(pid) || processGone(grandchild) {
			t.Fatalf("%s: the processes should be running before the cancellation", scenario)
		}
		time.Sleep(100 * time.Millisecond)
		cancel()
		var result toolloop.Result
		select {
		case result = <-done:
		case <-time.After(15 * time.Second):
			t.Fatalf("%s: the run did not return after the cancellation", scenario)
		}
		if result.Status() != toolloop.StatusCancelled {
			t.Fatalf("%s: status = %s", scenario, result.Status())
		}
		// 返回的那一刻子进程已经被回收：不需要再等。
		if !processGone(pid) {
			t.Fatalf("%s: the claude process (pid %d) outlived the run", scenario, pid)
		}
		expectGone(t, grandchild, "the process started by claude")
		if tracePID(t, result.Record) != pid {
			t.Fatalf("%s: the trace names another pid", scenario)
		}
		kinds := traceKinds(result.Record)
		if detail, _ := traceDetail(result.Record, "process.terminate"); detail != "cancelled" {
			t.Fatalf("%s: process.terminate = %q", scenario, detail)
		}
		ignored := terminationCanBeIgnored && scenario == "hang-ignoring-termination"
		if killed := contains(kinds, "process.kill"); killed != ignored {
			t.Fatalf("%s: process.kill recorded = %v", scenario, killed)
		}
		exited, _ := traceDetail(result.Record, "process.exited")
		wanted := terminatedDetail
		if ignored {
			wanted = killedDetail
		}
		if !strings.HasPrefix(exited, wanted) {
			t.Fatalf("%s: process.exited = %q", scenario, exited)
		}
	}
}

// 墙钟上限：到时结束子进程，状态是 timeout。
func TestExecutor_TheWallClockLimitStopsTheProcess(t *testing.T) {
	result, dir := runFake(t, "hang", 5, func(_ *ClaudeCodeExecutor, request *toolloop.RunRequest) {
		request.Budgets.MaxWallClock = 2 * time.Second // 负载与 -race 下，太短会在假进程写下 pid 之前就结束它
	})
	if result.Status() != toolloop.StatusTimeout {
		t.Fatalf("status = %s", result.Status())
	}
	if detail, ok := traceDetail(result.Record, "watchdog.terminate"); !ok || detail != "wallclock" {
		t.Fatalf("watchdog.terminate = %q", detail)
	}
	if !processGone(readPID(t, dir, "pid")) {
		t.Fatal("the claude process outlived the run")
	}
	expectGone(t, readPID(t, dir, "grandchild"), "the process started by claude")
}

// 停滞超时（Swift 没有）：长时间没有任何输出，结束子进程，记为执行器故障。
func TestExecutor_AStalledStreamEndsTheRun(t *testing.T) {
	started := time.Now()
	result, dir := runFake(t, "hang", 5, func(executor *ClaudeCodeExecutor, _ *toolloop.RunRequest) {
		// 留足子进程启动并输出第一行的时间：机器繁忙时（并行构建）测试二进制自身作为假 claude 启动可能超过半秒，
		// 停滞会在第一行之前触发，摘要为空。这里测的是"沉默之后结束"，不是启动速度。
		executor.StallTimeout = 3 * time.Second
		executor.stallReportInterval = time.Second
	})
	if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureExecutorError || result.Record.ErrorType != "StreamStalled" {
		t.Fatalf("status = %s / %s / %s", result.Status(), result.Record.Failure, result.Record.ErrorType)
	}
	if elapsed := time.Since(started); elapsed > 10*time.Second {
		t.Fatalf("took %s", elapsed)
	}
	if !processGone(readPID(t, dir, "pid")) {
		t.Fatal("the claude process outlived the run")
	}
	// 之前照旧记下 `stall` 诊断事件：在等什么、子进程是否还活着。
	detail, ok := traceDetail(result.Record, "stall")
	if !ok || !strings.Contains(detail, " after=") || !strings.Contains(detail, "toolRunning=false queued=0 alive=true stderrBytes=0") {
		t.Fatalf("stall = %q", detail)
	}
	if result.Summary != "开始等待" {
		t.Fatalf("summary = %q", result.Summary)
	}
}

// 停滞超时可以关掉；输出一直有的运行不受它影响。
func TestExecutor_TheStallTimeoutOnlyCountsSilence(t *testing.T) {
	result, _ := runFake(t, "undelivered", 5, func(executor *ClaudeCodeExecutor, request *toolloop.RunRequest) {
		executor.StallTimeout = 2 * time.Second // tool_progress 每 100 毫秒一条：不算停滞
		executor.UndeliveredReplyLimit = time.Hour
		request.Budgets.MaxWallClock = 5 * time.Second
	})
	if result.Status() != toolloop.StatusTimeout {
		t.Fatalf("status = %s / %s", result.Status(), result.Record.ErrorType)
	}
}

// 内部入口已经回复了工具调用，CLI 却一直报告"还在等工具"：执行器在限时之后结束子进程，记为执行器故障，
// 而不是等到墙钟上限。时间线里有完整的经过。
func TestExecutor_AnUndeliveredToolResultEndsTheRunEarly(t *testing.T) {
	started := time.Now()
	result, _ := runFake(t, "undelivered", 5, func(executor *ClaudeCodeExecutor, _ *toolloop.RunRequest) {
		executor.UndeliveredReplyLimit = time.Second
	})
	if result.Status() != toolloop.StatusFailed || result.Record.Failure != toolloop.FailureExecutorError || result.Record.ErrorType != "ToolResultNotDelivered" {
		t.Fatalf("status = %s / %s / %s", result.Status(), result.Record.Failure, result.Record.ErrorType)
	}
	if elapsed := time.Since(started); elapsed > 15*time.Second {
		t.Fatalf("took %s", elapsed)
	}
	kinds := traceKinds(result.Record)
	if !contains(kinds, "mcp.call_replied") || !contains(kinds, "process.terminate") || !contains(kinds, "process.exited") {
		t.Fatalf("trace = %v", kinds)
	}
	if result.Record.ToolStats["echo"].Calls != 1 {
		t.Fatalf("echo calls = %d", result.Record.ToolStats["echo"].Calls)
	}
}

// 令牌不对的客户端调不到任何工具：宿主没有收到调用，时间线记下了拒绝。
func TestExecutor_AClientWithTheWrongTokenReachesNoTool(t *testing.T) {
	result, _ := runFake(t, "bad-token", 5, nil)
	if result.Status() != toolloop.StatusCompleted {
		t.Fatalf("status = %s", result.Status())
	}
	if result.Record.ToolCalls != 0 {
		t.Fatalf("tool calls = %d", result.Record.ToolCalls)
	}
	kinds := traceKinds(result.Record)
	if !contains(kinds, "mcp.token_rejected") || contains(kinds, "mcp.connected") {
		t.Fatalf("trace = %v", kinds)
	}
	if detail, _ := traceDetail(result.Record, "stream.system"); detail != "subtype=init mcp=amai:failed" {
		t.Fatalf("stream.system = %q", detail)
	}
}

// 真实的 Claude Code CLI（默认跳过）：`AMAI_TEST_REAL_CLAUDE=1` 时用本机已登录的 `claude` 与 haiku 模型，
// 只用合成内容跑一次两个工具的调用。会消耗一点订阅额度。`AMAI_CLAUDE_CODE_PATH` 可以指定程序路径。
func TestExecutor_RealCLISmoke(t *testing.T) {
	if os.Getenv("AMAI_TEST_REAL_CLAUDE") != "1" {
		t.Skip("set AMAI_TEST_REAL_CLAUDE=1 to run against the real claude CLI")
	}
	executable, ok := Locate(os.Getenv("AMAI_CLAUDE_CODE_PATH"), "")
	if !ok {
		t.Fatal("claude not found")
	}
	var calls []string
	read := mustTool(t, "get_observation", "Read one screen observation by id.",
		`{"type":"object","properties":{"id":{"type":"string","description":"observation id, e.g. o:1"}},"required":["id"]}`, toolloop.AccessRead,
		func(_ context.Context, arguments toolloop.Arguments, _ toolloop.ToolContext) (toolloop.Output, error) {
			id, _ := arguments.String("id")
			calls = append(calls, "get_observation")
			return toolloop.TextOutput("window Terminal: build finished, marker AMAI-"+strings.ToUpper(strings.TrimPrefix(id, "o:"))+"-KIWI", nil), nil
		})
	write := mustTool(t, "write_activity", "Record one activity with a short title.",
		`{"type":"object","properties":{"title":{"type":"string","description":"short activity title"}},"required":["title"]}`, toolloop.AccessWrite,
		func(_ context.Context, arguments toolloop.Arguments, _ toolloop.ToolContext) (toolloop.Output, error) {
			title, _ := arguments.String("title")
			calls = append(calls, "write_activity")
			if !strings.Contains(title, "KIWI") {
				return toolloop.FailureOutput("the title must contain the marker", "missing_marker", nil), nil
			}
			return toolloop.TextOutput("accepted", &toolloop.WriteTarget{Kind: "activity", ID: "a-1", Operation: "create"}), nil
		})
	catalog, err := toolloop.NewCatalog(read, write)
	if err != nil {
		t.Fatal(err)
	}
	request := toolloop.RunRequest{
		SystemPrompt: "You are a test harness driver. Use only the provided tools. Be terse.",
		Task:         "Call get_observation with id o:1. Then call write_activity once with a title that contains the marker you read. Then answer with the single word DONE.",
		Tools:        catalog,
		Budgets:      toolloop.NewBudgets(8, 400_000, 3*time.Minute),
		Hooks:        toolloop.RunHooks{Logger: quietLogger()},
	}
	started := time.Now()
	result := NewClaudeCodeExecutor(executable, "haiku").Run(context.Background(), request, nil)
	record := result.Record
	t.Logf("status=%s failure=%s errorType=%s steps=%d usage=%+v elapsed=%s", record.Status, record.Failure, record.ErrorType,
		record.Steps, record.Usage, time.Since(started).Round(time.Millisecond))
	t.Logf("tool calls=%d stats=%+v writes=%+v calls=%v", record.ToolCalls, record.ToolStats, record.Writes, calls)
	for _, event := range record.ExecutorTrace {
		t.Logf("%6dms %-20s %s", event.MS, event.Kind, event.Detail)
	}
	t.Logf("summary=%q", result.Summary)
	if record.Status != toolloop.StatusCompleted {
		t.Fatalf("status = %s", record.Status)
	}
	if record.ToolStats["get_observation"].Calls < 1 || record.WritesAccepted < 1 {
		t.Fatalf("the CLI did not call both tools: %+v", record.ToolStats)
	}
	if detail, _ := traceDetail(record, "stream.system"); !strings.Contains(detail, "mcp=amai:connected") {
		t.Fatalf("stream.system = %q", detail)
	}
	if !waitGone(tracePID(t, record), 3*time.Second) {
		t.Fatal("the claude process is still running")
	}
}
