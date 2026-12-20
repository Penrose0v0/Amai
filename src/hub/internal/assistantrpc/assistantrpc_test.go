package assistantrpc

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 端到端（Go 内）：真实的主数据库、检索索引与对话记录（临时目录，合成数据）+ llmtest 的假模型 +
// httptest 起的 Connect 处理器 + 生成的 connect-go 客户端。调用方由一个模拟 transport 的中间件按请求头放进 context。

var bg = context.Background()

const deviceHeader = "X-Test-Device"

type callerKey struct{}

// fakeTransport 模拟 transport 的认证：请求头 "<设备>[,owner]" 决定调用方；没有请求头 = 没有认证。
func fakeTransport(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if v := r.Header.Get(deviceHeader); v != "" {
			id, roles, _ := strings.Cut(v, ",")
			r = r.WithContext(context.WithValue(r.Context(), callerKey{}, Caller{DeviceID: id, Owner: roles == "owner"}))
		}
		next.ServeHTTP(w, r)
	})
}

func callerFrom(ctx context.Context) (Caller, bool) {
	c, ok := ctx.Value(callerKey{}).(Caller)
	return c, ok
}

type asDevice struct {
	device string
	base   http.RoundTripper
}

func (a asDevice) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	if a.device != "" {
		r.Header.Set(deviceHeader, a.device)
	}
	return a.base.RoundTrip(r)
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// scriptedModel 按顺序给出回合；blockNext 为 true 时下一次调用阻塞到 ctx 结束（模拟正在生成时客户端断开）。
type scriptedModel struct {
	mu        sync.Mutex
	turns     []llmtest.Turn
	block     bool
	blocked   chan struct{}
	cancelled chan struct{}
}

func (m *scriptedModel) respond(ctx context.Context, _ int, _ llm.Request) llmtest.Turn {
	m.mu.Lock()
	if m.block {
		m.block = false
		m.mu.Unlock()
		close(m.blocked)
		<-ctx.Done()
		close(m.cancelled)
		return llmtest.Turn{Err: ctx.Err()}
	}
	defer m.mu.Unlock()
	if len(m.turns) == 0 {
		return llmtest.Turn{Events: llmtest.Say("好的")}
	}
	turn := m.turns[0]
	m.turns = m.turns[1:]
	return turn
}

type fixture struct {
	t       *testing.T
	store   *store.Store
	chat    *store.ChatSessions
	server  *httptest.Server
	model   *scriptedModel
	logs    *syncBuffer
	memory  string
	service *assistant.Service
	turns   chan bool
}

func newFixture(t *testing.T, available bool) *fixture {
	t.Helper()
	now := time.Date(2026, 11, 11, 12, 0, 0, 0, time.UTC)
	logs := &syncBuffer{}
	logger := slog.New(slog.NewJSONHandler(logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	dir := t.TempDir()
	st, err := store.Open(bg, dir, store.Options{Logger: logger, Now: func() time.Time { return now }})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	f := &fixture{t: t, store: st, logs: logs, model: &scriptedModel{}, turns: make(chan bool, 64)}

	// 合成数据：一条工作记忆（L1），助手有 work 的授权。
	section := "Lumen"
	created, err := st.CreateMemory(bg, store.MemoryWrite{
		Category: "work", Section: &section, Text: "Lumen 放弃 CloudKit，改用自建同步服务",
		Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")}),
	}, nil, domain.AuthorImporter(), now)
	if err != nil {
		t.Fatal(err)
	}
	f.memory = created.ID
	if err := assistant.WriteAccess(bg, st, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{
		domain.ScopeMemory("work"): domain.Sensitive,
	}), now); err != nil {
		t.Fatal(err)
	}
	recall, err := store.OpenRecallIndex(bg, filepath.Join(dir, "index", "assistant-recall.sqlite"), store.RecallIndexOptions{Logger: logger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = recall.Close() })
	source, err := assistant.NewDatabaseSourceFromGrants(bg, st, retrieval.NewIndex(recall, logger), assistant.DatabaseSourceOptions{
		Location: time.UTC, Logger: logger, Now: func() time.Time { return now },
	})
	if err != nil {
		t.Fatal(err)
	}
	f.chat, err = store.OpenChatSessions(bg, filepath.Join(dir, "index", "assistant.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.chat.Close() })
	config := assistant.DefaultConfig()
	config.Now = func() time.Time { return now }
	f.service = assistant.NewService(llmtest.New(f.model.respond), source, assistant.NewContextBuilder("Chinese", time.UTC),
		assistant.Options{Config: &config, Chat: f.chat, Logger: logger})
	t.Cleanup(f.service.Close)

	handler, err := New(Options{
		Assistant: func(context.Context) (*assistant.Service, error) {
			if !available {
				return nil, ErrUnavailable
			}
			return f.service, nil
		},
		Chat: f.chat, Caller: callerFrom, Logger: logger,
		OnTurn: func(active bool) { f.turns <- active },
	})
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	handler.Register(mux)
	server := httptest.NewUnstartedServer(fakeTransport(mux))
	server.EnableHTTP2 = true
	server.StartTLS()
	t.Cleanup(server.Close)
	f.server = server
	return f
}

func (f *fixture) client(device string) amaiv1connect.AssistantServiceClient {
	shared := f.server.Client()
	httpClient := &http.Client{Transport: asDevice{device: device, base: shared.Transport}}
	return amaiv1connect.NewAssistantServiceClient(httpClient, f.server.URL)
}

func screen(app, text string) *amaiv1.ScreenContext {
	return &amaiv1.ScreenContext{
		TimeZone:   "UTC",
		Focus:      &amaiv1.AssistantFocus{AppName: &app, WindowTitle: ptr("SyncEngine.swift")},
		ScreenText: &text,
	}
}

func ptr[T any](v T) *T { return &v }

// askAll 读完一轮的流，返回全部事件与结束时的错误。
func askAll(client amaiv1connect.AssistantServiceClient, request *amaiv1.AskRequest) ([]*amaiv1.AskResponse, error) {
	stream, err := client.Ask(bg, connect.NewRequest(request))
	if err != nil {
		return nil, err
	}
	defer stream.Close()
	var events []*amaiv1.AskResponse
	for stream.Receive() {
		events = append(events, stream.Msg())
	}
	return events, stream.Err()
}

func TestPrepareAskCancelListAndDelete(t *testing.T) {
	f := newFixture(t, true)
	owner := f.client("dev-a,owner")
	secret := "CANARY-ASSISTANT-RPC-8841"

	// Prepare：上下文摘要。
	prepared, err := owner.PrepareTurn(bg, connect.NewRequest(&amaiv1.PrepareTurnRequest{SessionId: "s1", Context: screen("Xcode", "func merge() "+secret)}))
	if err != nil {
		t.Fatalf("prepare: %v", err)
	}
	if s := prepared.Msg.GetSummary(); s.GetAppName() != "Xcode" || !s.GetIncludesScreenText() {
		t.Fatalf("prepare summary %+v", s)
	}

	// Ask：上下文 → 增量 → 完成与来源。屏幕上下文沿用准备好的那份。
	f.model.turns = []llmtest.Turn{{Events: []llm.Event{llm.TextDelta{Text: "Lumen 改用"}, llm.TextDelta{Text: "自建同步。"}, llm.Finished{}}}}
	events, err := askAll(owner, &amaiv1.AskRequest{SessionId: "s1", Question: "为什么放弃 CloudKit？", IncludeLiveContext: true, IncludeMemory: true})
	if err != nil {
		t.Fatalf("ask: %v", err)
	}
	if len(events) != 4 || events[0].GetContext() == nil || events[1].GetTextDelta() != "Lumen 改用" || events[2].GetTextDelta() != "自建同步。" {
		t.Fatalf("events %v", events)
	}
	finished := events[3].GetFinished()
	if finished.GetText() != "Lumen 改用自建同步。" || len(finished.GetSources()) != 1 || finished.GetSources()[0].GetFile() != "work.md" ||
		finished.GetSources()[0].GetSection() != "Lumen" || events[0].GetContext().GetMemorySourceCount() != 1 ||
		!events[0].GetContext().GetUsedPreparedContext() {
		t.Fatalf("finished %+v context %+v", finished, events[0].GetContext())
	}
	if !<-f.turns || <-f.turns {
		t.Fatal("OnTurn was not called around the turn")
	}

	// 取消：模型正在生成时客户端断开，模型的 context 被取消，回答不写进记录。
	f.model.block, f.model.blocked, f.model.cancelled = true, make(chan struct{}), make(chan struct{})
	ctx, cancel := context.WithCancel(bg)
	stream, err := owner.Ask(ctx, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s1", Question: "再说一遍", IncludeMemory: true}))
	if err != nil {
		t.Fatal(err)
	}
	if !stream.Receive() || stream.Msg().GetContext() == nil {
		t.Fatalf("the first event of a turn is the context summary: %v", stream.Err())
	}
	<-f.model.blocked
	cancel()
	select {
	case <-f.model.cancelled:
	case <-time.After(5 * time.Second):
		t.Fatal("the model call was not cancelled when the client went away")
	}
	_ = stream.Close()
	// 取消之后同一段对话可以继续（不再是"上一轮没结束"）。
	deadline := time.Now().Add(5 * time.Second)
	for {
		_, err := askAll(owner, &amaiv1.AskRequest{SessionId: "s1", Question: "第三个问题"})
		if err == nil {
			break
		}
		if connect.CodeOf(err) != connect.CodeFailedPrecondition || time.Now().After(deadline) {
			t.Fatalf("ask after cancel: %v", err)
		}
		time.Sleep(10 * time.Millisecond)
	}

	// 对话记录：问题与完成的回答；取消的那一轮没有回答。
	transcript, err := owner.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "s1"}))
	if err != nil {
		t.Fatal(err)
	}
	var roles []string
	for _, m := range transcript.Msg.GetMessages() {
		roles = append(roles, m.GetRole())
	}
	if strings.Join(roles, ",") != "user,assistant,user,user,assistant" {
		t.Fatalf("transcript roles %v", roles)
	}
	if got := transcript.Msg.GetMessages()[1]; got.GetText() != "Lumen 改用自建同步。" || len(got.GetSources()) != 1 {
		t.Fatalf("saved answer %+v", got)
	}

	// 另一台 owner 设备：看不到 dev-a 的会话，读、删都不行。
	other := f.client("dev-b,owner")
	if _, err := askAll(other, &amaiv1.AskRequest{SessionId: "s2", Question: "你好"}); err != nil {
		t.Fatal(err)
	}
	list, err := other.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{}))
	if err != nil || len(list.Msg.GetSessions()) != 1 || list.Msg.GetSessions()[0].GetId() != "s2" {
		t.Fatalf("dev-b sessions %+v %v", list, err)
	}
	peek, err := other.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "s1"}))
	if err != nil || len(peek.Msg.GetMessages()) != 0 {
		t.Fatalf("dev-b read dev-a's conversation: %+v %v", peek, err)
	}
	messageOfA := transcript.Msg.GetMessages()[1].GetId()
	if _, err := other.DeleteAssistantMessage(bg, connect.NewRequest(&amaiv1.DeleteAssistantMessageRequest{MessageId: messageOfA})); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("dev-b deleted dev-a's message: %v", err)
	}
	if _, err := other.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{})); err != nil {
		t.Fatal(err)
	}
	list, err = owner.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{}))
	if err != nil || len(list.Msg.GetSessions()) != 1 || list.Msg.GetSessions()[0].GetId() != "s1" || list.Msg.GetSessions()[0].GetTitle() == "" {
		t.Fatalf("dev-a sessions after dev-b deleted all of its own: %+v %v", list, err)
	}

	// 删除一条消息，再删除会话。
	if _, err := owner.DeleteAssistantMessage(bg, connect.NewRequest(&amaiv1.DeleteAssistantMessageRequest{MessageId: messageOfA})); err != nil {
		t.Fatal(err)
	}
	transcript, _ = owner.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "s1"}))
	if len(transcript.Msg.GetMessages()) != 4 {
		t.Fatalf("after deleting a message: %d", len(transcript.Msg.GetMessages()))
	}
	if _, err := owner.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{SessionId: "s1"})); err != nil {
		t.Fatal(err)
	}
	list, _ = owner.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{}))
	if len(list.Msg.GetSessions()) != 0 {
		t.Fatalf("sessions after delete: %+v", list.Msg.GetSessions())
	}

	// 日志里没有内容。
	logs := f.logs.String()
	for _, canary := range []string{secret, "Lumen", "CloudKit", "再说一遍"} {
		if strings.Contains(logs, canary) {
			t.Fatalf("content %q leaked into the log", canary)
		}
	}
}

func TestOnlyOwnerDevicesAndValidArguments(t *testing.T) {
	f := newFixture(t, true)
	for _, tc := range []struct {
		device string
		code   connect.Code
	}{{"", connect.CodeUnauthenticated}, {"dev-s,sensor", connect.CodePermissionDenied}} {
		client := f.client(tc.device)
		if _, err := client.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{})); connect.CodeOf(err) != tc.code {
			t.Fatalf("%q list: %v", tc.device, err)
		}
		if _, err := askAll(client, &amaiv1.AskRequest{SessionId: "s", Question: "q"}); connect.CodeOf(err) != tc.code {
			t.Fatalf("%q ask: %v", tc.device, err)
		}
	}
	owner := f.client("dev-a,owner")
	for _, id := range []string{"", "a/b", strings.Repeat("x", 129), "空格 id"} {
		if _, err := owner.PrepareTurn(bg, connect.NewRequest(&amaiv1.PrepareTurnRequest{SessionId: id})); connect.CodeOf(err) != connect.CodeInvalidArgument {
			t.Fatalf("session id %q: %v", id, err)
		}
	}
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "s", Question: "   "}); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("empty question: %v", err)
	}
	// 屏幕与准备时相同（不设置），但这段对话没有准备过。
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "fresh", Question: "q", IncludeLiveContext: true}); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("no prepared context: %v", err)
	}
	// 上一轮还没结束。
	f.model.block, f.model.blocked, f.model.cancelled = true, make(chan struct{}), make(chan struct{})
	ctx, cancel := context.WithCancel(bg)
	defer cancel()
	stream, err := owner.Ask(ctx, connect.NewRequest(&amaiv1.AskRequest{SessionId: "busy", Question: "q1"}))
	if err != nil {
		t.Fatal(err)
	}
	<-f.model.blocked
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "busy", Question: "q2"}); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("busy: %v", err)
	}
	cancel()
	_ = stream.Close()
}

func TestModelUnavailableStillServesHistory(t *testing.T) {
	f := newFixture(t, false)
	owner := f.client("dev-a,owner")
	if _, err := askAll(owner, &amaiv1.AskRequest{SessionId: "s", Question: "q"}); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("ask without a model: %v", err)
	}
	if _, err := owner.PrepareTurn(bg, connect.NewRequest(&amaiv1.PrepareTurnRequest{SessionId: "s"})); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("prepare without a model: %v", err)
	}
	// 之前的对话记录照常可读。
	if err := f.chat.Save(bg, internalID("dev-a", "old"), store.ChatMessage{ID: "M1", Role: "user", Content: "旧问题", SourcesJSON: "[]", CreatedAt: time.Now()}, "旧问题", time.Now()); err != nil {
		t.Fatal(err)
	}
	list, err := owner.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{}))
	if err != nil || len(list.Msg.GetSessions()) != 1 || list.Msg.GetSessions()[0].GetId() != "old" {
		t.Fatalf("%+v %v", list, err)
	}
	transcript, err := owner.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "old"}))
	if err != nil || len(transcript.Msg.GetMessages()) != 1 {
		t.Fatalf("%+v %v", transcript, err)
	}
}

func TestModelFailuresAreUnavailable(t *testing.T) {
	f := newFixture(t, true)
	f.model.turns = []llmtest.Turn{{Err: &llm.CallError{Kind: llm.KindServer, StatusCode: 503}}, {Err: &llm.CallError{Kind: llm.KindServer, StatusCode: 503}}}
	_, err := askAll(f.client("dev-a,owner"), &amaiv1.AskRequest{SessionId: "s", Question: "q"})
	if connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("model failure: %v", err)
	}
	if !errors.Is(ErrUnavailable, ErrUnavailable) {
		t.Fatal()
	}
}
