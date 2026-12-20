package toolloop

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// 对应 Tests/AmaiAgentTests/AgentRunHostTests.swift。
// 直接驱动宿主的测试：模拟一个"不走原生循环"的执行器（例如内部 MCP 入口）怎样使用它。

type hostOptions struct {
	budgets   budgetOptions
	offDevice bool
	noImages  bool
	events    *list[Event]
	hooks     RunHooks
}

func newTestHost(catalog Catalog, o hostOptions) *RunHost {
	config := DefaultScriptedConfig()
	config.SendsDataOffDevice = o.offDevice
	config.SupportsImageToolResults = !o.noImages
	request := testRequest(catalog, o.budgets)
	request.Hooks = o.hooks
	var onEvent EventHandler
	if o.events != nil {
		onEvent = o.events.append
	}
	return NewRunHost(request, NewScriptedExecutorWithActions(config), onEvent)
}

func completed() Stop { return Stop{Status: StatusCompleted} }

func rejectReasons(writes []WriteAudit) []string {
	reasons := make([]string, len(writes))
	for i, write := range writes {
		reasons[i] = write.RejectReason
	}
	return reasons
}

// 并发提交的工具调用（子进程类 Runtime 经 MCP 可能这样做）在宿主里排队，一次只执行一个。
func TestRunHost_ConcurrentInvocationsAreSerialized(t *testing.T) {
	bubble(t, func(t *testing.T) {
		var running, maxRunning box[int]
		tool := mustTool(t, "write", "写入。", noParameters, AccessWrite, func(context.Context, Arguments, ToolContext) (Output, error) {
			running.update(func(v *int) { *v++ })
			now := running.get()
			maxRunning.update(func(v *int) { *v = max(*v, now) })
			time.Sleep(15 * time.Millisecond)
			running.update(func(v *int) { *v-- })
			return TextOutput("ok", nil), nil
		})
		host := newTestHost(mustCatalog(t, tool), hostOptions{budgets: budgetOptions{toolCalls: 100}})
		var group sync.WaitGroup
		for index := 0; index < 8; index++ {
			group.Go(func() {
				if outcome := host.Invoke(context.Background(), fmt.Sprintf("c%d", index), "write", "{}").Outcome; outcome != OutcomeOK {
					t.Errorf("outcome %s", outcome)
				}
			})
		}
		group.Wait()
		if maxRunning.get() != 1 {
			t.Errorf("%d tools ran at once", maxRunning.get())
		}
		result := host.Finish(completed(), "", "")
		if result.Record.WritesAccepted != 8 {
			t.Errorf("accepted %d", result.Record.WritesAccepted)
		}
		var sequences []int
		for _, write := range result.Record.Writes {
			sequences = append(sequences, write.Sequence)
		}
		sort.Ints(sequences)
		if !reflect.DeepEqual(sequences, []int{1, 2, 3, 4, 5, 6, 7, 8}) {
			t.Errorf("sequences %v", sequences)
		}
		if running, waiting := host.ToolSlotState(); running || waiting != 0 {
			t.Errorf("tool slot still held: running=%v waiting=%d", running, waiting)
		}
	})
}

// 宿主判定停止之后，执行器无法把结果改成 completed，之后的调用也不再执行。
func TestRunHost_TheHostsStopDecisionCannotBeOverriddenByTheExecutor(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	host := newTestHost(box.catalog(box.saveNote()), hostOptions{budgets: budgetOptions{toolCalls: 1}})
	if first := host.Invoke(ctx, "1", "save_note", `{"content":"第一条"}`); first.Stop != nil {
		t.Errorf("first call stopped the run: %+v", first.Stop)
	}
	second := host.Invoke(ctx, "2", "save_note", `{"content":"第二条"}`)
	if second.Outcome != OutcomeRefused || second.Stop == nil || *second.Stop != (Stop{Status: StatusMaxSteps}) {
		t.Errorf("second: %s %+v", second.Outcome, second.Stop)
	}
	if second.Text != "[工具 save_note · 未执行] 这次运行已经停止（达到步数上限），不再执行任何工具。" {
		t.Errorf("text %q", second.Text)
	}

	result := host.Finish(completed(), "", "假装正常结束")
	if result.Status() != StatusMaxSteps {
		t.Errorf("status %s", result.Status())
	}
	if len(box.calls("save_note")) != 1 {
		t.Errorf("save_note ran %d times", len(box.calls("save_note")))
	}
	// 被拒绝的写入也进审计。
	if !reflect.DeepEqual(rejectReasons(result.Record.Writes), []string{"", "refused"}) || result.Record.RefusedToolCalls != 1 {
		t.Errorf("writes %+v refused %d", result.Record.Writes, result.Record.RefusedToolCalls)
	}
}

func TestRunHost_FinishIsIdempotentAndCallsAfterItAreRefused(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	events := &list[Event]{}
	host := newTestHost(box.catalog(box.saveNote()), hostOptions{events: events})
	first := host.Finish(completed(), "", "完成")
	second := host.Finish(Stop{Status: StatusFailed, Failure: FailureExecutorError}, "", "另一种说法")
	if !reflect.DeepEqual(first, second) || first.Status() != StatusCompleted {
		t.Errorf("first %+v second %+v", first.Status(), second.Status())
	}
	finished := 0
	for _, event := range events.snapshot() {
		if _, ok := event.(EventFinished); ok {
			finished++
		}
	}
	if finished != 1 {
		t.Errorf("%d finished events", finished)
	}

	late := host.Invoke(ctx, "x", "save_note", `{"content":"迟到的写入"}`)
	if late.Outcome != OutcomeRefused || len(box.calls("save_note")) != 0 {
		t.Errorf("late call: %s", late.Outcome)
	}
	if stop := host.BeginStep(ctx); stop == nil || *stop != completed() {
		t.Errorf("BeginStep after finish: %+v", stop)
	}
}

// Cancel() 可以从运行之外调用：正在执行的工具被打断，之后的调用被拒绝。
func TestRunHost_CancelFromOutsideInterruptsTheRunningToolAndRefusesLaterCalls(t *testing.T) {
	bubble(t, func(t *testing.T) {
		ctx := context.Background()
		box := newToolBox()
		host := newTestHost(box.catalog(box.slow(), box.saveNote()), hostOptions{})
		pending := make(chan Invocation, 1)
		go func() { pending <- host.Invoke(ctx, "1", "slow", "{}") }()
		<-box.slowStarted
		started := time.Now()
		host.Cancel()
		interrupted := <-pending
		if interrupted.Outcome != OutcomeCancelled || interrupted.Stop == nil || *interrupted.Stop != (Stop{Status: StatusCancelled}) {
			t.Errorf("interrupted: %s %+v", interrupted.Outcome, interrupted.Stop)
		}
		if time.Since(started) != 0 {
			t.Errorf("the cancelled call returned after %v", time.Since(started))
		}

		later := host.Invoke(ctx, "2", "save_note", `{"content":"取消之后"}`)
		if later.Outcome != OutcomeCancelled || len(box.calls("save_note")) != 0 {
			t.Errorf("later: %s", later.Outcome)
		}
		result := host.Finish(completed(), "", "")
		if result.Status() != StatusCancelled {
			t.Errorf("status %s", result.Status())
		}
		want := []WriteAudit{{Sequence: 2, Tool: "save_note", Accepted: false, RejectReason: "cancelled"}}
		if !reflect.DeepEqual(result.Record.Writes, want) {
			t.Errorf("writes %+v", result.Record.Writes)
		}
	})
}

// 不响应取消的工具不能拖住运行：宿主到时限（写入类工具再加一段有上限的等待）就返回，不等它跑完。
func TestRunHost_AToolThatIgnoresCancellationCannotHoldTheRun(t *testing.T) {
	bubble(t, func(t *testing.T) {
		tool := mustTool(t, "stuck", "卡住的工具。", noParameters, AccessWrite, func(context.Context, Arguments, ToolContext) (Output, error) {
			sleepIgnoringCancel(8 * time.Second)
			return TextOutput("迟到的结果", nil), nil
		})
		host := newTestHost(mustCatalog(t, tool), hostOptions{budgets: budgetOptions{toolCallTimeout: 100 * time.Millisecond}})
		started := time.Now()
		invocation := host.Invoke(context.Background(), "1", "stuck", "{}")
		// 时限 + 等待上限就返回，远早于工具自己结束（8 秒）。
		if elapsed := time.Since(started); elapsed != 100*time.Millisecond+writeSettleLimit {
			t.Errorf("returned after %v", elapsed)
		}
		if invocation.Outcome != OutcomeTimedOut || invocation.Stop != nil {
			t.Errorf("invocation: %s %+v", invocation.Outcome, invocation.Stop)
		}
		// 写入类工具超时：结果未知，审计里如实记为 timeout，并提醒模型先查询确认。
		if !strings.Contains(invocation.Text, "写入可能已经生效") {
			t.Errorf("text %q", invocation.Text)
		}
		result := host.Finish(completed(), "", "")
		if !reflect.DeepEqual(rejectReasons(result.Record.Writes), []string{"timeout"}) {
			t.Errorf("writes %+v", result.Record.Writes)
		}
	})
}

// 写入类工具超过时限、但在随后的等待里完成了：按真实结果记录与回复，而不是"超时"——宿主的审计与存储层一致。
func TestRunHost_ASlowWriteThatFinishesSoonAfterTheTimeoutIsRecordedAsWhatItDid(t *testing.T) {
	bubble(t, func(t *testing.T) {
		target := &WriteTarget{Kind: "memory", ID: "m-1", Operation: "create"}
		tool := mustTool(t, "save", "写入。", noParameters, AccessWrite, func(context.Context, Arguments, ToolContext) (Output, error) {
			// 不响应取消，像已经过了提交点的写入。
			sleepIgnoringCancel(400 * time.Millisecond)
			return TextOutput("已保存", target), nil
		})
		host := newTestHost(mustCatalog(t, tool), hostOptions{budgets: budgetOptions{toolCallTimeout: 100 * time.Millisecond}})
		started := time.Now()
		invocation := host.Invoke(context.Background(), "1", "save", "{}")
		if invocation.Outcome != OutcomeOK || !strings.Contains(invocation.Text, "已保存") {
			t.Errorf("invocation: %s %q", invocation.Outcome, invocation.Text)
		}
		if elapsed := time.Since(started); elapsed != 400*time.Millisecond {
			t.Errorf("returned after %v", elapsed)
		}
		result := host.Finish(completed(), "", "")
		want := []WriteAudit{{Sequence: 1, Tool: "save", Accepted: true, Target: target}}
		if !reflect.DeepEqual(result.Record.Writes, want) {
			t.Errorf("writes %+v", result.Record.Writes)
		}
	})
}

// 读取类工具超时不等：立刻按超时返回。
func TestRunHost_ASlowReadIsNotWaitedFor(t *testing.T) {
	bubble(t, func(t *testing.T) {
		tool := mustTool(t, "slow_read", "读取。", noParameters, AccessRead, func(context.Context, Arguments, ToolContext) (Output, error) {
			sleepIgnoringCancel(3 * time.Second)
			return TextOutput("迟到的结果", nil), nil
		})
		host := newTestHost(mustCatalog(t, tool), hostOptions{budgets: budgetOptions{toolCallTimeout: 100 * time.Millisecond}})
		started := time.Now()
		invocation := host.Invoke(context.Background(), "1", "slow_read", "{}")
		if invocation.Outcome != OutcomeTimedOut {
			t.Errorf("outcome %s", invocation.Outcome)
		}
		// 如果也等了，至少要多花 writeSettleLimit。
		if elapsed := time.Since(started); elapsed != 100*time.Millisecond {
			t.Errorf("returned after %v", elapsed)
		}
	})
}

// 调用方给出的运行标识贯穿宿主与运行记录。
func TestRunHost_TheCallersRunIDIsUsed(t *testing.T) {
	box := newToolBox()
	request := testRequest(box.catalog(box.echo()), budgetOptions{})
	request.RunID = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
	host := NewRunHost(request, NewScriptedExecutorWithActions(DefaultScriptedConfig()), nil)
	if host.RunID() != request.RunID || host.Finish(completed(), "", "").Record.RunID != request.RunID {
		t.Errorf("run id %q", host.RunID())
	}
	// 没有给时宿主生成一个 UUID（写法同 Swift 的 uuidString：大写）。
	generated := newTestHost(box.catalog(), hostOptions{}).RunID()
	if len(generated) != 36 || generated != strings.ToUpper(generated) || generated[14] != '4' || strings.Count(generated, "-") != 4 {
		t.Errorf("generated run id %q", generated)
	}
	if generated == newTestHost(box.catalog(), hostOptions{}).RunID() {
		t.Error("generated run ids must differ")
	}
}

func TestRunHost_BudgetsGateNewStepsAndToolCalls(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	host := newTestHost(box.catalog(box.echo()), hostOptions{budgets: budgetOptions{steps: 2, tokens: 100}})
	if stop := host.BeginStep(ctx); stop != nil {
		t.Fatalf("first step: %+v", stop)
	}
	host.RecordUsage(llm.Usage{InputTokens: 40, OutputTokens: 20, CachedInputTokens: 30})
	if remaining := host.RemainingTokens(); remaining != 40 {
		t.Errorf("remaining %d", remaining)
	}
	if stop := host.BeginStep(ctx); stop != nil {
		t.Fatalf("second step: %+v", stop)
	}
	// 缓存命中的输入不另外计入：预算按 输入 + 输出 计。
	host.RecordUsage(llm.Usage{InputTokens: 30, OutputTokens: 10})
	if remaining := host.RemainingTokens(); remaining != 0 {
		t.Errorf("remaining %d", remaining)
	}
	if stop := host.Checkpoint(ctx); stop == nil || *stop != (Stop{Status: StatusBudget}) {
		t.Errorf("checkpoint %+v", stop)
	}
	if outcome := host.Invoke(ctx, "1", "echo", `{"text":"x"}`).Outcome; outcome != OutcomeRefused {
		t.Errorf("outcome %s", outcome)
	}
	result := host.Finish(completed(), "", "")
	if result.Status() != StatusBudget {
		t.Errorf("status %s", result.Status())
	}
	// 逐步的结构记录：每一轮各自的用量。
	want := []StepTrace{
		{Step: 1, InputTokens: 40, OutputTokens: 20, CachedInputTokens: 30, ToolCalls: []StepToolCall{}},
		{Step: 2, InputTokens: 30, OutputTokens: 10, ToolCalls: []StepToolCall{
			{Tool: "echo", Outcome: OutcomeRefused, ResultCharacters: characterCount("[工具 echo · 未执行] 这次运行已经停止（token 预算用尽），不再执行任何工具。")},
		}},
	}
	if !reflect.DeepEqual(result.Record.StepTrace, want) {
		t.Errorf("step trace %+v", result.Record.StepTrace)
	}
}

func TestRunHost_StepLimitIsReportedAsMaxSteps(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	host := newTestHost(box.catalog(box.echo()), hostOptions{budgets: budgetOptions{steps: 1}})
	if stop := host.BeginStep(ctx); stop != nil {
		t.Fatalf("first step: %+v", stop)
	}
	if stop := host.BeginStep(ctx); stop == nil || *stop != (Stop{Status: StatusMaxSteps}) {
		t.Errorf("second step: %+v", stop)
	}
	result := host.Finish(completed(), "", "")
	if result.Status() != StatusMaxSteps || result.Steps() != 1 {
		t.Errorf("status %s steps %d", result.Status(), result.Steps())
	}
}

func TestRunHost_ArgumentEdgeCases(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	host := newTestHost(box.catalog(box.fixed("read_screen", TextOutput("内容", nil)), box.echo()),
		hostOptions{budgets: budgetOptions{toolCalls: 100, invalid: 100}})
	// 没有参数的工具：空字符串等同于 {}。
	if outcome := host.Invoke(ctx, "1", "read_screen", "").Outcome; outcome != OutcomeOK {
		t.Errorf("empty arguments: %s", outcome)
	}
	if outcome := host.Invoke(ctx, "2", "read_screen", "  \n").Outcome; outcome != OutcomeOK {
		t.Errorf("blank arguments: %s", outcome)
	}
	// 顶层不是对象。
	array := host.Invoke(ctx, "3", "echo", `["text"]`)
	if array.Outcome != OutcomeInvalidArguments || !strings.Contains(array.Text, "参数必须是一个 JSON 对象，收到的是 array") {
		t.Errorf("array: %s %q", array.Outcome, array.Text)
	}
	// 过大的参数在解析之前就被拒绝。
	huge := `{"text":"` + strings.Repeat("a", maxArgumentsBytes) + `"}`
	tooBig := host.Invoke(ctx, "4", "echo", huge)
	if tooBig.Outcome != OutcomeInvalidArguments || !strings.Contains(tooBig.Text, "参数过大") {
		t.Errorf("too big: %s %q", tooBig.Outcome, tooBig.Text)
	}
	if len(box.calls("echo")) != 0 {
		t.Error("echo ran")
	}
}

// 工具给出的拒绝代码进入审计记录，所以只接受短代码；其他内容一律记为 rejected。
func TestRunHost_RejectCodesThatAreNotShortCodesAreReplaced(t *testing.T) {
	writer := func(name, code string) Tool {
		return mustTool(t, name, "写入。", noParameters, AccessWrite, func(context.Context, Arguments, ToolContext) (Output, error) {
			return FailureOutput("被拒绝", code, nil), nil
		})
	}
	host := newTestHost(mustCatalog(t,
		writer("a", "missing_evidence"), writer("b", ""),
		writer("c", "用户在 11 月 26 日写下的私人内容"), writer("d", strings.Repeat("x", 49)),
		writer("e", "Has-Upper"),
	), hostOptions{})
	for _, name := range []string{"a", "b", "c", "d", "e"} {
		host.Invoke(context.Background(), name, name, "{}")
	}
	result := host.Finish(completed(), "", "")
	want := []string{"missing_evidence", "rejected", "rejected", "rejected", "rejected"}
	if !reflect.DeepEqual(rejectReasons(result.Record.Writes), want) || result.Record.WritesRejected != 5 {
		t.Errorf("writes %+v", result.Record.Writes)
	}
	if result.Record.ToolStats["a"] != (ToolCallStats{Calls: 1, Failures: 1}) {
		t.Errorf("stats %+v", result.Record.ToolStats["a"])
	}
}

// 读取类工具不进审计；工具上下文里的主体与预算来自宿主。
func TestRunHost_ToolContextComesFromTheHost(t *testing.T) {
	var seen list[ToolContext]
	tool := mustTool(t, "probe", "探针。", noParameters, AccessRead, func(_ context.Context, _ Arguments, tool ToolContext) (Output, error) {
		seen.append(tool)
		return TextOutput("ok", nil), nil
	})
	host := newTestHost(mustCatalog(t, tool), hostOptions{budgets: budgetOptions{resultCharacters: 777}, offDevice: true, noImages: true})
	host.Invoke(context.Background(), "1", "probe", "{}")
	contexts := seen.snapshot()
	if len(contexts) != 1 {
		t.Fatalf("the tool ran %d times", len(contexts))
	}
	got := contexts[0]
	if got.Principal.Identifier() != "engine:scripted" || got.Principal != host.Principal() || !got.Principal.SendsDataOffDevice() {
		t.Errorf("principal %q", got.Principal.Identifier())
	}
	if got.RunID != host.RunID() || got.ResultCharacterBudget != 777 || got.SupportsImages {
		t.Errorf("context %+v", got)
	}
	if writes := host.Finish(completed(), "", "").Record.Writes; len(writes) != 0 {
		t.Errorf("a read tool was audited: %+v", writes)
	}
}

// 没有任何途径让一次运行以用户本人的身份读取数据。
func TestRunHost_AnExecutorCanNeverRunAsTheOwner(t *testing.T) {
	for _, offDevice := range []bool{false, true} {
		for _, name := range []string{"owner", "", "device:owner"} {
			config := DefaultScriptedConfig()
			config.PrincipalName, config.SendsDataOffDevice = name, offDevice
			principal := PrincipalOf(NewScriptedExecutorWithActions(config))
			// 外发的执行器是 Amai 自己的云端引擎，不是下游 Agent；本机的是本机引擎。两者都不是用户本人。
			if principal.SendsDataOffDevice() != offDevice {
				t.Errorf("%q: off device %v", name, principal.SendsDataOffDevice())
			}
			identifier := principal.Identifier()
			wantPrefix := map[bool]string{false: "device:", true: "engine:"}[offDevice]
			if identifier != wantPrefix+name || identifier == "owner" || identifier == "assistant" || strings.HasPrefix(identifier, "external:") {
				t.Errorf("%q: identifier %q", name, identifier)
			}
		}
	}
}

func TestRunHost_EventsCarryNoArgumentOrResultContent(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	events := &list[Event]{}
	host := newTestHost(box.catalog(box.echo()), hostOptions{events: events})
	host.Invoke(ctx, "1", "echo", `{"text":"CANARY-参数内容"}`)
	host.Invoke(ctx, "2", "CANARY-编造的工具名", "{}")
	host.Finish(completed(), "", "摘要")
	// 摘要是内容，只在 finished 事件的 Summary 里；其余事件与运行记录都不含内容。
	var described []string
	for _, event := range events.snapshot() {
		if finished, ok := event.(EventFinished); ok {
			data, err := json.Marshal(finished.Result.Record)
			if err != nil {
				t.Fatal(err)
			}
			described = append(described, string(data), fmt.Sprintf("%+v", finished.Result.Record))
		} else {
			described = append(described, fmt.Sprintf("%+v", event))
		}
	}
	withoutSummary := strings.Join(described, "\n")
	if strings.Contains(withoutSummary, "CANARY") || !strings.Contains(withoutSummary, "<unknown>") {
		t.Errorf("events: %s", withoutSummary)
	}
}

// MARK: AgentBudgets

func TestBudgets_TheDefaultToolCallLimitScalesWithStepsWithoutOverflowing(t *testing.T) {
	if got := NewBudgets(10, 1, time.Second).MaxToolCalls; got != 40 {
		t.Errorf("default %d", got)
	}
	if got := NewBudgets(math.MaxInt, 1, time.Second).MaxToolCalls; got != math.MaxInt {
		t.Errorf("overflow %d", got)
	}
	defaults := NewBudgets(10, 1, time.Second)
	if defaults.ModelCallTimeout != 120*time.Second || defaults.ToolCallTimeout != 30*time.Second ||
		defaults.MaxToolResultCharacters != 12_000 || defaults.MaxConsecutiveInvalidToolCalls != 3 {
		t.Errorf("defaults %+v", defaults)
	}
}

func TestBudgets_RoundTripThroughJSON(t *testing.T) {
	value := testBudgets(budgetOptions{steps: 5, tokens: 9_000, wallClock: 90 * time.Second, toolCalls: 12})
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var decoded Budgets
	if err := json.Unmarshal(data, &decoded); err != nil || decoded != value {
		t.Errorf("decoded %+v (%v)", decoded, err)
	}
}

// MARK: Argument coercion
// 本机模型常把字符串数组写成一个字符串：宿主对"短字符串的数组"放宽，其余照常严格。

func citeTool(t *testing.T) Tool {
	return mustTool(t, "cite", "引用。",
		`{"type":"object","properties":{"evidence":{"type":"array","items":{"type":"string","maxLength":70}},"note":{"type":"array","items":{"type":"string","maxLength":2000}},"title":{"type":"string"}},"required":["evidence"]}`,
		AccessWrite, noopHandler)
}

func TestCoercion_StringsBecomeArraysForShortStringArrays(t *testing.T) {
	tool := citeTool(t)
	cases := []struct {
		input string
		want  []string
	}{
		{`{"evidence":"b:1, b:2"}`, []string{"b:1", "b:2"}},
		{`{"evidence":"[\"b:1\",\"o:x\"]"}`, []string{"b:1", "o:x"}},
		{`{"evidence":"b:1 b:2\nb:3"}`, []string{"b:1", "b:2", "b:3"}},
		{`{"evidence":"b: 1, o: x"}`, []string{"b:1", "o:x"}},
		{`{"evidence":["b:9"]}`, []string{"b:9"}},
	}
	for _, c := range cases {
		arguments, problem := parseArguments(c.input, tool)
		if problem != "" {
			t.Errorf("rejected %s: %s", c.input, problem)
			continue
		}
		if got, ok := arguments.Strings("evidence"); !ok || !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %q", c.input, got)
		}
	}
}

func TestCoercion_OtherMismatchesAreStillRejected(t *testing.T) {
	tool := citeTool(t)
	// 长文本数组、非数组字段、数字：不放宽。
	for _, input := range []string{`{"evidence":["b:1"],"note":"a, b"}`, `{"evidence":["b:1"],"title":["x"]}`, `{"evidence":5}`} {
		if _, problem := parseArguments(input, tool); problem == "" {
			t.Errorf("accepted %s", input)
		}
	}
}

// MARK: Go 侧新增的接口

type recordingSink struct{ entries list[string] }

func (s *recordingSink) RecordWrite(runID string, audit WriteAudit) {
	s.entries.append(fmt.Sprintf("%s#%d %s accepted=%v reason=%s", runID, audit.Sequence, audit.Tool, audit.Accepted, audit.RejectReason))
}

type fixedLedger struct{ summary ReadSummary }

func (l fixedLedger) ReadSummary() ReadSummary { return l.summary }

// 上层注入的审计持久化按调用的先后收到每一条写入审计；读取账本在结束时被读一次，进入运行记录。
func TestRunHost_AuditSinkAndReadLedgerHooks(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	sink := &recordingSink{}
	level := 2
	ledger := fixedLedger{summary: ReadSummary{MaxLevel: &level, IncludesUnclassified: true, Reads: 3}}
	request := testRequest(box.catalog(box.saveNote(), box.echo()), budgetOptions{})
	request.RunID = "RUN-1"
	request.Hooks = RunHooks{AuditSink: sink, ReadLedger: ledger}
	host := NewRunHost(request, NewScriptedExecutorWithActions(DefaultScriptedConfig()), nil)
	host.Invoke(ctx, "1", "save_note", `{"content":"一条"}`)
	host.Invoke(ctx, "2", "echo", `{"text":"读取不进审计"}`)
	host.Invoke(ctx, "3", "save_note", `{"content":"拒绝：改写"}`)
	host.Invoke(ctx, "4", "save_note", `{}`)
	want := []string{
		"RUN-1#1 save_note accepted=true reason=",
		"RUN-1#3 save_note accepted=false reason=user_edited",
		"RUN-1#4 save_note accepted=false reason=invalid_arguments",
	}
	if got := sink.entries.snapshot(); !reflect.DeepEqual(got, want) {
		t.Errorf("sink received %q", got)
	}
	record := host.Finish(completed(), "", "").Record
	if record.Read == nil || !reflect.DeepEqual(*record.Read, ledger.summary) {
		t.Errorf("read summary %+v", record.Read)
	}
	// 没有注入时记录里没有这一项（与 Swift 的运行记录相同）。
	if plain := newTestHost(box.catalog(), hostOptions{}).Finish(completed(), "", "").Record; plain.Read != nil {
		t.Errorf("unexpected read summary %+v", plain.Read)
	}
}

// 诊断事件有上限，超出的只计数；只含结构信息。
func TestRunHost_TraceIsBoundedAndStructural(t *testing.T) {
	box := newToolBox()
	host := newTestHost(box.catalog(box.echo()), hostOptions{budgets: budgetOptions{toolCalls: 10_000, invalid: 10_000}})
	host.Invoke(context.Background(), "1", "echo", `{"text":"CANARY-内容"}`)
	for i := 0; i < maxTraceEvents+5; i++ {
		host.Trace("stream.event", "n")
	}
	if _, kind := host.SinceLastTrace(); kind != "stream.event" {
		t.Errorf("last trace kind %q", kind)
	}
	trace := host.Finish(completed(), "", "").Record.ExecutorTrace
	if len(trace) != maxTraceEvents+1 {
		t.Fatalf("%d trace events", len(trace))
	}
	if trace[0].Kind != "tool.start" || trace[0].Detail != "echo" || trace[1].Kind != "tool.end" || trace[1].Detail != fmt.Sprintf("echo ok 0ms chars=%d", characterCount("[工具 echo · 成功]\n<amai_tool_data>\nCANARY-内容\n</amai_tool_data>")) {
		t.Errorf("tool trace %+v %+v", trace[0], trace[1])
	}
	if last := trace[len(trace)-1]; last.Kind != "trace.dropped" || last.Detail != "7" {
		t.Errorf("last trace event %+v", last)
	}
	for _, event := range trace {
		if strings.Contains(event.Detail, "CANARY") {
			t.Errorf("trace carries content: %+v", event)
		}
	}
}

// 工具转录（Benchmark 用）：只有显式开启时才记录参数与结果正文；返回错误的调用不进转录。
func TestTranscript_RecordsToolCallsOnlyWhenEnabled(t *testing.T) {
	ctx := context.Background()
	box := newToolBox()
	catalog := box.catalog(box.echo(), box.boom(), box.saveNote())
	var transcript Transcript
	observed := transcript.Observe(catalog)
	if observed.Digest() != catalog.Digest() || !reflect.DeepEqual(observed.Names(), catalog.Names()) {
		t.Error("observing must not change the tool definitions")
	}
	host := newTestHost(observed, hostOptions{})
	host.Invoke(ctx, "1", "echo", `{"text":"你好"}`)
	host.Invoke(ctx, "2", "boom", "{}")
	host.Invoke(ctx, "3", "echo", "{}") // 参数不合格：工具没有执行
	host.Invoke(ctx, "4", "save_note", `{"content":"拒绝：改写"}`)
	entries := transcript.Entries()
	if len(entries) != 2 {
		t.Fatalf("%d transcript entries", len(entries))
	}
	if text, _ := entries[0].Arguments.String("text"); entries[0].Tool != "echo" || text != "你好" || entries[0].Output.Parts[0].Text != "你好" {
		t.Errorf("first entry %+v", entries[0].Tool)
	}
	if entries[1].Tool != "save_note" || !entries[1].Output.IsError || entries[1].Output.RejectCode != "user_edited" {
		t.Errorf("second entry %+v", entries[1].Tool)
	}
	// 没有开启时：同样的调用，什么都没有记下。
	plain := newTestHost(catalog, hostOptions{})
	plain.Invoke(ctx, "1", "echo", `{"text":"你好"}`)
	if len(transcript.Entries()) != 2 {
		t.Error("an unobserved catalog reached the transcript")
	}
}
