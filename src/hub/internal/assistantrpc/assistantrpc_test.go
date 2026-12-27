package assistantrpc

import (
	"bytes"
	"context"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 端到端（Go 内）：真实的对话记录（临时目录，合成数据）+ httptest 起的 Connect 处理器 + 生成的 connect-go 客户端。
// 调用方由一个模拟 transport 的中间件按请求头放进 context。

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

type fixture struct {
	t      *testing.T
	chat   *store.ChatSessions
	server *httptest.Server
	logs   *bytes.Buffer
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	f := &fixture{t: t, logs: &bytes.Buffer{}}
	var err error
	if f.chat, err = store.OpenChatSessions(bg, filepath.Join(t.TempDir(), "assistant.sqlite")); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = f.chat.Close() })
	handler, err := New(Options{
		Chat: f.chat, Caller: callerFrom, Logger: slog.New(slog.NewJSONHandler(f.logs, &slog.HandlerOptions{Level: slog.LevelDebug})),
	})
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	handler.Register(mux)
	f.server = httptest.NewServer(fakeTransport(mux))
	t.Cleanup(f.server.Close)
	return f
}

func (f *fixture) client(device string) amaiv1connect.AssistantServiceClient {
	return amaiv1connect.NewAssistantServiceClient(&http.Client{Transport: asDevice{device: device, base: http.DefaultTransport}}, f.server.URL)
}

// save 写一条 0.5.0 的内置助手留下的消息。
func (f *fixture) save(device, session, id, role, text, sources string, at time.Time) {
	f.t.Helper()
	message := store.ChatMessage{ID: id, Role: role, Content: text, SourcesJSON: sources, CreatedAt: at}
	if err := f.chat.Save(bg, internalID(device, session), message, "关于 "+session, at); err != nil {
		f.t.Fatal(err)
	}
}

func sessionIDs(t *testing.T, client amaiv1connect.AssistantServiceClient, limit int32) string {
	t.Helper()
	list, err := client.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{Limit: limit}))
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, s := range list.Msg.GetSessions() {
		if s.GetTitle() != "关于 "+s.GetId() || s.GetUpdateTime() == nil {
			t.Fatalf("summary %+v", s)
		}
		ids = append(ids, s.GetId())
	}
	return strings.Join(ids, ",")
}

func TestEachDeviceReadsAndDeletesItsOwnConversations(t *testing.T) {
	f := newFixture(t)
	at := time.Date(2026, 11, 11, 12, 0, 0, 0, time.UTC)
	f.save("dev-a", "s1", "M1", "user", "为什么放弃 CloudKit？", "[]", at)
	f.save("dev-a", "s1", "M2", "assistant", "Lumen 改用自建同步。",
		`[{"category":"work","file":"work.md","section":"Lumen"},{"category":"unknown","file":"x.md"},{"category":"daily","file":"daily\/2026-11-10.md","date":"2026-11-10"}]`,
		at.Add(time.Second))
	f.save("dev-a", "s1", "M3", "system", "不该出现", "[]", at.Add(2*time.Second))
	f.save("dev-a", "s2", "M4", "user", "第二段对话", "坏掉的 JSON", at.Add(time.Minute))
	f.save("dev-b", "s3", "M5", "user", "另一台设备的对话", "[]", at)
	a, b := f.client("dev-a,owner"), f.client("dev-b,owner")

	// 最近的在前；只有自己的。
	if ids := sessionIDs(t, a, 0); ids != "s2,s1" {
		t.Fatalf("dev-a: %s", ids)
	}
	if ids := sessionIDs(t, a, 1); ids != "s2" {
		t.Fatalf("limit: %s", ids)
	}
	if ids := sessionIDs(t, b, 0); ids != "s3" {
		t.Fatalf("dev-b: %s", ids)
	}

	read := func(client amaiv1connect.AssistantServiceClient, session string) []*amaiv1.AssistantMessage {
		t.Helper()
		reply, err := client.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: session}))
		if err != nil {
			t.Fatal(err)
		}
		return reply.Msg.GetMessages()
	}
	messages := read(a, "s1")
	if len(messages) != 2 || messages[0].GetText() != "为什么放弃 CloudKit？" || messages[1].GetRole() != "assistant" ||
		!messages[1].GetCreateTime().AsTime().Equal(at.Add(time.Second)) {
		t.Fatalf("transcript %+v", messages)
	}
	sources := messages[1].GetSources()
	if len(sources) != 2 || sources[0].GetSection() != "Lumen" || sources[0].Date != nil ||
		sources[1].GetFile() != "daily/2026-11-10.md" || sources[1].GetDate() != "2026-11-10" || sources[1].Section != nil {
		t.Fatalf("sources %+v", sources)
	}
	if messages := read(a, "s2"); len(messages) != 1 || len(messages[0].GetSources()) != 0 {
		t.Fatalf("unreadable sources %+v", messages)
	}

	// 另一台设备的对话：读不到、删不掉。
	if messages := read(b, "s1"); len(messages) != 0 {
		t.Fatalf("dev-b read dev-a's conversation: %+v", messages)
	}
	if _, err := b.DeleteAssistantMessage(bg, connect.NewRequest(&amaiv1.DeleteAssistantMessageRequest{MessageId: "M2"})); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("dev-b deleted dev-a's message: %v", err)
	}
	if _, err := b.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{SessionId: "s1"})); err != nil {
		t.Fatal(err)
	}
	if _, err := b.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{})); err != nil {
		t.Fatal(err)
	}
	if ids := sessionIDs(t, b, 0); ids != "" {
		t.Fatalf("dev-b after deleting everything: %s", ids)
	}
	if ids := sessionIDs(t, a, 0); ids != "s2,s1" {
		t.Fatalf("dev-a after dev-b deleted everything of its own: %s", ids)
	}

	// 删除一条消息，再删除会话。
	if _, err := a.DeleteAssistantMessage(bg, connect.NewRequest(&amaiv1.DeleteAssistantMessageRequest{MessageId: "M2"})); err != nil {
		t.Fatal(err)
	}
	if messages := read(a, "s1"); len(messages) != 1 {
		t.Fatalf("after deleting a message: %+v", messages)
	}
	if _, err := a.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{SessionId: "s1"})); err != nil {
		t.Fatal(err)
	}
	if ids := sessionIDs(t, a, 0); ids != "s2" {
		t.Fatalf("after deleting a conversation: %s", ids)
	}

	for _, canary := range []string{"CloudKit", "Lumen", "关于"} {
		if strings.Contains(f.logs.String(), canary) {
			t.Fatalf("content %q leaked into the log", canary)
		}
	}
}

func TestOnlyOwnerDevicesAndValidArguments(t *testing.T) {
	f := newFixture(t)
	for _, tc := range []struct {
		device string
		code   connect.Code
	}{{"", connect.CodeUnauthenticated}, {"dev-s,sensor", connect.CodePermissionDenied}} {
		client := f.client(tc.device)
		if _, err := client.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{})); connect.CodeOf(err) != tc.code {
			t.Fatalf("%q list: %v", tc.device, err)
		}
		if _, err := client.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "s"})); connect.CodeOf(err) != tc.code {
			t.Fatalf("%q read: %v", tc.device, err)
		}
		if _, err := client.DeleteAssistantSession(bg, connect.NewRequest(&amaiv1.DeleteAssistantSessionRequest{})); connect.CodeOf(err) != tc.code {
			t.Fatalf("%q delete: %v", tc.device, err)
		}
	}
	owner := f.client("dev-a,owner")
	for _, id := range []string{"", "a/b", strings.Repeat("x", 129), "空格 id"} {
		if _, err := owner.GetAssistantTranscript(bg, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: id})); connect.CodeOf(err) != connect.CodeInvalidArgument {
			t.Fatalf("session id %q: %v", id, err)
		}
	}
	if _, err := owner.ListAssistantSessions(bg, connect.NewRequest(&amaiv1.ListAssistantSessionsRequest{Limit: -1})); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("negative limit: %v", err)
	}
}

// 助手由 Amai Agent 执行（ADR-0030）：Hub 不再回答问题。旧版 App 得到明确的 UNIMPLEMENTED。
func TestAskingIsUnimplemented(t *testing.T) {
	owner := newFixture(t).client("dev-a,owner")
	if _, err := owner.PrepareTurn(bg, connect.NewRequest(&amaiv1.PrepareTurnRequest{SessionId: "s"})); connect.CodeOf(err) != connect.CodeUnimplemented {
		t.Fatalf("prepare: %v", err)
	}
	stream, err := owner.Ask(bg, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s", Question: "q"}))
	if err == nil {
		defer stream.Close()
		if stream.Receive() {
			t.Fatal("the hub answered")
		}
		err = stream.Err()
	}
	if connect.CodeOf(err) != connect.CodeUnimplemented {
		t.Fatalf("ask: %v", err)
	}
}
