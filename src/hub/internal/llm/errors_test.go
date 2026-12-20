package llm_test

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

func TestClassifyRetry(t *testing.T) {
	timeout := &net.DNSError{Err: "lookup timed out", IsTimeout: true}
	cases := []struct {
		name string
		err  error
		want llm.Retry
	}{
		{"nil", nil, llm.Retry{}},
		{"network", &llm.CallError{Kind: llm.KindNetwork}, llm.Retry{Retryable: true}},
		{"429 with Retry-After", &llm.CallError{Kind: llm.KindRateLimited, StatusCode: 429, RetryAfter: 7 * time.Second}, llm.Retry{Retryable: true, After: 7 * time.Second}},
		{"5xx", &llm.CallError{Kind: llm.KindServer, StatusCode: 503}, llm.Retry{Retryable: true}},
		{"stream interrupted", &llm.CallError{Kind: llm.KindStreamInterrupted}, llm.Retry{Retryable: true}},
		{"incomplete stream", llm.IncompleteStream{}, llm.Retry{Retryable: true}},
		{"wrapped 429", fmt.Errorf("provider: %w", &llm.CallError{Kind: llm.KindRateLimited, RetryAfter: time.Second}), llm.Retry{Retryable: true, After: time.Second}},
		{"negative Retry-After", &llm.CallError{Kind: llm.KindServer, RetryAfter: -time.Second}, llm.Retry{Retryable: true}},
		{"bad request", &llm.CallError{Kind: llm.KindBadRequest, StatusCode: 400, RetryAfter: time.Second}, llm.Retry{}},
		{"unauthorized", &llm.CallError{Kind: llm.KindUnauthorized, StatusCode: 401}, llm.Retry{}},
		{"refusal", &llm.CallError{Kind: llm.KindRefusal}, llm.Retry{}},
		{"truncated", &llm.CallError{Kind: llm.KindTruncated}, llm.Retry{}},
		{"usage limit", &llm.CallError{Kind: llm.KindUsageLimit}, llm.Retry{}},
		{"net.Error", &url.Error{Op: "Post", URL: "https://example.invalid", Err: timeout}, llm.Retry{Retryable: true}},
		{"connection closed early", fmt.Errorf("read: %w", io.ErrUnexpectedEOF), llm.Retry{Retryable: true}},
		{"cancelled", context.Canceled, llm.Retry{}},
		{"cancelled inside a network error", &llm.CallError{Kind: llm.KindNetwork, Err: context.Canceled}, llm.Retry{}},
		{"plain error", errors.New("something else"), llm.Retry{}},
	}
	for _, c := range cases {
		if got := llm.ClassifyRetry(c.err); got != c.want {
			t.Errorf("%s: got %+v, want %+v", c.name, got, c.want)
		}
	}
}

func TestErrorForStatus(t *testing.T) {
	now := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	cases := []struct {
		status     int
		retryAfter string
		kind       llm.ErrorKind
		retry      llm.Retry
	}{
		{429, "12", llm.KindRateLimited, llm.Retry{Retryable: true, After: 12 * time.Second}},
		{429, "", llm.KindRateLimited, llm.Retry{Retryable: true}},
		// 408 与 5xx 同样可重试（对齐 Swift 侧 Q2 修复）。
		{408, "3", llm.KindServer, llm.Retry{Retryable: true, After: 3 * time.Second}},
		{500, "", llm.KindServer, llm.Retry{Retryable: true}},
		{503, "Tue, 15 Dec 2026 10:00:30 GMT", llm.KindServer, llm.Retry{Retryable: true, After: 30 * time.Second}},
		{529, "garbage", llm.KindServer, llm.Retry{Retryable: true}},
		{400, "5", llm.KindBadRequest, llm.Retry{}},
		{401, "", llm.KindUnauthorized, llm.Retry{}},
		{403, "", llm.KindUnauthorized, llm.Retry{}},
		{404, "", llm.KindBadRequest, llm.Retry{}},
		{302, "", llm.KindOther, llm.Retry{}},
	}
	for _, c := range cases {
		err := llm.ErrorForStatus(c.status, c.retryAfter, now)
		if err.Kind != c.kind || err.StatusCode != c.status {
			t.Errorf("%d: kind %s", c.status, err.Kind)
		}
		if got := llm.ClassifyRetry(err); got != c.retry {
			t.Errorf("%d: retry %+v, want %+v", c.status, got, c.retry)
		}
	}
}

func TestParseRetryAfter(t *testing.T) {
	now := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	cases := []struct {
		value string
		want  time.Duration
		ok    bool
	}{
		{"0", 0, true}, {"120", 120 * time.Second, true}, {" 3 ", 3 * time.Second, true},
		{"Tue, 15 Dec 2026 10:01:00 GMT", time.Minute, true},
		{"Tue, 15 Dec 2026 09:00:00 GMT", 0, true}, // 已经过去
		{"99999999999999", 365 * 24 * time.Hour, true},
		{"", 0, false}, {"-1", 0, false}, {"1.5", 0, false}, {"soon", 0, false},
	}
	for _, c := range cases {
		got, ok := llm.ParseRetryAfter(c.value, now)
		if got != c.want || ok != c.ok {
			t.Errorf("%q: got %v %v, want %v %v", c.value, got, ok, c.want, c.ok)
		}
	}
}

// 错误的文字只有类别与状态码：底层原因可能带有内容。
func TestCallErrorDoesNotPrintItsCause(t *testing.T) {
	cause := errors.New("CANARY-响应正文里的私人内容")
	err := &llm.CallError{Kind: llm.KindServer, StatusCode: 502, Err: cause}
	if strings.Contains(err.Error(), "CANARY") || err.Error() != "llm: server (status 502)" {
		t.Errorf("Error() = %q", err.Error())
	}
	if !errors.Is(err, cause) {
		t.Error("the cause must stay reachable through errors.Is")
	}
	if got := (&llm.CallError{Kind: llm.KindNetwork}).Error(); got != "llm: network" {
		t.Errorf("Error() = %q", got)
	}
}

// 脚本化的假模型：按脚本给出事件，可以注入延迟与错误，等待响应取消。
func TestScriptedModel(t *testing.T) {
	boom := errors.New("boom")
	model := llmtest.New(func(_ context.Context, call int, _ llm.Request) llmtest.Turn {
		switch call {
		case 0:
			return llmtest.Turn{Delay: 3 * time.Second, Events: llmtest.Say("你好")}
		case 1:
			return llmtest.Turn{Events: []llm.Event{llm.TextDelta{Text: "半截"}}, Err: boom}
		default:
			return llmtest.Turn{Delay: time.Hour, Events: llmtest.Say("太晚了")}
		}
	})
	synctest.Test(t, func(t *testing.T) {
		started := time.Now()
		text, err := llm.Complete(context.Background(), model, request("s", llm.UserMessage("一")))
		if err != nil || text != "你好" || time.Since(started) != 3*time.Second {
			t.Errorf("first call: %q %v after %v", text, err, time.Since(started))
		}

		var events []llm.Event
		var failure error
		for event, err := range model.Stream(context.Background(), request("s", llm.UserMessage("二"))) {
			if err != nil {
				failure = err
				continue
			}
			events = append(events, event)
		}
		if len(events) != 1 || events[0] != (llm.TextDelta{Text: "半截"}) || !errors.Is(failure, boom) {
			t.Errorf("second call: %v %v", events, failure)
		}

		ctx, cancel := context.WithCancel(context.Background())
		go func() {
			time.Sleep(time.Second)
			cancel()
		}()
		started = time.Now()
		_, err = llm.Complete(ctx, model, request("s", llm.UserMessage("三")))
		if !errors.Is(err, context.Canceled) || time.Since(started) != time.Second {
			t.Errorf("third call: %v after %v", err, time.Since(started))
		}
	})
	requests := model.Requests()
	if len(requests) != 3 || requests[1].Messages[0].Text != "二" {
		t.Errorf("recorded %d requests", len(requests))
	}
}

func TestScriptedModelTurnsFallBackToDone(t *testing.T) {
	model := llmtest.New(llmtest.Turns(llmtest.Call("echo", `{"text":"x"}`, "")), llmtest.WithoutImages(), llmtest.OffDevice())
	var first []llm.Event
	for event, err := range model.Stream(context.Background(), llm.Request{}) {
		if err != nil {
			t.Fatal(err)
		}
		first = append(first, event)
	}
	want := llm.ToolCallEvent{Call: llm.ToolCall{ID: "call-echo", Name: "echo", ArgumentsJSON: `{"text":"x"}`}}
	if len(first) != 2 || first[0] != want || first[1] != (llm.Finished{Usage: llmtest.DefaultUsage}) {
		t.Errorf("first turn: %v", first)
	}
	if text, err := llm.Complete(context.Background(), model, llm.Request{}); err != nil || text != "完成" {
		t.Errorf("after the script ran out: %q %v", text, err)
	}
	if model.SupportsImages() || !model.SupportsTools() || !model.SendsDataOffDevice() {
		t.Error("options were not applied")
	}
}

// 内容类型传给日志时只输出占位符。
func TestContentTypesDoNotLogTheirContent(t *testing.T) {
	message := llm.UserMessage("CANARY-消息")
	for _, value := range []fmt.Stringer{
		message.LogValue(), llm.Request{System: "CANARY"}.LogValue(), llm.ToolCall{ArgumentsJSON: "CANARY"}.LogValue(),
	} {
		if strings.Contains(value.String(), "CANARY") {
			t.Errorf("log value leaks content: %s", value)
		}
	}
}
