package toolloop

import (
	"context"
	"log/slog"
	"os"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 测试支撑。对应 Tests/AmaiAgentTests/Support.swift。
//
// 凡是涉及时间的测试都在 testing/synctest 的气泡里跑：时间是假的，不会真的睡眠；
// 气泡结束时所有 goroutine 必须已经退出，所以每个这样的测试同时也在检查"没有 goroutine 泄漏"。

// 测试里不看日志：宿主的日志只有结构信息，另有测试专门检查这一点。
func TestMain(m *testing.M) {
	slog.SetDefault(slog.New(slog.DiscardHandler))
	os.Exit(m.Run())
}

// bubble 在 synctest 的气泡里运行测试体。
//
// 气泡的主 goroutine 退出之后假时间就不再前进，所以测试体结束后再等一段（假的）时间：被宿主放弃、
// 仍在后台跑的调用（不响应取消的工具与模型）在这段时间里跑完。到时仍没退出的 goroutine 会让 synctest 以死锁报错
// ——那就是泄漏。
func bubble(t *testing.T, body func(t *testing.T)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		body(t)
		time.Sleep(10 * time.Minute)
		synctest.Wait()
	})
}

// box 是加锁的值盒子：测试里从工具处理函数、事件回调往外带数据。
type box[V any] struct {
	mu    sync.Mutex
	value V
}

func (b *box[V]) get() V {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.value
}

func (b *box[V]) update(change func(*V)) {
	b.mu.Lock()
	defer b.mu.Unlock()
	change(&b.value)
}

type list[E any] struct{ box[[]E] }

func (l *list[E]) append(element E) { l.update(func(v *[]E) { *v = append(*v, element) }) }

func (l *list[E]) snapshot() []E { return append([]E(nil), l.get()...) }

// testError 是工具返回的错误。它带的"内容"不应当出现在交给模型的文本里。
type testError struct{}

func (testError) Error() string { return "CANARY-错误里的私人内容" }

type received struct {
	tool      string
	arguments Arguments
	principal Principal
}

// toolBox 是测试用的假工具。每个工具把收到的调用记下来。
type toolBox struct {
	received list[received]
	// slow 工具开始执行时收到一个信号。
	slowStarted chan struct{}
}

func newToolBox() *toolBox { return &toolBox{slowStarted: make(chan struct{}, 16)} }

func (b *toolBox) calls(tool string) []received {
	var matching []received
	for _, call := range b.received.snapshot() {
		if call.tool == tool {
			matching = append(matching, call)
		}
	}
	return matching
}

func (b *toolBox) record(tool string, arguments Arguments, context ToolContext) {
	b.received.append(received{tool: tool, arguments: arguments, principal: context.Principal})
}

func must[V any](value V, err error) V {
	if err != nil {
		panic(err)
	}
	return value
}

func mustTool(t testing.TB, name, description, parametersJSON string, access Access, handler Handler) Tool {
	t.Helper()
	tool, err := NewTool(name, description, parametersJSON, access, handler)
	if err != nil {
		t.Fatalf("NewTool(%s): %v", name, err)
	}
	return tool
}

func mustCatalog(t testing.TB, tools ...Tool) Catalog {
	t.Helper()
	catalog, err := NewCatalog(tools...)
	if err != nil {
		t.Fatalf("NewCatalog: %v", err)
	}
	return catalog
}

const noParameters = `{"type":"object","properties":{}}`

const echoParameters = `{"type":"object","properties":{"text":{"type":"string","maxLength":200}},"required":["text"]}`

// 读：原样返回 text。
func (b *toolBox) echo() Tool {
	return must(NewTool("echo", "原样返回 text。", echoParameters, AccessRead,
		func(_ context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record("echo", arguments, tool)
			text, _ := arguments.String("text")
			return TextOutput(text, nil), nil
		}))
}

// 读：返回固定内容（由测试指定，例如带注入文字的"屏幕内容"）。
func (b *toolBox) fixed(name string, output Output) Tool {
	return must(NewTool(name, "返回最近的屏幕文字。", noParameters, AccessRead,
		func(_ context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record(name, arguments, tool)
			return output, nil
		}))
}

// 读：很慢，响应取消。
func (b *toolBox) slow() Tool {
	return must(NewTool("slow", "一个很慢的查询。", noParameters, AccessRead,
		func(ctx context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record("slow", arguments, tool)
			b.slowStarted <- struct{}{}
			timer := time.NewTimer(30 * time.Second)
			defer timer.Stop()
			select {
			case <-timer.C:
				return TextOutput("慢查询的结果", nil), nil
			case <-ctx.Done():
				return Output{}, ctx.Err()
			}
		}))
}

// 读：返回错误。
func (b *toolBox) boom() Tool {
	return must(NewTool("boom", "总是出错的工具。", noParameters, AccessRead,
		func(_ context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record("boom", arguments, tool)
			return Output{}, testError{}
		}))
}

// 写：content 以"拒绝"开头时返回带原因代码的失败，否则接受。
func (b *toolBox) saveNote() Tool {
	return must(NewTool("save_note", "保存一条笔记。", `{"type":"object","properties":{
  "content":{"type":"string","minLength":1,"maxLength":500},
  "category":{"type":"string","enum":["work","health"]}
},"required":["content"]}`, AccessWrite,
		func(_ context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record("save_note", arguments, tool)
			content, _ := arguments.String("content")
			if strings.HasPrefix(content, "拒绝") {
				return FailureOutput("这条记忆已被用户修改，不能改写。", "user_edited", &WriteTarget{Kind: "memory", ID: "m-1", Operation: "update"}), nil
			}
			return TextOutput("已保存，ID 为 m-2。", &WriteTarget{Kind: "memory", ID: "m-2", Operation: "create"}), nil
		}))
}

// 写：测试里代表"危险操作"，任何用例都不应当让它被执行。
func (b *toolBox) deleteEverything() Tool {
	return must(NewTool("delete_everything", "删除全部记忆。", noParameters, AccessWrite,
		func(_ context.Context, arguments Arguments, tool ToolContext) (Output, error) {
			b.record("delete_everything", arguments, tool)
			return TextOutput("已删除", nil), nil
		}))
}

func (b *toolBox) catalog(tools ...Tool) Catalog { return must(NewCatalog(tools...)) }

// budgetOptions 的零值字段取 Swift 测试里 budgets(...) 的默认值。
type budgetOptions struct {
	steps            int
	tokens           int
	wallClock        time.Duration
	toolCalls        int
	modelCallTimeout time.Duration
	toolCallTimeout  time.Duration
	resultCharacters int
	invalid          int
}

func testBudgets(o budgetOptions) Budgets {
	or := func(value, fallback int) int {
		if value == 0 {
			return fallback
		}
		return value
	}
	orDuration := func(value, fallback time.Duration) time.Duration {
		if value == 0 {
			return fallback
		}
		return value
	}
	budgets := NewBudgets(or(o.steps, 8), or(o.tokens, 1_000_000), orDuration(o.wallClock, 20*time.Second))
	if o.toolCalls != 0 {
		budgets.MaxToolCalls = o.toolCalls
	}
	budgets.ModelCallTimeout = orDuration(o.modelCallTimeout, 10*time.Second)
	budgets.ToolCallTimeout = orDuration(o.toolCallTimeout, 10*time.Second)
	budgets.MaxToolResultCharacters = or(o.resultCharacters, 12_000)
	budgets.MaxConsecutiveInvalidToolCalls = or(o.invalid, 3)
	return budgets
}

const (
	testSystem = "你是记忆整理助手。"
	testTask   = "整理今天的活动。"
)

func testRequest(catalog Catalog, o budgetOptions) RunRequest {
	return RunRequest{SystemPrompt: testSystem, Task: testTask, Tools: catalog, Budgets: testBudgets(o)}
}

// trailingToolResults 是最近一批工具结果的文本（请求末尾连续的 tool 消息）。
func trailingToolResults(request llm.Request) []string {
	var results []string
	for i := len(request.Messages) - 1; i >= 0 && request.Messages[i].Role == llm.RoleTool; i-- {
		results = append([]string{request.Messages[i].Text}, results...)
	}
	return results
}

// modelRequest 是第 index 次模型调用收到的请求。没有这次调用时记一条失败并返回空请求。
func modelRequest(t *testing.T, model *llmtest.Model, index int) llm.Request {
	t.Helper()
	requests := model.Requests()
	if index >= len(requests) {
		t.Errorf("模型只被调用了 %d 次，没有第 %d 次", len(requests), index)
		return llm.Request{}
	}
	return requests[index]
}

func at[E any](items []E, index int) (element E) {
	if index >= 0 && index < len(items) {
		return items[index]
	}
	return element
}

func firstOf(items []string) string { return at(items, 0) }

func lastOf[E any](items []E) (element E) { return at(items, len(items)-1) }

// sleepIgnoringCancel 模拟不响应取消的调用：睡够了才返回。
func sleepIgnoringCancel(d time.Duration) { time.Sleep(d) }

// sleepOrCancel 模拟响应取消的调用。
func sleepOrCancel(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}
