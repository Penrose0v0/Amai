package chatgptplan

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
)

// Status 是会话的登录状态。对应 ChatGPTSession.Status。
type Status struct {
	SignedIn         bool
	Email            string
	PlanUsageGranted bool
	NeedsWelcome     bool
}

// Session 是一个 ChatGPT 账户的 SIWC 会话：登录、令牌刷新、退出登录、模型列表。
// 令牌记录与本机 host ID 存在 secrets.Store 里。对应 ChatGPTSession（Swift 里是 actor）。
//
// **单一持有者**：刷新令牌是轮换的——每次刷新都会让旧的刷新令牌作废。同一份令牌记录只能由一个 Session 持有：
// 另一个进程（或另一个 Session）刷新一次，这里手上的刷新令牌就失效了。Host 进程里只创建一个 Session，
// 所有用到 ChatGPT 订阅的地方（记忆生成、助手、隐私分类）共用它；旧的 App 与 Host 不能同时持有同一份记录。
//
// **刷新的串行化**：同一时刻只有一次刷新在进行，其他调用方等它的结果（refreshed）。刷新不随发起它的调用方取消：
// 请求一旦发出，服务端可能已经轮换了令牌，必须等到响应并把新的刷新令牌存下来。
type Session struct {
	config    Configuration
	store     secrets.Store
	endpoints endpoints
	now       func() time.Time
	sleep     func(context.Context, time.Duration)

	mu         sync.Mutex
	credential *Credential
	refreshing *refreshCall
	pending    *pendingSignIn
}

type refreshCall struct {
	done       chan struct{}
	credential Credential
	err        error
}

// SessionOption 配置 Session。
type SessionOption func(*Session)

// WithHTTPClient 指定访问授权服务与模型列表用的 HTTP 客户端（缺省不带总超时、不跟随重定向；每个请求另有 30 秒的上限）。
func WithHTTPClient(client *http.Client) SessionOption {
	return func(s *Session) { s.endpoints.http = client }
}

// WithClock 指定时钟（测试用）。
func WithClock(now func() time.Time) SessionOption { return func(s *Session) { s.now = now } }

// WithSleep 指定等待的方式（测试用：退出登录时撤销失败的重试间隔）。
func WithSleep(sleep func(context.Context, time.Duration)) SessionOption {
	return func(s *Session) { s.sleep = sleep }
}

// 不跟随重定向：令牌端点的请求正文里有刷新令牌与授权码（见 cloudhttp.NewHTTPClient）。
var defaultHTTPClient = cloudhttp.NewHTTPClient()

// NewSession 创建会话，并从 store 里读出已有的令牌记录（读不出来就是未登录）。
func NewSession(config Configuration, store secrets.Store, options ...SessionOption) *Session {
	s := &Session{
		config: config, store: store, endpoints: endpoints{config: config, http: defaultHTTPClient}, now: time.Now,
		sleep: func(ctx context.Context, d time.Duration) {
			timer := time.NewTimer(d)
			defer timer.Stop()
			select {
			case <-timer.C:
			case <-ctx.Done():
			}
		},
	}
	for _, option := range options {
		option(s)
	}
	if data, err := store.Get(secrets.NameChatGPTCredential); err == nil {
		var credential Credential
		if json.Unmarshal(data, &credential) == nil {
			s.credential = &credential
		}
	}
	return s
}

// Config 返回会话的配置。
func (s *Session) Config() Configuration { return s.config }

// Status 返回登录状态。
func (s *Session) Status() Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.statusLocked()
}

func (s *Session) statusLocked() Status {
	if s.credential == nil {
		return Status{}
	}
	signedIn := s.credential.IsSignedIn()
	return Status{
		SignedIn: signedIn, Email: s.credential.Email,
		PlanUsageGranted: slices.Contains(s.credential.Scopes, s.config.PlanScope),
		NeedsWelcome:     signedIn && !s.credential.Welcomed,
	}
}

// HostID 是本机稳定的 `ext_agent_host_id`（`urn:uuid:…`）：首次登录前生成并永久保存，退出登录也不变。
func (s *Session) HostID() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.hostIDLocked()
}

func (s *Session) hostIDLocked() (string, error) {
	if data, err := s.store.Get(secrets.NameChatGPTHostID); err == nil && len(data) > 0 {
		return string(data), nil
	}
	var raw [16]byte
	_, _ = rand.Read(raw[:])
	raw[6] = raw[6]&0x0F | 0x40 // 版本 4
	raw[8] = raw[8]&0x3F | 0x80 // RFC 4122 变体
	text := hex.EncodeToString(raw[:])
	id := "urn:uuid:" + text[0:8] + "-" + text[8:12] + "-" + text[12:16] + "-" + text[16:20] + "-" + text[20:32]
	if err := s.store.Set(secrets.NameChatGPTHostID, []byte(id)); err != nil {
		return "", err
	}
	return id, nil
}

func signInRequired(reason string) *llm.CallError {
	return cloudhttp.CallError(llm.KindSignInRequired, 0, reason)
}

// MARK: 登录
//
// Swift 的 signIn 是一个函数：启动回调服务 → 打开授权页 → 等回调 → 换令牌。浏览器与回环回调必须在用户面前的那台机器上，
// 而令牌只能由 Host 持有，所以这里拆成可以由上层驱动的两步：
//
//  1. BeginSignIn(redirectURI)：生成 PKCE、state、nonce，返回要在浏览器里打开的授权页地址。
//  2. CompleteSignIn(回调的查询参数)：校验 state 与 client ID，用授权码换令牌，校验 ID token，保存。
//
// 两种部署形态都用这两步：
//   - Host 与浏览器在同一台机器：SignIn 一步做完（Host 自己起回环监听 Loopback，由调用方给出"打开浏览器"的办法）。
//   - Host 在别的机器：Client 在自己的机器上监听 `http://127.0.0.1:<端口>/auth/callback`，把这个地址交给 Host 的
//     BeginSignIn，打开返回的授权页；浏览器回调到 Client 之后，Client 把回调的查询参数原样交给 Host 的 CompleteSignIn。
//     授权码只有配上 Host 手里的 code_verifier 才能换到令牌，令牌不经过 Client。

// 一次登录从开始到完成最多多久（Swift 的 signIn 缺省等 300 秒）。
const signInTTL = 10 * time.Minute

type pendingSignIn struct {
	state, nonce, verifier, redirectURI, hostID string
	// 开始时已有的 client ID（为空表示首次注册）。
	existingClient string
	expires        time.Time
}

// SignInStart 是 BeginSignIn 的结果。
type SignInStart struct {
	// 要在用户的浏览器里打开的授权页。
	AuthorizeURL string
	// 这次登录的 state：回调里必须带回同样的值。
	State string
	// 过了这个时间还没有完成，这次登录作废。
	ExpiresAt time.Time
}

// BeginSignIn 开始一次登录。redirectURI 必须是 `http://127.0.0.1:<端口><CallbackPath>`
// （SIWC 要求回调到 127.0.0.1，不能用 localhost），并且在打开授权页之前就已经在监听。
// 同一时刻只有一次登录在进行：再次调用会让上一次作废。
func (s *Session) BeginSignIn(redirectURI string) (SignInStart, error) {
	if !s.validRedirect(redirectURI) {
		return SignInStart{}, cloudhttp.CallError(llm.KindBadRequest, 0, "redirect URI must be http://127.0.0.1:<port>"+s.config.CallbackPath)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	host, err := s.hostIDLocked()
	if err != nil {
		return SignInStart{}, &llm.CallError{Kind: llm.KindOther, Err: err}
	}
	pending := &pendingSignIn{
		state: RandomURLSafe(32), nonce: RandomURLSafe(32), verifier: RandomURLSafe(48),
		redirectURI: redirectURI, hostID: host, expires: s.now().Add(signInTTL),
	}
	parameters := AuthorizeParameters{
		HostID: host, RedirectURI: redirectURI, State: pending.state, Nonce: pending.nonce,
		CodeChallenge: Challenge(pending.verifier),
	}
	if s.credential != nil && s.credential.ClientID != "" {
		pending.existingClient = s.credential.ClientID
		parameters.ClientID = s.credential.ClientID
		parameters.IDTokenHint = s.credential.IDToken
		parameters.LoginHint = s.credential.Email
	}
	s.pending = pending
	return SignInStart{AuthorizeURL: s.config.AuthorizeURL(parameters), State: pending.state, ExpiresAt: pending.expires}, nil
}

func (s *Session) validRedirect(redirectURI string) bool {
	parsed, err := url.Parse(redirectURI)
	if err != nil || parsed.Scheme != "http" || parsed.Hostname() != "127.0.0.1" || parsed.Path != s.config.CallbackPath ||
		parsed.RawQuery != "" || parsed.Fragment != "" || parsed.User != nil {
		return false
	}
	port, err := strconv.Atoi(parsed.Port())
	return err == nil && port > 0 && port < 65536
}

// CompleteSignIn 用授权回调的查询参数（`code`、`state`、`client_id`，或 `error`）完成登录。
// 对应 ChatGPTSession.signIn 在收到回调之后的部分。
//
// state 对不上时这次登录保持等待（别的进程也能往回调端口发请求，伪造的回调不应该让真正的登录作废）；
// state 对上之后，无论成败这次登录都结束，授权码不会被用第二次。
func (s *Session) CompleteSignIn(ctx context.Context, callback url.Values) (Status, error) {
	s.mu.Lock()
	pending := s.pending
	if pending == nil || !s.now().Before(pending.expires) {
		s.pending = nil
		s.mu.Unlock()
		return Status{}, signInRequired("no sign-in in progress")
	}
	if callback.Get("state") != pending.state {
		s.mu.Unlock()
		return Status{}, signInRequired("state mismatch")
	}
	s.pending = nil
	previous := s.credential
	s.mu.Unlock()

	if failure := callback.Get("error"); failure != "" {
		// access_denied：用户在浏览器中取消了授权。只带固定的短代码。
		if failure != "access_denied" {
			failure = "authorization_failed"
		}
		return Status{}, signInRequired(failure)
	}
	code := callback.Get("code")
	if code == "" {
		return Status{}, signInRequired("callback without code")
	}
	clientID := pending.existingClient
	returned := callback.Get("client_id")
	if clientID != "" {
		if returned != "" && returned != clientID {
			return Status{}, signInRequired("callback returned a different client ID")
		}
	} else {
		if returned == "" || returned == s.config.DynamicClientID {
			return Status{}, signInRequired("registration returned no client ID")
		}
		clientID = returned
	}

	tokens, err := s.endpoints.exchange(ctx, code, pending.verifier, clientID, pending.redirectURI)
	if err != nil {
		return Status{}, ctxOr(ctx, err)
	}
	if tokens.IDToken == nil || tokens.RefreshToken == nil {
		return Status{}, &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	keys, err := s.endpoints.jwks(ctx)
	if err != nil {
		return Status{}, ctxOr(ctx, err)
	}
	claims, err := ValidateIDToken(*tokens.IDToken, keys, s.config.Issuer, clientID, pending.nonce, s.now())
	if err != nil {
		return Status{}, &llm.CallError{Kind: llm.KindSignInRequired, Err: err}
	}

	now := s.now()
	credential := &Credential{
		Email: claims.Email, Subject: claims.Subject, ClientID: clientID, HostID: pending.hostID,
		IDToken: *tokens.IDToken, AccessToken: *tokens.AccessToken, RefreshToken: *tokens.RefreshToken,
		ExpiresAt: Timestamp{now.Add(expiresIn(tokens))}, Scopes: scopes(tokens.Scope), SavedAt: Timestamp{now},
		// 换了账户就重新显示首次登录说明。
		Welcomed: previous != nil && previous.Subject == claims.Subject && previous.Welcomed,
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.credential = credential
	if err := s.saveLocked(); err != nil {
		return Status{}, &llm.CallError{Kind: llm.KindOther, Err: err}
	}
	return s.statusLocked(), nil
}

func expiresIn(tokens TokenResponse) time.Duration {
	if tokens.ExpiresIn != nil {
		return time.Duration(*tokens.ExpiresIn) * time.Second
	}
	return time.Hour
}

func scopes(scope *string) []string {
	if scope == nil {
		return []string{}
	}
	parts := strings.FieldsFunc(*scope, func(r rune) bool { return r == ' ' })
	if parts == nil {
		parts = []string{}
	}
	return parts
}

// ctxOr：调用方自己取消时给出 ctx 的错误。
func ctxOr(ctx context.Context, err error) error {
	if cause := ctx.Err(); cause != nil {
		return cause
	}
	return err
}

// SignIn 是 Host 与浏览器在同一台机器时的一步登录：启动回环回调监听 → BeginSignIn → 用 openURL 打开授权页 →
// 等回调 → CompleteSignIn。对应 ChatGPTSession.signIn。timeout 是等用户在浏览器里完成授权的上限（Swift 缺省 300 秒）。
func (s *Session) SignIn(ctx context.Context, openURL func(authorizeURL string), timeout time.Duration) (Status, error) {
	loopback, err := ListenLoopback(s.config.PreferredPort, s.config.CallbackPath)
	if err != nil {
		return Status{}, &llm.CallError{Kind: llm.KindOther, Err: err}
	}
	defer loopback.Close()
	start, err := s.BeginSignIn(loopback.RedirectURI())
	if err != nil {
		return Status{}, err
	}
	openURL(start.AuthorizeURL)
	callback, err := loopback.Wait(ctx, timeout)
	if err != nil {
		return Status{}, err
	}
	return s.CompleteSignIn(ctx, callback)
}

// MarkWelcomed：首次登录说明已被用户关闭（"Got it"）。
func (s *Session) MarkWelcomed() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.credential == nil {
		return nil
	}
	s.credential.Welcomed = true
	return s.saveLocked()
}

// MARK: 令牌

// AccessTokenForInference 给出用于推理的访问令牌：到期前 5 分钟内自动刷新；未登录、或登录时没有授予套餐用量时报错。
func (s *Session) AccessTokenForInference(ctx context.Context) (string, error) {
	s.mu.Lock()
	current := s.credential
	if current == nil || !current.IsSignedIn() {
		s.mu.Unlock()
		return "", signInRequired("not signed in")
	}
	if !slices.Contains(current.Scopes, s.config.PlanScope) {
		s.mu.Unlock()
		return "", cloudhttp.CallError(llm.KindPlanNotEligible, 0, "plan usage was not granted at sign-in")
	}
	if current.ExpiresAt.Sub(s.now()) > 300*time.Second {
		token := current.AccessToken
		s.mu.Unlock()
		return token, nil
	}
	s.mu.Unlock()
	return s.refreshed(ctx)
}

// ForceRefresh 强制刷新（收到 401 后使用一次），返回新的访问令牌。
func (s *Session) ForceRefresh(ctx context.Context) (string, error) {
	return s.refreshed(ctx)
}

// refreshed 返回刷新之后的访问令牌。已经有一次刷新在进行时等它的结果，不再发第二次。
func (s *Session) refreshed(ctx context.Context) (string, error) {
	s.mu.Lock()
	call := s.refreshing
	if call == nil {
		if s.credential == nil || !s.credential.IsSignedIn() {
			s.mu.Unlock()
			return "", signInRequired("not signed in")
		}
		call = &refreshCall{done: make(chan struct{})}
		s.refreshing = call
		// 不随调用方取消：见 Session 的说明。请求自己有 30 秒的上限。
		go s.refresh(context.WithoutCancel(ctx), call, *s.credential)
	}
	s.mu.Unlock()
	select {
	case <-call.done:
		if call.err != nil {
			return "", call.err
		}
		return call.credential.AccessToken, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (s *Session) refresh(ctx context.Context, call *refreshCall, current Credential) {
	tokens, err := s.endpoints.refresh(ctx, current.ClientID, current.RefreshToken)
	s.mu.Lock()
	defer s.mu.Unlock()
	defer close(call.done)
	s.refreshing = nil
	if err != nil {
		var failure *llm.CallError
		if errors.As(err, &failure) && failure.Kind == llm.KindSignInRequired && s.credential != nil {
			// 终止性刷新错误：清除不可用的令牌，保留 client ID 与 host ID 供重新授权。
			s.credential.AccessToken = ""
			s.credential.RefreshToken = ""
			_ = s.saveLocked()
		}
		call.err = err
		return
	}
	next := current
	next.AccessToken = *tokens.AccessToken
	if tokens.RefreshToken != nil {
		next.RefreshToken = *tokens.RefreshToken
	}
	if tokens.IDToken != nil {
		next.IDToken = *tokens.IDToken
	}
	if tokens.Scope != nil {
		next.Scopes = scopes(tokens.Scope)
	}
	now := s.now()
	next.ExpiresAt = Timestamp{now.Add(expiresIn(tokens))}
	next.SavedAt = Timestamp{now}
	s.credential = &next
	call.credential = next
	if err := s.saveLocked(); err != nil {
		// 新的刷新令牌没能存下来：这次运行里还能用，但进程重启之后存储里的旧令牌已经作废。
		call.err = &llm.CallError{Kind: llm.KindOther, Err: err}
	}
}

// MARK: 退出登录

// SignOut 撤销刷新令牌并清除本地令牌（保留签发的 client ID 以便下次登录复用）。
// 返回 false 表示撤销未确认，界面需提示用户到 ChatGPT 设置中断开 Amai。
func (s *Session) SignOut(ctx context.Context) bool {
	s.mu.Lock()
	if s.credential == nil {
		s.mu.Unlock()
		return true
	}
	current := *s.credential
	s.mu.Unlock()

	revoked := !current.IsSignedIn()
	if current.IsSignedIn() {
		for attempt := range 3 {
			if err := s.endpoints.revoke(ctx, current.ClientID, current.RefreshToken); err == nil {
				revoked = true
				break
			}
			if attempt < 2 {
				s.sleep(ctx, time.Duration(attempt+1)*time.Second)
			}
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.credential != nil {
		s.credential.AccessToken = ""
		s.credential.RefreshToken = ""
		_ = s.saveLocked()
	}
	return revoked
}

// MARK: 模型列表

// ListModels 对应 `GET {APIBase}/models`，保留 `visibility == "list"` 的模型。
func (s *Session) ListModels(ctx context.Context) ([]PlanModel, error) {
	token, err := s.AccessTokenForInference(ctx)
	if err != nil {
		return nil, err
	}
	status, data, err := s.endpoints.do(ctx, http.MethodGet, cloudhttp.JoinURL(s.config.APIBase, "models"), "", token)
	if err != nil {
		return nil, ctxOr(ctx, err)
	}
	if status != http.StatusOK {
		return nil, mapError(status, data)
	}
	object, _ := cloudhttp.ParseObject(string(data))
	list, ok := cloudhttp.Objects(object, "models")
	if !ok {
		list, _ = cloudhttp.Objects(object, "data")
	}
	models := []PlanModel{}
	for _, item := range list {
		slug, ok := cloudhttp.String(item, "slug")
		if !ok {
			if slug, ok = cloudhttp.String(item, "id"); !ok {
				continue
			}
		}
		if visibility, ok := cloudhttp.String(item, "visibility"); ok && visibility != "list" {
			continue
		}
		name, ok := cloudhttp.String(item, "display_name")
		if !ok {
			name = slug
		}
		models = append(models, PlanModel{Slug: slug, DisplayName: name})
	}
	return models, nil
}

// ImportFromDevice 接管时把同机 Swift 应用钥匙串里的 ChatGPT 登录（ChatGPTSession 的 credential 与 host-id，格式相同）
// 写进 Host 的凭据存储。Host 已经有自己的登录或 host-id 时对应的一项不动（Host 为准）；credential 不是有效的已登录状态时不导入。
// 返回实际导入了哪几项（只有名字）。
func (s *Session) ImportFromDevice(credential, hostID []byte) ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var imported []string
	if len(hostID) > 0 {
		if existing, err := s.store.Get(secrets.NameChatGPTHostID); err != nil || len(existing) == 0 {
			if err := s.store.Set(secrets.NameChatGPTHostID, hostID); err != nil {
				return imported, err
			}
			imported = append(imported, secrets.NameChatGPTHostID)
		}
	}
	if len(credential) > 0 && s.credential == nil {
		var parsed Credential
		if err := json.Unmarshal(credential, &parsed); err != nil || !parsed.IsSignedIn() {
			return imported, nil
		}
		s.credential = &parsed
		if err := s.saveLocked(); err != nil {
			s.credential = nil
			return imported, err
		}
		imported = append(imported, secrets.NameChatGPTCredential)
	}
	return imported, nil
}

func (s *Session) saveLocked() error {
	if s.credential == nil {
		return nil
	}
	data, err := json.Marshal(s.credential)
	if err != nil {
		return err
	}
	return s.store.Set(secrets.NameChatGPTCredential, data)
}
