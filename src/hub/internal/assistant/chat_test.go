//go:build amai_testcontrol

package assistant

import (
	"fmt"
	"log/slog"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 对话记录在 Hub 上的规则（对应 Sources/Amai/Assistant/ChatViewModel.swift 的保存时机与 ChatSessionStore 的用法）：
// 问题在发送时保存，回答只在完整结束时保存；重新生成撤回旧回答；超过 200 段的旧对话清理；会话状态被回收后从记录恢复。

func openChat(t *testing.T) *store.ChatSessions {
	t.Helper()
	chat, err := store.OpenChatSessions(bg, filepath.Join(t.TempDir(), "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = chat.Close() })
	return chat
}

func chatService(t *testing.T, model llm.Model, source RecallSource, mutate ...func(*Config)) (*Service, *store.ChatSessions) {
	chat := openChat(t)
	service := NewService(model, source, testBuilder(), Options{Config: testConfig(mutate...), Chat: chat, Logger: quiet()})
	t.Cleanup(service.Close)
	return service, chat
}

func historyText(t *testing.T, service *Service, session string) []string {
	t.Helper()
	history, err := service.History(bg, session)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, message := range history {
		out = append(out, string(message.Role)+":"+message.Text)
	}
	return out
}

func TestChatQuestionAndFinishedAnswerAreSaved(t *testing.T) {
	d := memoryFixture(t)
	model := llmtest.New(scripted(say("  投到了 CHI 2027。 ")))
	service, _ := chatService(t, model, d.api(retrieval.Work, retrieval.Daily))
	result := ask(service, AskRequest{SessionID: "A", Question: " 我的论文投到哪里了？ ", SkipScreenContext: true})
	finished := result.finished(t)
	context := result.events[0].(ContextEvent)
	if context.UserMessageID == "" || finished.MessageID == "" {
		t.Fatal("message ids missing")
	}
	history, err := service.History(bg, "A")
	if err != nil || len(history) != 2 {
		t.Fatalf("history: %+v %v", history, err)
	}
	if history[0].ID != context.UserMessageID || history[0].Text != "我的论文投到哪里了？" || history[0].Role != RoleUser {
		t.Fatalf("question: %+v", history[0])
	}
	// 回答保存的是去掉首尾空白的完整文字，连同这一轮的来源。
	if history[1].ID != finished.MessageID || history[1].Text != "投到了 CHI 2027。" || !slices.Equal(history[1].Sources, finished.Sources) || len(finished.Sources) == 0 {
		t.Fatalf("answer: %+v", history[1])
	}
	sessions, err := service.RecentSessions(bg, 0)
	if err != nil || len(sessions) != 1 || sessions[0].ID != "A" || sessions[0].Title != "我的论文投到哪里了？" {
		t.Fatalf("sessions: %+v %v", sessions, err)
	}
}

func TestChatFailedOrCancelledAnswerIsNotSaved(t *testing.T) {
	model := llmtest.New(scripted(llmtest.Turn{Events: []llm.Event{llm.TextDelta{Text: "半句"}}, Err: errFake}))
	service, _ := chatService(t, model, nil)
	if result := ask(service, AskRequest{SessionID: "A", Question: "一", SkipScreenContext: true}); result.err != errFake {
		t.Fatalf("error: %v", result.err)
	}
	// 问题在发送时已经保存（与 Swift 相同），回答没有。
	if got := historyText(t, service, "A"); !slices.Equal(got, []string{"user:一"}) {
		t.Fatalf("history: %v", got)
	}
}

func TestChatRegenerateWithdrawsOnlyTheOldAnswer(t *testing.T) {
	model := llmtest.New(scripted(say("旧回答"), say("新回答")))
	service, _ := chatService(t, model, nil)
	ask(service, AskRequest{SessionID: "A", Question: "问题", SkipScreenContext: true})
	result := ask(service, AskRequest{SessionID: "A", Regenerate: true, SkipScreenContext: true})
	if result.err != nil || result.finished(t).Text != "新回答" {
		t.Fatalf("regenerate: %+v", result)
	}
	if got := historyText(t, service, "A"); !slices.Equal(got, []string{"user:问题", "assistant:新回答"}) {
		t.Fatalf("history: %v", got)
	}
	// 重新生成时会话退回到问题之前：发给模型的历史里没有旧回答。
	second := model.Requests()[1]
	if len(second.Messages) != 1 || !strings.HasSuffix(lastUserText(t, second), "User's message:\n问题") {
		t.Fatalf("second request: %d messages", len(second.Messages))
	}
	if got := roles(service.Transcript("A")); !slices.Equal(got, []llm.Role{llm.RoleUser, llm.RoleAssistant}) {
		t.Fatalf("transcript: %v", got)
	}
	// 最后一条不是回答时不能重新生成。
	empty, _ := chatService(t, model, nil)
	if result := ask(empty, AskRequest{SessionID: "B", Regenerate: true}); result.err != ErrNothingToRegenerate {
		t.Fatalf("nothing to regenerate: %v", result.err)
	}
}

// 会话状态被回收（空闲过久、超过数量上限，或 Hub 重启）之后继续聊：从对话记录恢复文字，历史不丢。
func TestChatSessionIsRestoredFromTheRecord(t *testing.T) {
	model := llmtest.New(scripted(say("你好！"), say("接着说")))
	service, _ := chatService(t, model, nil)
	ask(service, AskRequest{SessionID: "A", Question: "你好", SkipScreenContext: true})
	service.EndSession("A")
	if service.SessionCount() != 0 {
		t.Fatal("session state kept")
	}
	ask(service, AskRequest{SessionID: "A", Question: "继续", SkipScreenContext: true})
	request := model.Requests()[1]
	if got := roles(request.Messages); !slices.Equal(got, []llm.Role{llm.RoleUser, llm.RoleAssistant, llm.RoleUser}) {
		t.Fatalf("roles: %v", got)
	}
	// 恢复的只有当时的文字（上下文块与记忆块不保存）。
	if request.Messages[0].Text != "你好" || request.Messages[1].Text != "你好！" {
		t.Fatalf("restored: %q %q", request.Messages[0].Text, request.Messages[1].Text)
	}
}

func TestChatSessionLimits(t *testing.T) {
	now := testClock
	model := llmtest.New(scripted())
	service, _ := chatService(t, model, nil, func(c *Config) {
		c.MaxSessions = 2
		c.SessionIdleTimeout = time.Minute
		c.Now = func() time.Time { return now }
	})
	for _, id := range []string{"A", "B"} {
		ask(service, AskRequest{SessionID: id, Question: "q" + id, SkipScreenContext: true})
		now = now.Add(time.Second)
	}
	// 超过上限：回收最久没有用过的 A。
	ask(service, AskRequest{SessionID: "C", Question: "qC", SkipScreenContext: true})
	if service.SessionCount() != 2 || service.Transcript("A") != nil || service.Transcript("B") == nil {
		t.Fatalf("after the limit: %d sessions", service.SessionCount())
	}
	// 空闲超过一分钟：回收。
	now = now.Add(2 * time.Minute)
	ask(service, AskRequest{SessionID: "D", Question: "qD", SkipScreenContext: true})
	if service.SessionCount() != 1 || service.Transcript("D") == nil {
		t.Fatalf("after idling: %d sessions", service.SessionCount())
	}
	// A 的记录还在，继续聊时恢复。
	ask(service, AskRequest{SessionID: "A", Question: "again", SkipScreenContext: true})
	if got := roles(service.Transcript("A")); len(got) != 4 {
		t.Fatalf("A restored: %v", got)
	}
}

func TestChatOldSessionsArePruned(t *testing.T) {
	model := llmtest.New(scripted())
	service, chat := chatService(t, model, nil)
	for i := 0; i < store.MaxChatSessions; i++ {
		message := store.ChatMessage{ID: fmt.Sprintf("M%03d", i), Role: "user", Content: "旧", CreatedAt: testClock.Add(-time.Hour)}
		if err := chat.Save(bg, fmt.Sprintf("old-%03d", i), message, "旧", testClock.Add(-time.Hour+time.Duration(i)*time.Second)); err != nil {
			t.Fatal(err)
		}
	}
	ask(service, AskRequest{SessionID: "new", Question: "新问题", SkipScreenContext: true})
	sessions, err := chat.RecentSessions(bg, domain.Owner(), 1000)
	if err != nil || len(sessions) != store.MaxChatSessions || sessions[0].ID != "new" {
		t.Fatalf("sessions: %d %v", len(sessions), err)
	}
	if sessions[len(sessions)-1].ID != "old-001" {
		t.Fatalf("oldest kept: %s", sessions[len(sessions)-1].ID)
	}
}

func TestChatDeleteSessions(t *testing.T) {
	model := llmtest.New(scripted())
	service, _ := chatService(t, model, nil)
	for _, id := range []string{"A", "B"} {
		ask(service, AskRequest{SessionID: id, Question: "q", SkipScreenContext: true})
	}
	if err := service.DeleteSession(bg, "A"); err != nil {
		t.Fatal(err)
	}
	if len(historyText(t, service, "A")) != 0 || service.Transcript("A") != nil || len(historyText(t, service, "B")) != 2 {
		t.Fatal("delete one")
	}
	if err := service.DeleteAllSessions(bg); err != nil {
		t.Fatal(err)
	}
	if sessions, _ := service.RecentSessions(bg, 0); len(sessions) != 0 || service.SessionCount() != 0 {
		t.Fatal("delete all")
	}
}

// 标题取第一行、最多 60 个字形簇。对应 ChatSessionStore.title(from:) 与 ChatSessionStoreTests.roundTrip 的标题断言。
func TestChatTitle(t *testing.T) {
	if got := chatTitle("论文投到哪了？\n第二行"); got != "论文投到哪了？" {
		t.Fatalf("title: %q", got)
	}
	long := chatTitle(strings.Repeat("长", 80))
	if characterCount(long) != 61 || !strings.HasSuffix(long, "…") {
		t.Fatalf("long title: %q", long)
	}
	if got := chatTitle("  \r\n  "); got != "" {
		t.Fatalf("blank title: %q", got)
	}
}

// 来源的 JSON 与 Swift 的 JSONEncoder 逐字节相同（`/` 转义、没有的字段省略、键的顺序）。
func TestChatSourcesEncodeLikeSwift(t *testing.T) {
	got := encodeSources([]MemorySource{
		{Category: retrieval.Work, File: "work.md", Section: "Amai", Date: "2026-11-10"},
		{Category: retrieval.Daily, File: "daily/2026-11-10.md", Date: "2026-11-10"},
		{Category: retrieval.Social, File: "social.md", Section: "王芳 \"<a&b>\"\n"},
	})
	want := `[{"category":"work","file":"work.md","section":"Amai","date":"2026-11-10"},` +
		`{"category":"daily","file":"daily\/2026-11-10.md","date":"2026-11-10"},` +
		`{"category":"social","file":"social.md","section":"王芳 \"<a&b>\"\n"}]`
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
	if encodeSources(nil) != "[]" {
		t.Fatal("empty")
	}
}

// 日志里只有数量、耗时与错误的类型名：问题、回答、屏幕文字、记忆与来源都不进日志。
func TestServiceLogsCarryNoContent(t *testing.T) {
	d := memoryFixture(t)
	var buffer scrubLockedBuffer
	logger := slog.New(slog.NewTextHandler(&buffer, &slog.HandlerOptions{Level: slog.LevelDebug}))
	model := llmtest.New(scripted(say("投到了 CHI 2027。"), llmtest.Turn{Err: errFake}))
	source := d.api(retrieval.Work, retrieval.Daily)
	source.log = logger
	chat := openChat(t)
	service := NewService(model, source, testBuilder(), Options{Config: testConfig(), Chat: chat, Logger: logger})
	t.Cleanup(service.Close)
	screen := newFakeLive().screen()
	if _, err := service.Prepare(bg, "s", screen); err != nil {
		t.Fatal(err)
	}
	ask(service, AskRequest{SessionID: "s", Question: "我的论文投到哪里了？", Screen: screen})
	ask(service, AskRequest{SessionID: "s", Question: "昨天呢？", Screen: screen})
	output := buffer.String()
	if output == "" {
		t.Fatal("nothing logged")
	}
	for _, content := range []string{"论文", "CHI", "昨天", "func runTurn", "AgentSession.swift", "let x = 1", "work.md", "Amai"} {
		if strings.Contains(output, content) {
			t.Fatalf("%q in the log:\n%s", content, output)
		}
	}
}
