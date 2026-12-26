package query

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 这些测试不访问任何真实的服务：ChatGPT 的登录只走到浏览器回调（用户拒绝、超时、取消都在换令牌之前结束），
// 测试连接指向 httptest 的假 OpenAI 兼容端点，Claude Code 是一个临时目录里的假程序。

func chatGPTHarness(t *testing.T) (*harness, *chatgptplan.Session) {
	t.Helper()
	session := chatgptplan.NewSession(chatgptplan.DefaultConfiguration(), secrets.NewMemory())
	return newHarness(t, func(d *Deps) { d.ChatGPT = session }), session
}

func TestModelAccounts_ChatGPTAccountWithoutNetwork(t *testing.T) {
	h, _ := chatGPTHarness(t)
	ctx := context.Background()
	c := h.owner()

	account := must(c.accounts.GetChatGPTAccount(ctx, req(&amaiv1.GetChatGPTAccountRequest{})))
	if account.GetAccount().GetSignedIn() || account.GetManageUsageUrl() == "" {
		t.Fatalf("account = %v", account)
	}
	// 没有登录：模型列表需要登录；退出登录与"看过欢迎说明"什么都不做。
	_, err := c.accounts.ListChatGPTModels(ctx, req(&amaiv1.ListChatGPTModelsRequest{}))
	expectCode(t, err, connect.CodeFailedPrecondition)
	out := must(c.accounts.SignOutChatGPT(ctx, req(&amaiv1.SignOutChatGPTRequest{})))
	if !out.GetRevoked() || out.GetAccount().GetSignedIn() {
		t.Fatalf("sign out = %v", out)
	}
	must(c.accounts.MarkChatGPTWelcomed(ctx, req(&amaiv1.MarkChatGPTWelcomedRequest{})))

	// 没有会话的 Hub：UNAVAILABLE。
	bare := newHarness(t)
	_, err = bare.owner().accounts.GetChatGPTAccount(ctx, req(&amaiv1.GetChatGPTAccountRequest{}))
	expectCode(t, err, connect.CodeUnavailable)
}

// beginSignIn 开始登录，读到第一条消息（授权页），返回流、回调地址与 state。
func beginSignIn(t *testing.T, ctx context.Context, c clients, timeout int32) (*connect.ServerStreamForClient[amaiv1.SignInChatGPTResponse], string, string) {
	t.Helper()
	stream, err := c.accounts.SignInChatGPT(ctx, req(&amaiv1.SignInChatGPTRequest{TimeoutSeconds: timeout}))
	if err != nil {
		t.Fatal(err)
	}
	if !stream.Receive() {
		t.Fatalf("no authorize URL: %v", stream.Err())
	}
	authorize, err := url.Parse(stream.Msg().GetAuthorizeUrl())
	if err != nil || authorize.Scheme != "https" {
		t.Fatalf("authorize URL %q: %v", stream.Msg().GetAuthorizeUrl(), err)
	}
	redirect := authorize.Query().Get("redirect_uri")
	state := authorize.Query().Get("state")
	if !strings.HasPrefix(redirect, "http://127.0.0.1:") || state == "" {
		t.Fatalf("redirect %q state %q", redirect, state)
	}
	return stream, redirect, state
}

func TestModelAccounts_SignInChatGPTCallbackOnTheHub(t *testing.T) {
	h, session := chatGPTHarness(t)
	ctx := context.Background()
	c := h.owner()

	// 用户在浏览器里拒绝：回调到 Hub 的回环端口，流以 UNAUTHENTICATED 结束，没有登录。
	stream, redirect, state := beginSignIn(t, ctx, c, 30)
	resp, err := http.Get(redirect + "?error=access_denied&state=" + url.QueryEscape(state))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	_ = resp.Body.Close()
	for stream.Receive() {
		t.Fatalf("unexpected message %v", stream.Msg())
	}
	if connect.CodeOf(stream.Err()) != connect.CodeUnauthenticated || !strings.Contains(stream.Err().Error(), "access_denied") {
		t.Fatalf("denied sign-in: %v", stream.Err())
	}
	_ = stream.Close()
	if session.Status().SignedIn {
		t.Fatal("signed in after a denied authorization")
	}

	// 超时：DEADLINE_EXCEEDED。
	stream, _, _ = beginSignIn(t, ctx, c, 1)
	for stream.Receive() {
		t.Fatalf("unexpected message %v", stream.Msg())
	}
	expectCode(t, stream.Err(), connect.CodeDeadlineExceeded)
	_ = stream.Close()

	// 客户端取消：回调监听随之关闭。
	cancelCtx, cancel := context.WithCancel(ctx)
	stream, redirect, _ = beginSignIn(t, cancelCtx, c, 60)
	cancel()
	_ = stream.Close()
	address := strings.TrimPrefix(strings.SplitN(strings.TrimPrefix(redirect, "http://"), "/", 2)[0], "")
	deadline := time.Now().Add(5 * time.Second)
	for {
		conn, err := net.DialTimeout("tcp", address, 200*time.Millisecond)
		if err != nil {
			break
		}
		_ = conn.Close()
		if time.Now().After(deadline) {
			t.Fatal("the callback listener is still open after the client cancelled")
		}
		time.Sleep(20 * time.Millisecond)
	}

	// 只有 owner。
	_, err = h.as("external:claude").accounts.GetChatGPTAccount(ctx, req(&amaiv1.GetChatGPTAccountRequest{}))
	expectCode(t, err, connect.CodePermissionDenied)
	s, err := h.as("assistant").accounts.SignInChatGPT(ctx, req(&amaiv1.SignInChatGPTRequest{}))
	if err == nil {
		for s.Receive() {
			t.Fatal("a non-owner started a sign-in")
		}
		err = s.Err()
	}
	expectCode(t, err, connect.CodePermissionDenied)
}

// fakeOpenAI 是 OpenAI Chat Completions 的假端点：检查 Key，回 "OK" 与用量。
func fakeOpenAI(t *testing.T, key string) (*httptest.Server, *int) {
	t.Helper()
	calls := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		body, _ := io.ReadAll(r.Body)
		if r.URL.Path != "/v1/chat/completions" || !strings.Contains(string(body), "Reply with the single word OK.") ||
			!strings.Contains(string(body), "ping") {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if r.Header.Get("Authorization") != "Bearer "+key {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = io.WriteString(w, `{"error":{"message":"Incorrect API key provided"}}`)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"},\"finish_reason\":\"stop\"}]}\n\n"+
			"data: {\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n")
	}))
	t.Cleanup(server.Close)
	return server, &calls
}

func TestModelAccounts_TestModelConnection(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()
	server, calls := fakeOpenAI(t, "sk-good-1234")
	model := &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_OPENAI,
		OpenaiModel: "gpt-test", OpenaiBaseUrl: server.URL + "/v1",
	}

	// 缺省端点没有 Key：missing_api_key，不发请求。
	out := must(c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, Provider: amaiv1.ModelProvider_MODEL_PROVIDER_OPENAI, OpenaiModel: "gpt-test",
	}})))
	if out.GetFailure().GetKind() != "missing_api_key" || *calls != 0 {
		t.Fatalf("no key: %v (%d calls)", out, *calls)
	}
	// 自定义端点（外部模型服务）不强制要求 Key：不带 Authorization 发出请求，由服务决定（这里要 Key → unauthorized）。
	out = must(c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: model})))
	if out.GetFailure().GetKind() != "unauthorized" || *calls != 1 {
		t.Fatalf("custom endpoint without a key: %v (%d calls)", out, *calls)
	}
	// 设置页里还没保存的 Key：用它，不写进凭据存储。
	out = must(c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: model, ApiKey: " sk-good-1234 "})))
	if s := out.GetSuccess(); s.GetModel() != "gpt-test" || s.GetInputTokens() != 12 || s.GetOutputTokens() != 1 {
		t.Fatalf("success = %v", out)
	}
	if _, ok := secrets.APIKey(h.secrets, secrets.NameOpenAI); ok {
		t.Fatal("the unsaved key was stored")
	}
	// 凭据存储里的 Key：错的 → unauthorized，带服务端的说明。
	if err := secrets.SetAPIKey(h.secrets, secrets.NameOpenAI, "sk-wrong"); err != nil {
		t.Fatal(err)
	}
	out = must(c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: model})))
	if f := out.GetFailure(); f.GetKind() != "unauthorized" || f.GetStatusCode() != 401 || !strings.Contains(f.GetDetail(), "Incorrect API key") {
		t.Fatalf("wrong key = %v", out)
	}
	if strings.Contains(h.logs.String(), "sk-wrong") || strings.Contains(h.logs.String(), "sk-good") {
		t.Fatal("a key leaked into the log")
	}

	// 未配置与 Claude 订阅不在这里测。
	for _, source := range []amaiv1.ModelSource{amaiv1.ModelSource_MODEL_SOURCE_UNSPECIFIED, amaiv1.ModelSource_MODEL_SOURCE_CLAUDE_CODE} {
		_, err := c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: &amaiv1.MemoryModelSettings{Source: source}}))
		expectCode(t, err, connect.CodeInvalidArgument)
	}
	// ChatGPT 订阅，Hub 没有会话：sign_in_required。
	out = must(c.accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: &amaiv1.MemoryModelSettings{
		Source: amaiv1.ModelSource_MODEL_SOURCE_CHATGPT_PLAN, ChatgptModel: "gpt-6.2-sol",
	}})))
	if out.GetFailure().GetKind() != "sign_in_required" {
		t.Fatalf("chatgpt without session = %v", out)
	}
	_, err := h.as("external:claude").accounts.TestModelConnection(ctx, req(&amaiv1.TestModelConnectionRequest{Model: model}))
	expectCode(t, err, connect.CodePermissionDenied)
}

func TestModelAccounts_DetectClaudeCode(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the stand-in for claude is a shell script (internal/claudecode runs real processes on Windows)")
	}
	work := filepath.Join(t.TempDir(), "claude-cli")
	h := newHarness(t, func(d *Deps) { d.DetectClaudeCode = DefaultClaudeCodeDetector(work) })
	ctx := context.Background()
	c := h.owner()

	program := filepath.Join(t.TempDir(), "claude")
	script := "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo '9.9.9 (Claude Code)'; exit 0; fi\n" +
		"echo '{\"loggedIn\": true, \"authMethod\": \"claude.ai\", \"subscriptionType\": \"max\"}'\n"
	if err := os.WriteFile(program, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	out := must(c.accounts.DetectClaudeCode(ctx, req(&amaiv1.DetectClaudeCodeRequest{ConfiguredPath: program})))
	if s := out.GetStatus(); s.GetExecutable() != program || s.GetVersion() != "9.9.9 (Claude Code)" || !s.GetLoggedIn() ||
		s.GetAuthMethod() != "claude.ai" || s.GetSubscriptionType() != "max" {
		t.Fatalf("status = %v", out)
	}
	missing := filepath.Join(t.TempDir(), "nope", "claude")
	out = must(c.accounts.DetectClaudeCode(ctx, req(&amaiv1.DetectClaudeCodeRequest{ConfiguredPath: missing})))
	if f := out.GetFailure(); f.GetKind() != "tool_not_found" || f.GetDetail() != missing {
		t.Fatalf("missing = %v", out)
	}
	_, err := h.as("assistant").accounts.DetectClaudeCode(ctx, req(&amaiv1.DetectClaudeCodeRequest{}))
	expectCode(t, err, connect.CodePermissionDenied)
}

func TestModelAccounts_DescribeMemoryEngine(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	c := h.owner()
	claude := &amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource_MODEL_SOURCE_API_KEY, AnthropicModel: " claude-sonnet-5-5 "}

	out := must(c.accounts.DescribeMemoryEngine(ctx, req(&amaiv1.DescribeMemoryEngineRequest{Model: claude})))
	if e := out.GetEngine(); !e.GetCloud() || e.GetPrincipalName() != "anthropic:claude-sonnet-5-5" || e.GetConfirmed() {
		t.Fatalf("engine = %v", out)
	}
	// 草稿不保存：当前设置仍是本机模型。
	settings := must(c.settings.GetSettings(ctx, req(&amaiv1.GetSettingsRequest{})))
	if settings.GetMemoryEngine().GetCloud() {
		t.Fatalf("the draft was saved: %v", settings)
	}
	// 确认过的引擎：confirmed；主体名与 UpdateSettings 之后 GetSettings 给出的相同。
	confirmed := "anthropic:claude-sonnet-5-5"
	_, err := h.store.UpdateSettings(ctx, settings.GetVersion(), func(s *store.HubSettings) error {
		s.ConfirmedCloudEngine = &confirmed
		return nil
	}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	out = must(c.accounts.DescribeMemoryEngine(ctx, req(&amaiv1.DescribeMemoryEngineRequest{Model: claude})))
	if !out.GetEngine().GetConfirmed() {
		t.Fatalf("engine = %v", out)
	}
	updated := must(c.settings.UpdateSettings(ctx, req(&amaiv1.UpdateSettingsRequest{
		Settings: &amaiv1.HostSettings{MemoryModel: claude}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"memory_model"}}, ExpectedVersion: settings.GetVersion() + 1,
	})))
	if updated.GetMemoryEngine().GetPrincipalName() != out.GetEngine().GetPrincipalName() {
		t.Fatalf("describe %v vs saved %v", out.GetEngine(), updated.GetMemoryEngine())
	}
	// 本机模型：不外发。
	out = must(c.accounts.DescribeMemoryEngine(ctx, req(&amaiv1.DescribeMemoryEngineRequest{Model: &amaiv1.MemoryModelSettings{}})))
	if out.GetEngine().GetCloud() || out.GetEngine().GetPrincipalName() != "" {
		t.Fatalf("local = %v", out)
	}
}
