// Package llmtest 提供脚本化的假模型，只用于测试。对应 Tests/AmaiAgentTests/Support.swift 的 ScriptedChatModel。
package llmtest

import (
	"context"
	"iter"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// Turn 是一次模型调用的脚本：先等 Delay，再依次给出 Events，最后（Err 非 nil 时）以 Err 结束流。
// Events 不以 llm.Finished 结尾、Err 也为 nil 时，得到的是一个"中断的流"。
type Turn struct {
	// 给出第一个事件之前的等待。等待响应 ctx 的取消。
	Delay  time.Duration
	Events []llm.Event
	// 在全部事件之后注入的错误。
	Err error
}

// Respond 决定第 call 次调用（从 0 起）发生什么。它在 Stream 的迭代里同步调用，可以自己阻塞
// （模拟卡住的模型）；想要响应取消就看 ctx。
type Respond func(ctx context.Context, call int, request llm.Request) Turn

// Model 是脚本化的假 llm.Model：按脚本返回事件流，并记下收到的请求。
type Model struct {
	identifier string
	offDevice  bool
	images     bool
	tools      bool
	respond    Respond

	mu       sync.Mutex
	requests []llm.Request
	prepared []llm.Request
	resets   int
}

// Option 配置 Model。
type Option func(*Model)

// WithIdentifier 设置模型标识（默认 "test:scripted-model"）。
func WithIdentifier(identifier string) Option { return func(m *Model) { m.identifier = identifier } }

// OffDevice 让模型自称会把内容发出本机。
func OffDevice() Option { return func(m *Model) { m.offDevice = true } }

// WithoutImages 让模型自称不能接收图像。
func WithoutImages() Option { return func(m *Model) { m.images = false } }

// WithoutTools 让模型自称不支持工具调用。
func WithoutTools() Option { return func(m *Model) { m.tools = false } }

// New 创建一个假模型。默认在本机、支持图像与工具。
func New(respond Respond, options ...Option) *Model {
	m := &Model{identifier: "test:scripted-model", images: true, tools: true, respond: respond}
	for _, option := range options {
		option(m)
	}
	return m
}

// Turns 是固定的回合列表；用完之后以"完成"结束。
func Turns(turns ...[]llm.Event) Respond {
	return func(_ context.Context, call int, _ llm.Request) Turn {
		if call < len(turns) {
			return Turn{Events: turns[call]}
		}
		return Turn{Events: Say("完成")}
	}
}

// DefaultUsage 是 Say 与 Call 默认上报的用量。
var DefaultUsage = llm.Usage{InputTokens: 10, OutputTokens: 5}

// Say 是一轮只有文字的回复。
func Say(text string, usage ...llm.Usage) []llm.Event {
	return []llm.Event{llm.TextDelta{Text: text}, llm.Finished{Usage: usageOrDefault(usage)}}
}

// Call 是一轮只有一个工具调用的回复。id 为空时用 "call-<name>"。
func Call(name, argumentsJSON, id string, usage ...llm.Usage) []llm.Event {
	if id == "" {
		id = "call-" + name
	}
	return []llm.Event{
		llm.ToolCallEvent{Call: llm.ToolCall{ID: id, Name: name, ArgumentsJSON: argumentsJSON}},
		llm.Finished{Usage: usageOrDefault(usage)},
	}
}

func usageOrDefault(usage []llm.Usage) llm.Usage {
	if len(usage) > 0 {
		return usage[0]
	}
	return DefaultUsage
}

func (m *Model) Identifier() string       { return m.identifier }
func (m *Model) SendsDataOffDevice() bool { return m.offDevice }
func (m *Model) SupportsImages() bool     { return m.images }
func (m *Model) SupportsTools() bool      { return m.tools }

// Stream 实现 llm.Model。
func (m *Model) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	m.mu.Lock()
	call := len(m.requests)
	m.requests = append(m.requests, request)
	m.mu.Unlock()
	return func(yield func(llm.Event, error) bool) {
		turn := m.respond(ctx, call, request)
		if turn.Delay > 0 {
			timer := time.NewTimer(turn.Delay)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				yield(nil, ctx.Err())
				return
			}
		}
		for _, event := range turn.Events {
			if !yield(event, nil) {
				return
			}
		}
		if turn.Err != nil {
			yield(nil, turn.Err)
		}
	}
}

// Prepare 实现 llm.Model：只记下请求。
func (m *Model) Prepare(_ context.Context, request llm.Request) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prepared = append(m.prepared, request)
}

// Reset 实现 llm.Model：只计数。
func (m *Model) Reset(context.Context) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.resets++
}

// Requests 返回到目前为止收到的全部请求。
func (m *Model) Requests() []llm.Request {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]llm.Request(nil), m.requests...)
}

// Prepared 返回到目前为止收到的全部预热请求。
func (m *Model) Prepared() []llm.Request {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]llm.Request(nil), m.prepared...)
}

// Resets 返回 Reset 被调用的次数。
func (m *Model) Resets() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.resets
}
