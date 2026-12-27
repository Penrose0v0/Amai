//go:build amai_testcontrol

package assistant

import (
	"context"
	"errors"
	"net"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// MARK: Tests/AmaiAssistantTests/AssistantPrivacyTests.swift

const privacyKey = "sk-ant-api03-abcdefghijklmnopqrstuv"

// privacyContext 对应 AssistantPrivacyTests.context：Terminal 在前台。
func privacyContext(selection, title, recentTitle string) LiveContext {
	time0 := time.Unix(1_792_378_800, 0).UTC()
	context := LiveContext{Time: time0, Focus: &Focus{AppName: "Terminal", BundleID: "com.apple.Terminal", SelectedText: selection, WindowTitle: title}}
	if recentTitle != "" {
		context.Recent = []RecentState{{FirstSeen: time0, LastSeen: time0, AppName: "Safari", WindowTitle: recentTitle, Text: "page text"}}
	}
	return context
}

func TestPrivacyOrdinaryContextPassesThrough(t *testing.T) {
	block := testBuilder().ContextBlock(privacyContext("func captureFrame()", "ScreenFrameSource.swift — Amai", ""))
	if !strings.Contains(block, "func captureFrame()") || !strings.Contains(block, "ScreenFrameSource.swift — Amai") {
		t.Fatalf("block: %s", block)
	}
}

func TestPrivacySelectionRedacted(t *testing.T) {
	block := testBuilder().ContextBlock(privacyContext("export ANTHROPIC_API_KEY="+privacyKey, "", ""))
	if strings.Contains(block, privacyKey) {
		t.Fatalf("block: %s", block)
	}
}

func TestPrivacyTitlesRedacted(t *testing.T) {
	title := "dashboard?token=" + privacyKey + " — Safari"
	block := testBuilder().ContextBlock(privacyContext("", title, title))
	if strings.Contains(block, privacyKey) {
		t.Fatalf("block: %s", block)
	}
}

// egressContext 对应 AssistantEgressTests.context。
func egressContext(app, bundle, screen string) LiveContext {
	return LiveContext{Time: time.Unix(1_792_378_800, 0).UTC(), Focus: &Focus{AppName: app, BundleID: bundle}, ScreenText: screen}
}

func TestEgressScreenLinesMarkedL4NeverReachTheModel(t *testing.T) {
	block := testBuilder().ContextBlock(egressContext("Notes", "com.apple.Notes", "周五的会议改到三点\n密码：hunter2\n记得带电脑"))
	if !strings.Contains(block, "周五的会议改到三点") || !strings.Contains(block, "记得带电脑") {
		t.Fatalf("block: %s", block)
	}
	if strings.Contains(block, "hunter2") || !strings.Contains(block, llm.WithheldLine) {
		t.Fatalf("block: %s", block)
	}
}

func TestEgressNothingFromAPasswordManager(t *testing.T) {
	live := egressContext("1Password", "com.1password.1password", "GitHub\nalice@example.com")
	live.Focus.WindowTitle = "Personal vault"
	block := testBuilder().ContextBlock(live)
	for _, leaked := range []string{"GitHub", "alice@example.com", "Personal vault"} {
		if strings.Contains(block, leaked) {
			t.Errorf("%q leaked: %s", leaked, block)
		}
	}
	// "此刻在用密码管理器"这一事实本身不是 L4。
	if !strings.Contains(block, "1Password") {
		t.Fatalf("block: %s", block)
	}
}

func TestEgressMemoryIsAlwaysScreened(t *testing.T) {
	for _, screensUserInput := range []bool{true, false} {
		builder := testBuilder()
		builder.ScreensUserInput = screensUserInput
		message := builder.UserMessage("<context></context>", "- 正在准备学会发表\n- 银行卡验证码 482913", "", "我最近在忙什么？")
		if !strings.Contains(message, "正在准备学会发表") || strings.Contains(message, "482913") {
			t.Fatalf("screensUserInput=%v: %s", screensUserInput, message)
		}
	}
}

func TestEgressUserInputSetting(t *testing.T) {
	question := "帮我看看这个配置\napi_key = abc123\n为什么连不上"
	checked := testBuilder().UserMessage("<context></context>", "", "", question+" "+privacyKey)
	if strings.Contains(checked, "abc123") || strings.Contains(checked, privacyKey) {
		t.Fatalf("checked: %s", checked)
	}
	if !strings.Contains(checked, "帮我看看这个配置") || !strings.Contains(checked, "为什么连不上") {
		t.Fatalf("checked: %s", checked)
	}
	raw := testBuilder()
	raw.ScreensUserInput = false
	message := raw.UserMessage("<context></context>", "", "", question+" "+privacyKey)
	if !strings.Contains(message, "api_key = abc123") || !strings.Contains(message, privacyKey) {
		t.Fatalf("raw: %s", message)
	}
}

func TestEgressOrdinaryQuestionIsNotBlocked(t *testing.T) {
	message := testBuilder().UserMessage("<context></context>", "", "", "How should I store passwords safely?")
	if !strings.Contains(message, "How should I store passwords safely?") || strings.Contains(message, llm.WithheldLine) {
		t.Fatalf("message: %s", message)
	}
	// 单数的 password 会被拦下：这是关键词规则的已知误伤，用户可以在设置里关掉对输入的检查。
	singular := testBuilder().UserMessage("<context></context>", "", "", "What makes a password strong?")
	if !strings.Contains(singular, llm.WithheldLine) {
		t.Fatalf("singular: %s", singular)
	}
}

// 外发闸门装在模型出口上（llm.NewGatedModel）：会离开本机的模型收到的 system 经过凭据替换；
// 消息的文字已由 ContextBuilder 逐段处理，出口不再整段替换——用户关掉"检查我的输入"时，输入原样发出。
func TestEgressGateOnTheModel(t *testing.T) {
	model := llmtest.New(scripted(say("好")), llmtest.OffDevice())
	builder := testBuilder()
	builder.ScreensUserInput = false
	builder.Language = "Chinese " + privacyKey // 只是让 system 里出现一段凭据
	service := NewService(model, nil, builder, Options{Config: testConfig(), Logger: quiet()})
	ask(service, AskRequest{SessionID: "s", Question: "api_key = " + privacyKey, SkipScreenContext: true})
	request := model.Requests()[0]
	if strings.Contains(request.System, privacyKey) {
		t.Fatal("system sent off device with a credential")
	}
	if !strings.Contains(lastUserText(t, request), privacyKey) {
		t.Fatal("the user's own input was rewritten although the setting is off")
	}
}

// MARK: Tests/AmaiAssistantTests/AssistantRetryTests.swift

// overloaded 是瞬时失败的替身（Retry-After 可选）。
type overloaded struct{ retryAfter time.Duration }

func (overloaded) Error() string                      { return "overloaded" }
func (o overloaded) Transient() (bool, time.Duration) { return true, o.retryAfter }
func (unauthorized) Error() string                    { return "unauthorized" }
func (unauthorized) Transient() (bool, time.Duration) { return false, 0 }
func attempt(err error, texts ...string) llmtest.Turn {
	return llmtest.Turn{Events: textEvents(texts), Err: err}
}
func ok(texts ...string) llmtest.Turn { return say(texts...) }
func flaky(turns ...llmtest.Turn) *llmtest.Model {
	return llmtest.New(scriptedOr(say("好"), turns...), llmtest.OffDevice())
}
func textEvents(texts []string) []llm.Event { return say(texts...).Events[:len(texts)] }
func (s *sleeps) values() []time.Duration {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.recorded)
}
func (s *sleeps) record(_ context.Context, d time.Duration) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.recorded = append(s.recorded, d)
	return nil
}

type unauthorized struct{}

type sleeps struct {
	mu       sync.Mutex
	recorded []time.Duration
}

// scriptedOr 依次给出 turns；用完之后给 fallback。
func scriptedOr(fallback llmtest.Turn, turns ...llmtest.Turn) llmtest.Respond {
	return func(_ context.Context, call int, _ llm.Request) llmtest.Turn {
		if call < len(turns) {
			return turns[call]
		}
		return fallback
	}
}

// retryService 不真的等：只记下要等多久。对应 makeSession。
func retryService(model llm.Model, recorded *sleeps) *Service {
	return newTestService(model, nil, func(o *Options) { o.Config.Sleep = recorded.record })
}

func run(service *Service, text string) askResult {
	return ask(service, AskRequest{SessionID: "s", Question: text, SkipScreenContext: true})
}

func TestRetryBeforeFirstText(t *testing.T) {
	model := flaky(attempt(overloaded{}), ok("你", "好"))
	recorded := &sleeps{}
	service := retryService(model, recorded)
	result := run(service, "在吗")
	if result.err != nil || !slices.Equal(result.texts(), []string{"你", "好"}) || result.finished(t).Text != "你好" {
		t.Fatalf("result: %+v", result)
	}
	// 重发的是同一份请求；等了默认的 1 秒。
	requests := model.Requests()
	if len(requests) != 2 || !requests[0].Equal(requests[1]) {
		t.Fatalf("requests: %d", len(requests))
	}
	if !slices.Equal(recorded.values(), []time.Duration{time.Second}) || service.LastTimings("s").ModelRetries != 1 {
		t.Fatalf("sleeps %v, retries %d", recorded.values(), service.LastTimings("s").ModelRetries)
	}
	transcript := service.Transcript("s")
	if len(transcript) != 2 || !transcript[1].Equal(llm.AssistantMessage("你好")) {
		t.Fatalf("transcript: %+v", transcript)
	}
}

func TestRetryOnlyOnce(t *testing.T) {
	model := flaky(attempt(overloaded{}), attempt(overloaded{}), ok("不应到这里"))
	recorded := &sleeps{}
	service := retryService(model, recorded)
	result := run(service, "在吗")
	if !errors.Is(result.err, overloaded{}) || len(model.Requests()) != 2 || len(result.texts()) != 0 {
		t.Fatalf("result: %+v, requests %d", result, len(model.Requests()))
	}
	if !slices.Equal(recorded.values(), []time.Duration{time.Second}) || len(service.Transcript("s")) != 0 {
		t.Fatal("sleeps or transcript")
	}
}

func TestRetryDoesNotReplayAfterFirstText(t *testing.T) {
	model := flaky(attempt(overloaded{}, "今天"), ok("今天", "天气不错"))
	recorded := &sleeps{}
	service := retryService(model, recorded)
	result := run(service, "天气怎么样")
	if !errors.Is(result.err, overloaded{}) || len(model.Requests()) != 1 || len(recorded.values()) != 0 {
		t.Fatalf("result: %+v", result)
	}
	// 界面只收到过一次"今天"。
	if !slices.Equal(result.texts(), []string{"今天"}) || len(service.Transcript("s")) != 0 {
		t.Fatalf("texts %v", result.texts())
	}
	// 会话还能继续：下一轮照常。
	next := run(service, "再说一遍")
	if next.err != nil || !slices.Equal(next.texts(), []string{"今天", "天气不错"}) || len(service.Transcript("s")) != 2 {
		t.Fatalf("next: %+v", next)
	}
}

func TestRetryNeverForPermanentFailures(t *testing.T) {
	// URLError(.badURL) 的对应物：不是网络层错误的普通错误。
	for _, failure := range []error{unauthorized{}, errors.New("unknown"), errors.New("bad url")} {
		model := flaky(attempt(failure))
		recorded := &sleeps{}
		result := run(retryService(model, recorded), "在吗")
		if result.err == nil || len(model.Requests()) != 1 || len(recorded.values()) != 0 {
			t.Fatalf("%v: %+v", failure, result)
		}
	}
}

func TestRetryConnectionFailures(t *testing.T) {
	lost := &net.OpError{Op: "read", Net: "tcp", Err: syscall.ECONNRESET}
	model := flaky(attempt(lost))
	result := run(retryService(model, &sleeps{}), "在吗")
	if result.err != nil || len(model.Requests()) != 2 {
		t.Fatalf("result: %+v, requests %d", result, len(model.Requests()))
	}
}

func TestRetryAfterIsHonouredUpToALimit(t *testing.T) {
	short := flaky(attempt(overloaded{5 * time.Second}))
	recorded := &sleeps{}
	if result := run(retryService(short, recorded), "在吗"); result.err != nil {
		t.Fatal(result.err)
	}
	if !slices.Equal(recorded.values(), []time.Duration{5 * time.Second}) {
		t.Fatalf("sleeps: %v", recorded.values())
	}
	long := flaky(attempt(overloaded{120 * time.Second}))
	none := &sleeps{}
	result := run(retryService(long, none), "在吗")
	if !errors.Is(result.err, overloaded{120 * time.Second}) || len(long.Requests()) != 1 || len(none.values()) != 0 {
		t.Fatalf("long: %+v", result)
	}
}

// 默认的等待（不注入）同样响应取消。
func TestRetryCancelDuringDefaultWait(t *testing.T) {
	model := flaky(attempt(overloaded{9 * time.Second}))
	service := newTestService(model, nil)
	ctx, cancel := context.WithCancel(bg)
	started := time.Now()
	done := make(chan askResult)
	go func() {
		var result askResult
		for event, err := range service.Ask(ctx, AskRequest{SessionID: "s", Question: "在吗", SkipScreenContext: true}) {
			if err != nil {
				result.err = err
				break
			}
			result.events = append(result.events, event)
		}
		done <- result
	}()
	for len(model.Requests()) == 0 {
		time.Sleep(time.Millisecond)
	}
	time.Sleep(100 * time.Millisecond)
	cancel()
	result := <-done
	for _, event := range result.events {
		if _, finished := event.(FinishedEvent); finished {
			t.Fatal("finished after cancellation")
		}
	}
	if len(model.Requests()) != 1 || len(service.Transcript("s")) != 0 || time.Since(started) > 5*time.Second {
		t.Fatalf("requests %d, transcript %d, %v", len(model.Requests()), len(service.Transcript("s")), time.Since(started))
	}
	if !errors.Is(result.err, context.Canceled) {
		t.Fatalf("error: %v", result.err)
	}
}

// 等待重发时取消：结束这一轮，不再发送。
func TestRetryCancelDuringWait(t *testing.T) {
	model := flaky(attempt(overloaded{}))
	waiting := make(chan struct{}, 1)
	service := newTestService(model, nil, func(o *Options) {
		o.Config.Sleep = func(ctx context.Context, _ time.Duration) error {
			waiting <- struct{}{}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(30 * time.Second):
				return nil
			}
		}
	})
	ctx, cancel := context.WithCancel(bg)
	started := time.Now()
	done := make(chan askResult)
	go func() {
		var result askResult
		for event, err := range service.Ask(ctx, AskRequest{SessionID: "s", Question: "在吗", SkipScreenContext: true}) {
			if err != nil {
				result.err = err
				break
			}
			result.events = append(result.events, event)
		}
		done <- result
	}()
	<-waiting
	cancel()
	result := <-done
	for _, event := range result.events {
		if _, finished := event.(FinishedEvent); finished {
			t.Fatal("finished after cancellation")
		}
	}
	if len(model.Requests()) != 1 || len(service.Transcript("s")) != 0 || time.Since(started) > 10*time.Second {
		t.Fatalf("requests %d, transcript %d", len(model.Requests()), len(service.Transcript("s")))
	}
}

// 调用方停止读取事件流 = 取消：整轮撤回，模型的流随之结束。
func TestStoppingTheStreamRollsBackTheTurn(t *testing.T) {
	model := llmtest.New(scripted(say("第一段", "第二段", "第三段"), say("好")))
	service := newTestService(model, nil)
	for event := range service.Ask(bg, AskRequest{SessionID: "s", Question: "说三段", SkipScreenContext: true}) {
		if _, isText := event.(TextEvent); isText {
			break
		}
	}
	if n := len(service.Transcript("s")); n != 0 {
		t.Fatalf("transcript after stopping: %d", n)
	}
	if result := run(service, "再来"); result.err != nil || len(service.Transcript("s")) != 2 {
		t.Fatalf("next turn: %+v", result)
	}
}
