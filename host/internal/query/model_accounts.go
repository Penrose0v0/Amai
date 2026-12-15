package query

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/agentmcp"
	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/chatgptplan"
	"github.com/Penrose0v0/Amai/host/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/host/internal/llm/modelconfig"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
)

// modelAccountService 是记忆模型来源的账户与检测（ModelAccountService）。全部方法只有 owner 能调用。
//
// 这些都在 Host 所在的机器上进行：ChatGPT 的令牌在 Host 的凭据存储里（与记忆生成、助手、按需分类共用的唯一会话），
// Claude Code 在 Host 所在机器上查找，测试连接从 Host 发出。日志只有方法名与错误类别。
type modelAccountService struct{ *server }

// defaultSignInTimeout 与 Swift 的 ChatGPTSession.signIn 相同。
const defaultSignInTimeout = 300 * time.Second

// connectionTestSystem / connectionTestUser 是测试连接的极小请求（AppModel.testConnection），不含任何记忆内容。
const (
	connectionTestSystem = "Reply with the single word OK."
	connectionTestUser   = "ping"
)

func accountToProto(status chatgptplan.Status) *amaiv1.ChatGPTAccount {
	return &amaiv1.ChatGPTAccount{
		SignedIn: status.SignedIn, Email: status.Email, PlanUsageGranted: status.PlanUsageGranted, NeedsWelcome: status.NeedsWelcome,
	}
}

// chatGPTSession 是 Host 里唯一的 ChatGPT 会话；没有时 UNAVAILABLE。
func (s modelAccountService) chatGPTSession() (*chatgptplan.Session, error) {
	if s.chatgpt == nil {
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("ChatGPT sign-in is not available on this host"))
	}
	return s.chatgpt, nil
}

// modelFailure 把模型调用或检测的错误归成 ModelCallFailure（只有类别、状态码与服务端的简短说明）。
func modelFailure(err error) *amaiv1.ModelCallFailure {
	var call *llm.CallError
	if errors.As(err, &call) {
		return &amaiv1.ModelCallFailure{Kind: string(call.Kind), StatusCode: int32(call.StatusCode), Detail: cloudhttp.MessageOf(err)}
	}
	if errors.Is(err, agentmcp.ErrToolNotFound) {
		return &amaiv1.ModelCallFailure{Kind: "tool_not_found"}
	}
	var unavailable *modelconfig.Unavailable
	if errors.As(err, &unavailable) {
		switch unavailable.Reason {
		case "no api key":
			return &amaiv1.ModelCallFailure{Kind: string(llm.KindMissingAPIKey)}
		case "no chatgpt model":
			return &amaiv1.ModelCallFailure{Kind: string(llm.KindMissingModel)}
		case "no chatgpt session":
			return &amaiv1.ModelCallFailure{Kind: string(llm.KindSignInRequired)}
		}
		return &amaiv1.ModelCallFailure{Kind: string(llm.KindOther), Detail: unavailable.Reason}
	}
	var transient llm.Transient
	if errors.As(err, &transient) {
		return &amaiv1.ModelCallFailure{Kind: string(llm.KindStreamInterrupted)}
	}
	return &amaiv1.ModelCallFailure{Kind: string(llm.KindOther)}
}

// accountError 把会话的错误换成 connect 的错误码：需要登录 → FAILED_PRECONDITION（或 UNAUTHENTICATED，见调用方），
// 调用方取消 / 超时照常，其余（网络、服务端）→ UNAVAILABLE。说明里只有类别。
func (s modelAccountService) accountError(method string, err error, signInRequired connect.Code) error {
	switch {
	case errors.Is(err, context.Canceled):
		return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
	case errors.Is(err, context.DeadlineExceeded):
		return connect.NewError(connect.CodeDeadlineExceeded, errors.New("timed out waiting for the browser"))
	}
	var call *llm.CallError
	if errors.As(err, &call) {
		message := string(call.Kind)
		if detail := cloudhttp.MessageOf(err); detail != "" {
			message += ": " + detail
		}
		switch call.Kind {
		case llm.KindSignInRequired:
			return connect.NewError(signInRequired, errors.New(message))
		case llm.KindBadRequest, llm.KindInvalidResponse, llm.KindPlanNotEligible, llm.KindUnauthorized:
			return connect.NewError(connect.CodeFailedPrecondition, errors.New(message))
		default:
			return connect.NewError(connect.CodeUnavailable, errors.New(message))
		}
	}
	s.log.Warn("query: model account request failed", "method", method, "error_type", errorType(err))
	return connect.NewError(connect.CodeUnavailable, errors.New("the request could not be completed"))
}

func (s modelAccountService) GetChatGPTAccount(
	ctx context.Context, _ *connect.Request[amaiv1.GetChatGPTAccountRequest],
) (*connect.Response[amaiv1.GetChatGPTAccountResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	session, err := s.chatGPTSession()
	if err != nil {
		return nil, err
	}
	return connectResponse(&amaiv1.GetChatGPTAccountResponse{
		Account: accountToProto(session.Status()), ManageUsageUrl: session.Config().ManageUsageURL,
	}), nil
}

// SignInChatGPT：回调监听开在 Host 所在机器的 127.0.0.1 上（SIWC 要求浏览器回调到 127.0.0.1），所以只在 Client 与 Host
// 同机时可用。流的第一条是授权页地址，最后一条是登录后的状态。客户端断开即放弃（监听随之关闭）。
func (s modelAccountService) SignInChatGPT(
	ctx context.Context, req *connect.Request[amaiv1.SignInChatGPTRequest], stream *connect.ServerStream[amaiv1.SignInChatGPTResponse],
) error {
	if err := s.owner(ctx); err != nil {
		return err
	}
	session, err := s.chatGPTSession()
	if err != nil {
		return err
	}
	timeout := defaultSignInTimeout
	if seconds := req.Msg.GetTimeoutSeconds(); seconds > 0 {
		timeout = time.Duration(seconds) * time.Second
	} else if seconds < 0 {
		return invalid("timeout_seconds must not be negative")
	}
	config := session.Config()
	loopback, err := chatgptplan.ListenLoopback(config.PreferredPort, config.CallbackPath)
	if err != nil {
		s.log.Warn("query: chatgpt sign-in could not listen for the callback", "error_type", errorType(err))
		return connect.NewError(connect.CodeUnavailable, errors.New("the sign-in callback port could not be opened on the host"))
	}
	defer loopback.Close()
	start, err := session.BeginSignIn(loopback.RedirectURI())
	if err != nil {
		return s.accountError("SignInChatGPT", err, connect.CodeUnauthenticated)
	}
	if err := stream.Send(&amaiv1.SignInChatGPTResponse{Event: &amaiv1.SignInChatGPTResponse_AuthorizeUrl{AuthorizeUrl: start.AuthorizeURL}}); err != nil {
		return connect.NewError(connect.CodeCanceled, errors.New("the client went away"))
	}
	// 等待的上限由 ctx 给出（超过时 DEADLINE_EXCEEDED）；回环监听自己的计时器留一点余量，不会先到。
	waitCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	callback, err := loopback.Wait(waitCtx, timeout+time.Minute)
	if err != nil {
		if ctx.Err() != nil {
			return connect.NewError(connect.CodeCanceled, errors.New("canceled"))
		}
		return s.accountError("SignInChatGPT", err, connect.CodeUnauthenticated)
	}
	status, err := session.CompleteSignIn(ctx, callback)
	if err != nil {
		return s.accountError("SignInChatGPT", err, connect.CodeUnauthenticated)
	}
	s.log.Info("query: chatgpt signed in")
	return stream.Send(&amaiv1.SignInChatGPTResponse{Event: &amaiv1.SignInChatGPTResponse_Account{Account: accountToProto(status)}})
}

func (s modelAccountService) SignOutChatGPT(
	ctx context.Context, _ *connect.Request[amaiv1.SignOutChatGPTRequest],
) (*connect.Response[amaiv1.SignOutChatGPTResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	session, err := s.chatGPTSession()
	if err != nil {
		return nil, err
	}
	revoked := session.SignOut(ctx)
	return connectResponse(&amaiv1.SignOutChatGPTResponse{Revoked: revoked, Account: accountToProto(session.Status())}), nil
}

func (s modelAccountService) ListChatGPTModels(
	ctx context.Context, _ *connect.Request[amaiv1.ListChatGPTModelsRequest],
) (*connect.Response[amaiv1.ListChatGPTModelsResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	session, err := s.chatGPTSession()
	if err != nil {
		return nil, err
	}
	models, err := session.ListModels(ctx)
	if err != nil {
		return nil, s.accountError("ListChatGPTModels", err, connect.CodeFailedPrecondition)
	}
	out := &amaiv1.ListChatGPTModelsResponse{}
	for _, m := range models {
		out.Models = append(out.Models, &amaiv1.ChatGPTModel{Slug: m.Slug, DisplayName: m.DisplayName})
	}
	return connectResponse(out), nil
}

func (s modelAccountService) MarkChatGPTWelcomed(
	ctx context.Context, _ *connect.Request[amaiv1.MarkChatGPTWelcomedRequest],
) (*connect.Response[amaiv1.MarkChatGPTWelcomedResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	session, err := s.chatGPTSession()
	if err != nil {
		return nil, err
	}
	if err := session.MarkWelcomed(); err != nil {
		s.log.Error("query: chatgpt credential write failed", "error_type", errorType(err))
		return nil, connect.NewError(connect.CodeInternal, errors.New("the sign-in state could not be saved"))
	}
	return connectResponse(&amaiv1.MarkChatGPTWelcomedResponse{Account: accountToProto(session.Status())}), nil
}

// DefaultClaudeCodeDetector 在本机查找 Claude Code（设置里的路径优先，否则常见位置）并读取登录状态。
// workingDirectory 是运行 `claude` 的目录（不存在时创建）。对应 AppModel.claudeCodeStatus。
func DefaultClaudeCodeDetector(workingDirectory string) func(ctx context.Context, configuredPath string) (agentmcp.Status, error) {
	return func(ctx context.Context, configuredPath string) (agentmcp.Status, error) {
		executable, ok := agentmcp.Locate(configuredPath, "")
		if !ok {
			return agentmcp.Status{}, agentmcp.ErrToolNotFound
		}
		return agentmcp.QueryStatus(ctx, executable, workingDirectory)
	}
}

func (s modelAccountService) DetectClaudeCode(
	ctx context.Context, req *connect.Request[amaiv1.DetectClaudeCodeRequest],
) (*connect.Response[amaiv1.DetectClaudeCodeResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	detect := s.claudeCode
	if detect == nil {
		detect = DefaultClaudeCodeDetector(filepath.Join(os.TempDir(), "amai-claude-cli"))
	}
	status, err := detect(ctx, req.Msg.GetConfiguredPath())
	if err != nil {
		if ctx.Err() != nil {
			return nil, s.fail("DetectClaudeCode", ctx.Err())
		}
		failure := &amaiv1.ModelCallFailure{Kind: "local"}
		if errors.Is(err, agentmcp.ErrToolNotFound) {
			failure = &amaiv1.ModelCallFailure{Kind: "tool_not_found", Detail: strings.TrimSpace(req.Msg.GetConfiguredPath())}
		}
		return connectResponse(&amaiv1.DetectClaudeCodeResponse{Result: &amaiv1.DetectClaudeCodeResponse_Failure{Failure: failure}}), nil
	}
	return connectResponse(&amaiv1.DetectClaudeCodeResponse{Result: &amaiv1.DetectClaudeCodeResponse_Status{Status: &amaiv1.ClaudeCodeStatus{
		Executable: status.Executable, Version: status.Version, LoggedIn: status.LoggedIn,
		AuthMethod: status.AuthMethod, SubscriptionType: status.SubscriptionType,
	}}}), nil
}

// keyOverride 是只有一个 API Key 的凭据存储：测试连接用设置页里还没保存的输入，不写进 Host 的凭据存储。
type keyOverride struct {
	secrets.Store
	name, key string
}

func (k keyOverride) Get(name string) ([]byte, error) {
	if name == k.name {
		return []byte(k.key), nil
	}
	return k.Store.Get(name)
}

func (s modelAccountService) TestModelConnection(
	ctx context.Context, req *connect.Request[amaiv1.TestModelConnectionRequest],
) (*connect.Response[amaiv1.TestModelConnectionResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	config, _, err := modelFromProto(req.Msg.GetModel())
	if err != nil {
		return nil, err
	}
	if config.Mode != modelconfig.ModeAPIKey && config.Mode != modelconfig.ModeChatGPTPlan {
		return nil, invalid("only API key and ChatGPT sources can be tested here (local models: the inference service; Claude: DetectClaudeCode)")
	}
	deps := modelconfig.Dependencies{Secrets: s.secrets, ChatGPT: s.chatgpt}
	if s.modelDeps != nil {
		deps = s.modelDeps()
	}
	if key := strings.TrimSpace(req.Msg.GetApiKey()); key != "" && config.Mode == modelconfig.ModeAPIKey {
		base := deps.Secrets
		if base == nil {
			base = secrets.NewMemory()
		}
		deps.Secrets = keyOverride{Store: base, name: string(config.Provider), key: key}
	}
	fail := func(err error) (*connect.Response[amaiv1.TestModelConnectionResponse], error) {
		if ctx.Err() != nil {
			return nil, s.fail("TestModelConnection", ctx.Err())
		}
		return connectResponse(&amaiv1.TestModelConnectionResponse{Result: &amaiv1.TestModelConnectionResponse_Failure{Failure: modelFailure(err)}}), nil
	}
	selection, err := modelconfig.Select(config, deps)
	if err != nil {
		return fail(err)
	}
	if selection.Model == nil {
		return fail(&modelconfig.Unavailable{Reason: "no chat model"})
	}
	var usage llm.Usage
	for event, err := range selection.Model.Stream(ctx, llm.Request{
		System: connectionTestSystem, Messages: []llm.Message{llm.UserMessage(connectionTestUser)}, MaxTokens: 16, Ephemeral: true,
	}) {
		if err != nil {
			return fail(err)
		}
		switch e := event.(type) {
		case llm.UsageUpdate:
			usage = e.Usage
		case llm.Finished:
			if e.Usage != (llm.Usage{}) {
				usage = e.Usage
			}
		}
	}
	model := selection.Model.Identifier()
	if _, name, ok := strings.Cut(model, ":"); ok {
		model = name
	}
	return connectResponse(&amaiv1.TestModelConnectionResponse{Result: &amaiv1.TestModelConnectionResponse_Success{Success: &amaiv1.TestModelConnectionSuccess{
		Model: model, InputTokens: int32(usage.InputTokens), OutputTokens: int32(usage.OutputTokens),
	}}}), nil
}

func (s modelAccountService) DescribeMemoryEngine(
	ctx context.Context, req *connect.Request[amaiv1.DescribeMemoryEngineRequest],
) (*connect.Response[amaiv1.DescribeMemoryEngineResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	config, tag, err := modelFromProto(req.Msg.GetModel())
	if err != nil {
		return nil, err
	}
	snap, err := s.store.Settings(ctx)
	if err != nil {
		return nil, s.fail("DescribeMemoryEngine", err)
	}
	// 与 GetSettings 的 memory_engine 同一个推导：把草稿放进当前设置的副本里，不保存。
	draft := snap.Settings
	if draft.MemoryModel, err = marshalModel(config); err != nil {
		return nil, s.fail("DescribeMemoryEngine", err)
	}
	draft.LocalModelTag = tag
	return connectResponse(&amaiv1.DescribeMemoryEngineResponse{Engine: memoryEngine(draft)}), nil
}
