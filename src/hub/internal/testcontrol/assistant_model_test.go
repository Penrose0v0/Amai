//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

type streamHeaders struct{ token string }

func (s streamHeaders) set(h http.Header) {
	h.Set("Authorization", "Bearer "+s.token)
	h.Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
}

func (s streamHeaders) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		s.set(req.Header())
		return next(ctx, req)
	}
}

func (s streamHeaders) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return func(ctx context.Context, spec connect.Spec) connect.StreamingClientConn {
		conn := next(ctx, spec)
		s.set(conn.RequestHeader())
		return conn
	}
}

func (s streamHeaders) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return next
}

func TestScriptedAssistantModelIsOnlyUsedWhenSelected(t *testing.T) {
	if assistantModelFromEnv(func(string) string { return "" }) != nil {
		t.Fatal("the scripted model was selected without the environment variable")
	}
	if assistantModelFromEnv(func(string) string { return "real" }) != nil {
		t.Fatal("an unknown value selected the scripted model")
	}
}

// 环境变量选中脚本化的模型时，助手经 AssistantService 流式回答、可以在回答到一半时取消，记录只有完整的回答。
func TestScriptedAssistantModelThroughTheAssistantService(t *testing.T) {
	t.Setenv(EnvAssistantModel, "scripted")
	f := start(t)
	client := amaiv1connect.NewAssistantServiceClient(f.http, apptest.UnixBaseURL, connect.WithInterceptors(streamHeaders{f.token}))
	ctx := context.Background()
	// 助手没有默认模型：脚本模型只在选了助手模型之后取代它。
	if early, err := client.Ask(ctx, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s0", Question: "在吗"})); err == nil {
		for early.Receive() {
		}
		if connect.CodeOf(early.Err()) != connect.CodeUnavailable {
			t.Fatalf("the assistant answered before a model was selected: %v", early.Err())
		}
	}
	snap, err := f.host.Store.Settings(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.host.Store.UpdateSettings(ctx, snap.Version, func(h *store.HostSettings) error {
		h.Assistant.Agent = json.RawMessage(`{"source":{"mode":"apiKey","provider":"openai","openaiModel":"test","openaiBaseURL":"http://127.0.0.1:9/v1"}}`)
		return nil
	}, time.Now()); err != nil {
		t.Fatal(err)
	}

	stream, err := client.Ask(ctx, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s1", Question: "今天做了什么"}))
	if err != nil {
		t.Fatal(err)
	}
	var deltas []string
	var finished *amaiv1.AskFinished
	for stream.Receive() {
		if d := stream.Msg().GetTextDelta(); d != "" {
			deltas = append(deltas, d)
		}
		if f := stream.Msg().GetFinished(); f != nil {
			finished = f
		}
	}
	if err := stream.Err(); err != nil {
		t.Fatal(err)
	}
	want := ScriptedDeltas("今天做了什么")
	if strings.Join(deltas, "|") != strings.Join(want, "|") || finished.GetText() != strings.Join(want, "") || finished.GetMessageId() == "" {
		t.Fatalf("deltas %q finished %+v", deltas, finished)
	}

	// 回答到一半时取消。
	cancelCtx, cancel := context.WithCancel(ctx)
	stream, err = client.Ask(cancelCtx, connect.NewRequest(&amaiv1.AskRequest{SessionId: "s1", Question: "等一下 " + HoldMarker}))
	if err != nil {
		t.Fatal(err)
	}
	for stream.Receive() {
		if stream.Msg().GetTextDelta() != "" {
			cancel()
			break
		}
	}
	_ = stream.Close()
	cancel()
	deadline := time.Now().Add(5 * time.Second)
	for {
		transcript, err := client.GetAssistantTranscript(ctx, connect.NewRequest(&amaiv1.GetAssistantTranscriptRequest{SessionId: "s1"}))
		if err != nil {
			t.Fatal(err)
		}
		var roles []string
		for _, m := range transcript.Msg.GetMessages() {
			roles = append(roles, m.GetRole())
		}
		if strings.Join(roles, ",") == "user,assistant,user" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("transcript roles %v", roles)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
