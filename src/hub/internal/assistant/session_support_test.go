//go:build amai_testcontrol

package assistant

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// MARK: 会话

// say 是脚本化模型的一轮文字回复。
func say(texts ...string) llmtest.Turn {
	var events []llm.Event
	for _, text := range texts {
		events = append(events, llm.TextDelta{Text: text})
	}
	return llmtest.Turn{Events: append(events, llm.Finished{})}
}

// scripted 依次给出 turns；用完之后回答 "ok"。对应 ScriptedModel。
func scripted(turns ...llmtest.Turn) llmtest.Respond {
	var mu sync.Mutex
	return func(_ context.Context, call int, _ llm.Request) llmtest.Turn {
		mu.Lock()
		defer mu.Unlock()
		if call < len(turns) {
			return turns[call]
		}
		return say("ok")
	}
}

// testBuilder：中文、UTC。对应 AssistantTests 的 builder。
func testBuilder() ContextBuilder { return NewContextBuilder("Chinese", time.UTC) }

func testConfig(mutate ...func(*Config)) *Config {
	config := DefaultConfig()
	config.Now = func() time.Time { return testClock }
	for _, m := range mutate {
		m(&config)
	}
	return &config
}

func newTestService(model llm.Model, source RecallSource, options ...func(*Options)) *Service {
	o := Options{Config: testConfig(), Logger: quiet()}
	for _, m := range options {
		m(&o)
	}
	service := NewService(model, source, testBuilder(), o)
	return service
}

// askResult 是一轮的全部事件与结束时的错误。
type askResult struct {
	events []Event
	err    error
}

func ask(service *Service, request AskRequest) askResult {
	var result askResult
	for event, err := range service.Ask(bg, request) {
		if err != nil {
			result.err = err
			break
		}
		result.events = append(result.events, event)
	}
	return result
}

func (r askResult) context(t *testing.T) TurnContextSummary {
	t.Helper()
	if len(r.events) == 0 {
		t.Fatalf("no events (error %v)", r.err)
	}
	event, ok := r.events[0].(ContextEvent)
	if !ok {
		t.Fatalf("first event is %T", r.events[0])
	}
	return event.Summary
}

func (r askResult) finished(t *testing.T) FinishedEvent {
	t.Helper()
	if len(r.events) == 0 {
		t.Fatalf("no events (error %v)", r.err)
	}
	event, ok := r.events[len(r.events)-1].(FinishedEvent)
	if !ok {
		t.Fatalf("last event is %T (error %v)", r.events[len(r.events)-1], r.err)
	}
	return event
}

func (r askResult) texts() []string {
	var out []string
	for _, event := range r.events {
		if text, ok := event.(TextEvent); ok {
			out = append(out, text.Text)
		}
	}
	return out
}

func lastUserText(t *testing.T, request llm.Request) string {
	t.Helper()
	if len(request.Messages) == 0 {
		t.Fatal("request has no messages")
	}
	return request.Messages[len(request.Messages)-1].Text
}

func roles(messages []llm.Message) []llm.Role {
	out := make([]llm.Role, len(messages))
	for i, m := range messages {
		out[i] = m.Role
	}
	return out
}

func containsSourceT(list []MemorySource, want MemorySource) bool { return containsSource(list, want) }

func ptr[T any](v T) *T { return &v }

// fakeLive 是 Node 交来的屏幕上下文的替身：对应 AssistantTests 的 FakeLive（焦点、屏幕文字、最近状态、被拦下）。
type fakeLive struct {
	focus   Focus
	text    string
	states  []RecentState
	blocked string
}

func newFakeLive() *fakeLive {
	return &fakeLive{
		focus: Focus{AppName: "Xcode", BundleID: "com.apple.dt.Xcode", WindowTitle: "AgentSession.swift", SelectedText: "let x = 1"},
		text:  "func runTurn\nlet checkpoint\nthrow error",
	}
}

// screen 是 Node 这一刻读到的屏幕上下文：被拦下时焦点为空（不含应用名）、只给原因。
func (l *fakeLive) screen() *ScreenContext {
	if l.blocked != "" {
		return &ScreenContext{BlockedReason: l.blocked}
	}
	text := l.text
	return &ScreenContext{Focus: l.focus, ScreenText: &text, Recent: append([]RecentState(nil), l.states...)}
}

var errFake = errors.New("fake model failure")
