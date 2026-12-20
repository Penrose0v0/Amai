package claudecode

import (
	"context"
	"os"
	"strconv"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// ClaudeCodeExecutor 把 Claude Code CLI（`claude -p`）作为 Agent Runtime。对应 Sources/AmaiAgentMCP/ClaudeCodeExecutor.swift。
//
//   - 关闭 CLI 的全部内置工具（`--tools ""`），只连接这次运行的内部 MCP 入口；不加载用户的 MCP、设置、钩子、技能与斜杠命令；
//     工作目录是一个新建的空目录；不保存会话。
//   - 所有工具调用都经过 agent.RunHost：参数校验、预算、写入审计与原生循环相同。
//   - 每条 assistant 消息算一步：第一次看到这条消息时 BeginStep，宿主要求停止就结束子进程；用量取这条消息最后报告的 usage。
//   - 内容会离开本机（Anthropic），访问主体是云端引擎：存储层要求有用户选定这个引擎时写下的授权。
//   - 子进程的环境只保留基本变量，不传 `ANTHROPIC_API_KEY`（`-p` 模式下有 Key 会改用 API 计费）。
//   - 这条路径不经过外发闸门（llm.GatedModel）：工具结果由 CLI 直接交给模型。L4 由存储层按云端引擎主体过滤，
//     凭据在入库时已经涂掉（与 Swift 相同，见审计 F.4）。
//
// 与 Swift 的有意差别：
//   - 内部入口是回环 HTTP，不需要转接进程（没有 relay 参数）。
//   - 取消、超时与宿主要求停止时，结束的是整个进程组，并且等到子进程确实退出才返回（SIGTERM，限时后 SIGKILL）；
//     Swift 只发 SIGTERM，然后一直读到输出结束，子进程不理会信号时会一直等下去。
//   - 取消立即生效；Swift 要等到输出里出现下一行才发现任务被取消。
//   - 停滞超时（StallTimeout）：长时间没有任何输出就结束运行，记为执行器故障。Swift 只每分钟记一条 `stall` 诊断事件。
//   - 输出按 "\n" 切行（NDJSON）；Swift 的 `bytes.lines` 还会在 U+2028 等处断行，把一行合法的 JSON 切坏。
type ClaudeCodeExecutor struct {
	Executable string
	// `claude --model` 的取值（如 `opus`、`sonnet`）。
	Model string
	// 访问主体的名称；空时用 `claude-code`。
	Principal string

	// 全部调用都已回复之后，CLI 仍在等工具结果超过这么久，就认为回复没有送达。零值用 DefaultUndeliveredReplyLimit。
	// CLI 约每 30 秒报告一次 tool_progress，所以实际在 120–150 秒之间判定。
	UndeliveredReplyLimit time.Duration
	// 一次运行内连续这么久没有任何输出（一行都没有），就结束子进程并以 failed / executor_error（StreamStalled）结束。
	// 零值用 DefaultStallTimeout；负值关闭。
	StallTimeout time.Duration
	// 请子进程退出（SIGTERM）之后等它多久；之后强制结束。零值用 DefaultTerminateGrace。
	TerminateGrace time.Duration

	// 多久没有进展就记一次 `stall` 诊断事件；零值是 60 秒。只在测试里改。
	stallReportInterval time.Duration
}

const (
	// DefaultUndeliveredReplyLimit 对应 ClaudeCodeExecutor.undeliveredReplyLimit。
	DefaultUndeliveredReplyLimit = 120 * time.Second
	// DefaultStallTimeout 取得保守：没有开 `--include-partial-messages`，一条很长的 assistant 消息（或长时间的思考）
	// 生成期间输出里没有任何事件；等工具时 CLI 每 30 秒左右报告一次 tool_progress，重试 API 时每次都有 api_retry。
	DefaultStallTimeout = 10 * time.Minute
	// DefaultTerminateGrace 对应 Swift 在输出结束之后等子进程退出的 10 秒。
	DefaultTerminateGrace = 10 * time.Second

	defaultStallReportInterval = 60 * time.Second
	// 子进程结束之后，仍在执行的工具调用最多等这么久再定格运行记录。
	callSettleLimit = 2 * time.Second
)

// NewClaudeCodeExecutor 创建执行器。
func NewClaudeCodeExecutor(executable, model string) *ClaudeCodeExecutor {
	return &ClaudeCodeExecutor{Executable: executable, Model: model}
}

func (e *ClaudeCodeExecutor) Identifier() string      { return "claude-code" }
func (e *ClaudeCodeExecutor) ModelIdentifier() string { return "claude-code:" + e.Model }

func (e *ClaudeCodeExecutor) PrincipalName() string {
	if e.Principal == "" {
		return "claude-code"
	}
	return e.Principal
}

func (e *ClaudeCodeExecutor) Capabilities() toolloop.Capabilities {
	return toolloop.Capabilities{SupportsImageToolResults: false, RunsOnDevice: false, SendsDataOffDevice: true}
}

func orDefault(value, fallback time.Duration) time.Duration {
	if value == 0 {
		return fallback
	}
	return value
}

// arguments 是 `claude` 的命令行参数。除 `--mcp-config` 的内容（HTTP 类型的服务器）之外与 Swift 相同。
func (e *ClaudeCodeExecutor) arguments(systemPrompt, mcpConfigJSON string) []string {
	return []string{
		"-p", "--output-format", "stream-json", "--verbose",
		"--model", e.Model,
		"--system-prompt", systemPrompt,
		"--tools", "",
		"--mcp-config", mcpConfigJSON, "--strict-mcp-config",
		"--allowedTools", "mcp__" + serverName,
		"--permission-mode", "dontAsk",
		"--no-session-persistence", "--setting-sources", "project", "--disable-slash-commands",
	}
}

// Run 实现 agent.Executor。
func (e *ClaudeCodeExecutor) Run(ctx context.Context, request toolloop.RunRequest, onEvent toolloop.EventHandler) toolloop.Result {
	host := toolloop.NewRunHost(request, e, onEvent)
	stopWatching := context.AfterFunc(ctx, host.Cancel)
	defer stopWatching()
	executorFailure := toolloop.Stop{Status: toolloop.StatusFailed, Failure: toolloop.FailureExecutorError}

	endpoint, err := NewEndpoint(ctx, host)
	if err != nil {
		return host.Finish(executorFailure, "InternalMCPEndpoint", "")
	}
	defer endpoint.Close()

	workdir, err := os.MkdirTemp("", "amai-claude-")
	if err != nil {
		host.Trace("process.launch_failed", "")
		return host.Finish(executorFailure, "ProcessLaunch", "")
	}
	defer os.RemoveAll(workdir)

	// 标准错误一直读掉（内容不进任何记录，只计字节数）：写满管道的缓冲区会让子进程卡住。
	stderrBytes := &byteCounter{}
	process, err := startChild(childSpec{
		executable:  e.Executable,
		arguments:   e.arguments(request.EffectiveSystemPrompt(), endpoint.MCPConfigJSON()),
		environment: Environment(e.Executable, nil),
		directory:   workdir,
		stdin:       []byte(request.Task),
		stderr:      stderrBytes,
	})
	if err != nil {
		host.Trace("process.launch_failed", "")
		return host.Finish(executorFailure, "ProcessLaunch", "")
	}
	host.Trace("process.launched", "pid="+strconv.Itoa(process.pid)+" model="+e.Model)

	// 墙钟上限：到时结束子进程。
	watchdog := time.NewTimer(host.RemainingWallClock())
	defer watchdog.Stop()
	// 长时间没有任何进展（流里没有新事件、宿主也没有记下事件）时，每分钟记一次在等什么：
	// 上一条事件是什么、有没有工具在执行或排队、子进程是否还活着、标准错误有多少字节。
	reportInterval := orDefault(e.stallReportInterval, defaultStallReportInterval)
	stallReport := time.NewTicker(reportInterval)
	defer stallReport.Stop()
	// 停滞超时：从上一行输出算起。
	var stalledC <-chan time.Time
	var stallTimer *time.Timer
	stallTimeout := orDefault(e.StallTimeout, DefaultStallTimeout)
	if stallTimeout > 0 {
		stallTimer = time.NewTimer(stallTimeout)
		defer stallTimer.Stop()
		stalledC = stallTimer.C
	}
	undeliveredLimit := orDefault(e.UndeliveredReplyLimit, DefaultUndeliveredReplyLimit)

	parser := newStreamParser(diagnosticWords(request.Tools))
	lines := readLines(process.stdout, maxLineBytes)
	defer lines.abandon()

	var stop *toolloop.Stop
	undelivered, stalled, terminated, reachedEOF := false, false, false, false
	lastText := ""
	terminate := func(reason string) {
		host.Trace("process.terminate", reason)
		process.terminate()
		terminated = true
	}

reading:
	for {
		select {
		case line, open := <-lines.lines:
			if !open {
				reachedEOF = true
				break reading
			}
			if stallTimer != nil {
				stallTimer.Reset(stallTimeout)
			}
			if line.oversized {
				host.Trace("stream.oversized", "")
				continue
			}
			for _, event := range parser.consume(line.text) {
				switch event.kind {
				case eventNewMessage:
					if previous := parser.takeCommittedUsage(); previous != nil {
						host.RecordUsage(*previous)
					}
					if refused := host.BeginStep(ctx); refused != nil && stop == nil {
						stop = refused
						terminate("host_stop=" + string(refused.Status))
					}
				case eventText:
					lastText = event.text
				case eventResult:
				case eventToolProgress:
					// 内部入口已经回复了全部调用、没有工具在执行，CLI 却还在等工具结果：回复没有送达。
					// 不再等到墙钟上限，结束并记为执行器故障。
					elapsed, kind := host.SinceLastTrace()
					if kind != "mcp.call_replied" || elapsed < undeliveredLimit {
						break
					}
					if running, waiting := host.ToolSlotState(); running || waiting != 0 {
						break
					}
					undelivered = true
					terminate("tool results not delivered for " + strconv.Itoa(int(elapsed.Seconds())) + "s")
				case eventTrace:
					host.Trace(event.trace, event.detail)
				}
			}
			if terminated {
				break reading
			}
		case <-ctx.Done():
			terminate("cancelled")
			break reading
		case <-host.Done():
			// 宿主被取消（ctx 之外的途径，例如工具执行中被取消）。
			terminate("cancelled")
			break reading
		case <-watchdog.C:
			host.Trace("watchdog.terminate", "wallclock")
			process.terminate()
			terminated = true
			break reading
		case <-stalledC:
			stalled = true
			terminate("no output for " + strconv.Itoa(int(stallTimeout.Seconds())) + "s")
			break reading
		case <-stallReport.C:
			elapsed, kind := host.SinceLastTrace()
			if elapsed < reportInterval-time.Second {
				continue
			}
			running, waiting := host.ToolSlotState()
			host.Trace("stall", "idle="+strconv.Itoa(int(elapsed.Seconds()))+"s after="+kind+
				" toolRunning="+strconv.FormatBool(running)+" queued="+strconv.Itoa(waiting)+
				" alive="+strconv.FormatBool(!process.hasExited())+" stderrBytes="+strconv.FormatInt(stderrBytes.count.Load(), 10))
		}
	}
	if failure := lines.failure(); reachedEOF && failure != nil {
		host.Trace("stream.error", typeName(failure))
	} else {
		host.Trace("stream.eof", "")
	}
	if last := parser.takeFinalUsage(); last != nil {
		host.RecordUsage(*last)
	}

	// 确认子进程结束：等它自己退出；限时内没有退出就强制结束整个进程组。
	grace := orDefault(e.TerminateGrace, DefaultTerminateGrace)
	exited, killed := process.settle(grace)
	if killed {
		after := "eof"
		if terminated {
			after = "terminate"
		}
		host.Trace("process.kill", "no exit "+strconv.Itoa(int(grace.Seconds()))+"s after "+after)
	}
	if exited {
		status, signaled := exitDescription(process.cmd)
		reason := "exit"
		if signaled {
			reason = "signal"
		}
		host.Trace("process.exited", "status="+strconv.Itoa(status)+" reason="+reason+
			" stderrBytes="+strconv.FormatInt(stderrBytes.count.Load(), 10))
	} else {
		host.Trace("process.exited", "still running")
	}

	// 子进程已经不在了：不再接受新的调用；还在执行的那一个给它一点时间收尾，让它进入运行记录。
	endpoint.Close()
	settled := endpoint.waitCalls(callSettleLimit)

	result := e.finish(ctx, host, parser, stop, undelivered, stalled, lastText)
	if !settled {
		// 运行记录已经定格。还没有返回的调用（连同排队的）不必再做：取消它们，等它们返回。
		host.Cancel()
		endpoint.waitCalls(request.Budgets.ToolCallTimeout + callSettleLimit)
	}
	return result
}

// finish 把结局映射成运行状态。顺序与 Swift 相同（ClaudeCodeExecutor.swift:177-188），多了停滞超时一项。
func (e *ClaudeCodeExecutor) finish(
	ctx context.Context, host *toolloop.RunHost, parser *streamParser, stop *toolloop.Stop, undelivered, stalled bool, summary string,
) toolloop.Result {
	executorFailure := toolloop.Stop{Status: toolloop.StatusFailed, Failure: toolloop.FailureExecutorError}
	switch {
	case ctx.Err() != nil:
		return host.Finish(toolloop.Stop{Status: toolloop.StatusCancelled}, "", summary)
	case stop != nil:
		return host.Finish(*stop, "", summary)
	case undelivered:
		return host.Finish(executorFailure, "ToolResultNotDelivered", summary)
	case stalled:
		return host.Finish(executorFailure, "StreamStalled", summary)
	}
	if refused := host.Checkpoint(ctx); refused != nil {
		return host.Finish(*refused, "", summary)
	}
	switch {
	case parser.hasResult && parser.resultSubtype == "success":
		return host.Finish(toolloop.Stop{Status: toolloop.StatusCompleted}, "", summary)
	case parser.hasResult && parser.resultSubtype == "error_max_turns":
		return host.Finish(toolloop.Stop{Status: toolloop.StatusMaxSteps}, "", summary)
	default:
		errorType := "NoResult"
		if parser.hasResult {
			errorType = parser.resultSubtype
		}
		return host.Finish(toolloop.Stop{Status: toolloop.StatusFailed, Failure: toolloop.FailureModelError}, errorType, summary)
	}
}

var _ toolloop.Executor = (*ClaudeCodeExecutor)(nil)
