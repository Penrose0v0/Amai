package chatgptplan

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
)

// 移植自 Tests/AmaiCloudTests/SubscriptionTests.swift 的 SIWC 与会话部分。授权服务、令牌端点与 API 都是本机的假服务端；
// 没有任何请求发往真实的 OpenAI 服务。

// MARK: 测试用的 RSA 密钥与 JWT（对应 TestSigner）

type signer struct {
	key *rsa.PrivateKey
}

var (
	signerOnce   sync.Once
	sharedSigner signer
)

// 生成 2048 位的密钥要一点时间，整个测试包共用一把。
func testSigner(t testing.TB) signer {
	t.Helper()
	signerOnce.Do(func() {
		key, err := rsa.GenerateKey(rand.Reader, 2048)
		if err != nil {
			t.Fatal(err)
		}
		sharedSigner = signer{key: key}
	})
	return sharedSigner
}

func newSigner(t testing.TB) signer {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	return signer{key: key}
}

func (s signer) jwk() JWK {
	kid, alg := "test-key", "RS256"
	n := base64.RawURLEncoding.EncodeToString(s.key.N.Bytes())
	e := base64.RawURLEncoding.EncodeToString(big.NewInt(int64(s.key.E)).Bytes())
	return JWK{Kty: "RSA", Kid: &kid, N: &n, E: &e, Alg: &alg}
}

func (s signer) jwksJSON() string {
	data, _ := json.Marshal(map[string]any{"keys": []JWK{s.jwk()}})
	return string(data)
}

func (s signer) token(claims map[string]any) string {
	header, _ := json.Marshal(map[string]any{"alg": "RS256", "kid": "test-key", "typ": "JWT"})
	payload, _ := json.Marshal(claims)
	signingInput := base64.RawURLEncoding.EncodeToString(header) + "." + base64.RawURLEncoding.EncodeToString(payload)
	digest := sha256.Sum256([]byte(signingInput))
	signature, _ := rsa.SignPKCS1v15(rand.Reader, s.key, crypto.SHA256, digest[:])
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(signature)
}

func claims(audience, nonce string, expiry time.Time) map[string]any {
	return map[string]any{
		"iss": "https://auth.openai.com", "aud": audience, "sub": "user-123", "email": "test@example.com",
		"nonce": nonce, "exp": float64(expiry.Unix()), "iat": float64(time.Now().Unix()),
	}
}

const fullScope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

// MARK: 假的授权服务 + API

type logged struct {
	Path string
	Body string
	Auth string
}

// fakeOpenAI 按路径返回响应，并记下请求（对应 RoutedURLProtocol）。
type fakeOpenAI struct {
	*httptest.Server
	mu      sync.Mutex
	log     []logged
	handler func(request logged) (int, string)
	signer  signer
}

func newFakeOpenAI(t testing.TB, handler func(request logged) (int, string)) *fakeOpenAI {
	t.Helper()
	fake := &fakeOpenAI{handler: handler, signer: testSigner(t)}
	fake.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		request := logged{Path: r.URL.Path, Body: string(body), Auth: r.Header.Get("authorization")}
		fake.mu.Lock()
		fake.log = append(fake.log, request)
		handler := fake.handler
		fake.mu.Unlock()
		status, text := 404, "{}"
		// 发现文档、JWKS 与撤销端点（对应 discoveryRoutes）。
		switch r.URL.Path {
		case "/.well-known/openid-configuration":
			status, text = 200, fmt.Sprintf(`{"jwks_uri":"%s/test-jwks","revocation_endpoint":"%s/test-revoke"}`, fake.URL, fake.URL)
		case "/test-jwks":
			status, text = 200, fake.signer.jwksJSON()
		case "/test-revoke":
			status, text = 200, ""
		}
		if handler != nil {
			if s, body := handler(request); s != 0 {
				status, text = s, body
			}
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, text)
	}))
	t.Cleanup(fake.Close)
	return fake
}

func (f *fakeOpenAI) setHandler(handler func(request logged) (int, string)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.handler = handler
	f.log = nil
}

func (f *fakeOpenAI) requests(path string) []logged {
	f.mu.Lock()
	defer f.mu.Unlock()
	var matching []logged
	for _, request := range f.log {
		if request.Path == path {
			matching = append(matching, request)
		}
	}
	return matching
}

func (f *fakeOpenAI) config() Configuration {
	config := DefaultConfiguration()
	config.AuthorizeEndpoint = f.URL + "/api/accounts/authorize"
	config.TokenEndpoint = f.URL + "/api/accounts/oauth/token"
	config.OpenIDConfigurationURL = f.URL + "/.well-known/openid-configuration"
	config.APIBase = f.URL + "/v1"
	config.PreferredPort = 0
	return config
}

const tokenPath = "/api/accounts/oauth/token"

func form(t testing.TB, body string) url.Values {
	t.Helper()
	values, err := url.ParseQuery(body)
	if err != nil {
		t.Fatal(err)
	}
	return values
}

func signedInCredential(expiresIn time.Duration, scope string) *Credential {
	return &Credential{
		Email: "test@example.com", Subject: "user-123", ClientID: "oaiapp_test", HostID: "urn:uuid:host",
		IDToken: "id", AccessToken: "access-1", RefreshToken: "refresh-1",
		ExpiresAt: Timestamp{time.Now().Add(expiresIn)}, Scopes: strings.Fields(scope),
		SavedAt: Timestamp{time.Now()}, Welcomed: true,
	}
}

func storeWith(t testing.TB, credential *Credential) *secrets.Memory {
	t.Helper()
	store := secrets.NewMemory()
	if credential != nil {
		data, err := json.Marshal(credential)
		if err != nil {
			t.Fatal(err)
		}
		_ = store.Set(secrets.NameChatGPTCredential, data)
	}
	return store
}

func saved(store secrets.Store) string {
	data, _ := store.Get(secrets.NameChatGPTCredential)
	return string(data)
}

func kindOf(err error) llm.ErrorKind {
	var call *llm.CallError
	if errors.As(err, &call) {
		return call.Kind
	}
	return ""
}

// MARK: SIWC 协议

type siwcVectors struct {
	PKCE struct {
		Verifier  string `json:"verifier"`
		Challenge string `json:"challenge"`
	} `json:"pkce"`
	Authorize []struct {
		In struct {
			ClientID    string `json:"clientId"`
			IDTokenHint string `json:"idTokenHint"`
			LoginHint   string `json:"loginHint"`
			RedirectURI string `json:"redirectURI"`
			State       string `json:"state"`
			Nonce       string `json:"nonce"`
			Challenge   string `json:"challenge"`
		} `json:"in"`
		Query [][2]string `json:"query"`
	} `json:"authorize"`
	Form struct {
		Fields map[string]string `json:"fields"`
		Body   string            `json:"body"`
	} `json:"form"`
	Credentials []string `json:"credentials"`
	TokenErrors []struct {
		Status    int    `json:"status"`
		Body      string `json:"body"`
		Category  string `json:"category"`
		Transient bool   `json:"transient"`
	} `json:"tokenErrors"`
	Configuration map[string]any `json:"configuration"`
}

func vectors(t testing.TB) siwcVectors {
	return clienttest.Vectors[siwcVectors](t, "siwc.json")[0]
}

// "PKCE S256 matches the RFC 7636 example"
func TestPKCE(t *testing.T) {
	if Challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") != "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" {
		t.Error("the challenge does not match the RFC 7636 example")
	}
	if v := vectors(t); Challenge(v.PKCE.Verifier) != v.PKCE.Challenge {
		t.Error("the challenge does not match Swift's")
	}
	// 随机数：无填充的 base64url，长度与字节数对应，两次不同。48 字节的 verifier 是 64 个字符（RFC 7636 要求 43–128）。
	a, b := RandomURLSafe(48), RandomURLSafe(48)
	if len(a) != 64 || a == b || strings.ContainsAny(a, "+/=") || len(RandomURLSafe(32)) != 43 {
		t.Errorf("%q %q", a, b)
	}
}

// "first authorization registers with dynamic_agent_client; later ones reuse the issued client"
func TestAuthorizeURL(t *testing.T) {
	config := DefaultConfiguration()
	query := func(p AuthorizeParameters) url.Values {
		parsed, err := url.Parse(config.AuthorizeURL(p))
		if err != nil {
			t.Fatal(err)
		}
		return parsed.Query()
	}
	first := query(AuthorizeParameters{HostID: "urn:uuid:h", RedirectURI: "http://127.0.0.1:1455/auth/callback", State: "s", Nonce: "n", CodeChallenge: "c"})
	for key, want := range map[string]string{
		"client_id": "dynamic_agent_client", "agent_name_hint": "Amai", "ext_agent_host_id": "urn:uuid:h", "scope": fullScope,
		"resource": "https://api.openai.com/v1", "code_challenge_method": "S256", "redirect_uri": "http://127.0.0.1:1455/auth/callback",
		"response_type": "code",
	} {
		if first.Get(key) != want {
			t.Errorf("%s = %q, want %q", key, first.Get(key), want)
		}
	}
	again := query(AuthorizeParameters{
		ClientID: "oaiapp_x", HostID: "urn:uuid:h", RedirectURI: "http://127.0.0.1:1455/auth/callback",
		State: "s", Nonce: "n", CodeChallenge: "c", IDTokenHint: "old", LoginHint: "a@b.c",
	})
	if again.Get("client_id") != "oaiapp_x" || again.Has("agent_name_hint") || again.Get("id_token_hint") != "old" || again.Get("login_hint") != "a@b.c" {
		t.Errorf("%v", again)
	}

	// 与 Swift 拼出的地址对照：参数的名称、值与顺序相同（值是解码之后的；转义的写法不同，见 AuthorizeURL 的说明）。
	for _, c := range vectors(t).Authorize {
		target := config.AuthorizeURL(AuthorizeParameters{
			ClientID: c.In.ClientID, HostID: "urn:uuid:0f8fad5b-d9cb-469f-a165-70867728950e", RedirectURI: c.In.RedirectURI,
			State: c.In.State, Nonce: c.In.Nonce, CodeChallenge: c.In.Challenge, IDTokenHint: c.In.IDTokenHint, LoginHint: c.In.LoginHint,
		})
		if !strings.HasPrefix(target, "https://auth.openai.com/api/accounts/authorize?") {
			t.Errorf("%s", target)
		}
		var got [][2]string
		for _, pair := range strings.Split(target[strings.Index(target, "?")+1:], "&") {
			name, value, _ := strings.Cut(pair, "=")
			name, _ = url.PathUnescape(name)
			value, _ = url.PathUnescape(value)
			got = append(got, [2]string{name, value})
		}
		if !reflect.DeepEqual(got, c.Query) {
			t.Errorf("query\n got %v\nwant %v", got, c.Query)
		}
		// 空格是 %20，`+` 被转义：服务端不会把它读成空格。
		if strings.Contains(target, "+") || strings.Contains(target, " ") {
			t.Errorf("unescaped characters in %s", target)
		}
	}
}

func TestFormBodyTokenErrorsAndConfigurationMatchSwift(t *testing.T) {
	v := vectors(t)
	if got := formBody(v.Form.Fields); got != v.Form.Body {
		t.Errorf("form body\n got %s\nwant %s", got, v.Form.Body)
	}
	for _, c := range v.TokenErrors {
		err := tokenError(c.Status, []byte(c.Body))
		if clienttest.Category(err) != c.Category || llm.ClassifyRetry(err).Retryable != c.Transient {
			t.Errorf("%d %q: %v, want %s", c.Status, c.Body, err, c.Category)
		}
	}
	config := DefaultConfiguration()
	scopes := make([]any, len(config.Scopes))
	for index, scope := range config.Scopes {
		scopes[index] = scope
	}
	got := map[string]any{
		"issuer": config.Issuer, "authorizeURL": config.AuthorizeEndpoint, "tokenURL": config.TokenEndpoint,
		"openIDConfigurationURL": config.OpenIDConfigurationURL, "resource": config.Resource, "apiBase": config.APIBase,
		"scopes": scopes, "planScope": config.PlanScope, "dynamicClientID": config.DynamicClientID, "appName": config.AppName,
		"callbackPath": config.CallbackPath, "preferredPort": float64(config.PreferredPort), "manageUsageURL": config.ManageUsageURL,
		"credentialName": secrets.NameChatGPTCredential, "hostIdName": secrets.NameChatGPTHostID,
	}
	if !reflect.DeepEqual(got, v.Configuration) {
		t.Errorf("configuration\n got %v\nwant %v", got, v.Configuration)
	}
}

// 令牌记录的 JSON 与 Swift 的 ChatGPTCredential 相同：Swift 保存的记录读得进来，这里保存的 Swift 也读得出同样的字段。
func TestCredentialJSONMatchesSwift(t *testing.T) {
	for _, text := range vectors(t).Credentials {
		var credential Credential
		if err := json.Unmarshal([]byte(text), &credential); err != nil {
			t.Fatal(err)
		}
		if credential.ClientID != "oaiapp_test" || credential.RefreshToken != "refresh-1" || !credential.IsSignedIn() ||
			!credential.ExpiresAt.Equal(time.Unix(1_797_332_400, 0)) || !credential.SavedAt.Equal(time.Unix(1_797_328_800, 0)) ||
			!reflect.DeepEqual(credential.Scopes, []string{"openid", "chatgpt.tokens.use.direct"}) {
			t.Errorf("%+v", credential)
		}
		data, _ := json.Marshal(credential)
		clienttest.SameJSON(t, "credential", data, []byte(text))
	}
	// App 保存的记录，Host 的会话直接接得上。
	store := secrets.NewMemory()
	_ = store.Set(secrets.NameChatGPTCredential, []byte(vectors(t).Credentials[0]))
	session := NewSession(DefaultConfiguration(), store)
	if status := session.Status(); !status.SignedIn || status.Email != "test@example.com" || !status.PlanUsageGranted || status.NeedsWelcome {
		t.Errorf("%+v", status)
	}
}

// "ID token validation checks signature, issuer, audience, expiry and nonce"
func TestIDTokenValidation(t *testing.T) {
	s := testSigner(t)
	keys := []JWK{s.jwk()}
	now := time.Now()
	good := s.token(claims("oaiapp_x", "n1", now.Add(time.Hour)))
	validate := func(token, audience, nonce string) (IDTokenClaims, error) {
		return ValidateIDToken(token, keys, "https://auth.openai.com", audience, nonce, now)
	}
	if result, err := validate(good, "oaiapp_x", "n1"); err != nil || result != (IDTokenClaims{Subject: "user-123", Email: "test@example.com"}) {
		t.Errorf("%+v %v", result, err)
	}
	if _, err := validate(good, "oaiapp_x", "other"); err != ErrNonceMismatch {
		t.Errorf("nonce: %v", err)
	}
	if _, err := validate(good, "oaiapp_y", "n1"); err != ErrWrongAudience {
		t.Errorf("audience: %v", err)
	}
	if _, err := validate(s.token(claims("oaiapp_x", "n1", now.Add(-time.Hour))), "oaiapp_x", "n1"); err != ErrExpired {
		t.Errorf("expiry: %v", err)
	}
	if _, err := validate(newSigner(t).token(claims("oaiapp_x", "n1", now.Add(time.Hour))), "oaiapp_x", "n1"); err != ErrBadSignature {
		t.Errorf("signature: %v", err)
	}
	// Swift 测试之外的几种情况。
	if _, err := ValidateIDToken(good, keys, "https://evil.example", "oaiapp_x", "n1", now); err != ErrWrongIssuer {
		t.Errorf("issuer: %v", err)
	}
	listed := claims("unused", "n1", now.Add(time.Hour))
	listed["aud"] = []any{"other", "oaiapp_x"}
	if _, err := validate(s.token(listed), "oaiapp_x", "n1"); err != nil {
		t.Errorf("audience list: %v", err)
	}
	for _, malformed := range []string{"", "a.b", "a.b.c.d", "!!!.e30.e30", good[:strings.LastIndex(good, ".")] + ".!!"} {
		if _, err := validate(malformed, "oaiapp_x", "n1"); err != ErrMalformed {
			t.Errorf("%q: %v", malformed, err)
		}
	}
	// 不接受 RS256 之外的算法（包括 "none"）。
	none := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none"}`)) + "." + strings.Split(good, ".")[1] + "."
	if _, err := validate(none, "oaiapp_x", "n1"); err != ErrUnsupportedAlgorithm {
		t.Errorf("alg none: %v", err)
	}
	other := "other-key"
	if _, err := ValidateIDToken(good, []JWK{{Kty: "RSA", Kid: &other, N: s.jwk().N, E: s.jwk().E}}, "https://auth.openai.com", "oaiapp_x", "n1", now); err != ErrUnknownKey {
		t.Errorf("unknown kid: %v", err)
	}
	// 篡改载荷之后签名不再成立。
	parts := strings.Split(good, ".")
	forged := parts[0] + "." + base64.RawURLEncoding.EncodeToString([]byte(strings.Replace(mustDecode(parts[1]), "user-123", "user-456", 1))) + "." + parts[2]
	if _, err := validate(forged, "oaiapp_x", "n1"); err != ErrBadSignature {
		t.Errorf("tampered payload: %v", err)
	}
}

func mustDecode(text string) string {
	data, _ := base64.RawURLEncoding.DecodeString(text)
	return string(data)
}

// MARK: 会话

// tokenHandler 让令牌端点签发一份完整的令牌（ID token 的 nonce 取自授权页地址）。
func tokenHandler(fake *fakeOpenAI, nonce func() string) func(logged) (int, string) {
	return func(request logged) (int, string) {
		if request.Path != tokenPath {
			return 0, ""
		}
		idToken := fake.signer.token(claims("oaiapp_test", nonce(), time.Now().Add(time.Hour)))
		return 200, fmt.Sprintf(`{"access_token":"access-1","refresh_token":"refresh-1","id_token":"%s","token_type":"Bearer","expires_in":3600,"scope":"%s"}`, idToken, fullScope)
	}
}

// browser 模拟浏览器：用户同意后，授权服务重定向到回调地址。返回授权页地址里的参数。
func browse(t testing.TB, authorizeURL string, callback url.Values) url.Values {
	t.Helper()
	parsed, err := url.Parse(authorizeURL)
	if err != nil {
		t.Fatal(err)
	}
	query := parsed.Query()
	if callback != nil {
		if !callback.Has("state") {
			callback.Set("state", query.Get("state"))
		}
		go func() {
			response, err := http.Get(query.Get("redirect_uri") + "?" + callback.Encode())
			if err == nil {
				response.Body.Close()
			}
		}()
	}
	return query
}

// "sign-in registers, exchanges the code with PKCE, validates the ID token, and stores the credential"
// 完整登录：真实的 127.0.0.1 回调服务，授权与令牌接口为假服务端。
func TestSignIn(t *testing.T) {
	var mu sync.Mutex
	nonce := ""
	fake := newFakeOpenAI(t, nil)
	fake.setHandler(tokenHandler(fake, func() string {
		mu.Lock()
		defer mu.Unlock()
		return nonce
	}))
	store := secrets.NewMemory()
	session := NewSession(fake.config(), store)
	var authorize url.Values
	status, err := session.SignIn(context.Background(), func(authorizeURL string) {
		authorize = browse(t, authorizeURL, url.Values{"code": {"auth-code"}, "client_id": {"oaiapp_test"}})
		mu.Lock()
		nonce = authorize.Get("nonce")
		mu.Unlock()
	}, 20*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if !status.SignedIn || !status.PlanUsageGranted || !status.NeedsWelcome || status.Email != "test@example.com" {
		t.Errorf("%+v", status)
	}
	// 首次登录：用 dynamic_agent_client 注册。
	if authorize.Get("client_id") != "dynamic_agent_client" || authorize.Get("agent_name_hint") != "Amai" {
		t.Errorf("authorize %v", authorize)
	}

	exchange := fake.requests(tokenPath)
	if len(exchange) != 1 {
		t.Fatalf("%d token requests", len(exchange))
	}
	fields := form(t, exchange[0].Body)
	if fields.Get("grant_type") != "authorization_code" || fields.Get("client_id") != "oaiapp_test" || fields.Get("code") != "auth-code" ||
		fields.Get("resource") != "https://api.openai.com/v1" || len(fields.Get("code_verifier")) < 43 ||
		!strings.HasPrefix(fields.Get("redirect_uri"), "http://127.0.0.1:") || fields.Get("redirect_uri") != authorize.Get("redirect_uri") {
		t.Errorf("exchange %v", fields)
	}
	// 换令牌用的 verifier 与授权页里的 challenge 对得上（PKCE）。
	if Challenge(fields.Get("code_verifier")) != authorize.Get("code_challenge") {
		t.Error("the verifier does not match the challenge")
	}
	if !strings.Contains(saved(store), "refresh-1") {
		t.Error("the credential was not stored")
	}
	host, err := session.HostID()
	if err != nil || !strings.HasPrefix(host, "urn:uuid:") || len(host) != len("urn:uuid:")+36 || authorize.Get("ext_agent_host_id") != host {
		t.Errorf("host id %q %v", host, err)
	}
	if err := session.MarkWelcomed(); err != nil || session.Status().NeedsWelcome {
		t.Errorf("welcome %v", err)
	}

	// 再次登录：复用签发的 client ID，带上 id_token_hint 与 login_hint；同一个账户不再显示首次说明。
	status, err = session.SignIn(context.Background(), func(authorizeURL string) {
		authorize = browse(t, authorizeURL, url.Values{"code": {"auth-code-2"}})
		mu.Lock()
		nonce = authorize.Get("nonce")
		mu.Unlock()
	}, 20*time.Second)
	if err != nil || status.NeedsWelcome {
		t.Errorf("second sign-in %+v %v", status, err)
	}
	if authorize.Get("client_id") != "oaiapp_test" || authorize.Has("agent_name_hint") || authorize.Get("id_token_hint") == "" ||
		authorize.Get("login_hint") != "test@example.com" || authorize.Get("ext_agent_host_id") != host {
		t.Errorf("second authorize %v", authorize)
	}
	// 一个新的会话从存储里读回同样的状态（进程重启）。
	if again := NewSession(fake.config(), store).Status(); !again.SignedIn || again.Email != "test@example.com" {
		t.Errorf("reloaded %+v", again)
	}
}

// "a callback with the wrong state is rejected"
func TestWrongStateIsRejected(t *testing.T) {
	fake := newFakeOpenAI(t, nil)
	session := NewSession(fake.config(), secrets.NewMemory())
	_, err := session.SignIn(context.Background(), func(authorizeURL string) {
		browse(t, authorizeURL, url.Values{"code": {"c"}, "state": {"forged"}})
	}, 20*time.Second)
	if kindOf(err) != llm.KindSignInRequired || cloudhttp.MessageOf(err) != "state mismatch" {
		t.Errorf("%v", err)
	}
	if len(fake.requests(tokenPath)) != 0 {
		t.Error("the code was exchanged")
	}
	if session.Status().SignedIn {
		t.Error("signed in")
	}
}

// 回调监听：只认回调路径，只认第一次回调；超时与取消。
func TestLoopback(t *testing.T) {
	loopback, err := ListenLoopback(0, "/auth/callback")
	if err != nil {
		t.Fatal(err)
	}
	defer loopback.Close()
	if !strings.HasPrefix(loopback.RedirectURI(), "http://127.0.0.1:") || !strings.HasSuffix(loopback.RedirectURI(), "/auth/callback") {
		t.Errorf("%s", loopback.RedirectURI())
	}
	get := func(target string) (int, string) {
		response, err := http.Get(target)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		body, _ := io.ReadAll(response.Body)
		return response.StatusCode, string(body)
	}
	base := strings.TrimSuffix(loopback.RedirectURI(), "/auth/callback")
	if status, _ := get(base + "/other?code=x&state=y"); status != 404 {
		t.Errorf("another path answered %d", status)
	}
	if status, body := get(loopback.RedirectURI() + "?code=first&state=s%20t"); status != 200 || !strings.Contains(body, "已完成授权") {
		t.Errorf("%d %s", status, body)
	}
	get(loopback.RedirectURI() + "?code=second&state=s")
	query, err := loopback.Wait(context.Background(), time.Second)
	if err != nil || query.Get("code") != "first" || query.Get("state") != "s t" {
		t.Errorf("%v %v", query, err)
	}

	// 首选端口被占用时改用别的端口。
	second, err := ListenLoopback(loopback.Port(), "/auth/callback")
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	if second.Port() == loopback.Port() || second.Port() == 0 {
		t.Errorf("port %d", second.Port())
	}
	if _, err := second.Wait(context.Background(), 20*time.Millisecond); kindOf(err) != llm.KindSignInRequired {
		t.Errorf("timeout: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := second.Wait(ctx, time.Minute); !errors.Is(err, context.Canceled) {
		t.Errorf("cancel: %v", err)
	}
}

// Host 不在浏览器所在的机器上时的登录：Client 监听回调并打开浏览器，Host 只做 BeginSignIn 与 CompleteSignIn。
func TestSignInDrivenByAClient(t *testing.T) {
	var mu sync.Mutex
	nonce := ""
	fake := newFakeOpenAI(t, nil)
	fake.setHandler(tokenHandler(fake, func() string {
		mu.Lock()
		defer mu.Unlock()
		return nonce
	}))
	store := secrets.NewMemory()
	session := NewSession(fake.config(), store)
	ctx := context.Background()
	const redirect = "http://127.0.0.1:49152/auth/callback"

	// 回调地址必须是 127.0.0.1 上的回调路径。
	for _, bad := range []string{
		"http://localhost:49152/auth/callback", "https://127.0.0.1:49152/auth/callback", "http://127.0.0.1/auth/callback",
		"http://127.0.0.1:49152/other", "http://example.test:49152/auth/callback", "http://127.0.0.1:49152/auth/callback?x=1",
		"http://user@127.0.0.1:49152/auth/callback", "",
	} {
		if _, err := session.BeginSignIn(bad); kindOf(err) != llm.KindBadRequest {
			t.Errorf("%q was accepted: %v", bad, err)
		}
	}
	// 没有开始过登录。
	if _, err := session.CompleteSignIn(ctx, url.Values{"code": {"c"}, "state": {"s"}}); kindOf(err) != llm.KindSignInRequired {
		t.Errorf("%v", err)
	}

	start, err := session.BeginSignIn(redirect)
	if err != nil {
		t.Fatal(err)
	}
	authorize := browse(t, start.AuthorizeURL, nil)
	if authorize.Get("state") != start.State || authorize.Get("redirect_uri") != redirect || start.ExpiresAt.Before(time.Now()) {
		t.Errorf("%v", authorize)
	}
	mu.Lock()
	nonce = authorize.Get("nonce")
	mu.Unlock()

	// 伪造的回调（state 不对）被拒绝，但不会让真正的登录作废。
	if _, err := session.CompleteSignIn(ctx, url.Values{"code": {"stolen"}, "state": {"forged"}, "client_id": {"oaiapp_evil"}}); cloudhttp.MessageOf(err) != "state mismatch" {
		t.Errorf("%v", err)
	}
	status, err := session.CompleteSignIn(ctx, url.Values{"code": {"auth-code"}, "state": {start.State}, "client_id": {"oaiapp_test"}})
	if err != nil || !status.SignedIn || status.Email != "test@example.com" {
		t.Fatalf("%+v %v", status, err)
	}
	fields := form(t, fake.requests(tokenPath)[0].Body)
	if fields.Get("code") != "auth-code" || fields.Get("redirect_uri") != redirect || Challenge(fields.Get("code_verifier")) != authorize.Get("code_challenge") {
		t.Errorf("exchange %v", fields)
	}
	// 同一个回调不能用第二次。
	if _, err := session.CompleteSignIn(ctx, url.Values{"code": {"auth-code"}, "state": {start.State}, "client_id": {"oaiapp_test"}}); kindOf(err) != llm.KindSignInRequired {
		t.Errorf("replayed callback: %v", err)
	}
	if len(fake.requests(tokenPath)) != 1 {
		t.Errorf("%d token requests", len(fake.requests(tokenPath)))
	}

	fail := func(name string, callback url.Values, wantMessage string) {
		t.Helper()
		start, err := session.BeginSignIn(redirect)
		if err != nil {
			t.Fatal(err)
		}
		callback.Set("state", start.State)
		before := len(fake.requests(tokenPath))
		_, err = session.CompleteSignIn(ctx, callback)
		if kindOf(err) != llm.KindSignInRequired || cloudhttp.MessageOf(err) != wantMessage {
			t.Errorf("%s: %v (%q)", name, err, cloudhttp.MessageOf(err))
		}
		if len(fake.requests(tokenPath)) != before {
			t.Errorf("%s: the code was exchanged", name)
		}
	}
	fail("the user cancelled", url.Values{"error": {"access_denied"}}, "access_denied")
	fail("another error", url.Values{"error": {"server_error CANARY"}}, "authorization_failed")
	fail("no code", url.Values{}, "callback without code")
	// 已有 client ID 时，回调带回不同的 client ID 就拒绝。
	fail("a different client", url.Values{"code": {"c"}, "client_id": {"oaiapp_other"}}, "callback returned a different client ID")

	// 首次注册必须带回新签发的 client ID。
	fresh := NewSession(fake.config(), secrets.NewMemory())
	for _, returned := range []string{"", "dynamic_agent_client"} {
		start, _ := fresh.BeginSignIn(redirect)
		_, err := fresh.CompleteSignIn(ctx, url.Values{"code": {"c"}, "state": {start.State}, "client_id": {returned}})
		if cloudhttp.MessageOf(err) != "registration returned no client ID" {
			t.Errorf("client id %q: %v", returned, err)
		}
	}
	// 开始新的一次登录会让上一次作废；过期的登录不能完成。
	first, _ := fresh.BeginSignIn(redirect)
	second, _ := fresh.BeginSignIn(redirect)
	if first.State == second.State {
		t.Error("two sign-ins share a state")
	}
	if _, err := fresh.CompleteSignIn(ctx, url.Values{"code": {"c"}, "state": {first.State}, "client_id": {"oaiapp_test"}}); cloudhttp.MessageOf(err) != "state mismatch" {
		t.Errorf("superseded sign-in: %v", err)
	}
	now := time.Now()
	clocked := NewSession(fake.config(), secrets.NewMemory(), WithClock(func() time.Time { return now }))
	expiring, _ := clocked.BeginSignIn(redirect)
	now = now.Add(11 * time.Minute)
	if _, err := clocked.CompleteSignIn(ctx, url.Values{"code": {"c"}, "state": {expiring.State}, "client_id": {"oaiapp_test"}}); cloudhttp.MessageOf(err) != "no sign-in in progress" {
		t.Errorf("expired sign-in: %v", err)
	}

	// ID token 校验不过（nonce 对不上）：不保存任何东西。
	mu.Lock()
	nonce = "not-the-nonce"
	mu.Unlock()
	start, _ = fresh.BeginSignIn(redirect)
	_, err = fresh.CompleteSignIn(ctx, url.Values{"code": {"c"}, "state": {start.State}, "client_id": {"oaiapp_test"}})
	if kindOf(err) != llm.KindSignInRequired || !errors.Is(err, ErrNonceMismatch) || fresh.Status().SignedIn {
		t.Errorf("bad id token: %v", err)
	}
}

// "expiring tokens are refreshed once, serialized, and the rotated refresh token is saved"
func TestRefreshIsSerializedAndTheRotatedTokenIsSaved(t *testing.T) {
	store := storeWith(t, signedInCredential(60*time.Second, fullScope))
	release := make(chan struct{})
	fake := newFakeOpenAI(t, func(request logged) (int, string) {
		if request.Path != tokenPath {
			return 0, ""
		}
		<-release
		return 200, `{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}`
	})
	session := NewSession(fake.config(), store)
	const callers = 8
	tokens := make([]string, callers)
	errs := make([]error, callers)
	var group sync.WaitGroup
	for index := range callers {
		group.Add(1)
		go func() {
			defer group.Done()
			if index%2 == 0 {
				tokens[index], errs[index] = session.AccessTokenForInference(context.Background())
			} else {
				tokens[index], errs[index] = session.ForceRefresh(context.Background())
			}
		}()
	}
	// 等刷新请求到达服务端，再多等一会儿让其余的调用方排上队，然后放行。
	for len(fake.requests(tokenPath)) == 0 {
		time.Sleep(time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
	close(release)
	group.Wait()
	for index := range callers {
		if errs[index] != nil || tokens[index] != "access-2" {
			t.Errorf("caller %d: %q %v", index, tokens[index], errs[index])
		}
	}
	refreshes := fake.requests(tokenPath)
	if len(refreshes) != 1 {
		t.Fatalf("%d refresh requests: the refresh token was used more than once", len(refreshes))
	}
	fields := form(t, refreshes[0].Body)
	if fields.Get("grant_type") != "refresh_token" || fields.Get("client_id") != "oaiapp_test" || fields.Get("refresh_token") != "refresh-1" ||
		fields.Has("scope") || fields.Get("resource") != "https://api.openai.com/v1" {
		t.Errorf("refresh %v", fields)
	}
	if !strings.Contains(saved(store), "refresh-2") || strings.Contains(saved(store), "refresh-1") {
		t.Errorf("the rotated token was not saved: %s", saved(store))
	}
	// 之后不再刷新：令牌还有一个小时。原来的 scope 保留（刷新的响应里没有 scope）。
	if token, err := session.AccessTokenForInference(context.Background()); err != nil || token != "access-2" || len(fake.requests(tokenPath)) != 1 {
		t.Errorf("%q %v", token, err)
	}
	// 下一次刷新用的是轮换之后的令牌。
	if _, err := session.ForceRefresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	if again := form(t, fake.requests(tokenPath)[1].Body); again.Get("refresh_token") != "refresh-2" {
		t.Errorf("the second refresh used %q", again.Get("refresh_token"))
	}
}

// 刷新不随发起它的调用方取消：请求已经发出，服务端可能已经轮换了令牌，新的刷新令牌必须存下来。
func TestRefreshOutlivesTheCallerThatStartedIt(t *testing.T) {
	store := storeWith(t, signedInCredential(10*time.Second, fullScope))
	release := make(chan struct{})
	fake := newFakeOpenAI(t, func(request logged) (int, string) {
		if request.Path != tokenPath {
			return 0, ""
		}
		<-release
		return 200, `{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}`
	})
	session := NewSession(fake.config(), store)
	ctx, cancel := context.WithCancel(context.Background())
	result := make(chan error, 1)
	go func() {
		_, err := session.AccessTokenForInference(ctx)
		result <- err
	}()
	for len(fake.requests(tokenPath)) == 0 {
		time.Sleep(time.Millisecond)
	}
	cancel()
	if err := <-result; !errors.Is(err, context.Canceled) {
		t.Errorf("the cancelled caller got %v", err)
	}
	close(release)
	// 另一个调用方接上同一次刷新，或在它结束之后直接拿到新的令牌；刷新只发生一次。
	token, err := session.AccessTokenForInference(context.Background())
	if err != nil || token != "access-2" {
		t.Errorf("%q %v", token, err)
	}
	if len(fake.requests(tokenPath)) != 1 || !strings.Contains(saved(store), "refresh-2") {
		t.Errorf("%d refreshes; saved %s", len(fake.requests(tokenPath)), saved(store))
	}
}

// "a terminal refresh error clears tokens but keeps the issued client ID"
func TestTerminalRefreshError(t *testing.T) {
	store := storeWith(t, signedInCredential(10*time.Second, fullScope))
	fake := newFakeOpenAI(t, func(logged) (int, string) { return 400, `{"error":"invalid_grant"}` })
	session := NewSession(fake.config(), store)
	_, err := session.AccessTokenForInference(context.Background())
	if kindOf(err) != llm.KindSignInRequired || cloudhttp.MessageOf(err) != "invalid_grant" || llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	if session.Status().SignedIn {
		t.Error("still signed in")
	}
	if text := saved(store); !strings.Contains(text, "oaiapp_test") || strings.Contains(text, "refresh-1") || strings.Contains(text, "access-1") {
		t.Errorf("saved %s", text)
	}
	// 之后不再去刷新。
	if _, err := session.ForceRefresh(context.Background()); kindOf(err) != llm.KindSignInRequired || len(fake.requests(tokenPath)) != 1 {
		t.Errorf("%v after %d requests", err, len(fake.requests(tokenPath)))
	}

	// 瞬时的失败（5xx、连不上）不清除令牌。
	store = storeWith(t, signedInCredential(10*time.Second, fullScope))
	fake.setHandler(func(logged) (int, string) { return 503, `{}` })
	session = NewSession(fake.config(), store)
	if _, err := session.AccessTokenForInference(context.Background()); kindOf(err) != llm.KindServer || !llm.ClassifyRetry(err).Retryable {
		t.Errorf("%v", err)
	}
	if !session.Status().SignedIn || !strings.Contains(saved(store), "refresh-1") {
		t.Error("a transient failure cleared the tokens")
	}
}

// "without the plan scope, inference is refused"
func TestMissingPlanScope(t *testing.T) {
	fake := newFakeOpenAI(t, nil)
	session := NewSession(fake.config(), storeWith(t, signedInCredential(time.Hour, "openid profile email offline_access")))
	if _, err := session.AccessTokenForInference(context.Background()); kindOf(err) != llm.KindPlanNotEligible {
		t.Errorf("%v", err)
	}
	if status := session.Status(); !status.SignedIn || status.PlanUsageGranted {
		t.Errorf("%+v", status)
	}
	// 没有登录。
	if _, err := NewSession(fake.config(), secrets.NewMemory()).AccessTokenForInference(context.Background()); kindOf(err) != llm.KindSignInRequired {
		t.Errorf("%v", err)
	}
}

// "sign-out revokes the refresh token and keeps the client and host IDs"
func TestSignOut(t *testing.T) {
	store := storeWith(t, signedInCredential(time.Hour, fullScope))
	_ = store.Set(secrets.NameChatGPTHostID, []byte("urn:uuid:host"))
	fake := newFakeOpenAI(t, nil)
	session := NewSession(fake.config(), store)
	if !session.SignOut(context.Background()) {
		t.Error("the revocation was not confirmed")
	}
	revoke := fake.requests("/test-revoke")
	if len(revoke) != 1 {
		t.Fatalf("%d revocations", len(revoke))
	}
	fields := form(t, revoke[0].Body)
	if fields.Get("token") != "refresh-1" || fields.Get("token_type_hint") != "refresh_token" || fields.Get("client_id") != "oaiapp_test" {
		t.Errorf("revoke %v", fields)
	}
	if session.Status().SignedIn {
		t.Error("still signed in")
	}
	if host, _ := session.HostID(); host != "urn:uuid:host" {
		t.Errorf("host id %q", host)
	}
	if text := saved(store); !strings.Contains(text, "oaiapp_test") || strings.Contains(text, "refresh-1") {
		t.Errorf("saved %s", text)
	}
	// 已经退出：不再撤销，算成功。
	if !session.SignOut(context.Background()) || len(fake.requests("/test-revoke")) != 1 {
		t.Error("a second sign-out revoked again")
	}

	// 撤销一直失败：试三次，本地令牌照样清除，返回 false。
	store = storeWith(t, signedInCredential(time.Hour, fullScope))
	fake.setHandler(func(request logged) (int, string) {
		if request.Path == "/test-revoke" {
			return 500, ""
		}
		return 0, ""
	})
	var waits []time.Duration
	session = NewSession(fake.config(), store, WithSleep(func(_ context.Context, d time.Duration) { waits = append(waits, d) }))
	if session.SignOut(context.Background()) {
		t.Error("an unconfirmed revocation was reported as confirmed")
	}
	if len(fake.requests("/test-revoke")) != 3 || !reflect.DeepEqual(waits, []time.Duration{time.Second, 2 * time.Second}) {
		t.Errorf("%d attempts, waits %v", len(fake.requests("/test-revoke")), waits)
	}
	if session.Status().SignedIn || strings.Contains(saved(store), "refresh-1") {
		t.Error("the local tokens survived")
	}
}

// "model list keeps only visible models"
func TestListModels(t *testing.T) {
	fake := newFakeOpenAI(t, func(logged) (int, string) {
		return 200, `{"models":[{"slug":"gpt-a","display_name":"GPT A","visibility":"list"},{"slug":"gpt-hidden","display_name":"Hidden","visibility":"hide"}]}`
	})
	session := NewSession(fake.config(), storeWith(t, signedInCredential(time.Hour, fullScope)))
	models, err := session.ListModels(context.Background())
	if err != nil || !reflect.DeepEqual(models, []PlanModel{{Slug: "gpt-a", DisplayName: "GPT A"}}) {
		t.Errorf("%v %v", models, err)
	}
	if requests := fake.requests("/v1/models"); len(requests) != 1 || requests[0].Auth != "Bearer access-1" {
		t.Errorf("%v", requests)
	}
	// 另一种外层键与字段名；没有 visibility 的保留；没有名称的用 slug。
	fake.setHandler(func(logged) (int, string) {
		return 200, `{"data":[{"id":"gpt-b"},{"display_name":"no slug"},{"id":"gpt-c","display_name":"C","visibility":"list"}]}`
	})
	models, err = session.ListModels(context.Background())
	if err != nil || !reflect.DeepEqual(models, []PlanModel{{Slug: "gpt-b", DisplayName: "gpt-b"}, {Slug: "gpt-c", DisplayName: "C"}}) {
		t.Errorf("%v %v", models, err)
	}
	fake.setHandler(func(logged) (int, string) { return 429, `{"error":{"message":"limit"}}` })
	if _, err := session.ListModels(context.Background()); kindOf(err) != llm.KindUsageLimit {
		t.Errorf("%v", err)
	}
}
