package toolloop

import (
	"context"
	"errors"
	"fmt"
	"io"
	"iter"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// Go 侧新增的测试：模型调用的重试（docs/host-client-architecture.md §12.2 的 Q2）、取消的传播、并发安全。
// 这些用例全部使用**默认**的重试判定（不注入），让假模型在流式路径上给出各类错误。

func defaultExecutor(model llm.Model, change func(*NativeLoopConfig)) *NativeLoopExecutor {
	config := DefaultNativeLoopConfig()
	if change != nil {
		change(&config)
	}
	return NewNativeLoopExecutor(model, "", config)
}

// 默认判定认 llm 的瞬时失败分类：网络错误、429、5xx、流中断都重试；其余不重试。
func TestRetry_TheDefaultClassificationRetriesTransientFailures(t *testing.T) {
	cases := []struct {
		name      string
		err       error
		retried   bool
		errorType string
	}{
		{"network", &llm.CallError{Kind: llm.KindNetwork}, true, "CallError"},
		{"429", llm.ErrorForStatus(429, "", time.Time{}), true, "CallError"},
		{"500", llm.ErrorForStatus(500, "", time.Time{}), true, "CallError"},
		{"529", llm.ErrorForStatus(529, "", time.Time{}), true, "CallError"},
		{"stream interrupted", &llm.CallError{Kind: llm.KindStreamInterrupted}, true, "CallError"},
		{"connection closed early", fmt.Errorf("read body: %w", io.ErrUnexpectedEOF), true, "wrapError"},
		{"400", llm.ErrorForStatus(400, "", time.Time{}), false, "CallError"},
		{"401", llm.ErrorForStatus(401, "", time.Time{}), false, "CallError"},
		{"refusal", &llm.CallError{Kind: llm.KindRefusal}, false, "CallError"},
		{"truncated", &llm.CallError{Kind: llm.KindTruncated}, false, "CallError"},
		{"other", errors.New("CANARY-something else"), false, "errorString"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			bubble(t, func(t *testing.T) {
				box := newToolBox()
				model := llmtest.New(func(_ context.Context, index int, _ llm.Request) llmtest.Turn {
					if index == 0 {
						return llmtest.Turn{Err: c.err}
					}
					return llmtest.Turn{Events: llmtest.Say("完成")}
				})
				result := defaultExecutor(model, nil).Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{}), nil)
				if c.retried {
					if result.Status() != StatusCompleted || result.Record.ModelRetries != 1 || len(model.Requests()) != 2 {
						t.Errorf("status %s retries %d requests %d", result.Status(), result.Record.ModelRetries, len(model.Requests()))
					}
					return
				}
				if result.Status() != StatusFailed || result.Record.Failure != FailureModelError || result.Record.ModelRetries != 0 || len(model.Requests()) != 1 {
					t.Errorf("status %s failure %s retries %d requests %d", result.Status(), result.Record.Failure, result.Record.ModelRetries, len(model.Requests()))
				}
				// 运行记录里只有错误的类型名。
				if result.Record.ErrorType != c.errorType {
					t.Errorf("error type %q", result.Record.ErrorType)
				}
			})
		})
	}
}

// 重试用尽：失败，记下重试次数与错误的类型名。
func TestRetry_TransientFailuresAreRetriedAtMostMaxModelRetriesTimes(t *testing.T) {
	bubble(t, func(t *testing.T) {
		box := newToolBox()
		model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
			return llmtest.Turn{Err: llm.ErrorForStatus(503, "", time.Time{})}
		})
		started := time.Now()
		result := defaultExecutor(model, nil).Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{}), nil)
		if result.Status() != StatusFailed || result.Record.Failure != FailureModelError || result.Record.ErrorType != "CallError" {
			t.Errorf("status %s failure %s error type %q", result.Status(), result.Record.Failure, result.Record.ErrorType)
		}
		if len(model.Requests()) != 3 || result.Record.ModelRetries != 2 {
			t.Errorf("requests %d retries %d", len(model.Requests()), result.Record.ModelRetries)
		}
		// 默认的退避：1 秒，再翻倍。
		if elapsed := time.Since(started); elapsed != 3*time.Second {
			t.Errorf("waited %v", elapsed)
		}
	})
}

// 模型流式输出了部分文字与工具调用之后中断：整轮重放，工具只执行一次。
//
// 一轮模型调用在成功返回之前不执行任何工具，所以中断的那次调用里流出来的工具调用被丢弃，
// 只有重试成功的那一轮里的调用被执行。
func TestRetry_AToolCallStreamedBeforeAnInterruptionRunsExactlyOnce(t *testing.T) {
	for _, interruption := range []struct {
		name string
		err  error
	}{
		{"connection dropped", &llm.CallError{Kind: llm.KindStreamInterrupted}},
		{"stream closed without finishing", nil},
	} {
		t.Run(interruption.name, func(t *testing.T) {
			bubble(t, func(t *testing.T) {
				box := newToolBox()
				write := llm.ToolCallEvent{Call: llm.ToolCall{ID: "toolu_1", Name: "save_note", ArgumentsJSON: `{"content":"只应当写入一次"}`}}
				model := llmtest.New(func(_ context.Context, index int, _ llm.Request) llmtest.Turn {
					switch index {
					case 0:
						// 文字、一个完整的工具调用都已经流出来，然后连接断了。
						return llmtest.Turn{
							Events: []llm.Event{
								llm.UsageUpdate{Usage: llm.Usage{InputTokens: 100, CachedInputTokens: 40}},
								llm.TextDelta{Text: "我来保存。"}, write,
								llm.UsageUpdate{Usage: llm.Usage{InputTokens: 100, OutputTokens: 20, CachedInputTokens: 40}},
							},
							Err: interruption.err,
						}
					case 1:
						return llmtest.Turn{Events: []llm.Event{
							llm.TextDelta{Text: "我来保存。"}, write,
							llm.Finished{Usage: llm.Usage{InputTokens: 100, OutputTokens: 30, CachedInputTokens: 90}},
						}}
					default:
						return llmtest.Turn{Events: llmtest.Say("完成", llm.Usage{InputTokens: 200, OutputTokens: 5})}
					}
				})
				result := defaultExecutor(model, nil).Run(context.Background(), testRequest(box.catalog(box.saveNote()), budgetOptions{}), nil)

				if result.Status() != StatusCompleted || result.Summary != "完成" {
					t.Errorf("status %s summary %q", result.Status(), result.Summary)
				}
				// 工具只执行了一次，审计里也只有一条。
				if len(box.calls("save_note")) != 1 || result.Record.WritesAccepted != 1 || len(result.Record.Writes) != 1 || result.Record.ToolCalls != 1 {
					t.Errorf("save_note ran %d times; writes %+v", len(box.calls("save_note")), result.Record.Writes)
				}
				requests := model.Requests()
				if len(requests) != 3 || !requests[0].Equal(requests[1]) {
					t.Fatalf("%d requests, or the retry changed the request", len(requests))
				}
				// 第三次请求的历史里只有成功那一轮的 assistant 消息与一条工具结果：中断的半截输出没有进入上下文。
				history := requests[2].Messages
				if len(history) != 3 || history[1].Role != llm.RoleAssistant || len(history[1].ToolCalls) != 1 || history[2].ToolCallID != "toolu_1" {
					t.Errorf("history %+v", history)
				}
				// 重试次数进入记录；用量包含被重试的那次调用已经报告的消耗。
				if result.Record.ModelRetries != 1 || result.Steps() != 2 {
					t.Errorf("retries %d steps %d", result.Record.ModelRetries, result.Steps())
				}
				if result.Usage() != (Usage{InputTokens: 400, OutputTokens: 55, CachedInputTokens: 130}) {
					t.Errorf("usage %+v", result.Usage())
				}
				first := result.Record.StepTrace[0]
				if first.InputTokens != 200 || first.OutputTokens != 50 || first.CachedInputTokens != 130 || len(first.ToolCalls) != 1 {
					t.Errorf("first step %+v", first)
				}
			})
		})
	}
}

// 遵守服务端建议的等待时间，有上限；建议比退避短时按退避等。
func TestRetry_TheSuggestedWaitIsHonouredUpToACap(t *testing.T) {
	cases := []struct {
		name       string
		retryAfter string
		want       time.Duration
	}{
		{"longer than the backoff", "7", 7 * time.Second},
		{"shorter than the backoff", "0", time.Second},
		{"no suggestion", "", time.Second},
		{"beyond the cap", "600", 60 * time.Second},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			bubble(t, func(t *testing.T) {
				box := newToolBox()
				var retriedAt time.Time
				model := llmtest.New(func(_ context.Context, index int, _ llm.Request) llmtest.Turn {
					if index == 0 {
						return llmtest.Turn{Err: llm.ErrorForStatus(429, c.retryAfter, time.Now())}
					}
					retriedAt = time.Now()
					return llmtest.Turn{Events: llmtest.Say("完成")}
				})
				started := time.Now()
				request := testRequest(box.catalog(box.echo()), budgetOptions{wallClock: 10 * time.Minute})
				result := defaultExecutor(model, nil).Run(context.Background(), request, nil)
				if result.Status() != StatusCompleted {
					t.Errorf("status %s", result.Status())
				}
				if waited := retriedAt.Sub(started); waited != c.want {
					t.Errorf("waited %v, want %v", waited, c.want)
				}
			})
		})
	}
}

// 等待不会超过剩余的墙钟时间：时间用完就以 timeout 结束，不再调用模型。
func TestRetry_TheWaitIsBoundedByTheRemainingWallClock(t *testing.T) {
	bubble(t, func(t *testing.T) {
		box := newToolBox()
		model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
			return llmtest.Turn{Err: llm.ErrorForStatus(429, "30", time.Now())}
		})
		started := time.Now()
		result := defaultExecutor(model, nil).Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{wallClock: 5 * time.Second}), nil)
		if result.Status() != StatusTimeout || len(model.Requests()) != 1 || time.Since(started) != 5*time.Second {
			t.Errorf("status %s requests %d after %v", result.Status(), len(model.Requests()), time.Since(started))
		}
	})
}

// 重试前的等待响应取消：取消后立刻结束，不再调用模型。
func TestRetry_TheWaitRespondsToCancellation(t *testing.T) {
	bubble(t, func(t *testing.T) {
		box := newToolBox()
		failed := make(chan struct{}, 1)
		model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
			failed <- struct{}{}
			return llmtest.Turn{Err: llm.ErrorForStatus(429, "30", time.Now())}
		})
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan Result, 1)
		go func() {
			done <- defaultExecutor(model, nil).Run(ctx, testRequest(box.catalog(box.saveNote()), budgetOptions{wallClock: 10 * time.Minute}), nil)
		}()
		<-failed
		time.Sleep(time.Second) // 这时执行器正在等 30 秒
		cancelledAt := time.Now()
		cancel()
		result := <-done
		if result.Status() != StatusCancelled || time.Since(cancelledAt) != 0 {
			t.Errorf("status %s, %v after the cancellation", result.Status(), time.Since(cancelledAt))
		}
		if len(model.Requests()) != 1 || result.Record.ModelRetries != 1 {
			t.Errorf("requests %d retries %d", len(model.Requests()), result.Record.ModelRetries)
		}
	})
}

// 被重试的调用报告过的用量计入预算：重试把预算用完时，运行以 budget 结束。
func TestRetry_UsageOfFailedAttemptsCountsAgainstTheBudget(t *testing.T) {
	bubble(t, func(t *testing.T) {
		box := newToolBox()
		model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn {
			return llmtest.Turn{
				Events: []llm.Event{llm.UsageUpdate{Usage: llm.Usage{InputTokens: 600}}},
				Err:    llm.ErrorForStatus(500, "", time.Time{}),
			}
		})
		result := defaultExecutor(model, func(c *NativeLoopConfig) { c.MaxModelRetries = 10 }).
			Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{tokens: 1_000}), nil)
		if result.Status() != StatusBudget || result.Usage().InputTokens != 1_200 || len(model.Requests()) != 2 {
			t.Errorf("status %s usage %+v requests %d", result.Status(), result.Usage(), len(model.Requests()))
		}
	})
}

// 单次调用超时被放弃时，它已经报告的用量同样计入。
func TestRetry_UsageOfATimedOutAttemptIsCounted(t *testing.T) {
	bubble(t, func(t *testing.T) {
		box := newToolBox()
		model := llmtest.New(func(_ context.Context, index int, _ llm.Request) llmtest.Turn {
			if index == 0 {
				return llmtest.Turn{} // 占位：真正的行为在下面的自定义模型里
			}
			return llmtest.Turn{Events: llmtest.Say("完成")}
		})
		slow := &usageThenHang{Model: model}
		config := DefaultNativeLoopConfig()
		config.RetryBackoff = 5 * time.Millisecond
		executor := NewNativeLoopExecutor(slow, "", config)
		result := executor.Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{modelCallTimeout: time.Second}), nil)
		if result.Status() != StatusCompleted || result.Record.ModelRetries != 1 {
			t.Errorf("status %s retries %d", result.Status(), result.Record.ModelRetries)
		}
		if result.Usage() != (Usage{InputTokens: 310, OutputTokens: 5}) {
			t.Errorf("usage %+v", result.Usage())
		}
	})
}

// usageThenHang 的第一次调用报告用量之后卡住（响应取消），之后的调用交给内层的假模型。
type usageThenHang struct {
	*llmtest.Model
	mu    sync.Mutex
	calls int
}

func (m *usageThenHang) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	m.mu.Lock()
	call := m.calls
	m.calls++
	m.mu.Unlock()
	inner := m.Model.Stream(ctx, request)
	if call > 0 {
		return inner
	}
	return func(yield func(llm.Event, error) bool) {
		if !yield(llm.UsageUpdate{Usage: llm.Usage{InputTokens: 300}}, nil) {
			return
		}
		<-ctx.Done()
		yield(nil, ctx.Err())
	}
}

// 取消的传播：取消之后不再调用模型、不再执行工具，Run 立刻返回；气泡结束时没有残留的 goroutine。
func TestCancellation_NoModelCallAndNoToolRunsAfterCancellation(t *testing.T) {
	type phase struct {
		name string
		// 在第几次模型调用里取消（-1：在工具执行期间取消）。
		duringModelCall int
	}
	for _, p := range []phase{{"during a model call", 1}, {"during a tool call", -1}} {
		t.Run(p.name, func(t *testing.T) {
			bubble(t, func(t *testing.T) {
				box := newToolBox()
				inModelCall := make(chan struct{}, 1)
				model := llmtest.New(func(ctx context.Context, index int, _ llm.Request) llmtest.Turn {
					if index == p.duringModelCall {
						inModelCall <- struct{}{}
						<-ctx.Done()
						return llmtest.Turn{Err: ctx.Err()}
					}
					if index == 0 && p.duringModelCall >= 0 {
						return llmtest.Turn{Events: llmtest.Call("echo", `{"text":"第一轮"}`, "")}
					}
					return llmtest.Turn{Events: []llm.Event{
						llm.ToolCallEvent{Call: llm.ToolCall{ID: "a", Name: "slow", ArgumentsJSON: "{}"}},
						llm.ToolCallEvent{Call: llm.ToolCall{ID: "b", Name: "save_note", ArgumentsJSON: `{"content":"不应当被写入"}`}},
						llm.Finished{},
					}}
				})
				ctx, cancel := context.WithCancel(context.Background())
				done := make(chan Result, 1)
				go func() {
					request := testRequest(box.catalog(box.echo(), box.slow(), box.saveNote()), budgetOptions{})
					done <- defaultExecutor(model, nil).Run(ctx, request, nil)
				}()
				if p.duringModelCall >= 0 {
					<-inModelCall
				} else {
					<-box.slowStarted
				}
				requestsBefore := len(model.Requests())
				cancelledAt := time.Now()
				cancel()
				result := <-done

				if result.Status() != StatusCancelled || time.Since(cancelledAt) != 0 {
					t.Errorf("status %s, %v after the cancellation", result.Status(), time.Since(cancelledAt))
				}
				// 再等很久：没有迟到的模型调用，也没有迟到的工具执行。
				time.Sleep(time.Hour)
				if len(model.Requests()) != requestsBefore {
					t.Errorf("the model was called %d more time(s) after the cancellation", len(model.Requests())-requestsBefore)
				}
				if len(box.calls("save_note")) != 0 || len(result.Record.Writes) != 0 {
					t.Errorf("save_note ran after the cancellation")
				}
				if result.Record.ModelRetries != 0 {
					t.Errorf("a cancelled call was retried %d time(s)", result.Record.ModelRetries)
				}
			})
		})
	}
}

// 模型的流 panic：这次调用按模型错误处理，Hub 不崩溃；运行记录里只有类型名。
func TestModelPanicIsContained(t *testing.T) {
	box := newToolBox()
	model := llmtest.New(func(context.Context, int, llm.Request) llmtest.Turn { panic("CANARY-panic 里的内容") })
	result := defaultExecutor(model, nil).Run(context.Background(), testRequest(box.catalog(box.echo()), budgetOptions{}), nil)
	if result.Status() != StatusFailed || result.Record.Failure != FailureModelError || result.Record.ErrorType != "OperationPanic" {
		t.Errorf("status %s failure %s error type %q", result.Status(), result.Record.Failure, result.Record.ErrorType)
	}
}

// 工具的处理函数 panic：模型得到"工具内部出错"，运行继续。
func TestToolPanicIsContained(t *testing.T) {
	tool := mustTool(t, "explode", "", noParameters, AccessRead, func(context.Context, Arguments, ToolContext) (Output, error) {
		panic("CANARY-panic 里的内容")
	})
	host := newTestHost(mustCatalog(t, tool), hostOptions{})
	invocation := host.Invoke(context.Background(), "1", "explode", "{}")
	if invocation.Outcome != OutcomeToolFailure || invocation.Text != "[工具 explode · 失败] 工具内部出错，这次调用没有结果。可以换一种方式再试。" {
		t.Errorf("invocation %s %q", invocation.Outcome, invocation.Text)
	}
}

// 并发安全（配合 -race）：宿主的全部方法可以同时从多个 goroutine 调用。
func TestRunHost_ConcurrentUseIsSafe(t *testing.T) {
	box := newToolBox()
	events := &list[Event]{}
	host := newTestHost(box.catalog(box.echo(), box.saveNote()),
		hostOptions{budgets: budgetOptions{steps: 1_000, toolCalls: 10_000, invalid: 10_000}, events: events})
	ctx := context.Background()
	var group sync.WaitGroup
	for worker := 0; worker < 8; worker++ {
		group.Go(func() {
			for i := 0; i < 50; i++ {
				switch (worker + i) % 6 {
				case 0:
					host.Invoke(ctx, "id", "echo", `{"text":"x"}`)
				case 1:
					host.Invoke(ctx, "id", "save_note", `{"content":"x"}`)
				case 2:
					host.BeginStep(ctx)
					host.RecordUsage(llm.Usage{InputTokens: 1, OutputTokens: 1})
				case 3:
					host.Trace("stream.event", "n")
					host.SinceLastTrace()
					host.ToolSlotState()
				case 4:
					host.Checkpoint(ctx)
					host.RemainingTokens()
					host.RemainingWallClock()
					host.NoteModelRetry()
					host.NoteStalledRound()
				case 5:
					host.Invoke(ctx, "id", "no_such_tool", "{}")
				}
			}
		})
	}
	group.Go(func() {
		time.Sleep(time.Millisecond)
		host.Cancel()
		host.Cancel()
	})
	group.Wait()
	// 取消在下一个检查点生效。8 个协程可能在取消之前就做完了全部调用，这里补上执行器循环在结束前总会经过的那一次检查，
	// 状态因此是确定的（不加时，约一半的运行里没有调用经过检查点，记录成 completed）。
	host.Checkpoint(ctx)
	first := host.Finish(completed(), "", "")
	if second := host.Finish(completed(), "", ""); !reflect.DeepEqual(first, second) {
		t.Error("Finish is not idempotent")
	}
	record := first.Record
	// 计数自洽：每一次提交给宿主的调用都被数到，且只数一次。
	executed := record.ToolStats["echo"].Calls + record.ToolStats["save_note"].Calls
	if record.ToolCalls != executed+record.UnknownToolCalls+record.RefusedToolCalls {
		t.Errorf("tool calls %d != executed %d + unknown %d + refused %d", record.ToolCalls, executed, record.UnknownToolCalls, record.RefusedToolCalls)
	}
	if len(box.calls("echo")) != record.ToolStats["echo"].Calls || len(box.calls("save_note")) != record.ToolStats["save_note"].Calls ||
		record.WritesAccepted > len(box.calls("save_note")) {
		t.Errorf("handlers ran %d/%d times, record says %d/%d",
			len(box.calls("echo")), len(box.calls("save_note")), record.ToolStats["echo"].Calls, record.WritesAccepted)
	}
	if record.Status != StatusCancelled {
		t.Errorf("status %s", record.Status)
	}
}

// 有界调用：值、错误、超时、取消四种结局，以及"先到的生效"。
func TestBoundedCall(t *testing.T) {
	bubble(t, func(t *testing.T) {
		ctx := context.Background()
		value := newBoundedCall(time.Second, func(context.Context) (int, error) { return 7, nil }).outcome(ctx)
		if value.kind != boundedValue || value.value != 7 {
			t.Errorf("value outcome %+v", value)
		}
		boom := errors.New("boom")
		threw := newBoundedCall(time.Second, func(context.Context) (int, error) { return 0, boom }).outcome(ctx)
		if threw.kind != boundedThrew || !errors.Is(threw.err, boom) {
			t.Errorf("threw outcome %+v", threw)
		}

		// 超时：立刻返回，被包住的调用的 ctx 被取消。
		sawCancel := make(chan error, 1)
		started := time.Now()
		slow := newBoundedCall(100*time.Millisecond, func(ctx context.Context) (int, error) {
			<-ctx.Done()
			sawCancel <- ctx.Err()
			return 0, ctx.Err()
		})
		if outcome := slow.outcome(ctx); outcome.kind != boundedTimedOut || time.Since(started) != 100*time.Millisecond {
			t.Errorf("timeout outcome %+v after %v", outcome, time.Since(started))
		}
		if err := <-sawCancel; !errors.Is(err, context.Canceled) {
			t.Errorf("the operation saw %v", err)
		}
		// 超时之后还能取到它自己的结局。
		if settled, ok := slow.settled(time.Second); !ok || settled.kind != boundedThrew {
			t.Errorf("settled %+v %v", settled, ok)
		}

		// 不配合的调用：超时照样返回；等它自己结束的等待也有上限。
		stubborn := newBoundedCall(100*time.Millisecond, func(context.Context) (int, error) {
			time.Sleep(5 * time.Second)
			return 9, nil
		})
		if outcome := stubborn.outcome(ctx); outcome.kind != boundedTimedOut {
			t.Errorf("stubborn outcome %+v", outcome)
		}
		started = time.Now()
		if _, ok := stubborn.settled(time.Second); ok || time.Since(started) != time.Second {
			t.Errorf("settled too early or too late: %v after %v", ok, time.Since(started))
		}
		if settled, ok := stubborn.settled(time.Minute); !ok || settled.kind != boundedValue || settled.value != 9 {
			t.Errorf("late settle %+v %v", settled, ok)
		}

		// 调用方的 ctx 被取消。
		cancellable, cancel := context.WithCancel(ctx)
		go func() {
			time.Sleep(50 * time.Millisecond)
			cancel()
		}()
		started = time.Now()
		blocked := newBoundedCall(time.Minute, func(ctx context.Context) (int, error) {
			<-ctx.Done()
			return 0, ctx.Err()
		})
		if outcome := blocked.outcome(cancellable); outcome.kind != boundedCancelled || time.Since(started) != 50*time.Millisecond {
			t.Errorf("cancelled outcome %+v after %v", outcome, time.Since(started))
		}

		// cancel() 在 outcome() 之前调用：仍然是取消。
		early := newBoundedCall(time.Minute, func(ctx context.Context) (int, error) {
			<-ctx.Done()
			return 0, ctx.Err()
		})
		early.cancel()
		if outcome := early.outcome(ctx); outcome.kind != boundedCancelled {
			t.Errorf("early cancel outcome %+v", outcome)
		}

		// ctx 里的值传给被包住的调用。
		type key struct{}
		carried := newBoundedCall(time.Second, func(ctx context.Context) (any, error) { return ctx.Value(key{}), nil })
		if outcome := carried.outcome(context.WithValue(ctx, key{}, "principal")); outcome.value != "principal" {
			t.Errorf("context value %v", outcome.value)
		}
	})
}
