// Package clienttest 是各模型客户端的测试共用的部分：读取 testdata/spec/llm 的参照向量、脚本化的假服务端、
// 与原生循环配合的端到端场景。只用于测试。
package clienttest

import (
	"bufio"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// specDir 找到 Hub 模块里的 testdata/spec/llm（测试的工作目录是包目录，往上找）。
func specDir(t testing.TB) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		candidate := filepath.Join(dir, "testdata", "spec", "llm")
		if info, err := os.Stat(candidate); err == nil && info.IsDir() {
			return candidate
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Fatal("testdata/spec/llm not found above the working directory")
		}
		dir = parent
	}
}

// Vectors 读取 testdata/spec/llm/<name>（每行一个 JSON 对象）。
func Vectors[T any](t testing.TB, name string) []T {
	t.Helper()
	file, err := os.Open(filepath.Join(specDir(t), name))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var cases []T
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 1<<20), 1<<26)
	for scanner.Scan() {
		if len(scanner.Bytes()) == 0 {
			continue
		}
		var value T
		if err := json.Unmarshal(scanner.Bytes(), &value); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		cases = append(cases, value)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	if len(cases) == 0 {
		t.Fatalf("%s is empty", name)
	}
	return cases
}

// RequestJSON 是 ChatRequest 在 testdata/spec/llm/bodies.jsonl 里的 JSON 表示（原由 testdata/spec/llm/gen/main.swift 写出；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。
type RequestJSON struct {
	System string `json:"system"`
	Tools  []struct {
		Name           string `json:"name"`
		Description    string `json:"description"`
		ParametersJSON string `json:"parametersJSON"`
	} `json:"tools"`
	Messages []struct {
		Role          string         `json:"role"`
		Text          string         `json:"text"`
		Images        [][]byte       `json:"images"`
		ToolCalls     []llm.ToolCall `json:"toolCalls"`
		ToolCallID    string         `json:"toolCallId"`
		ToolName      string         `json:"toolName"`
		ProviderState string         `json:"providerState"`
	} `json:"messages"`
	MaxTokens   int     `json:"maxTokens"`
	Temperature float32 `json:"temperature"`
	Ephemeral   bool    `json:"ephemeral"`
}

// Request 转成 llm.Request。
func (r RequestJSON) Request() llm.Request {
	request := llm.Request{System: r.System, MaxTokens: r.MaxTokens, Temperature: r.Temperature, Ephemeral: r.Ephemeral}
	for _, tool := range r.Tools {
		request.Tools = append(request.Tools, llm.ToolSpec{Name: tool.Name, Description: tool.Description, ParametersJSON: tool.ParametersJSON})
	}
	for _, m := range r.Messages {
		message := llm.Message{
			Role: llm.Role(m.Role), Text: m.Text, ToolCalls: m.ToolCalls,
			ToolCallID: m.ToolCallID, ToolName: m.ToolName, ProviderState: m.ProviderState,
		}
		for _, jpeg := range m.Images {
			message.Images = append(message.Images, llm.Image{JPEG: jpeg})
		}
		request.Messages = append(request.Messages, message)
	}
	return request
}

// BodyCase 是 testdata/spec/llm/bodies.jsonl 的一行：一个 ChatRequest 与 Swift 为三家接口各自构造的请求体。
type BodyCase struct {
	Name string `json:"name"`
	In   struct {
		Request   RequestJSON `json:"request"`
		Anthropic struct {
			Model  string `json:"model"`
			Effort string `json:"effort"`
		} `json:"anthropic"`
		OpenAI struct {
			Model           string `json:"model"`
			ReasoningEffort string `json:"reasoningEffort"`
		} `json:"openai"`
		ChatGPT struct {
			Model           string `json:"model"`
			ReasoningEffort string `json:"reasoningEffort"`
		} `json:"chatgpt"`
	} `json:"in"`
	Out map[string]json.RawMessage `json:"out"`
}

// SameJSON 断言两段 JSON 在语义上相等：键的顺序无关，值逐一相等。
func SameJSON(t testing.TB, label string, got, want []byte) {
	t.Helper()
	var g, w any
	if err := json.Unmarshal(got, &g); err != nil {
		t.Errorf("%s: produced invalid JSON: %v", label, err)
		return
	}
	if err := json.Unmarshal(want, &w); err != nil {
		t.Fatalf("%s: invalid reference JSON: %v", label, err)
	}
	if !reflect.DeepEqual(g, w) {
		t.Errorf("%s: request body differs from the Swift reference\n got: %s\nwant: %s", label, got, want)
	}
}

// UsageJSON 是 ChatUsage 的 JSON 表示。
type UsageJSON struct {
	InputTokens       int `json:"inputTokens"`
	OutputTokens      int `json:"outputTokens"`
	CachedInputTokens int `json:"cachedInputTokens"`
}

// Usage 转成 llm.Usage。
func (u UsageJSON) Usage() llm.Usage {
	return llm.Usage{InputTokens: u.InputTokens, OutputTokens: u.OutputTokens, CachedInputTokens: u.CachedInputTokens}
}

// EventJSON 是 ChatEvent 的 JSON 表示：四个字段里恰好有一个。
type EventJSON struct {
	Text          *string       `json:"text,omitempty"`
	ToolCall      *llm.ToolCall `json:"toolCall,omitempty"`
	ProviderState *string       `json:"providerState,omitempty"`
	Finished      *UsageJSON    `json:"finished,omitempty"`
}

// StreamCase 是 testdata/spec/llm/streams.jsonl 的一行：一串 SSE 的 data 内容，与 Swift 的解析器给出的结局。
type StreamCase struct {
	Name     string   `json:"name"`
	Provider string   `json:"provider"`
	In       []string `json:"in"`
	Out      struct {
		Events []EventJSON `json:"events"`
		Error  *struct {
			Category      string     `json:"category"`
			Transient     bool       `json:"transient"`
			ConsumedUsage *UsageJSON `json:"consumedUsage"`
		} `json:"error"`
		Finished bool `json:"finished"`
	} `json:"out"`
}

// Events 把 Swift 的事件转成 llm.Event。
func (c StreamCase) Events() []llm.Event {
	events := make([]llm.Event, 0, len(c.Out.Events))
	for _, event := range c.Out.Events {
		switch {
		case event.Text != nil:
			events = append(events, llm.TextDelta{Text: *event.Text})
		case event.ToolCall != nil:
			events = append(events, llm.ToolCallEvent{Call: *event.ToolCall})
		case event.ProviderState != nil:
			events = append(events, llm.ProviderState{State: *event.ProviderState})
		case event.Finished != nil:
			events = append(events, llm.Finished{Usage: event.Finished.Usage()})
		}
	}
	return events
}

// WithoutUsageUpdates 去掉 llm.UsageUpdate（Swift 的事件流里没有它），并返回最后一次报告的用量。
func WithoutUsageUpdates(events []llm.Event) (rest []llm.Event, last *llm.Usage) {
	for _, event := range events {
		if update, ok := event.(llm.UsageUpdate); ok {
			usage := update.Usage
			last = &usage
			continue
		}
		rest = append(rest, event)
	}
	return rest, last
}

// Category 把 Go 的错误换算成 Swift 的 TransientFailure.failureCategory，供与参照向量比较。
// Swift 没有单独的"流中断"类别：它与连接失败同属 network。
func Category(err error) string {
	var call *llm.CallError
	if !errors.As(err, &call) {
		return "other"
	}
	switch call.Kind {
	case llm.KindStreamInterrupted:
		return "network"
	case llm.KindServer:
		return "server_" + strconv.Itoa(call.StatusCode)
	case llm.KindUsageLimit:
		return "plan_usage_limit"
	default:
		return string(call.Kind)
	}
}

// CheckOutcome 断言一次解析的结局与 Swift 的相同：事件逐个相等（工具调用的参数与 ProviderState 逐字节相等），
// 错误的类别与是否瞬时相同。
func CheckOutcome(t testing.TB, c StreamCase, events []llm.Event, err error) {
	t.Helper()
	got, lastUsage := WithoutUsageUpdates(events)
	want := c.Events()
	if !reflect.DeepEqual(got, want) && !(len(got) == 0 && len(want) == 0) {
		t.Errorf("%s: events differ\n got: %#v\nwant: %#v", c.Name, got, want)
	}
	if c.Out.Error == nil {
		if err != nil {
			t.Errorf("%s: unexpected error %v", c.Name, err)
		}
		return
	}
	if err == nil {
		t.Errorf("%s: expected an error of category %s", c.Name, c.Out.Error.Category)
		return
	}
	if category := Category(err); category != c.Out.Error.Category {
		t.Errorf("%s: error category %s, want %s", c.Name, category, c.Out.Error.Category)
	}
	if retry := llm.ClassifyRetry(err); retry.Retryable != c.Out.Error.Transient {
		t.Errorf("%s: retryable %v, want %v", c.Name, retry.Retryable, c.Out.Error.Transient)
	}
	// Swift 附在错误上的用量，在 Go 侧是失败之前最后一次 UsageUpdate。
	if consumed := c.Out.Error.ConsumedUsage; consumed != nil {
		if lastUsage == nil || *lastUsage != consumed.Usage() {
			t.Errorf("%s: usage reported before the failure %v, want %v", c.Name, lastUsage, consumed.Usage())
		}
	}
}
