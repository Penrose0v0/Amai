package toolloop

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 日志里只有结构信息：用处处带 canary 的数据跑一遍完整的运行（含无效调用、工具出错、模型出错与重试），
// 然后扫描 Debug 级别的全部日志输出。
func TestLogsCarryNoContent(t *testing.T) {
	bubble(t, func(t *testing.T) {
		var logs bytes.Buffer
		box := newToolBox()
		model := llmtest.New(func(_ context.Context, index int, _ llm.Request) llmtest.Turn {
			switch index {
			case 0:
				return llmtest.Turn{
					Events: []llm.Event{llm.TextDelta{Text: "CANARY-半截输出"}},
					Err:    &llm.CallError{Kind: llm.KindServer, StatusCode: 500, Err: testError{}},
				}
			case 1:
				return llmtest.Turn{Events: []llm.Event{
					llm.TextDelta{Text: "CANARY-模型输出"},
					llm.ToolCallEvent{Call: llm.ToolCall{ID: "CANARY-id", Name: "echo", ArgumentsJSON: `{"text":"CANARY-参数"}`}},
					llm.ToolCallEvent{Call: llm.ToolCall{ID: "2", Name: "CANARY-编造的工具名", ArgumentsJSON: `{"CANARY-键":1}`}},
					llm.ToolCallEvent{Call: llm.ToolCall{ID: "3", Name: "echo", ArgumentsJSON: `{"CANARY-未知字段":"CANARY-值"}`}},
					llm.ToolCallEvent{Call: llm.ToolCall{ID: "4", Name: "boom", ArgumentsJSON: "{}"}},
					llm.ToolCallEvent{Call: llm.ToolCall{ID: "5", Name: "save_note", ArgumentsJSON: `{"content":"拒绝：CANARY-写入"}`}},
					llm.Finished{Usage: llm.Usage{InputTokens: 10, OutputTokens: 5}},
				}}
			default:
				return llmtest.Turn{Err: testError{}}
			}
		})
		request := testRequest(box.catalog(box.echo(), box.boom(), box.saveNote()), budgetOptions{invalid: 10})
		request.SystemPrompt, request.Task = "CANARY-系统提示", "CANARY-任务"
		request.Hooks.Logger = slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
		config := DefaultNativeLoopConfig()
		config.RetryBackoff = time.Millisecond
		result := NewNativeLoopExecutor(model, "", config).Run(context.Background(), request, nil)

		if result.Status() != StatusFailed || result.Record.ErrorType != "testError" || result.Record.ModelRetries != 1 {
			t.Errorf("status %s error type %q retries %d", result.Status(), result.Record.ErrorType, result.Record.ModelRetries)
		}
		if len(box.calls("echo")) != 1 || len(box.calls("boom")) != 1 || len(box.calls("save_note")) != 1 {
			t.Errorf("the tools did not all run: %d %d %d", len(box.calls("echo")), len(box.calls("boom")), len(box.calls("save_note")))
		}
		output := logs.String()
		if strings.Contains(output, "CANARY") {
			t.Errorf("the logs contain content:\n%s", output)
		}
		for _, expected := range []string{
			"agent run started", "agent run finished", "status=failed", "kind=tool.end", "tool=boom", "outcome=tool_failure", "tool=<unknown>",
		} {
			if !strings.Contains(output, expected) {
				t.Errorf("the logs do not contain %q:\n%s", expected, output)
			}
		}
		// 运行记录同样不含内容。
		data, err := json.Marshal(result.Record)
		if err != nil || strings.Contains(string(data), "CANARY") {
			t.Errorf("the record contains content (%v): %s", err, data)
		}
		// 内容类型传给日志时只输出占位符。
		invocation := Invocation{Text: "CANARY"}
		for _, value := range []slog.Value{
			String("CANARY").LogValue(), NewArguments(map[string]Value{"k": String("CANARY")}).LogValue(),
			TextOutput("CANARY", nil).LogValue(), invocation.LogValue(), TranscriptEntry{Tool: "CANARY"}.LogValue(),
		} {
			if strings.Contains(value.String(), "CANARY") {
				t.Errorf("a content type logs its content: %s", value)
			}
		}
	})
}
