// Package chatgptplan 用 ChatGPT 订阅额度调用模型（Sign in with ChatGPT，ADR-0005）：
// 登录、令牌的保存与刷新（Session），以及建在 Responses API 上的对话客户端（Client，实现 llm.Model）。
//
// 对应 Sources/AmaiCloud 的 SIWCProtocol.swift、ChatGPTSession.swift、LoopbackServer.swift、
// ChatGPTPlanClient.swift（错误码映射）与 SubscriptionChat.swift（对话）。协议细节照 Swift 的实现移植；
// Swift 的依据是 developers.openai.com/siwc/token-sharing-open-source/ 各页（2026-10-22 核对）。
// **这个包没有对真实的 OpenAI 服务验证过**：全部测试跑在本机的假服务端上。
package chatgptplan

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"log/slog"
	"math/big"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

// Configuration 是 SIWC 的端点与常量。对应 SIWCConfiguration；用 DefaultConfiguration 取得缺省值。
type Configuration struct {
	Issuer                 string
	AuthorizeEndpoint      string
	TokenEndpoint          string
	OpenIDConfigurationURL string
	Resource               string
	APIBase                string
	Scopes                 []string
	PlanScope              string
	DynamicClientID        string
	AppName                string
	CallbackPath           string
	// 回调服务首选的端口；被占用时改用系统分配的端口。
	PreferredPort int
	// 官方 UI 规范要求提供 "Manage usage" 入口，指向 ChatGPT 设置中的用量页面。
	ManageUsageURL string
}

// DefaultConfiguration 对应 SIWCConfiguration.init()。
func DefaultConfiguration() Configuration {
	return Configuration{
		Issuer:                 "https://auth.openai.com",
		AuthorizeEndpoint:      "https://auth.openai.com/api/accounts/authorize",
		TokenEndpoint:          "https://auth.openai.com/api/accounts/oauth/token",
		OpenIDConfigurationURL: "https://auth.openai.com/.well-known/openid-configuration",
		Resource:               "https://api.openai.com/v1",
		APIBase:                "https://api.openai.com/v1",
		Scopes:                 []string{"openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"},
		PlanScope:              "chatgpt.tokens.use.direct",
		DynamicClientID:        "dynamic_agent_client",
		AppName:                "Amai",
		CallbackPath:           "/auth/callback",
		PreferredPort:          1455,
		ManageUsageURL:         "https://chatgpt.com/#settings",
	}
}

// Timestamp 是令牌记录里的时间：JSON 里是不带小数秒的 ISO 8601（与 Swift 的 JSONEncoder `.iso8601` 相同）。
type Timestamp struct{ time.Time }

func (t Timestamp) MarshalJSON() ([]byte, error) {
	return json.Marshal(t.UTC().Format("2006-01-02T15:04:05Z"))
}

func (t *Timestamp) UnmarshalJSON(data []byte) error {
	var text string
	if err := json.Unmarshal(data, &text); err != nil {
		return err
	}
	parsed, err := time.Parse(time.RFC3339, text)
	if err != nil {
		return err
	}
	t.Time = parsed
	return nil
}

// Credential 是保存在凭据存储里的令牌记录。JSON 的字段与 Swift 的 ChatGPTCredential 相同，
// 所以 Host 能读到 App 保存的记录（接管时两边不能同时刷新，见 Session）。
type Credential struct {
	Email   string `json:"email,omitempty"`
	Subject string `json:"subject"`
	// 签发的 `oaiapp_…` client ID，按账户保存并在之后的登录中复用。
	ClientID     string    `json:"clientId"`
	HostID       string    `json:"hostId"`
	IDToken      string    `json:"idToken"`
	AccessToken  string    `json:"accessToken"`
	RefreshToken string    `json:"refreshToken"`
	ExpiresAt    Timestamp `json:"expiresAt"`
	Scopes       []string  `json:"scopes"`
	SavedAt      Timestamp `json:"savedAt"`
	// 是否已显示过首次登录说明（"You're using your ChatGPT plan"）。
	Welcomed bool `json:"welcomed"`
}

// IsSignedIn：有刷新令牌就算已登录。
func (c Credential) IsSignedIn() bool { return c.RefreshToken != "" }

// LogValue 不输出任何令牌。
func (Credential) LogValue() slog.Value { return slog.StringValue("[credential]") }

// PlanModel 是订阅可用的一个模型。对应 ChatGPTModel。
type PlanModel struct {
	Slug        string
	DisplayName string
}

// MARK: PKCE 与随机数

// RandomURLSafe 给出 count 个随机字节的 base64url（无填充）。对应 PKCE.randomURLSafe。
func RandomURLSafe(count int) string {
	bytes := make([]byte, count)
	// crypto/rand 在读不到随机数时直接终止进程，不会返回可预测的内容。
	_, _ = rand.Read(bytes)
	return base64.RawURLEncoding.EncodeToString(bytes)
}

// Challenge 是 `code_challenge = base64url(SHA256(verifier))`，无填充（RFC 7636，S256）。对应 PKCE.challenge。
func Challenge(verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

func base64URLDecode(text string) ([]byte, bool) {
	data, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(text, "="))
	return data, err == nil
}

// MARK: 令牌端点

// TokenResponse 是令牌端点的响应。对应 SIWCTokenResponse。
type TokenResponse struct {
	AccessToken  *string `json:"access_token"`
	RefreshToken *string `json:"refresh_token"`
	IDToken      *string `json:"id_token"`
	TokenType    *string `json:"token_type"`
	ExpiresIn    *int    `json:"expires_in"`
	Scope        *string `json:"scope"`
}

// LogValue 不输出任何令牌。
func (TokenResponse) LogValue() slog.Value { return slog.StringValue("[tokens]") }

// 令牌端点、模型列表的请求超时。
const endpointTimeout = 30 * time.Second

// endpoints 是授权请求、令牌交换、刷新与撤销。对应 SIWCEndpoints。
type endpoints struct {
	config Configuration
	http   *http.Client
}

// AuthorizeParameters 是授权请求的参数。ClientID 为空表示首次注册。
type AuthorizeParameters struct {
	ClientID      string
	HostID        string
	RedirectURI   string
	State         string
	Nonce         string
	CodeChallenge string
	IDTokenHint   string
	LoginHint     string
}

// percentEncode 只保留 RFC 3986 的非保留字符（字母、数字与 `-._~`），其余按 UTF-8 逐字节转义。
// 对应 formBody 里的 addingPercentEncoding（允许集里 ASCII 之外的字符不起作用）。空格是 `%20`，不是 `+`。
func percentEncode(text string) string {
	const hex = "0123456789ABCDEF"
	var b strings.Builder
	for i := 0; i < len(text); i++ {
		c := text[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~' {
			b.WriteByte(c)
		} else {
			b.WriteByte('%')
			b.WriteByte(hex[c>>4])
			b.WriteByte(hex[c&0xF])
		}
	}
	return b.String()
}

// AuthorizeURL 拼出授权页的地址。首次注册用 `dynamic_agent_client` 并带 `agent_name_hint`；之后用签发的 client ID。
// 对应 SIWCEndpoints.authorizeURL：参数与顺序相同。转义比 URLComponents 更严（它不转义 `:`、`/` 等），
// 服务端解码之后得到的值相同。
func (c Configuration) AuthorizeURL(p AuthorizeParameters) string {
	registering := p.ClientID == ""
	clientID := p.ClientID
	if registering {
		clientID = c.DynamicClientID
	}
	items := [][2]string{
		{"client_id", clientID},
		{"ext_agent_host_id", p.HostID},
		{"response_type", "code"},
		{"redirect_uri", p.RedirectURI},
		{"scope", strings.Join(c.Scopes, " ")},
		{"resource", c.Resource},
		{"state", p.State},
		{"nonce", p.Nonce},
		{"code_challenge_method", "S256"},
		{"code_challenge", p.CodeChallenge},
	}
	if registering {
		items = append(items, [2]string{"agent_name_hint", c.AppName})
	} else {
		if p.IDTokenHint != "" {
			items = append(items, [2]string{"id_token_hint", p.IDTokenHint})
		}
		if p.LoginHint != "" {
			items = append(items, [2]string{"login_hint", p.LoginHint})
		}
	}
	pairs := make([]string, len(items))
	for index, item := range items {
		pairs[index] = percentEncode(item[0]) + "=" + percentEncode(item[1])
	}
	base := c.AuthorizeEndpoint
	if cut := strings.IndexAny(base, "?#"); cut >= 0 {
		base = base[:cut]
	}
	return base + "?" + strings.Join(pairs, "&")
}

// formBody 对应 SIWCEndpoints.formBody：按键排序，值做百分号转义。
func formBody(fields map[string]string) string {
	keys := make([]string, 0, len(fields))
	for key := range fields {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	pairs := make([]string, len(keys))
	for index, key := range keys {
		pairs[index] = key + "=" + percentEncode(fields[key])
	}
	return strings.Join(pairs, "&")
}

func (e endpoints) exchange(ctx context.Context, code, verifier, clientID, redirectURI string) (TokenResponse, error) {
	return e.postForm(ctx, e.config.TokenEndpoint, map[string]string{
		"grant_type":    "authorization_code",
		"client_id":     clientID,
		"code":          code,
		"code_verifier": verifier,
		"redirect_uri":  redirectURI,
		"resource":      e.config.Resource,
	})
}

// refresh：不带 scope 以保留原授权；返回新的轮换刷新令牌。
func (e endpoints) refresh(ctx context.Context, clientID, refreshToken string) (TokenResponse, error) {
	return e.postForm(ctx, e.config.TokenEndpoint, map[string]string{
		"grant_type":    "refresh_token",
		"client_id":     clientID,
		"refresh_token": refreshToken,
		"resource":      e.config.Resource,
	})
}

// revoke 撤销刷新令牌。空的 200 视为成功（包括令牌已失效）。
func (e endpoints) revoke(ctx context.Context, clientID, refreshToken string) error {
	configuration, err := e.openIDConfiguration(ctx)
	if err != nil {
		return err
	}
	body := formBody(map[string]string{"token": refreshToken, "token_type_hint": "refresh_token", "client_id": clientID})
	status, _, err := e.do(ctx, http.MethodPost, configuration.revocationEndpoint, body, "")
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return &llm.CallError{Kind: llm.KindServer, StatusCode: status}
	}
	return nil
}

type openIDConfiguration struct {
	jwksURI            string
	revocationEndpoint string
}

func (e endpoints) openIDConfiguration(ctx context.Context) (openIDConfiguration, error) {
	_, data, err := e.do(ctx, http.MethodGet, e.config.OpenIDConfigurationURL, "", "")
	if err != nil {
		return openIDConfiguration{}, err
	}
	object, _ := cloudhttp.ParseObject(string(data))
	jwks, hasJWKS := cloudhttp.String(object, "jwks_uri")
	revoke, hasRevoke := cloudhttp.String(object, "revocation_endpoint")
	if !hasJWKS || !hasRevoke || !validURL(jwks) || !validURL(revoke) {
		return openIDConfiguration{}, &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	return openIDConfiguration{jwksURI: jwks, revocationEndpoint: revoke}, nil
}

func validURL(text string) bool {
	parsed, err := url.Parse(text)
	return err == nil && parsed.Scheme != "" && parsed.Host != ""
}

func (e endpoints) jwks(ctx context.Context) ([]JWK, error) {
	configuration, err := e.openIDConfiguration(ctx)
	if err != nil {
		return nil, err
	}
	_, data, err := e.do(ctx, http.MethodGet, configuration.jwksURI, "", "")
	if err != nil {
		return nil, err
	}
	var set struct {
		Keys *[]JWK `json:"keys"`
	}
	if json.Unmarshal(data, &set) != nil || set.Keys == nil {
		return nil, &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	return *set.Keys, nil
}

// do 发出一个请求并读完响应。连不上是瞬时的网络错误；调用方自己取消时给出 ctx 的错误。
func (e endpoints) do(ctx context.Context, method, target, form, bearer string) (int, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, endpointTimeout)
	defer cancel()
	var body io.Reader
	if method == http.MethodPost {
		body = strings.NewReader(form)
	}
	request, err := http.NewRequestWithContext(ctx, method, target, body)
	if err != nil {
		return 0, nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err}
	}
	if method == http.MethodPost {
		request.Header.Set("content-type", "application/x-www-form-urlencoded")
	}
	if bearer != "" {
		request.Header.Set("authorization", "Bearer "+bearer)
	}
	response, err := e.http.Do(request)
	if err != nil {
		return 0, nil, &llm.CallError{Kind: llm.KindNetwork, Err: err}
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, 1<<22))
	if err != nil {
		return 0, nil, &llm.CallError{Kind: llm.KindNetwork, Err: err}
	}
	return response.StatusCode, data, nil
}

func (e endpoints) postForm(ctx context.Context, target string, fields map[string]string) (TokenResponse, error) {
	status, data, err := e.do(ctx, http.MethodPost, target, formBody(fields), "")
	if err != nil {
		return TokenResponse{}, err
	}
	if status != http.StatusOK {
		return TokenResponse{}, tokenError(status, data)
	}
	var tokens TokenResponse
	if json.Unmarshal(data, &tokens) != nil || tokens.AccessToken == nil {
		return TokenResponse{}, &llm.CallError{Kind: llm.KindInvalidResponse}
	}
	return tokens, nil
}

// 刷新错误中的终止性错误：清除令牌，用已保存的 client ID 重新授权。对应 SIWCEndpoints.terminalRefreshErrors。
var terminalRefreshErrors = []string{
	"invalid_grant", "invalid_refresh_token", "token_expired",
	"refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
}

// tokenError 把令牌端点的失败归类。对应 SIWCEndpoints.tokenError。
// 说明文字只带错误码（固定的短代码，不含令牌）。
func tokenError(status int, data []byte) *llm.CallError {
	object, _ := cloudhttp.ParseObject(string(data))
	code, ok := cloudhttp.String(object, "error")
	if !ok {
		inner, _ := cloudhttp.Object(object, "error")
		code, _ = cloudhttp.String(inner, "code")
	}
	switch {
	case slices.Contains(terminalRefreshErrors, code):
		return cloudhttp.CallError(llm.KindSignInRequired, status, code)
	case code == "invalid_client":
		return cloudhttp.CallError(llm.KindBadRequest, status, code)
	case status >= 500:
		return &llm.CallError{Kind: llm.KindServer, StatusCode: status}
	case code == "":
		return cloudhttp.CallError(llm.KindBadRequest, status, "HTTP "+strconv.Itoa(status))
	default:
		return cloudhttp.CallError(llm.KindBadRequest, status, code)
	}
}

// MARK: ID token 的校验（RS256，对照 OpenAI 的 JWKS）

// JWK 是 JWKS 里的一把密钥。
type JWK struct {
	Kty string  `json:"kty"`
	Kid *string `json:"kid"`
	N   *string `json:"n"`
	E   *string `json:"e"`
	Alg *string `json:"alg"`
}

// IDTokenClaims 是校验通过之后取出的声明。
type IDTokenClaims struct {
	Subject string
	Email   string
}

// ValidationError 是 ID token 校验失败的原因。对应 IDTokenValidator.ValidationError。
type ValidationError string

const (
	ErrMalformed            ValidationError = "malformed"
	ErrUnsupportedAlgorithm ValidationError = "unsupportedAlgorithm"
	ErrUnknownKey           ValidationError = "unknownKey"
	ErrBadSignature         ValidationError = "badSignature"
	ErrWrongIssuer          ValidationError = "wrongIssuer"
	ErrWrongAudience        ValidationError = "wrongAudience"
	ErrExpired              ValidationError = "expired"
	ErrNonceMismatch        ValidationError = "nonceMismatch"
)

func (e ValidationError) Error() string { return "chatgptplan: id token " + string(e) }

// ValidateIDToken 验证签名、issuer、audience（签发的 client ID）、有效期（60 秒容差）与 nonce。
// 对应 IDTokenValidator.validate。
func ValidateIDToken(token string, keys []JWK, issuer, audience, nonce string, now time.Time) (IDTokenClaims, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return IDTokenClaims{}, ErrMalformed
	}
	headerData, ok1 := base64URLDecode(parts[0])
	payloadData, ok2 := base64URLDecode(parts[1])
	signature, ok3 := base64URLDecode(parts[2])
	if !ok1 || !ok2 || !ok3 {
		return IDTokenClaims{}, ErrMalformed
	}
	header, ok1 := cloudhttp.ParseObject(string(headerData))
	claims, ok2 := cloudhttp.ParseObject(string(payloadData))
	if !ok1 || !ok2 {
		return IDTokenClaims{}, ErrMalformed
	}
	if algorithm, _ := cloudhttp.String(header, "alg"); algorithm != "RS256" {
		return IDTokenClaims{}, ErrUnsupportedAlgorithm
	}
	kid, hasKid := cloudhttp.String(header, "kid")
	var key *rsa.PublicKey
	for _, jwk := range keys {
		if jwk.Kty == "RSA" && (!hasKid || (jwk.Kid != nil && *jwk.Kid == kid)) {
			// 与 Swift 相同：只看第一把匹配的密钥，它构造不出来就算找不到。
			key = rsaPublicKey(jwk)
			break
		}
	}
	if key == nil {
		return IDTokenClaims{}, ErrUnknownKey
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], signature) != nil {
		return IDTokenClaims{}, ErrBadSignature
	}
	if value, _ := cloudhttp.String(claims, "iss"); value != issuer {
		return IDTokenClaims{}, ErrWrongIssuer
	}
	audienceOK := false
	switch aud := claims["aud"].(type) {
	case string:
		audienceOK = aud == audience
	case []any:
		// `aud as? [String]`：数组里有不是字符串的元素时整个不算。
		audienceOK = true
		found := false
		for _, item := range aud {
			text, isString := item.(string)
			audienceOK = audienceOK && isString
			found = found || text == audience
		}
		audienceOK = audienceOK && found
	}
	if !audienceOK {
		return IDTokenClaims{}, ErrWrongAudience
	}
	expiry, ok := number(claims["exp"])
	if !ok || !(expiry > float64(now.Add(-60*time.Second).UnixNano())/1e9) {
		return IDTokenClaims{}, ErrExpired
	}
	if value, _ := cloudhttp.String(claims, "nonce"); value != nonce {
		return IDTokenClaims{}, ErrNonceMismatch
	}
	subject, ok := cloudhttp.String(claims, "sub")
	if !ok {
		return IDTokenClaims{}, ErrMalformed
	}
	email, _ := cloudhttp.String(claims, "email")
	return IDTokenClaims{Subject: subject, Email: email}, nil
}

func number(value any) (float64, bool) {
	switch v := value.(type) {
	case int64:
		return float64(v), true
	case float64:
		return v, true
	}
	return 0, false
}

func rsaPublicKey(jwk JWK) *rsa.PublicKey {
	if jwk.N == nil || jwk.E == nil {
		return nil
	}
	modulus, ok1 := base64URLDecode(*jwk.N)
	exponent, ok2 := base64URLDecode(*jwk.E)
	exponent = bytes.TrimLeft(exponent, "\x00")
	if !ok1 || !ok2 || len(modulus) == 0 || len(exponent) == 0 || len(exponent) > 4 {
		return nil
	}
	e := 0
	for _, b := range exponent {
		e = e<<8 | int(b)
	}
	return &rsa.PublicKey{N: new(big.Int).SetBytes(modulus), E: e}
}
